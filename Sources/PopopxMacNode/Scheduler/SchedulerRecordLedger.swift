//
//  SchedulerRecordLedger.swift
//  PopopxMacNode — the persisted execution history of `EngineScheduler`.
//
//  `ledger/scheduler.json` holds terminal job records so that `records()` and
//  the idempotency dedupe survive a restart: a succeeded job's idempotency key
//  must keep meaning "already done" after the process is replaced, or a restart
//  would be a replay hole. Only terminal records are written — an unfinished
//  job is evidence for the in-flight journal (P1-08), not for this file — and
//  a row that arrives non-terminal (torn or foreign write) is not adopted.
//
//  Same on-disk discipline as the other P1-05 ledgers: 0600, O_NOFOLLOW,
//  O_EXLOCK serialisation, POSIX atomic write with fsync of file and directory,
//  corruption quarantined (bytes kept), and a newer schema refused read-only so
//  a future build's history is never silently replaced.
//

import Foundation
import Darwin

/// One terminal job record as it appears on disk. Field names are explicit
/// because this file outlives any single build.
public struct SchedulerPersistedRecord: Codable, Sendable, Equatable {
    public var id: String
    public var idempotencyKey: String?
    public var priority: SchedulerPriority
    public var state: SchedulerTaskState
    public var attempts: Int
    public var maximumAttempts: Int
    public var cost: Int
    public var submittedAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var lastError: String?

    public init(
        id: String,
        idempotencyKey: String?,
        priority: SchedulerPriority,
        state: SchedulerTaskState,
        attempts: Int,
        maximumAttempts: Int,
        cost: Int,
        submittedAt: Date,
        startedAt: Date?,
        finishedAt: Date?,
        lastError: String?
    ) {
        self.id = id
        self.idempotencyKey = idempotencyKey
        self.priority = priority
        self.state = state
        self.attempts = attempts
        self.maximumAttempts = maximumAttempts
        self.cost = cost
        self.submittedAt = submittedAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.lastError = lastError
    }

    init(_ record: SchedulerRecord) {
        self.init(
            id: record.id,
            idempotencyKey: record.idempotencyKey,
            priority: record.priority,
            state: record.state,
            attempts: record.attempts,
            maximumAttempts: record.maximumAttempts,
            cost: record.cost,
            submittedAt: record.submittedAt,
            startedAt: record.startedAt,
            finishedAt: record.finishedAt,
            lastError: record.lastError
        )
    }

    enum CodingKeys: String, CodingKey {
        case id
        case idempotencyKey = "idempotency_key"
        case priority
        case state
        case attempts
        case maximumAttempts = "maximum_attempts"
        case cost
        case submittedAt = "submitted_at"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case lastError = "last_error"
    }
}

struct SchedulerRecordHistoryState: Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var records: [SchedulerPersistedRecord]
}

struct SchedulerRecordHistoryLoad {
    var state: SchedulerRecordHistoryState
    var warning: String?
    var readOnly: Bool

    init(state: SchedulerRecordHistoryState, warning: String? = nil, readOnly: Bool = false) {
        self.state = state
        self.warning = warning
        self.readOnly = readOnly
    }
}

public struct SchedulerHistoryStatus: Sendable, Equatable {
    /// Most recent load or write problem, already scrubbed of paths.
    public var warning: String?
    /// `true` when the file carries a newer schema; writes are refused so the
    /// future build's history survives this one.
    public var readOnly: Bool
    public var writeFailures: Int
    public var persistedRecords: Int
}

enum SchedulerRecordLedgerError: Error, Equatable, NodeStructuredError, CustomStringConvertible {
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
            return "scheduler history 目录创建失败 / directory creation failed: \(detail)"
        case let .permissionFailed(detail):
            return "scheduler history 权限设置失败 / permission change failed: \(detail)"
        case let .unsafePath(detail):
            return "scheduler history 路径不安全，已拒绝 / unsafe history path refused: \(detail)"
        case let .readFailed(detail):
            return "scheduler history 读取失败 / history read failed: \(detail)"
        case let .writeFailed(detail):
            return "scheduler history 写入失败 / history write failed: \(detail)"
        case let .encodingFailed(detail):
            return "scheduler history 编码失败 / history encoding failed: \(detail)"
        case let .corrupted(detail):
            return "scheduler history 数据损坏 / history is corrupted: \(detail)"
        case let .incompatibleSchema(found, supported):
            return "scheduler history schema v\(found) 高于本程序支持的 v\(supported)，拒绝覆盖 / newer history schema v\(found) > supported v\(supported); refusing to overwrite"
        }
    }
}

final class FileSchedulerRecordLedger: @unchecked Sendable {
    private static let tempPrefix = ".scheduler.json.tmp-"
    private static let lockName = ".scheduler.json.lock"

    let url: URL
    private let fileManager = FileManager.default

    init(url: URL) {
        self.url = url
    }

    private var directory: URL { url.deletingLastPathComponent() }
    private var ledgerName: String { url.lastPathComponent }

    // MARK: Load

    func load() throws -> SchedulerRecordHistoryLoad {
        guard let data = try readLedgerDataIfPresent() else {
            return SchedulerRecordHistoryLoad(state: emptyState())
        }
        do {
            return SchedulerRecordHistoryLoad(state: try Self.decode(data))
        } catch let error as SchedulerRecordLedgerError {
            switch error {
            case .incompatibleSchema:
                return SchedulerRecordHistoryLoad(state: emptyState(), warning: error.description, readOnly: true)
            case .corrupted:
                do {
                    let movedTo = try quarantine()
                    return SchedulerRecordHistoryLoad(
                        state: emptyState(),
                        warning: "scheduler history 已损坏，原件已隔离为 \(movedTo)：\(error.description)"
                    )
                } catch {
                    return SchedulerRecordHistoryLoad(
                        state: emptyState(),
                        warning: "scheduler history 已损坏且无法隔离，写入暂停 / corrupt scheduler history could not be quarantined; writes blocked: \(error)",
                        readOnly: true
                    )
                }
            default:
                throw error
            }
        } catch {
            throw SchedulerRecordLedgerError.corrupted(String(describing: error))
        }
    }

    private func emptyState() -> SchedulerRecordHistoryState {
        SchedulerRecordHistoryState(schemaVersion: SchedulerRecordHistoryState.currentSchemaVersion, records: [])
    }

    private func readLedgerDataIfPresent() throws -> Data? {
        var status = stat()
        let present = url.withUnsafeFileSystemRepresentation { lstat($0, &status) == 0 }
        guard present else { return nil }
        let type = status.st_mode & S_IFMT
        if type == S_IFLNK {
            throw SchedulerRecordLedgerError.unsafePath("\(ledgerName) is a symbolic link")
        }
        guard type == S_IFREG else {
            throw SchedulerRecordLedgerError.unsafePath("\(ledgerName) is not a regular file")
        }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw SchedulerRecordLedgerError.readFailed("open errno \(errno)")
        }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else {
            throw SchedulerRecordLedgerError.unsafePath("\(ledgerName) changed type between lstat and open")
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
                throw SchedulerRecordLedgerError.readFailed("read errno \(errno)")
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    static func decode(_ data: Data) throws -> SchedulerRecordHistoryState {
        let decoder = NodeJSON.decoder()

        struct SchemaProbe: Decodable {
            var schemaVersion: Int?
            enum CodingKeys: String, CodingKey {
                case schemaVersion = "schema_version"
            }
        }

        guard let probe = try? decoder.decode(SchemaProbe.self, from: data),
              let found = probe.schemaVersion else {
            throw SchedulerRecordLedgerError.corrupted("missing the schema_version envelope")
        }
        guard found <= SchedulerRecordHistoryState.currentSchemaVersion else {
            throw SchedulerRecordLedgerError.incompatibleSchema(
                found: found,
                supported: SchedulerRecordHistoryState.currentSchemaVersion
            )
        }
        do {
            let envelope = try decoder.decode(Envelope.self, from: data)
            return SchedulerRecordHistoryState(schemaVersion: envelope.schemaVersion, records: envelope.records)
        } catch {
            throw SchedulerRecordLedgerError.corrupted(String(describing: error))
        }
    }

    private struct Envelope: Codable {
        var schemaVersion: Int
        var updatedAt: Date
        var records: [SchedulerPersistedRecord]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case updatedAt = "updated_at"
            case records
        }
    }

    // MARK: Save

    /// Rewrites the history to exactly `records`. One scheduler per process and
    /// a crashed predecessor can no longer write, so no merge: the live ring is
    /// the truth (same reasoning as the in-flight journal).
    func save(_ records: [SchedulerPersistedRecord]) throws {
        try ensureDirectory()
        try withDirectoryDescriptor { descriptor in
            let lockFD = Self.lockName.withCString {
                openat(descriptor, $0, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, mode_t(0o600))
            }
            guard lockFD >= 0 else {
                throw SchedulerRecordLedgerError.writeFailed("lock openat errno \(errno)")
            }
            defer { close(lockFD) }

            var status = stat()
            let present = ledgerName.withCString { fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) == 0 }
            if present && (status.st_mode & S_IFMT) == S_IFLNK {
                throw SchedulerRecordLedgerError.unsafePath("\(ledgerName) is a symbolic link")
            }

            let data = try encodeEnvelope(records)
            try writeAtomically(data, into: descriptor)
            try removeStaleTemps(in: descriptor)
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
            throw SchedulerRecordLedgerError.directoryCreationFailed(String(describing: error))
        }
    }

    private func withDirectoryDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw SchedulerRecordLedgerError.permissionFailed("directory open errno \(errno)")
        }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw SchedulerRecordLedgerError.permissionFailed("directory fstat errno \(errno)")
        }
        guard status.st_uid == getuid() else {
            throw SchedulerRecordLedgerError.unsafePath("\(directory.lastPathComponent) is owned by uid \(status.st_uid)")
        }
        guard fchmod(fd, 0o700) == 0 else {
            throw SchedulerRecordLedgerError.permissionFailed("fchmod 0700 errno \(errno)")
        }
        return try body(fd)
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
            throw SchedulerRecordLedgerError.writeFailed(
                "corrupt scheduler history could not be quarantined, refusing to overwrite: \(error)"
            )
        }
        return destination.lastPathComponent
    }

    private func encodeEnvelope(_ records: [SchedulerPersistedRecord]) throws -> Data {
        let envelope = Envelope(
            schemaVersion: SchedulerRecordHistoryState.currentSchemaVersion,
            updatedAt: Date(),
            records: records
        )
        do {
            return try NodeJSON.encoder(prettyPrinted: true).encode(envelope)
        } catch {
            throw SchedulerRecordLedgerError.encodingFailed(String(describing: error))
        }
    }

    private func writeAtomically(_ data: Data, into descriptor: Int32) throws {
        let tempName = Self.tempPrefix + TextKit.randomToken(bytes: 8)
        let fd = tempName.withCString {
            openat(descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw SchedulerRecordLedgerError.writeFailed("temp openat errno \(errno)")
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
                        throw SchedulerRecordLedgerError.writeFailed("write errno \(errno)")
                    }
                    if written == 0 {
                        throw SchedulerRecordLedgerError.writeFailed("short write")
                    }
                    offset += written
                }
            }
        } catch let error as SchedulerRecordLedgerError {
            throw error
        } catch {
            throw SchedulerRecordLedgerError.writeFailed(String(describing: error))
        }
        guard fsync(fd) == 0 else {
            throw SchedulerRecordLedgerError.writeFailed("fsync errno \(errno)")
        }
        guard tempName.withCString({ temp in
            ledgerName.withCString { name in renameat(descriptor, temp, descriptor, name) == 0 }
        }) else {
            throw SchedulerRecordLedgerError.writeFailed("renameat errno \(errno)")
        }
        renamed = true
        guard fsync(descriptor) == 0 else {
            throw SchedulerRecordLedgerError.writeFailed("directory fsync errno \(errno)")
        }
    }

    private func removeStaleTemps(in descriptor: Int32) throws {
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(Self.tempPrefix) {
            _ = name.withCString { unlinkat(descriptor, $0, 0) }
        }
    }
}
