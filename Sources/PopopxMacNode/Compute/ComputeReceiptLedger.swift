import Foundation
import Darwin

/// The compute erasure-receipt history (`ledger/compute.json`) with a versioned
/// envelope. Receipts are signed evidence that a workspace was erased, so the
/// store never silently replaces unreadable bytes: a newer schema is read-only,
/// corruption is quarantined, and a write failure is reported to the caller.
struct ComputeReceiptLedgerState: Equatable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int
    var receipts: [ComputeErasureReceipt]
}

struct ComputeReceiptLedgerLoad {
    var state: ComputeReceiptLedgerState
    var warning: String?
    var readOnly: Bool

    init(state: ComputeReceiptLedgerState, warning: String? = nil, readOnly: Bool = false) {
        self.state = state
        self.warning = warning
        self.readOnly = readOnly
    }
}

enum ComputeReceiptLedgerError: Error, Equatable, NodeStructuredError, CustomStringConvertible {
    case directoryCreationFailed(String)
    case permissionFailed(String)
    case unsafePath(String)
    case readFailed(String)
    case writeFailed(String)
    case encodingFailed(String)
    case corrupted(String)
    case incompatibleSchema(found: Int, supported: Int)

    var category: NodeErrorCategory {
        switch self {
        case .directoryCreationFailed, .writeFailed, .readFailed: return .retryable
        case .permissionFailed, .unsafePath: return .securityViolation
        case .encodingFailed, .corrupted, .incompatibleSchema: return .nonRetryable
        }
    }

    var description: String {
        switch self {
        case let .directoryCreationFailed(detail):
            return "compute ledger 目录创建失败 / directory creation failed: \(detail)"
        case let .permissionFailed(detail):
            return "compute ledger 权限设置失败 / permission change failed: \(detail)"
        case let .unsafePath(detail):
            return "compute ledger 路径不安全，已拒绝 / unsafe ledger path refused: \(detail)"
        case let .readFailed(detail):
            return "compute ledger 读取失败 / ledger read failed: \(detail)"
        case let .writeFailed(detail):
            return "compute ledger 写入失败 / ledger write failed: \(detail)"
        case let .encodingFailed(detail):
            return "compute ledger 编码失败 / ledger encoding failed: \(detail)"
        case let .corrupted(detail):
            return "compute ledger 数据损坏 / ledger is corrupted: \(detail)"
        case let .incompatibleSchema(found, supported):
            return "compute ledger schema v\(found) 高于本程序支持的 v\(supported)，拒绝覆盖 / newer ledger schema v\(found) > supported v\(supported); refusing to overwrite"
        }
    }
}

final class FileComputeReceiptLedger: @unchecked Sendable {
    private static let tempPrefix = ".compute.json.tmp-"
    private static let lockName = ".compute.json.lock"

    let url: URL
    private let fileManager = FileManager.default

    init(url: URL) {
        self.url = url
    }

    private var directory: URL { url.deletingLastPathComponent() }
    private var ledgerName: String { url.lastPathComponent }

    // MARK: Load

    func load() throws -> ComputeReceiptLedgerLoad {
        guard let data = try readLedgerDataIfPresent() else {
            return ComputeReceiptLedgerLoad(state: ComputeReceiptLedgerState(schemaVersion: ComputeReceiptLedgerState.currentSchemaVersion, receipts: []))
        }
        do {
            return ComputeReceiptLedgerLoad(state: try Self.decode(data))
        } catch let error as ComputeReceiptLedgerError {
            switch error {
            case .incompatibleSchema:
                return ComputeReceiptLedgerLoad(state: emptyState(), warning: error.description, readOnly: true)
            case .corrupted:
                do {
                    let movedTo = try quarantine()
                    return ComputeReceiptLedgerLoad(
                        state: emptyState(),
                        warning: "compute ledger 已损坏，原件已隔离为 \(movedTo)：\(error.description)"
                    )
                } catch {
                    return ComputeReceiptLedgerLoad(
                        state: emptyState(),
                        warning: "compute ledger 已损坏且无法隔离，写入暂停 / corrupt compute ledger could not be quarantined; writes blocked: \(error)",
                        readOnly: true
                    )
                }
            default:
                throw error
            }
        } catch {
            throw ComputeReceiptLedgerError.corrupted(String(describing: error))
        }
    }

    private func emptyState() -> ComputeReceiptLedgerState {
        ComputeReceiptLedgerState(schemaVersion: ComputeReceiptLedgerState.currentSchemaVersion, receipts: [])
    }

    private func readLedgerDataIfPresent() throws -> Data? {
        var status = stat()
        let present = url.withUnsafeFileSystemRepresentation { lstat($0, &status) == 0 }
        guard present else { return nil }
        let type = status.st_mode & S_IFMT
        if type == S_IFLNK {
            throw ComputeReceiptLedgerError.unsafePath("\(ledgerName) is a symbolic link")
        }
        guard type == S_IFREG else {
            throw ComputeReceiptLedgerError.unsafePath("\(ledgerName) is not a regular file")
        }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw ComputeReceiptLedgerError.readFailed("open errno \(errno)")
        }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else {
            throw ComputeReceiptLedgerError.unsafePath("\(ledgerName) changed type between lstat and open")
        }
        return try Self.readAll(fd: fd)
    }

    private static func readAll(fd: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw ComputeReceiptLedgerError.readFailed("read errno \(errno)")
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    /// Envelope first, legacy bare receipt array second, anything else is corruption.
    static func decode(_ data: Data) throws -> ComputeReceiptLedgerState {
        let decoder = NodeJSON.decoder()

        struct SchemaProbe: Decodable {
            var schemaVersion: Int?
            enum CodingKeys: String, CodingKey {
                case schemaVersion = "schema_version"
            }
        }

        if let probe = try? decoder.decode(SchemaProbe.self, from: data),
           let found = probe.schemaVersion {
            guard found <= ComputeReceiptLedgerState.currentSchemaVersion else {
                throw ComputeReceiptLedgerError.incompatibleSchema(
                    found: found,
                    supported: ComputeReceiptLedgerState.currentSchemaVersion
                )
            }
            do {
                let envelope = try decoder.decode(Envelope.self, from: data)
                return ComputeReceiptLedgerState(schemaVersion: envelope.schemaVersion, receipts: envelope.receipts)
            } catch {
                throw ComputeReceiptLedgerError.corrupted(String(describing: error))
            }
        }
        if let legacy = try? decoder.decode([ComputeErasureReceipt].self, from: data) {
            return ComputeReceiptLedgerState(schemaVersion: 1, receipts: legacy)
        }
        throw ComputeReceiptLedgerError.corrupted("neither a v2 envelope nor a legacy receipt array")
    }

    private struct Envelope: Codable {
        var schemaVersion: Int
        var updatedAt: Date
        var receipts: [ComputeErasureReceipt]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case updatedAt = "updated_at"
            case receipts
        }
    }

    // MARK: Save

    /// Persists `receipts`, merging with what is on disk so a stale writer never
    /// drops another process's evidence, and returns the merged list.
    func save(_ receipts: [ComputeErasureReceipt], limit: Int) throws -> [ComputeErasureReceipt] {
        try ensureDirectory()
        return try withDirectoryDescriptor { descriptor in
            let lockFD = Self.lockName.withCString {
                openat(descriptor, $0, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, mode_t(0o600))
            }
            guard lockFD >= 0 else {
                throw ComputeReceiptLedgerError.writeFailed("lock openat errno \(errno)")
            }
            defer { close(lockFD) }

            var status = stat()
            let present = ledgerName.withCString { fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) == 0 }
            if present && (status.st_mode & S_IFMT) == S_IFLNK {
                throw ComputeReceiptLedgerError.unsafePath("\(ledgerName) is a symbolic link")
            }

            let current = try currentReceiptsForMerge()
            let merged = Self.merge(current: current, candidate: receipts, limit: limit)
            let data = try encodeEnvelope(merged)
            try writeAtomically(data, into: descriptor)
            try removeStaleTemps(in: descriptor)
            return merged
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
            throw ComputeReceiptLedgerError.directoryCreationFailed(String(describing: error))
        }
    }

    private func withDirectoryDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw ComputeReceiptLedgerError.permissionFailed("directory open errno \(errno)")
        }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw ComputeReceiptLedgerError.permissionFailed("directory fstat errno \(errno)")
        }
        guard status.st_uid == getuid() else {
            throw ComputeReceiptLedgerError.unsafePath("\(directory.lastPathComponent) is owned by uid \(status.st_uid)")
        }
        guard fchmod(fd, 0o700) == 0 else {
            throw ComputeReceiptLedgerError.permissionFailed("fchmod 0700 errno \(errno)")
        }
        return try body(fd)
    }

    private func currentReceiptsForMerge() throws -> [ComputeErasureReceipt] {
        guard let data = try readLedgerDataIfPresent() else { return [] }
        do {
            return try Self.decode(data).receipts
        } catch let error as ComputeReceiptLedgerError {
            if case .incompatibleSchema = error { throw error }
            _ = try quarantine()
            return []
        }
    }

    @discardableResult
    private func quarantine() throws -> String {
        let stamp = Int(Date().timeIntervalSince1970)
        var destination = directory.appendingPathComponent("\(ledgerName).corrupt-\(stamp)")
        var suffix = 1
        while fileManager.fileExists(atPath: destination.path) {
            destination = directory.appendingPathComponent("\(ledgerName).corrupt-\(stamp)-\(suffix)")
            suffix += 1
        }
        do {
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            throw ComputeReceiptLedgerError.writeFailed(
                "corrupt compute ledger could not be quarantined, refusing to overwrite: \(error)"
            )
        }
        return destination.lastPathComponent
    }

    private func encodeEnvelope(_ receipts: [ComputeErasureReceipt]) throws -> Data {
        let envelope = Envelope(
            schemaVersion: ComputeReceiptLedgerState.currentSchemaVersion,
            updatedAt: Date(),
            receipts: receipts
        )
        do {
            return try NodeJSON.encoder(prettyPrinted: true).encode(envelope)
        } catch {
            throw ComputeReceiptLedgerError.encodingFailed(String(describing: error))
        }
    }

    private func writeAtomically(_ data: Data, into descriptor: Int32) throws {
        let tempName = Self.tempPrefix + TextKit.randomToken(bytes: 8)
        let fd = tempName.withCString {
            openat(descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw ComputeReceiptLedgerError.writeFailed("temp openat errno \(errno)")
        }
        var renamed = false
        defer {
            close(fd)
            if !renamed {
                _ = tempName.withCString { unlinkat(descriptor, $0, 0) }
            }
        }
        do {
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = write(fd, raw.baseAddress?.advanced(by: offset), raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw ComputeReceiptLedgerError.writeFailed("write errno \(errno)")
                    }
                    if written == 0 {
                        throw ComputeReceiptLedgerError.writeFailed("short write")
                    }
                    offset += written
                }
            }
        } catch let error as ComputeReceiptLedgerError {
            throw error
        } catch {
            throw ComputeReceiptLedgerError.writeFailed(String(describing: error))
        }
        guard fsync(fd) == 0 else {
            throw ComputeReceiptLedgerError.writeFailed("fsync errno \(errno)")
        }
        guard tempName.withCString({ temp in
            ledgerName.withCString { name in renameat(descriptor, temp, descriptor, name) == 0 }
        }) else {
            throw ComputeReceiptLedgerError.writeFailed("renameat errno \(errno)")
        }
        renamed = true
        guard fsync(descriptor) == 0 else {
            throw ComputeReceiptLedgerError.writeFailed("directory fsync errno \(errno)")
        }
    }

    private func removeStaleTemps(in descriptor: Int32) throws {
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(Self.tempPrefix) {
            _ = name.withCString { unlinkat(descriptor, $0, 0) }
        }
    }

    // MARK: Merge

    /// Receipts are append-only signed evidence. The merge unions both sides by
    /// identity, keeps the newest `limit` by issue time, and never invents or
    /// rewrites a receipt — an older copy of the same evidence simply stays once.
    static func merge(
        current: [ComputeErasureReceipt],
        candidate: [ComputeErasureReceipt],
        limit: Int
    ) -> [ComputeErasureReceipt] {
        func key(_ receipt: ComputeErasureReceipt) -> String {
            "\(receipt.taskID)|\(Int(receipt.issuedAt.timeIntervalSince1970))|\(receipt.receipt)"
        }
        var seen = Set<String>()
        var merged: [ComputeErasureReceipt] = []
        for receipt in current + candidate {
            if seen.insert(key(receipt)).inserted {
                merged.append(receipt)
            }
        }
        let capped = max(limit, 1)
        if merged.count > capped {
            merged.removeFirst(merged.count - capped)
        }
        return merged
    }
}
