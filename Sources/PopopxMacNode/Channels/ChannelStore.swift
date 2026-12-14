//
//  ChannelStore.swift
//  PopopxMacNode — POPOPX Channels: storage layout and the one hardened ledger.
//
//  Layout (all under the node root, never served as a directory):
//    channels/index.json                      this ledger
//    channels/<channel>/…                      media, manifests, inbox
//    vault/channels/<channel>.signing.key      Ed25519 seed, 0600, O_NOFOLLOW
//    vault/channels/access.key                 token HMAC key, 0600
//    vault/channels/content/<c>--<v>.key       per-video content key, 0600
//

import Foundation
import CryptoKit

/// Hardened seed file access with caller-chosen names. Same rules as
/// `MeshKeyFileStore`: 0700 directory, O_NOFOLLOW, 0600, temp+fsync+rename.
struct ChannelKeyFiles: Sendable {
    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    func loadOrCreate(name: String) throws -> Data {
        try ensureDirectory(directory)
        let url = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) {
            return try readSeed(name: name)
        }
        let seed = MeshCrypto.randomBytes(32)
        try writeSeed(seed, name: name)
        return seed
    }

    func readSeed(name: String) throws -> Data {
        let url = directory.appendingPathComponent(name)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw ChannelFailure.failed("channel key file cannot be opened safely")
        }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = read(fd, &buffer, 64)
        guard count == 32 else {
            throw ChannelFailure.failed("channel key file is not a 32-byte seed")
        }
        return Data(buffer.prefix(count))
    }

    func writeSeed(_ seed: Data, name: String) throws {
        guard seed.count == 32 else { throw ChannelFailure.invalid("a key seed must be 32 bytes") }
        try ensureDirectory(directory)
        let temporary = directory.appendingPathComponent(".tmp-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ChannelFailure.failed("cannot create a channel key temp file") }
        var failed = false
        seed.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let step = write(fd, raw.baseAddress!.advanced(by: written), raw.count - written)
                if step <= 0 { failed = true; return }
                written += step
            }
        }
        if failed || fsync(fd) != 0 {
            close(fd)
            unlink(temporary.path)
            throw ChannelFailure.failed("channel key write failed")
        }
        close(fd)
        let url = directory.appendingPathComponent(name)
        if rename(temporary.path, url.path) != 0 {
            unlink(temporary.path)
            throw ChannelFailure.failed("channel key rename failed")
        }
        let directoryFD = open(directory.path, O_RDONLY)
        if directoryFD >= 0 {
            fsync(directoryFD)
            close(directoryFD)
        }
    }

    func exists(name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }

    func remove(name: String) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }

    private func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw ChannelFailure.refused("the channel key path is not a directory")
            }
        } else {
            do {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw ChannelFailure.failed("cannot create the channel key directory")
            }
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}

/// One actor per node, one JSON document. Mutations are validate-then-save;
/// a failed save surfaces as a failed operation, never a silent warning.
actor ChannelStore {
    private let root: URL
    private let keys: ChannelKeyFiles
    private let contentKeys: ChannelKeyFiles
    private let ledger: AgentJSONLedger<ChannelLedgerState>

    private var state = ChannelLedgerState()
    private var loaded = false
    private(set) var readOnly = false
    private(set) var warning: String?

    init(
        root: URL = AppPaths.channels,
        ledgerURL: URL = AppPaths.channelLedgerFile,
        keyDirectory: URL = AppPaths.channelKeyDirectory,
        contentKeyDirectory: URL = AppPaths.channelContentKeyDirectory
    ) {
        self.root = root
        self.keys = ChannelKeyFiles(directory: keyDirectory)
        self.contentKeys = ChannelKeyFiles(directory: contentKeyDirectory)
        self.ledger = AgentJSONLedger(
            url: ledgerURL, schemaVersion: 1, makeEmpty: { ChannelLedgerState() }
        )
    }

    // MARK: Ledger

    func current() -> ChannelLedgerState {
        ensureLoaded()
        return state
    }

    func update(_ body: (inout ChannelLedgerState) throws -> Void) throws {
        ensureLoaded()
        guard !readOnly else {
            throw ChannelFailure.failed("the channels ledger is read-only: \(warning ?? "schema or corruption")")
        }
        var next = state
        try body(&next)
        trim(&next)
        do {
            try ledger.save(next)
        } catch {
            throw ChannelFailure.failed("could not save the channels ledger: \(error)")
        }
        state = next
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        let outcome = ledger.load()
        state = outcome.state
        warning = outcome.warning
        readOnly = outcome.readOnly
    }

    private func trim(_ state: inout ChannelLedgerState) {
        if state.receipts.count > ChannelLimits.ledgerReceiptRows {
            state.receipts.removeFirst(state.receipts.count - ChannelLimits.ledgerReceiptRows)
        }
        if state.earnings.count > ChannelLimits.ledgerEarningsRows {
            state.earnings.removeFirst(state.earnings.count - ChannelLimits.ledgerEarningsRows)
        }
        if state.announcements.count > ChannelLimits.ledgerAnnouncementRows {
            state.announcements.removeFirst(state.announcements.count - ChannelLimits.ledgerAnnouncementRows)
        }
        if state.audit.count > ChannelLimits.ledgerAuditRows {
            state.audit.removeFirst(state.audit.count - ChannelLimits.ledgerAuditRows)
        }
        if state.badges.count > ChannelLimits.ledgerReceiptRows {
            state.badges.removeFirst(state.badges.count - ChannelLimits.ledgerReceiptRows)
        }
        if state.tasks.count > 512 {
            state.tasks.removeFirst(state.tasks.count - 512)
        }
        if state.mirrors.count > 64 {
            state.mirrors.removeFirst(state.mirrors.count - 64)
        }
        if state.btcpayBindings.count > ChannelLimits.btcpayBindingRows {
            state.btcpayBindings.removeFirst(
                state.btcpayBindings.count - ChannelLimits.btcpayBindingRows)
        }
        if state.btcpayInvoices.count > ChannelLimits.btcpayInvoiceRows {
            state.btcpayInvoices.removeFirst(
                state.btcpayInvoices.count - ChannelLimits.btcpayInvoiceRows)
        }
    }

    // MARK: Directories

    func channelDirectory(_ channelID: String) -> URL {
        root.appendingPathComponent(channelID, isDirectory: true)
    }

    func inboxDirectory(_ channelID: String) -> URL {
        channelDirectory(channelID).appendingPathComponent("inbox", isDirectory: true)
    }

    func videoDirectory(channel: String, video: String) -> URL {
        channelDirectory(channel)
            .appendingPathComponent("videos", isDirectory: true)
            .appendingPathComponent(video, isDirectory: true)
    }

    func partialVideoDirectory(channel: String, video: String) -> URL {
        channelDirectory(channel)
            .appendingPathComponent("videos", isDirectory: true)
            .appendingPathComponent(".partial-\(video)", isDirectory: true)
    }

    /// Staging area for chunked external ingests. The caller validates the
    /// upload id (alphanumeric/underscore/hyphen) before building names.
    func ingestDirectory(_ channelID: String) -> URL {
        channelDirectory(channelID).appendingPathComponent("ingest", isDirectory: true)
    }

    func ensureIngestDirectory(_ channelID: String) throws -> URL {
        let directory = ingestDirectory(channelID)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ChannelFailure.failed("could not create the ingest staging directory")
        }
        return directory
    }

    func ingestPartURL(channel: String, uploadId: String) -> URL {
        ingestDirectory(channel).appendingPathComponent(".upload-\(uploadId).part")
    }

    func ingestMetaURL(channel: String, uploadId: String) -> URL {
        ingestDirectory(channel).appendingPathComponent(".upload-\(uploadId).json")
    }

    func ensureChannelLayout(_ channelID: String) throws {
        let directories = [
            channelDirectory(channelID),
            inboxDirectory(channelID),
            channelDirectory(channelID).appendingPathComponent("videos", isDirectory: true)
        ]
        for url in directories {
            do {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw ChannelFailure.failed("could not create the channel directory")
            }
        }
    }

    /// The inbox file named by `name`; refuses anything that is not a single
    /// regular-file component inside the channel's inbox.
    func inboxFile(channel: String, name: String) throws -> URL {
        guard !name.isEmpty, name.count <= 200,
              !name.hasPrefix("."),
              !name.contains("/"), !name.contains("\\"),
              name.range(of: "^[^\\x00-\\x1f]+$", options: .regularExpression) != nil else {
            throw ChannelFailure.invalid("the inbox name must be a single plain file name")
        }
        let url = inboxDirectory(channel).appendingPathComponent(name)
        var status = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &status) }) == 0,
              (status.st_mode & S_IFMT) == S_IFREG else {
            throw ChannelFailure.notFound("no inbox file named \(name)")
        }
        return url
    }

    func inboxFiles(channel: String) -> [URL] {
        let directory = inboxDirectory(channel)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.filter { url in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true else { return false }
            let ext = url.pathExtension.lowercased()
            return ["mp4", "mov", "m4v", "avi", "mkv", "webm"].contains(ext)
        }.sorted { left, right in
            let leftDate = (try? left.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rightDate = (try? right.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return leftDate > rightDate
        }
    }

    // MARK: Keys

    func signingKey(_ channel: String) throws -> Curve25519.Signing.PrivateKey {
        let seed = try keys.loadOrCreate(name: "\(channel).signing.key")
        do {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        } catch {
            throw ChannelFailure.failed("the channel signing key file is not a usable Ed25519 seed")
        }
    }

    func accessKey() throws -> Data {
        try keys.loadOrCreate(name: "access.key")
    }

    func contentKey(channel: String, video: String) throws -> Data {
        try contentKeys.loadOrCreate(name: "\(channel)--\(video).key")
    }

    func contentKeyIfPresent(channel: String, video: String) -> Data? {
        guard contentKeys.exists(name: "\(channel)--\(video).key") else { return nil }
        return try? contentKeys.readSeed(name: "\(channel)--\(video).key")
    }

    func deleteContentKey(channel: String, video: String) {
        contentKeys.remove(name: "\(channel)--\(video).key")
    }

    // MARK: Media files

    /// Resolves a manifest-relative segment name inside one video directory.
    /// Rejects traversal, absolute paths and symlinked components; the caller
    /// must still have the name on the signed manifest.
    func mediaFile(channel: String, video: String, name: String) throws -> URL {
        guard !name.isEmpty, name.count <= 300,
              !name.hasPrefix("/"), !name.hasPrefix("."),
              !name.contains(".."), !name.contains("\\"),
              name.range(of: "^[A-Za-z0-9._/-]+$", options: .regularExpression) != nil else {
            throw ChannelFailure.notFound("the segment name is not a manifest-relative file")
        }
        let base = videoDirectory(channel: channel, video: video)
        let url = base.appendingPathComponent(name)
        let standard = url.standardizedFileURL
        guard standard.path.hasPrefix(base.standardizedFileURL.path + "/") else {
            throw ChannelFailure.notFound("the segment name escapes the video directory")
        }
        var status = stat()
        guard standard.withUnsafeFileSystemRepresentation({ lstat($0, &status) }) == 0,
              (status.st_mode & S_IFMT) == S_IFREG else {
            throw ChannelFailure.notFound("no media file with that name")
        }
        return standard
    }
}
