//
//  ExecutionWorkspace.swift
//  PopopxMacNode — the only place a compute task may touch disk.
//
//  One actor per task. The capability token is kept as a value in the manager's
//  memory and as a SHA-256 digest here; every operation presents the token and
//  the workspace checks it, the expiry, the revoke flag and the permission
//  scope. The root is jail-resolved on every call: absolute paths, `..`, empty
//  components, backslashes and any symlink component are refused, and the
//  resolved path must still be inside the resolved root.
//
//  The file ledger is in memory. A file the worker creates through a shell is
//  impossible by construction — there is no shell worker — and everything that
//  does create files goes through `write`, so the byte and file ceilings see
//  the whole tree.
//

import Foundation

public struct ComputeWorkspaceUsage: Sendable, Equatable {
    public let files: Int
    public let bytes: Int64
    public let tokenID: String
    public let tokenExpiresAt: Date
    public let revoked: Bool

    public init(files: Int, bytes: Int64, tokenID: String, tokenExpiresAt: Date, revoked: Bool) {
        self.files = files
        self.bytes = bytes
        self.tokenID = tokenID
        self.tokenExpiresAt = tokenExpiresAt
        self.revoked = revoked
    }
}

public actor ExecutionWorkspace {
    public nonisolated let taskID: String
    public nonisolated let root: URL
    public nonisolated let retention: ComputeRetentionMode
    public nonisolated let permissions: ComputePermissions
    public nonisolated let limits: ComputeResourceLimits
    public nonisolated let tokenID: String
    public nonisolated let tokenExpiresAt: Date

    private let tokenDigest: String
    private var revoked = false
    private var fileSizes: [String: Int64] = [:]
    private let fileManager = FileManager.default

    /// Creates the root itself. `token` is the only copy of the secret value; the
    /// digest kept here cannot be replayed.
    public init(
        taskID: String,
        root: URL,
        retention: ComputeRetentionMode,
        permissions: ComputePermissions,
        limits: ComputeResourceLimits,
        token: String,
        now: Date = Date()
    ) throws {
        guard ComputeIdentifiers.isSafeTaskID(taskID) else { throw ComputeError.invalidTaskID }
        guard !token.isEmpty else { throw ComputeError.tokenInvalid }
        self.taskID = taskID
        self.root = root
        self.retention = retention
        self.permissions = permissions
        self.limits = limits
        self.tokenID = TextKit.fingerprint(token, length: 10)
        self.tokenExpiresAt = now.addingTimeInterval(TimeInterval(limits.tokenLifetimeSeconds))
        self.tokenDigest = Digest.sha256Hex(Data(token.utf8))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    }

    // MARK: Operations

    /// Provisioning, not a worker write: a read-only job still needs its inputs.
    /// The path jail, the file ceiling and the byte ceiling apply unchanged.
    public func seed(_ files: [ComputeSeedFile], token: String) async throws {
        try authorize(token, needWrite: false)
        for file in files {
            guard ComputeIdentifiers.isSafeFlatFileName(file.name) else {
                throw ComputeError.unsafeFileName(file.name)
            }
            try store(file.text, as: file.name)
        }
    }

    public func write(_ relativePath: String, text: String, token: String) async throws {
        try authorize(token, needWrite: true)
        try store(text, as: relativePath)
    }

    public func read(_ relativePath: String, token: String) async throws -> String {
        try authorize(token, needWrite: false)
        let url = try resolve(relativePath)
        guard let data = try? Data(contentsOf: url) else {
            throw ComputeError.readFailed(relativePath)
        }
        guard data.count <= Int(limits.fileByteLimit) else { throw ComputeError.fileTooLarge }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ComputeError.readFailed("\(relativePath) is not UTF-8")
        }
        return text
    }

    public func list(token: String) async throws -> [String: Int64] {
        try authorize(token, needWrite: false)
        return fileSizes
    }

    /// Owner-facing counters. No token, because the console reads this for the
    /// card and the card is the owner's own page.
    public func usage() -> ComputeWorkspaceUsage {
        ComputeWorkspaceUsage(
            files: fileSizes.count,
            bytes: fileSizes.values.reduce(0, +),
            tokenID: tokenID,
            tokenExpiresAt: tokenExpiresAt,
            revoked: revoked
        )
    }

    /// Immediate and irreversible for this process. A later operation presents a
    /// token that no longer validates.
    public func revoke() {
        revoked = true
    }

    public func isRevoked() -> Bool { revoked }

    // MARK: Internals

    private func authorize(_ token: String, needWrite: Bool) throws {
        guard !revoked else { throw ComputeError.tokenRevoked }
        let now = Date()
        guard now < tokenExpiresAt else { throw ComputeError.tokenExpired }
        let candidate = Digest.sha256Hex(Data(token.utf8))
        guard Digest.matches(candidate, tokenDigest) else { throw ComputeError.tokenInvalid }
        if needWrite {
            guard permissions.write else { throw ComputeError.permissionDenied("files.write") }
        } else {
            guard permissions.read else { throw ComputeError.permissionDenied("files.read") }
        }
    }

    private func store(_ text: String, as relativePath: String) throws {
        let url = try resolve(relativePath)
        let data = Data(text.utf8)
        guard data.count <= Int(limits.fileByteLimit) else { throw ComputeError.fileTooLarge }
        let key = relativePath
        let previous = fileSizes[key] ?? 0
        let isNew = fileSizes[key] == nil
        if isNew, fileSizes.count + 1 > limits.workspaceFileLimit {
            throw ComputeError.fileLimitExceeded
        }
        let nextBytes = fileSizes.values.reduce(0, +) - previous + Int64(data.count)
        guard nextBytes <= limits.workspaceByteLimit else { throw ComputeError.workspaceLimitExceeded }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw ComputeError.writeFailed(String(describing: error))
        }
        fileSizes[key] = Int64(data.count)
    }

    /// Absolute paths, `..`, empty components, control characters and any
    /// existing symlink component are refused before a directory is created.
    /// The resolved path is then checked against the resolved root, which is
    /// what catches a link planted by a worker between two calls.
    private func resolve(_ relativePath: String) throws -> URL {
        guard ComputeIdentifiers.isSafeRelativePath(relativePath) else {
            throw ComputeError.pathOutsideWorkspace
        }
        let parts = relativePath.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { throw ComputeError.pathOutsideWorkspace }
        var current = root
        for (index, part) in parts.enumerated() {
            current.appendPathComponent(part, isDirectory: index < parts.count - 1)
            let exists = fileManager.fileExists(atPath: current.path)
            if exists {
                let values = try? current.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                if values?.isSymbolicLink == true { throw ComputeError.symlinkRefused }
                if index < parts.count - 1, values?.isDirectory != true {
                    throw ComputeError.pathOutsideWorkspace
                }
            }
        }
        let resolved = current.resolvingSymlinksInPath().standardizedFileURL
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path == base.path || resolved.path.hasPrefix(base.path + "/") else {
            throw ComputeError.pathOutsideWorkspace
        }
        if parts.count > 1 {
            do {
                try fileManager.createDirectory(
                    at: current.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                throw ComputeError.writeFailed(String(describing: error))
            }
        }
        return current
    }
}
