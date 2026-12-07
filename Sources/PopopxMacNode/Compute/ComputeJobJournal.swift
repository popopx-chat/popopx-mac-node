//
//  ComputeJobJournal.swift
//  PopopxMacNode — the crash-surviving record of admitted compute jobs.
//
//  One row per admitted job, written before the job starts and removed only
//  when it reaches a terminal state. The row carries identity and phase only —
//  never the request payload, the capability token or any path — so a crash
//  leaves evidence of *what was unfinished*, not a second copy of user data.
//

import Foundation
import Darwin

struct ComputeInflightEntry: Codable, Sendable, Equatable {
    enum Phase: String, Codable, Sendable, Equatable {
        case queued, running
    }

    var taskID: String
    var worker: String
    var retention: String
    var phase: Phase
    var createdAt: Date
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case worker, retention, phase
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct ComputeJobJournalState: Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var entries: [ComputeInflightEntry]
}

struct ComputeJobJournalLoad {
    var state: ComputeJobJournalState
    var warning: String?
    var readOnly: Bool

    init(state: ComputeJobJournalState, warning: String? = nil, readOnly: Bool = false) {
        self.state = state
        self.warning = warning
        self.readOnly = readOnly
    }
}

enum ComputeJobJournalError: Error, Equatable, NodeStructuredError, CustomStringConvertible {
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
            return "compute 任务日志目录创建失败 / directory creation failed: \(detail)"
        case let .permissionFailed(detail):
            return "compute 任务日志权限设置失败 / permission change failed: \(detail)"
        case let .unsafePath(detail):
            return "compute 任务日志路径不安全，已拒绝 / unsafe journal path refused: \(detail)"
        case let .readFailed(detail):
            return "compute 任务日志读取失败 / journal read failed: \(detail)"
        case let .writeFailed(detail):
            return "compute 任务日志写入失败 / journal write failed: \(detail)"
        case let .encodingFailed(detail):
            return "compute 任务日志编码失败 / journal encoding failed: \(detail)"
        case let .corrupted(detail):
            return "compute 任务日志损坏 / journal is corrupted: \(detail)"
        case let .incompatibleSchema(found, supported):
            return "compute 任务日志 schema v\(found) 高于本程序支持的 v\(supported)，拒绝覆盖 / newer journal schema v\(found) > supported v\(supported); refusing to overwrite"
        }
    }
}

/// `ledger/inflight.json` — sibling of the receipt ledger, same on-disk
/// discipline: 0600, O_NOFOLLOW, O_EXLOCK serialisation, POSIX atomic write
/// with fsync of file and directory, corruption quarantined (never silently
/// replaced), and a newer schema refused read-only.
final class FileComputeJobJournal: @unchecked Sendable {
    private static let tempPrefix = ".inflight.json.tmp-"
    private static let lockName = ".inflight.json.lock"

    let url: URL
    private let fileManager = FileManager.default

    init(url: URL) {
        self.url = url
    }

    private var directory: URL { url.deletingLastPathComponent() }
    private var journalName: String { url.lastPathComponent }

    // MARK: Load

    func load() throws -> ComputeJobJournalLoad {
        guard let data = try readJournalDataIfPresent() else {
            return ComputeJobJournalLoad(
                state: ComputeJobJournalState(schemaVersion: ComputeJobJournalState.currentSchemaVersion, entries: [])
            )
        }
        do {
            return ComputeJobJournalLoad(state: try Self.decode(data))
        } catch let error as ComputeJobJournalError {
            switch error {
            case .incompatibleSchema:
                return ComputeJobJournalLoad(state: emptyState(), warning: error.description, readOnly: true)
            case .corrupted:
                do {
                    let movedTo = try quarantine()
                    return ComputeJobJournalLoad(
                        state: emptyState(),
                        warning: "compute 任务日志已损坏，原件已隔离为 \(movedTo)：\(error.description)"
                    )
                } catch {
                    return ComputeJobJournalLoad(
                        state: emptyState(),
                        warning: "compute 任务日志已损坏且无法隔离，写入暂停 / corrupt journal could not be quarantined; writes blocked: \(error)",
                        readOnly: true
                    )
                }
            default:
                throw error
            }
        } catch {
            throw ComputeJobJournalError.corrupted(String(describing: error))
        }
    }

    private func emptyState() -> ComputeJobJournalState {
        ComputeJobJournalState(schemaVersion: ComputeJobJournalState.currentSchemaVersion, entries: [])
    }

    private func readJournalDataIfPresent() throws -> Data? {
        var status = stat()
        let present = url.withUnsafeFileSystemRepresentation { lstat($0, &status) == 0 }
        guard present else { return nil }
        let type = status.st_mode & S_IFMT
        if type == S_IFLNK {
            throw ComputeJobJournalError.unsafePath("\(journalName) is a symbolic link")
        }
        guard type == S_IFREG else {
            throw ComputeJobJournalError.unsafePath("\(journalName) is not a regular file")
        }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw ComputeJobJournalError.readFailed("open errno \(errno)")
        }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else {
            throw ComputeJobJournalError.unsafePath("\(journalName) changed type between lstat and open")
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
                throw ComputeJobJournalError.readFailed("read errno \(errno)")
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    static func decode(_ data: Data) throws -> ComputeJobJournalState {
        let decoder = NodeJSON.decoder()

        struct SchemaProbe: Decodable {
            var schemaVersion: Int?
            enum CodingKeys: String, CodingKey {
                case schemaVersion = "schema_version"
            }
        }

        guard let probe = try? decoder.decode(SchemaProbe.self, from: data),
              let found = probe.schemaVersion else {
            throw ComputeJobJournalError.corrupted("missing the schema_version envelope")
        }
        guard found <= ComputeJobJournalState.currentSchemaVersion else {
            throw ComputeJobJournalError.incompatibleSchema(
                found: found,
                supported: ComputeJobJournalState.currentSchemaVersion
            )
        }
        do {
            let envelope = try decoder.decode(Envelope.self, from: data)
            return ComputeJobJournalState(schemaVersion: envelope.schemaVersion, entries: envelope.entries)
        } catch {
            throw ComputeJobJournalError.corrupted(String(describing: error))
        }
    }

    private struct Envelope: Codable {
        var schemaVersion: Int
        var updatedAt: Date
        var entries: [ComputeInflightEntry]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case updatedAt = "updated_at"
            case entries
        }
    }

    // MARK: Save

    /// Rewrites the journal to exactly `entries`. Unlike the receipt ledger
    /// there is no merge: there is one manager per process, and a crashed
    /// predecessor can no longer write, so the live process's list is the truth.
    func save(_ entries: [ComputeInflightEntry]) throws {
        try ensureDirectory()
        try withDirectoryDescriptor { descriptor in
            let lockFD = Self.lockName.withCString {
                openat(descriptor, $0, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, mode_t(0o600))
            }
            guard lockFD >= 0 else {
                throw ComputeJobJournalError.writeFailed("lock openat errno \(errno)")
            }
            defer { close(lockFD) }

            var status = stat()
            let present = journalName.withCString { fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) == 0 }
            if present && (status.st_mode & S_IFMT) == S_IFLNK {
                throw ComputeJobJournalError.unsafePath("\(journalName) is a symbolic link")
            }

            let data = try encodeEnvelope(entries)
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
            throw ComputeJobJournalError.directoryCreationFailed(String(describing: error))
        }
    }

    private func withDirectoryDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw ComputeJobJournalError.permissionFailed("directory open errno \(errno)")
        }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw ComputeJobJournalError.permissionFailed("directory fstat errno \(errno)")
        }
        guard status.st_uid == getuid() else {
            throw ComputeJobJournalError.unsafePath("\(directory.lastPathComponent) is owned by uid \(status.st_uid)")
        }
        guard fchmod(fd, 0o700) == 0 else {
            throw ComputeJobJournalError.permissionFailed("fchmod 0700 errno \(errno)")
        }
        return try body(fd)
    }

    @discardableResult
    private func quarantine() throws -> String {
        let stamp = Int(Date().timeIntervalSince1970)
        var destination = directory.appendingPathComponent("\(journalName).corrupt-\(stamp)")
        var suffix = 1
        while fileManager.fileExists(atPath: destination.path) {
            destination = directory.appendingPathComponent("\(journalName).corrupt-\(stamp)-\(suffix)")
            suffix += 1
        }
        do {
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            throw ComputeJobJournalError.writeFailed(
                "corrupt compute journal could not be quarantined, refusing to overwrite: \(error)"
            )
        }
        return destination.lastPathComponent
    }

    private func encodeEnvelope(_ entries: [ComputeInflightEntry]) throws -> Data {
        let envelope = Envelope(
            schemaVersion: ComputeJobJournalState.currentSchemaVersion,
            updatedAt: Date(),
            entries: entries
        )
        do {
            return try NodeJSON.encoder(prettyPrinted: true).encode(envelope)
        } catch {
            throw ComputeJobJournalError.encodingFailed(String(describing: error))
        }
    }

    private func writeAtomically(_ data: Data, into descriptor: Int32) throws {
        let tempName = Self.tempPrefix + TextKit.randomToken(bytes: 8)
        let fd = tempName.withCString {
            openat(descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw ComputeJobJournalError.writeFailed("temp openat errno \(errno)")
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
                        throw ComputeJobJournalError.writeFailed("write errno \(errno)")
                    }
                    if written == 0 {
                        throw ComputeJobJournalError.writeFailed("short write")
                    }
                    offset += written
                }
            }
        } catch let error as ComputeJobJournalError {
            throw error
        } catch {
            throw ComputeJobJournalError.writeFailed(String(describing: error))
        }
        guard fsync(fd) == 0 else {
            throw ComputeJobJournalError.writeFailed("fsync errno \(errno)")
        }
        guard tempName.withCString({ temp in
            journalName.withCString { name in renameat(descriptor, temp, descriptor, name) == 0 }
        }) else {
            throw ComputeJobJournalError.writeFailed("renameat errno \(errno)")
        }
        renamed = true
        guard fsync(descriptor) == 0 else {
            throw ComputeJobJournalError.writeFailed("directory fsync errno \(errno)")
        }
    }

    private func removeStaleTemps(in descriptor: Int32) throws {
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(Self.tempPrefix) {
            _ = name.withCString { unlinkat(descriptor, $0, 0) }
        }
    }
}

// MARK: - Recovery classification

/// How the next boot treats a job the previous process did not finish.
/// Nothing is ever replayed automatically — the classes decide what the owner
/// is told, and whether re-submitting is safe at all.
public enum ComputeRecoveryClass: String, Codable, Sendable, Equatable {
    /// Never started: no side effect occurred, so re-submitting is safe.
    case resumable
    /// Was running with a confined worker: effects stay inside the (erased)
    /// workspace, but the outcome is unknown, so the owner must confirm.
    case needsConfirmation = "needs_confirmation"
    /// Was running with the automation worker: its tool calls reach outside
    /// the sandbox, so replaying could duplicate external effects. Never.
    case replayForbidden = "replay_forbidden"
}

public struct ComputeRecoveryEntry: Codable, Sendable, Equatable {
    public var taskID: String
    public var worker: String
    public var retention: String
    public var phase: String
    public var classification: ComputeRecoveryClass
    public var createdAt: Date

    public init(
        taskID: String,
        worker: String,
        retention: String,
        phase: String,
        classification: ComputeRecoveryClass,
        createdAt: Date
    ) {
        self.taskID = taskID
        self.worker = worker
        self.retention = retention
        self.phase = phase
        self.classification = classification
        self.createdAt = createdAt
    }
}

/// The result of checking the journal at boot. Kept in memory and surfaced in
/// the compute card until the next process start; it carries no payloads.
public struct ComputeRecoveryReport: Codable, Sendable, Equatable {
    public var generatedAt: Date
    public var entries: [ComputeRecoveryEntry]
    /// Carried with the report so a reader cannot mistake it for a resume log.
    public var policy: String

    public init(generatedAt: Date, entries: [ComputeRecoveryEntry], policy: String) {
        self.generatedAt = generatedAt
        self.entries = entries
        self.policy = policy
    }

    public static let policyText =
        "不自动重放任何任务：未开始的需重新提交；运行中的需你确认；自动化任务禁止自动重放 / nothing is replayed automatically: unstarted jobs may be resubmitted, interrupted jobs need your confirmation, automation jobs must never be replayed automatically"

    public var resumableCount: Int { entries.filter { $0.classification == .resumable }.count }
    public var needsConfirmationCount: Int { entries.filter { $0.classification == .needsConfirmation }.count }
    public var replayForbiddenCount: Int { entries.filter { $0.classification == .replayForbidden }.count }

    static func classify(entries: [ComputeInflightEntry], at date: Date) -> ComputeRecoveryReport {
        let classified = entries.map { entry -> ComputeRecoveryEntry in
            let classification: ComputeRecoveryClass
            switch entry.phase {
            case .queued:
                classification = .resumable
            case .running:
                classification = entry.worker == ComputeWorkerKind.automation.rawValue
                    ? .replayForbidden
                    : .needsConfirmation
            }
            return ComputeRecoveryEntry(
                taskID: entry.taskID,
                worker: entry.worker,
                retention: entry.retention,
                phase: entry.phase.rawValue,
                classification: classification,
                createdAt: entry.createdAt
            )
        }
        return ComputeRecoveryReport(generatedAt: date, entries: classified, policy: policyText)
    }
}
