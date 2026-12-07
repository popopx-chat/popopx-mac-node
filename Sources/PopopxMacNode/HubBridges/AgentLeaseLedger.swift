//
//  AgentLeaseLedger.swift
//  PopopxMacNode — the disk side of the agent-lease table, made transactional.
//
//  The lease table is a security ledger: a revocation that only lives in memory
//  resurrects on the next launch, and a write failure that answers "ok" is the
//  difference between a lease being dead and secretly alive. So this file:
//
//  * writes atomically — a 0600 temp file created with O_EXCL inside the ledger
//    directory, fsynced, then `renameat` over the ledger, then the directory is
//    fsynced, so a crash leaves either the old file or the new one, never a torn
//    half;
//  * serialises writers across processes with an O_EXLOCK lock file, and merges
//    the on-disk state into every write (see `merge`) so a stale writer can
//    never clobber a revocation it never saw — revocation wins, always;
//  * refuses ambiguous paths: a symlinked or non-regular ledger is never
//    followed, the directory must belong to this user, and both are forced to
//    0700 / 0600;
//  * quarantines, never deletes, a ledger it cannot decode — the unreadable
//    bytes are moved to `<name>.corrupt-<epoch>` and the store starts empty with
//    a warning the console can show;
//  * refuses to overwrite a ledger written by a newer schema than this binary
//    understands, and still loads the pre-versioning bare-array format, so an
//    upgrade never loses the owner's existing leases.
//

import Foundation
import Darwin

// MARK: - Audit event

/// One lifecycle action, carried inside the ledger so it commits in the same
/// atomic write as the mutation it describes. `detail` never carries a token.
public struct AgentLeaseAuditEvent: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var at: Date
    public var verb: String
    public var leaseID: String
    public var outcome: String
    public var detail: String
    public var source: String

    public init(
        id: String = "lea-\(TextKit.fingerprint(UUID().uuidString, length: 12))",
        at: Date,
        verb: String,
        leaseID: String = "",
        outcome: String,
        detail: String = "",
        source: String = ""
    ) {
        self.id = id
        self.at = at
        self.verb = verb
        self.leaseID = leaseID
        self.outcome = outcome
        self.detail = detail
        self.source = source
    }
}

// MARK: - State

public struct AgentLeaseLedgerState: Sendable, Equatable {
    /// 2 = versioned envelope. A bare JSON array on disk is the pre-versioning
    /// format and is read as schema 1.
    public static let currentSchemaVersion = 2
    public static let auditLimit = 100

    public var schemaVersion: Int
    public var records: [AgentLeaseRecord]
    public var audit: [AgentLeaseAuditEvent]

    public init(
        schemaVersion: Int = AgentLeaseLedgerState.currentSchemaVersion,
        records: [AgentLeaseRecord],
        audit: [AgentLeaseAuditEvent] = []
    ) {
        self.schemaVersion = schemaVersion
        self.records = records
        self.audit = audit
    }

    public static let empty = AgentLeaseLedgerState(records: [], audit: [])
}

/// What a load produced, plus whatever the operator must be told.
public struct AgentLeaseLedgerLoad: Sendable, Equatable {
    public var state: AgentLeaseLedgerState
    /// Human-readable note: quarantine location, incompatible schema, …
    public var warning: String?
    /// `true` when writing would destroy data this binary cannot understand.
    public var readOnly: Bool

    public init(state: AgentLeaseLedgerState, warning: String? = nil, readOnly: Bool = false) {
        self.state = state
        self.warning = warning
        self.readOnly = readOnly
    }
}

// MARK: - Errors

public enum AgentLeasePersistenceError: Error, Equatable, Sendable, CustomStringConvertible {
    case directoryCreationFailed(String)
    case permissionFailed(String)
    case unsafePath(String)
    case readFailed(String)
    case writeFailed(String)
    case corrupted(String)
    case incompatibleSchema(found: Int, supported: Int)
    case encodingFailed(String)

    public var description: String {
        switch self {
        case let .directoryCreationFailed(detail):
            return "ledger 目录创建失败 / directory creation failed: \(detail)"
        case let .permissionFailed(detail):
            return "ledger 权限设置失败 / permission change failed: \(detail)"
        case let .unsafePath(detail):
            return "ledger 路径不安全，已拒绝 / unsafe ledger path refused: \(detail)"
        case let .readFailed(detail):
            return "ledger 读取失败 / ledger read failed: \(detail)"
        case let .writeFailed(detail):
            return "ledger 写入失败 / ledger write failed: \(detail)"
        case let .corrupted(detail):
            return "ledger 数据损坏 / ledger is corrupted: \(detail)"
        case let .incompatibleSchema(found, supported):
            return "ledger schema v\(found) 高于本程序支持的 v\(supported)，拒绝覆盖 / newer ledger schema v\(found) > supported v\(supported); refusing to overwrite"
        case let .encodingFailed(detail):
            return "ledger 编码失败 / ledger encoding failed: \(detail)"
        }
    }
}

// MARK: - Contract

public protocol AgentLeaseLedgerStoring: Sendable {
    func load() throws -> AgentLeaseLedgerLoad
    /// Persists `state`, merging it with whatever is on disk, and returns the
    /// merged state the caller must adopt as its new truth.
    func save(_ state: AgentLeaseLedgerState) throws -> AgentLeaseLedgerState
}

// MARK: - File store

public final class FileAgentLeaseLedger: AgentLeaseLedgerStoring, @unchecked Sendable {
    private static let tempPrefix = ".agent-leases.tmp-"
    private static let lockName = ".agent-leases.lock"

    public let url: URL
    public let fileManager = FileManager.default

    public init(url: URL) {
        self.url = url
    }

    private var directory: URL { url.deletingLastPathComponent() }
    private var ledgerName: String { url.lastPathComponent }

    // MARK: Load

    public func load() throws -> AgentLeaseLedgerLoad {
        guard let data = try readLedgerDataIfPresent() else {
            return AgentLeaseLedgerLoad(state: .empty)
        }
        do {
            return AgentLeaseLedgerLoad(state: try Self.decode(data))
        } catch let error as AgentLeasePersistenceError {
            switch error {
            case .incompatibleSchema:
                // Never quarantine or overwrite data a newer binary wrote.
                return AgentLeaseLedgerLoad(state: .empty, warning: error.description, readOnly: true)
            case .corrupted:
                // Quarantine, never delete: the original bytes stay on disk
                // under a `.corrupt-<epoch>` name for a human to inspect.
                do {
                    let movedTo = try quarantine()
                    return AgentLeaseLedgerLoad(
                        state: .empty,
                        warning: "ledger 已损坏，原件已隔离为 \(movedTo)：\(error.description) / corrupt ledger quarantined; starting from an empty table"
                    )
                } catch {
                    return AgentLeaseLedgerLoad(
                        state: .empty,
                        warning: "ledger 已损坏且无法隔离，写入暂停 / corrupt ledger could not be quarantined; writes blocked: \(error)",
                        readOnly: true
                    )
                }
            default:
                throw error
            }
        } catch {
            throw AgentLeasePersistenceError.corrupted(String(describing: error))
        }
    }

    private func readLedgerDataIfPresent() throws -> Data? {
        var status = stat()
        let present = url.withUnsafeFileSystemRepresentation { lstat($0, &status) == 0 }
        guard present else { return nil }
        let type = status.st_mode & S_IFMT
        if type == S_IFLNK {
            throw AgentLeasePersistenceError.unsafePath("\(ledgerName) is a symbolic link")
        }
        guard type == S_IFREG else {
            throw AgentLeasePersistenceError.unsafePath("\(ledgerName) is not a regular file")
        }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw AgentLeasePersistenceError.readFailed("open errno \(errno)")
        }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else {
            throw AgentLeasePersistenceError.unsafePath("\(ledgerName) changed type between lstat and open")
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
                throw AgentLeasePersistenceError.readFailed("read errno \(errno)")
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    /// Envelope first, bare legacy array second, anything else is corruption.
    static func decode(_ data: Data) throws -> AgentLeaseLedgerState {
        let decoder = NodeJSON.decoder()

        struct SchemaProbe: Decodable {
            var schemaVersion: Int?
            enum CodingKeys: String, CodingKey {
                case schemaVersion = "schema_version"
            }
        }

        if let probe = try? decoder.decode(SchemaProbe.self, from: data),
           let found = probe.schemaVersion {
            guard found <= AgentLeaseLedgerState.currentSchemaVersion else {
                throw AgentLeasePersistenceError.incompatibleSchema(
                    found: found,
                    supported: AgentLeaseLedgerState.currentSchemaVersion
                )
            }
            do {
                let envelope = try decoder.decode(Envelope.self, from: data)
                return AgentLeaseLedgerState(
                    schemaVersion: envelope.schemaVersion,
                    records: envelope.records,
                    audit: envelope.audit ?? []
                )
            } catch {
                throw AgentLeasePersistenceError.corrupted(String(describing: error))
            }
        }
        if let legacy = try? decoder.decode([AgentLeaseRecord].self, from: data) {
            return AgentLeaseLedgerState(schemaVersion: 1, records: legacy, audit: [])
        }
        throw AgentLeasePersistenceError.corrupted("neither a v2 envelope nor a legacy record array")
    }

    private struct Envelope: Codable {
        var schemaVersion: Int
        var records: [AgentLeaseRecord]
        var audit: [AgentLeaseAuditEvent]?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case records, audit
        }
    }

    // MARK: Save

    public func save(_ state: AgentLeaseLedgerState) throws -> AgentLeaseLedgerState {
        try ensureDirectory()
        return try withDirectoryDescriptor { descriptor in
            // O_EXLOCK: blocks until every other writer is done, and releases on
            // close. The lock file itself is 0600 inside a 0700 directory.
            let lockFD = Self.lockName.withCString {
                openat(descriptor, $0, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, mode_t(0o600))
            }
            guard lockFD >= 0 else {
                throw AgentLeasePersistenceError.writeFailed("lock openat errno \(errno)")
            }
            defer { close(lockFD) }

            var status = stat()
            let present = ledgerName.withCString { fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) == 0 }
            if present && (status.st_mode & S_IFMT) == S_IFLNK {
                throw AgentLeasePersistenceError.unsafePath("\(ledgerName) is a symbolic link")
            }

            // Re-read under the lock and merge: a revocation written by another
            // process since our last load must survive this write.
            let current = try currentStateForMerge()
            let merged = Self.merge(current: current, candidate: state)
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
            throw AgentLeasePersistenceError.directoryCreationFailed(String(describing: error))
        }
    }

    private func withDirectoryDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw AgentLeasePersistenceError.permissionFailed("directory open errno \(errno)")
        }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw AgentLeasePersistenceError.permissionFailed("directory fstat errno \(errno)")
        }
        guard status.st_uid == getuid() else {
            throw AgentLeasePersistenceError.unsafePath("\(directory.lastPathComponent) is owned by uid \(status.st_uid)")
        }
        guard fchmod(fd, 0o700) == 0 else {
            throw AgentLeasePersistenceError.permissionFailed("fchmod 0700 errno \(errno)")
        }
        return try body(fd)
    }

    private func currentStateForMerge() throws -> AgentLeaseLedgerState {
        guard let data = try readLedgerDataIfPresent() else { return .empty }
        do {
            return try Self.decode(data)
        } catch let error as AgentLeasePersistenceError {
            if case .incompatibleSchema = error { throw error }
            // Corrupt ledger discovered under the lock: quarantine it (never
            // delete) and treat the disk as empty so this write can proceed.
            _ = try quarantine()
            return .empty
        }
    }

    @discardableResult
    private func quarantine() throws -> String {
        let stamp = Int(Date().timeIntervalSince1970)
        var destination = url.deletingLastPathComponent()
            .appendingPathComponent("\(ledgerName).corrupt-\(stamp)")
        var suffix = 1
        while fileManager.fileExists(atPath: destination.path) {
            destination = url.deletingLastPathComponent()
                .appendingPathComponent("\(ledgerName).corrupt-\(stamp)-\(suffix)")
            suffix += 1
        }
        do {
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            throw AgentLeasePersistenceError.writeFailed(
                "corrupt ledger could not be quarantined, refusing to overwrite: \(error)"
            )
        }
        return destination.lastPathComponent
    }

    private func encodeEnvelope(_ state: AgentLeaseLedgerState) throws -> Data {
        let envelope = Envelope(
            schemaVersion: AgentLeaseLedgerState.currentSchemaVersion,
            records: state.records,
            audit: Array(state.audit.suffix(AgentLeaseLedgerState.auditLimit))
        )
        do {
            return try NodeJSON.encoder(prettyPrinted: true).encode(envelope)
        } catch {
            throw AgentLeasePersistenceError.encodingFailed(String(describing: error))
        }
    }

    private func writeAtomically(_ data: Data, into descriptor: Int32) throws {
        let tempName = Self.tempPrefix + TextKit.randomToken(bytes: 8)
        let fd = tempName.withCString {
            openat(descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw AgentLeasePersistenceError.writeFailed("temp openat errno \(errno)")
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
                        throw AgentLeasePersistenceError.writeFailed("write errno \(errno)")
                    }
                    if written == 0 {
                        throw AgentLeasePersistenceError.writeFailed("short write")
                    }
                    offset += written
                }
            }
        } catch let error as AgentLeasePersistenceError {
            throw error
        } catch {
            throw AgentLeasePersistenceError.writeFailed(String(describing: error))
        }
        guard fsync(fd) == 0 else {
            throw AgentLeasePersistenceError.writeFailed("fsync errno \(errno)")
        }
        guard tempName.withCString({ temp in
            ledgerName.withCString { name in renameat(descriptor, temp, descriptor, name) == 0 }
        }) else {
            throw AgentLeasePersistenceError.writeFailed("renameat errno \(errno)")
        }
        renamed = true
        // The rename itself must be durable before success is reported.
        guard fsync(descriptor) == 0 else {
            throw AgentLeasePersistenceError.writeFailed("directory fsync errno \(errno)")
        }
    }

    private func removeStaleTemps(in descriptor: Int32) throws {
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(Self.tempPrefix) {
            _ = name.withCString { unlinkat(descriptor, $0, 0) }
        }
    }

    // MARK: Merge

    /// Reconciles two views of the same ledger. Record versions order the
    /// mutations; on a version tie the *most restrictive* record wins, so a
    /// stale resume can never undo a freeze, and a revocation is monotonic —
    /// there is no verb that unfreezes it, so no merge may.
    static func merge(
        current: AgentLeaseLedgerState,
        candidate: AgentLeaseLedgerState
    ) -> AgentLeaseLedgerState {
        var byID: [String: AgentLeaseRecord] = [:]
        for record in current.records { byID[record.id] = record }
        for record in candidate.records {
            guard let existing = byID[record.id] else {
                byID[record.id] = record
                continue
            }
            byID[record.id] = reconcile(existing, record)
        }
        let records = byID.values.sorted { lhs, rhs in
            lhs.createdAt != rhs.createdAt ? lhs.createdAt < rhs.createdAt : lhs.id < rhs.id
        }

        var eventsByID: [String: AgentLeaseAuditEvent] = [:]
        for event in current.audit + candidate.audit { eventsByID[event.id] = event }
        let audit = eventsByID.values
            .sorted { lhs, rhs in
                lhs.at != rhs.at ? lhs.at < rhs.at : lhs.id < rhs.id
            }
            .suffix(AgentLeaseLedgerState.auditLimit)

        return AgentLeaseLedgerState(
            schemaVersion: AgentLeaseLedgerState.currentSchemaVersion,
            records: records,
            audit: Array(audit)
        )
    }

    private static func reconcile(_ disk: AgentLeaseRecord, _ candidate: AgentLeaseRecord) -> AgentLeaseRecord {
        var merged: AgentLeaseRecord
        if disk.version != candidate.version {
            merged = disk.version > candidate.version ? disk : candidate
        } else {
            merged = disk
            merged.frozenAt = [disk.frozenAt, candidate.frozenAt].compactMap { $0 }.min()
            merged.expiresAt = min(disk.expiresAt, candidate.expiresAt)
        }
        // Revocation is monotonic no matter which side is newer.
        merged.revokedAt = [disk.revokedAt, candidate.revokedAt].compactMap { $0 }.min()
        merged.useCount = max(disk.useCount, candidate.useCount)
        merged.lastUsedAt = [disk.lastUsedAt, candidate.lastUsedAt].compactMap { $0 }.max()
        return merged
    }
}

// MARK: - In-memory double used by tests and previews

public final class InMemoryAgentLeaseLedger: AgentLeaseLedgerStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: AgentLeaseLedgerState
    /// When non-nil, every `save` throws it — the fault-injection switch for
    /// deterministic persistence-failure tests.
    public var saveError: AgentLeasePersistenceError?
    public private(set) var saveCount = 0

    public init(state: AgentLeaseLedgerState = .empty) {
        self.state = state
    }

    public func load() throws -> AgentLeaseLedgerLoad {
        lock.lock(); defer { lock.unlock() }
        return AgentLeaseLedgerLoad(state: state)
    }

    public func save(_ candidate: AgentLeaseLedgerState) throws -> AgentLeaseLedgerState {
        lock.lock(); defer { lock.unlock() }
        saveCount += 1
        if let saveError { throw saveError }
        state = FileAgentLeaseLedger.merge(current: state, candidate: candidate)
        return state
    }
}
