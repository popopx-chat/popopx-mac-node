//
//  RequestAuditLog.swift
//  PopopxMacNode — the gateway's durable request-identity trace.
//
//  Every SMP command the node routes gets one JSONL row: the command id the
//  console already prints, its namespace and action, whether the sender's key
//  verified, and a payload digest. The payload itself never reaches this file.
//
//  Shape: append-only JSONL at `logs/gateway-requests.jsonl`, 0600 under a 0700
//  directory, no symlink following. The file is rewritten (atomically) with the
//  newest `maximumRows` once it crosses `maximumBytes`. A row cut in half by a
//  crash and any undecodable line are skipped by the reader and counted in
//  `skippedRows` — the audit never pretends a damaged line was understood.
//

import Foundation
import Darwin

public actor RequestAuditLog {
    /// The per-row schema version written from 2026-12-07 on. Rows written by an
    /// earlier build carry no `schema_version` key and decode as v1.
    public static let rowSchemaVersion = 1

    public struct Row: Sendable, Equatable {
        public var schemaVersion: Int
        public var at: Date
        public var commandId: String
        public var service: String
        public var action: String
        public var authenticated: Bool
        public var payloadHash: String

        public init(
            at: Date = Date(),
            commandId: String,
            service: String,
            action: String,
            authenticated: Bool,
            payloadHash: String,
            schemaVersion: Int = RequestAuditLog.rowSchemaVersion
        ) {
            self.schemaVersion = schemaVersion
            self.at = at
            self.commandId = commandId
            self.service = service
            self.action = action
            self.authenticated = authenticated
            self.payloadHash = payloadHash
        }
    }

    public static let fileMode: mode_t = 0o600
    public static let directoryMode: mode_t = 0o700

    public let url: URL
    public let maximumBytes: Int
    public let maximumRows: Int
    private let fileManager: FileManager

    /// Write failures are counted, never silent: the caller gets the reason back
    /// from `append`, and this counter keeps the history for a snapshot reader.
    public private(set) var failureCount = 0
    public private(set) var lastError = ""
    /// Rows (or partial rows) the reader refused to decode. Kept apart from
    /// `failureCount`: the file exists and is readable, its content is damaged.
    public private(set) var skippedRows = 0

    public init(
        url: URL = AppPaths.gatewayRequestAuditFile,
        maximumBytes: Int = 256 * 1024,
        maximumRows: Int = 512,
        fileManager: FileManager = .default
    ) {
        self.url = url
        self.maximumBytes = max(maximumBytes, 1_024)
        self.maximumRows = max(maximumRows, 16)
        self.fileManager = fileManager
    }

    /// Appends one row. Returns `nil` when the row is on disk, or a reason when
    /// it is not; a rotation failure after a successful append returns the
    /// rotation reason even though the row itself survived.
    @discardableResult
    public func append(_ row: Row) async -> String? {
        do {
            try ensureDirectory()
            let line = try Self.encode(row) + "\n"
            let fd = try openForAppend()
            do {
                try Self.writeAll(fd: fd, bytes: Array(line.utf8))
                guard fsync(fd) == 0 else {
                    throw RequestAuditError.io("fsync errno \(errno)")
                }
            } catch {
                try? closeChecked(fd)
                throw error
            }
            try closeChecked(fd)
            if try fileSize() > maximumBytes {
                try rotate()
            }
            return nil
        } catch {
            failureCount += 1
            lastError = String(describing: error)
            return lastError
        }
    }

    /// The newest `limit` rows in chronological order, oldest first. A read
    /// failure returns no rows but is counted exactly like an append failure,
    /// so a reader cannot mistake it for a healthy empty log.
    public func recent(limit: Int = 50) async -> [Row] {
        let capped = max(limit, 1)
        let rows: [Row]
        do {
            rows = try readRows()
        } catch {
            failureCount += 1
            lastError = String(describing: error)
            return []
        }
        return Array(rows.suffix(capped))
    }

    // MARK: Disk

    private var directory: URL { url.deletingLastPathComponent() }
    private var fileName: String { url.lastPathComponent }

    private func ensureDirectory() throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.path
        var status = stat()
        guard lstat(target, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR else {
            throw RequestAuditError.io("\(directory.lastPathComponent) is not a directory")
        }
        guard status.st_uid == getuid() else {
            throw RequestAuditError.io("\(directory.lastPathComponent) is owned by uid \(status.st_uid)")
        }
        guard chmod(target, Self.directoryMode) == 0 else {
            throw RequestAuditError.io("chmod errno \(errno)")
        }
    }

    private func openForAppend() throws -> Int32 {
        var status = stat()
        let exists = url.withUnsafeFileSystemRepresentation { lstat($0, &status) == 0 }
        if exists {
            let type = status.st_mode & S_IFMT
            if type == S_IFLNK {
                throw RequestAuditError.unsafePath("\(fileName) is a symbolic link")
            }
            guard type == S_IFREG else {
                throw RequestAuditError.unsafePath("\(fileName) is not a regular file")
            }
        }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, Self.fileMode)
        }
        guard fd >= 0 else {
            throw RequestAuditError.io("open errno \(errno)")
        }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw RequestAuditError.unsafePath("\(fileName) changed type between lstat and open")
        }
        guard fchmod(fd, Self.fileMode) == 0 else {
            let code = errno
            close(fd)
            throw RequestAuditError.io("fchmod errno \(code)")
        }
        return fd
    }

    private func fileSize() throws -> Int {
        var status = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &status) }) == 0 else {
            throw RequestAuditError.io("lstat errno \(errno)")
        }
        return Int(status.st_size)
    }

    private func readRows() throws -> [Row] {
        var status = stat()
        let exists = url.withUnsafeFileSystemRepresentation { lstat($0, &status) == 0 }
        guard exists else { return [] }
        let type = status.st_mode & S_IFMT
        if type == S_IFLNK {
            throw RequestAuditError.unsafePath("\(fileName) is a symbolic link")
        }
        guard type == S_IFREG else {
            throw RequestAuditError.unsafePath("\(fileName) is not a regular file")
        }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw RequestAuditError.io("open errno \(errno)")
        }
        defer { close(fd) }
        let data = try Self.readAll(fd: fd)
        var rows: [Row] = []
        var skipped = 0
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            if let row = try? Self.decode(Data(line)) {
                rows.append(row)
            } else {
                skipped += 1
            }
        }
        skippedRows = skipped
        return rows
    }

    /// Rewrites the file with the newest rows. `rename(2)` replaces the symlink
    /// itself, never its target, and the directory is fsynced after the swap.
    private func rotate() throws {
        let kept = Array(try readRows().suffix(maximumRows))
        var text = ""
        for row in kept {
            text += try Self.encode(row) + "\n"
        }
        let temp = directory.appendingPathComponent(
            ".\(fileName).tmp-\(getpid())-\(UUID().uuidString.prefix(8))"
        )
        let tempFD = temp.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, Self.fileMode)
        }
        guard tempFD >= 0 else {
            throw RequestAuditError.io("temp open errno \(errno)")
        }
        do {
            try Self.writeAll(fd: tempFD, bytes: Array(text.utf8))
            guard fsync(tempFD) == 0 else {
                throw RequestAuditError.io("temp fsync errno \(errno)")
            }
        } catch {
            close(tempFD)
            try? fileManager.removeItem(at: temp)
            throw error
        }
        close(tempFD)
        let renamed = url.withUnsafeFileSystemRepresentation { target -> Int32 in
            guard let target else { return -1 }
            return temp.withUnsafeFileSystemRepresentation { source -> Int32 in
                guard let source else { return -1 }
                return rename(source, target)
            }
        }
        guard renamed == 0 else {
            try? fileManager.removeItem(at: temp)
            throw RequestAuditError.io("rename errno \(errno)")
        }
        let dirFD = directory.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        if dirFD >= 0 {
            _ = fsync(dirFD)
            close(dirFD)
        }
    }

    private static func writeAll(fd: Int32, bytes: [UInt8]) throws {
        guard !bytes.isEmpty else { return }
        var written = 0
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return write(fd, base.advanced(by: written), bytes.count - written)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw RequestAuditError.io("write errno \(errno)")
            }
            written += count
        }
    }

    private static func readAll(fd: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw RequestAuditError.io("read errno \(errno)")
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    private func closeChecked(_ fd: Int32) throws {
        guard close(fd) == 0 else {
            throw RequestAuditError.io("close errno \(errno)")
        }
    }

    // MARK: Coding

    static func encode(_ row: Row) throws -> String {
        let data = try NodeJSON.encoder().encode(row)
        guard let text = String(data: data, encoding: .utf8) else {
            throw RequestAuditError.io("row did not encode as UTF-8")
        }
        return text
    }

    static func decode(_ data: Data) throws -> Row {
        try NodeJSON.decoder().decode(Row.self, from: data)
    }
}

extension RequestAuditLog.Row: Codable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case at, commandId, service, action, authenticated, payloadHash
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let stamp = try container.decode(String.self, forKey: .at)
        guard let date = PrivacyStamp.parse(stamp) else {
            throw DecodingError.dataCorruptedError(
                forKey: .at, in: container,
                debugDescription: "unparseable timestamp \(stamp)"
            )
        }
        self.init(
            at: date,
            commandId: try container.decode(String.self, forKey: .commandId),
            service: try container.decode(String.self, forKey: .service),
            action: try container.decode(String.self, forKey: .action),
            authenticated: try container.decode(Bool.self, forKey: .authenticated),
            payloadHash: try container.decode(String.self, forKey: .payloadHash),
            schemaVersion: try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
                ?? RequestAuditLog.rowSchemaVersion
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(PrivacyStamp.iso(at), forKey: .at)
        try container.encode(commandId, forKey: .commandId)
        try container.encode(service, forKey: .service)
        try container.encode(action, forKey: .action)
        try container.encode(authenticated, forKey: .authenticated)
        try container.encode(payloadHash, forKey: .payloadHash)
    }
}

public enum RequestAuditError: Error, CustomStringConvertible {
    case io(String)
    case unsafePath(String)

    public var description: String {
        switch self {
        case let .io(reason): return "request audit io: \(reason)"
        case let .unsafePath(reason): return "request audit path: \(reason)"
        }
    }
}
