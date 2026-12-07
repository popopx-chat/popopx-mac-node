//
//  AgentLedgerSupport.swift
//  PopopxMacNode — P2 shared persistence for the Agent extension system.
//
//  One JSON document per subsystem (capabilities, tools, approvals, tasks,
//  idempotency, plugin registry, integration contracts), written with the same
//  hardening the scheduler history already uses: 0700 directory owned by the
//  current uid, O_NOFOLLOW everywhere, O_EXLOCK writer lock, 0600 temp file in
//  the same directory, full write + fsync + renameat + directory fsync. The
//  envelope carries an integer `schema_version`; a newer schema is read-only
//  (never overwritten) and corrupt bytes are quarantined before the store
//  starts empty, so a bad file cannot silently erase the owner's grants.
//
//  Load never throws: every outcome a store must survive (missing, corrupt,
//  newer schema) is a value. Save throws `PersistenceError`; the stores treat a
//  failed security-relevant write as a failed operation, not a warning.
//

import Foundation

/// Strict `major.minor.patch` version, used by tools, integration contracts
/// and plugins. Anything else (leading `v`, pre-release tags, two segments) is
/// refused at parse time instead of being compared by string, where "1.10.0"
/// sorts below "1.9.0".
public struct SemanticVersion: Codable, Sendable, Equatable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]),
              major >= 0, minor >= 0, patch >= 0 else {
            return nil
        }
        self.init(major: major, minor: minor, patch: patch)
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }
}

/// Outcome of reading one agent ledger document.
struct AgentLedgerLoad<State> {
    var state: State
    var warning: String?
    /// `true` when the document must not be overwritten (newer schema, or
    /// corrupt bytes that could not be quarantined).
    var readOnly: Bool

    init(state: State, warning: String? = nil, readOnly: Bool = false) {
        self.state = state
        self.warning = warning
        self.readOnly = readOnly
    }
}

/// Hardened single-document JSON ledger shared by the P2 stores.
struct AgentJSONLedger<State: Codable>: @unchecked Sendable {
    let url: URL
    let schemaVersion: Int
    private let makeEmpty: () -> State
    private let fileManager = FileManager.default

    init(url: URL, schemaVersion: Int, makeEmpty: @escaping () -> State) {
        self.url = url
        self.schemaVersion = schemaVersion
        self.makeEmpty = makeEmpty
    }

    private var directory: URL { url.deletingLastPathComponent() }
    private var ledgerName: String { url.lastPathComponent }
    private var tempPrefix: String { ".\(ledgerName).tmp-" }
    private var lockName: String { ".\(ledgerName).lock" }

    // MARK: - Load

    func load() -> AgentLedgerLoad<State> {
        guard let data = readDataIfPresent() else {
            return AgentLedgerLoad(state: makeEmpty())
        }
        do {
            return AgentLedgerLoad(state: try decode(data))
        } catch let error as PersistenceError {
            switch error {
            case .incompatibleSchema:
                return AgentLedgerLoad(
                    state: makeEmpty(),
                    warning: "\(ledgerName): \(error.description)",
                    readOnly: true
                )
            case .corrupted:
                if let movedTo = quarantine() {
                    return AgentLedgerLoad(
                        state: makeEmpty(),
                        warning: "\(ledgerName) 已损坏，原件已隔离为 \(movedTo)：\(error.description)"
                    )
                }
                return AgentLedgerLoad(
                    state: makeEmpty(),
                    warning: "\(ledgerName) 已损坏且无法隔离，写入暂停 / corrupt \(ledgerName) could not be quarantined; writes blocked",
                    readOnly: true
                )
            default:
                return AgentLedgerLoad(
                    state: makeEmpty(),
                    warning: "\(ledgerName) 读取失败，写入暂停 / unreadable \(ledgerName); writes blocked: \(error.description)",
                    readOnly: true
                )
            }
        } catch {
            return AgentLedgerLoad(
                state: makeEmpty(),
                warning: "\(ledgerName) 读取失败，写入暂停 / unreadable \(ledgerName); writes blocked: \(error)",
                readOnly: true
            )
        }
    }

    private func readDataIfPresent() -> Data? {
        var status = stat()
        let present = url.withUnsafeFileSystemRepresentation { lstat($0, &status) == 0 }
        guard present else { return nil }
        let type = status.st_mode & S_IFMT
        guard type == S_IFREG else {
            // A symlink or directory where the document should be is treated
            // as absent-but-hostile: quarantine handles bytes, not types, so
            // the store starts empty and the read-only flag blocks the write
            // path from following the link.
            return nil
        }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    private struct SchemaProbe: Decodable {
        var schemaVersion: Int?
        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
        }
    }

    private struct Envelope: Codable {
        var schemaVersion: Int
        var savedAt: Date
        var payload: State
        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case savedAt = "saved_at"
            case payload
        }
    }

    func decode(_ data: Data) throws -> State {
        let decoder = NodeJSON.decoder()
        guard let probe = try? decoder.decode(SchemaProbe.self, from: data),
              let found = probe.schemaVersion else {
            throw PersistenceError.corrupted("\(ledgerName): missing the schema_version envelope")
        }
        guard found <= schemaVersion else {
            throw PersistenceError.incompatibleSchema(found: found, supported: schemaVersion)
        }
        do {
            return try decoder.decode(Envelope.self, from: data).payload
        } catch {
            throw PersistenceError.corrupted("\(ledgerName): \(error)")
        }
    }

    // MARK: - Save

    func save(_ state: State) throws {
        try ensureDirectory()
        try withDirectoryDescriptor { descriptor in
            let lockFD = lockName.withCString {
                openat(descriptor, $0, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, mode_t(0o600))
            }
            guard lockFD >= 0 else {
                throw PersistenceError.writeFailed("\(ledgerName): lock openat errno \(errno)")
            }
            defer { close(lockFD) }

            var status = stat()
            let present = ledgerName.withCString { fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) == 0 }
            if present && (status.st_mode & S_IFMT) == S_IFLNK {
                throw PersistenceError.unsafePath("\(ledgerName) is a symbolic link")
            }

            let envelope = Envelope(schemaVersion: schemaVersion, savedAt: Date(), payload: state)
            let data: Data
            do {
                data = try NodeJSON.encoder(prettyPrinted: true).encode(envelope)
            } catch {
                throw PersistenceError.encodingFailed("\(ledgerName): \(error)")
            }
            try writeAtomically(data, into: descriptor)
        }
    }

    private func ensureDirectory() throws {
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw PersistenceError.directoryCreationFailed(String(describing: error))
        }
    }

    private func withDirectoryDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw PersistenceError.permissionFailed("\(ledgerName): directory open errno \(errno)")
        }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw PersistenceError.permissionFailed("\(ledgerName): directory fstat errno \(errno)")
        }
        guard status.st_uid == getuid() else {
            throw PersistenceError.unsafePath("\(directory.lastPathComponent) is owned by uid \(status.st_uid)")
        }
        guard fchmod(fd, 0o700) == 0 else {
            throw PersistenceError.permissionFailed("\(ledgerName): fchmod 0700 errno \(errno)")
        }
        return try body(fd)
    }

    private func quarantine() -> String? {
        let stamp = Int(Date().timeIntervalSince1970)
        var destination = directory.appendingPathComponent("\(ledgerName).corrupt-\(stamp)")
        var suffix = 1
        while fileManager.fileExists(atPath: destination.path) {
            destination = directory.appendingPathComponent("\(ledgerName).corrupt-\(stamp)-\(suffix)")
            suffix += 1
        }
        do {
            try fileManager.moveItem(at: url, to: destination)
            return destination.lastPathComponent
        } catch {
            return nil
        }
    }

    private func writeAtomically(_ data: Data, into descriptor: Int32) throws {
        let tempName = tempPrefix + TextKit.randomToken(bytes: 8)
        let fd = tempName.withCString {
            openat(descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw PersistenceError.writeFailed("\(ledgerName): temp openat errno \(errno)")
        }
        var renamed = false
        defer {
            close(fd)
            if !renamed {
                _ = tempName.withCString { unlinkat(descriptor, $0, 0) }
            }
        }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress?.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw PersistenceError.writeFailed("\(ledgerName): write errno \(errno)")
                }
                if written == 0 {
                    throw PersistenceError.writeFailed("\(ledgerName): short write")
                }
                offset += written
            }
        }
        guard fsync(fd) == 0 else {
            throw PersistenceError.writeFailed("\(ledgerName): fsync errno \(errno)")
        }
        guard tempName.withCString({ temp in
            ledgerName.withCString { name in renameat(descriptor, temp, descriptor, name) == 0 }
        }) else {
            throw PersistenceError.writeFailed("\(ledgerName): renameat errno \(errno)")
        }
        renamed = true
        guard fsync(descriptor) == 0 else {
            throw PersistenceError.writeFailed("\(ledgerName): directory fsync errno \(errno)")
        }
    }
}
