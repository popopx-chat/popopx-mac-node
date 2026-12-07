//
//  ComputeProfile.swift
//  PopopxMacNode — the owner's policy for the personal compute node.
//
//  Everything a task may do is decided here, before a workspace exists:
//
//    · which profile's resource ceiling applies (PersonalNode vs DedicatedWorker)
//    · whether the byte stream that remains on disk is erased (`zero_retention`)
//    · which file verbs the workspace token unlocks
//
//  The limits are policy, not measurements: the manager enforces them at every
//  write and at every scheduler admission, so a task cannot inherit a larger
//  ceiling by arriving from the phone instead of the console.
//

import Foundation
import CryptoKit

// MARK: - Profiles

/// Two ceilings, one code path. `personalNode` is the default because the Mac
/// is the owner's daily machine, not a worker someone else rented.
public enum ComputeProfile: String, Codable, Sendable, CaseIterable, Equatable {
    case personalNode = "personal_node"
    case dedicatedWorker = "dedicated_worker"

    public var maximumConcurrentWorkspaces: Int {
        self == .personalNode ? 2 : 4
    }

    /// Total bytes one workspace may hold, across every file it writes.
    public var workspaceByteLimit: Int64 {
        self == .personalNode ? 512 * 1_048_576 : 2 * 1_073_741_824
    }

    public var fileLimit: Int {
        self == .personalNode ? 5_000 : 50_000
    }

    /// A single write larger than this is refused even when the workspace has room:
    /// one 300 MB buffer is not a working file, and it must not stall the actor.
    public var fileByteLimit: Int64 {
        self == .personalNode ? 64 * 1_048_576 : 256 * 1_048_576
    }

    public var runtimeLimitSeconds: Int {
        self == .personalNode ? 15 * 60 : 60 * 60
    }

    public var tokenLifetimeSeconds: Int {
        self == .personalNode ? 15 * 60 : 60 * 60
    }

    public var displayNameEn: String {
        self == .personalNode ? "Personal node" : "Dedicated worker"
    }
}

// MARK: - Retention

/// What happens to the workspace when the job reaches a terminal state.
public enum ComputeRetentionMode: String, Codable, Sendable, CaseIterable, Equatable {
    /// Random overwrite, fsync, unlink, directory removal, then a verified absence.
    case zeroRetention = "zero_retention"
    /// Unlink without the overwrite pass — an honest "removed", not "erased".
    case session = "session"
    /// Keep the directory until the owner erases it. Never the default.
    case retained = "retained"

    public var isZeroRetention: Bool { self == .zeroRetention }
}

// MARK: - Permissions

/// The file verbs a token unlocks. A job that only reads is never issued a
/// write-capable token, even if its worker would like one.
public struct ComputePermissions: Codable, Sendable, Equatable {
    public var read: Bool
    public var write: Bool

    public init(read: Bool = true, write: Bool = true) {
        self.read = read
        self.write = write
    }

    public static let readWrite = ComputePermissions(read: true, write: true)
    public static let readOnly = ComputePermissions(read: true, write: false)

    public var label: String {
        switch (read, write) {
        case (true, true): return "read+write"
        case (true, false): return "read"
        case (false, true): return "write"
        case (false, false): return "none"
        }
    }
}

// MARK: - Limits

/// A snapshot of the numbers the workspace enforces. Captured at creation so a
/// settings change mid-job cannot widen a ceiling a task is already running under.
public struct ComputeResourceLimits: Codable, Sendable, Equatable {
    public var profile: ComputeProfile
    public var maximumConcurrentWorkspaces: Int
    public var workspaceByteLimit: Int64
    public var workspaceFileLimit: Int
    public var fileByteLimit: Int64
    public var runtimeLimitSeconds: Int
    public var tokenLifetimeSeconds: Int

    public init(profile: ComputeProfile) {
        self.profile = profile
        self.maximumConcurrentWorkspaces = profile.maximumConcurrentWorkspaces
        self.workspaceByteLimit = profile.workspaceByteLimit
        self.workspaceFileLimit = profile.fileLimit
        self.fileByteLimit = profile.fileByteLimit
        self.runtimeLimitSeconds = profile.runtimeLimitSeconds
        self.tokenLifetimeSeconds = profile.tokenLifetimeSeconds
    }
}

// MARK: - Saved configuration

/// Persisted under `settings.compute`. Absent means disabled — an upgrade must
/// never turn a Mac into a worker because a new default was added.
public struct ComputeConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var profile: ComputeProfile
    public var defaultRetention: ComputeRetentionMode
    /// The owner's switch for the loopback model worker. The runtime still refuses
    /// it in lightweight mode, so this can never re-enable a model the rest of the
    /// node has just decided not to run.
    public var allowLocalModel: Bool

    public init(
        enabled: Bool = false,
        profile: ComputeProfile = .personalNode,
        defaultRetention: ComputeRetentionMode = .zeroRetention,
        allowLocalModel: Bool = true
    ) {
        self.enabled = enabled
        self.profile = profile
        self.defaultRetention = defaultRetention
        self.allowLocalModel = allowLocalModel
    }

    public static let disabled = ComputeConfig()

    /// Only clamps the values this struct can carry; it never invents an owner's
    /// choice. Unknown raw values have already failed decoding, which is why the
    /// settings accessor treats a broken document as disabled.
    public var normalised: ComputeConfig { self }
}

// MARK: - Errors

public enum ComputeError: Error, Equatable, Sendable {
    case invalidTaskID
    case unsafeFileName(String)
    case pathOutsideWorkspace
    case symlinkRefused
    case permissionDenied(String)
    case tokenInvalid
    case tokenExpired
    case tokenRevoked
    case fileLimitExceeded
    case workspaceLimitExceeded
    case fileTooLarge
    case writeFailed(String)
    case readFailed(String)
    case workerUnavailable(String)
    case automationToolMissing
    case automationWriteRefused
    case localModelDisabled
    case runtimeFailure(String)
    case cancelled

    public var message: String {
        switch self {
        case .invalidTaskID:
            return "任务 ID 不合法 / the task id is not a safe identifier"
        case let .unsafeFileName(name):
            return "文件名不安全 / unsafe file name: \(name)"
        case .pathOutsideWorkspace:
            return "路径越出工作区 / the path escapes the workspace"
        case .symlinkRefused:
            return "拒绝跟随符号链接 / a symlink component was refused"
        case let .permissionDenied(scope):
            return "令牌无此权限 / the token does not carry \(scope)"
        case .tokenInvalid:
            return "令牌无效 / the workspace token is invalid"
        case .tokenExpired:
            return "令牌已过期 / the workspace token expired"
        case .tokenRevoked:
            return "令牌已撤销 / the workspace token was revoked"
        case .fileLimitExceeded:
            return "文件数超过上限 / the workspace file ceiling was reached"
        case .workspaceLimitExceeded:
            return "工作区容量超过上限 / the workspace byte ceiling was reached"
        case .fileTooLarge:
            return "单文件过大 / one file exceeded the per-file ceiling"
        case let .writeFailed(detail):
            return "写入失败 / the write failed: \(detail)"
        case let .readFailed(detail):
            return "读取失败 / the read failed: \(detail)"
        case let .workerUnavailable(kind):
            return "执行器不可用 / the worker is unavailable: \(kind)"
        case .automationToolMissing:
            return "未指定工具 / no automation server and tool were named"
        case .automationWriteRefused:
            return "写工具被拒绝 / a mutating tool is refused by this worker"
        case .localModelDisabled:
            return "本地模型执行器已关闭 / the local model worker is off"
        case let .runtimeFailure(detail):
            return "执行失败 / the job failed: \(detail)"
        case .cancelled:
            return "任务已取消 / the job was cancelled"
        }
    }
}

// MARK: - Identifiers

/// Validation shared by the manager, the workspace and the tests. Keeping it in
/// one place is what stops the console route from accepting an id the workspace
/// would then refuse halfway through creation.
public enum ComputeIdentifiers {
    public static func isSafeTaskID(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 64 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard raw.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        guard let first = raw.unicodeScalars.first else { return false }
        return CharacterSet.alphanumerics.contains(first)
    }

    public static func isSafeFlatFileName(_ raw: String) -> Bool {
        guard isSafeRelativePath(raw) else { return false }
        return !raw.contains("/")
    }

    public static func isSafeRelativePath(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.utf8.count <= 200, !raw.hasPrefix("/"), !raw.contains("\\") else { return false }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        return parts.allSatisfy { part in
            let name = String(part)
            guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 96 else { return false }
            return !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        }
    }
}

// MARK: - Snapshot values

public enum ComputeWorkerKind: String, Codable, Sendable, CaseIterable, Equatable {
    case fileTask = "file_task"
    case localModel = "local_model"
    case automation = "automation"

    public var displayNameEn: String {
        switch self {
        case .fileTask: return "File task"
        case .localModel: return "Local model"
        case .automation: return "Automation (MCP read-only)"
        }
    }

    public var labelKey: String {
        switch self {
        case .fileTask: return "cmpWorkerFile"
        case .localModel: return "cmpWorkerModel"
        case .automation: return "cmpWorkerAutomation"
        }
    }
}

public enum ComputeJobStatus: String, Codable, Sendable, Equatable {
    case queued, running, completed, failed, cancelled

    public var isActive: Bool { self == .queued || self == .running }
}

public struct ComputeWorkerCard: Codable, Sendable, Equatable {
    public var kind: ComputeWorkerKind
    public var state: String
    public var detail: String

    public init(kind: ComputeWorkerKind, state: String, detail: String = "") {
        self.kind = kind
        self.state = state
        self.detail = detail
    }
}

public struct ComputeJobCard: Codable, Sendable, Equatable {
    public var taskID: String
    public var worker: ComputeWorkerKind
    public var retention: ComputeRetentionMode
    public var permissions: String
    public var status: ComputeJobStatus
    public var createdAt: Date
    public var ageSeconds: Int
    public var files: Int
    public var bytes: Int64
    public var outputs: [String]
    public var tokenID: String
    public var tokenExpiresInSeconds: Int
    public var canTerminate: Bool
    public var detail: String
    /// The per-task hardened cell. `sealedOutput` is the only copy of the task's
    /// result that outlives the workspace; `proof` appears once cleanup ran.
    public var sandboxDirectory: String
    public var sandboxKeyFingerprint: String
    public var sealedOutput: EphemeralSealedEnvelope?
    public var proof: ZeroResidueProof?

    public init(
        taskID: String,
        worker: ComputeWorkerKind,
        retention: ComputeRetentionMode,
        permissions: String,
        status: ComputeJobStatus,
        createdAt: Date,
        ageSeconds: Int,
        files: Int,
        bytes: Int64,
        outputs: [String],
        tokenID: String,
        tokenExpiresInSeconds: Int,
        canTerminate: Bool,
        detail: String,
        sandboxDirectory: String = "",
        sandboxKeyFingerprint: String = "",
        sealedOutput: EphemeralSealedEnvelope? = nil,
        proof: ZeroResidueProof? = nil
    ) {
        self.taskID = taskID
        self.worker = worker
        self.retention = retention
        self.permissions = permissions
        self.status = status
        self.createdAt = createdAt
        self.ageSeconds = ageSeconds
        self.files = files
        self.bytes = bytes
        self.outputs = outputs
        self.tokenID = tokenID
        self.tokenExpiresInSeconds = tokenExpiresInSeconds
        self.canTerminate = canTerminate
        self.detail = detail
        self.sandboxDirectory = sandboxDirectory
        self.sandboxKeyFingerprint = sandboxKeyFingerprint
        self.sealedOutput = sealedOutput
        self.proof = proof
    }
}

/// The signed record of one terminal workspace. `removed` is only true after
/// the directory was re-checked as absent; a signed `false` is an honest
/// retained or failed cleanup, not a success.
public struct ComputeErasureReceipt: Codable, Sendable, Equatable {
    public var taskID: String
    public var mode: ComputeRetentionMode
    public var files: Int
    public var bytes: Int64
    public var digest: String
    public var removed: Bool
    public var issuedAt: Date
    public var receipt: String
    public var detail: String

    public init(
        taskID: String,
        mode: ComputeRetentionMode,
        files: Int,
        bytes: Int64,
        digest: String,
        removed: Bool,
        issuedAt: Date,
        receipt: String,
        detail: String
    ) {
        self.taskID = taskID
        self.mode = mode
        self.files = files
        self.bytes = bytes
        self.digest = digest
        self.removed = removed
        self.issuedAt = issuedAt
        self.receipt = receipt
        self.detail = detail
    }
}

public struct ComputeProbeCard: Codable, Sendable, Equatable {
    public var ok: Bool
    public var detail: String
    public var digest: String
    public var bytes: Int64
    public var at: Date

    public init(ok: Bool, detail: String, digest: String, bytes: Int64, at: Date) {
        self.ok = ok
        self.detail = detail
        self.digest = digest
        self.bytes = bytes
        self.at = at
    }
}

public struct ComputeSnapshot: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var profile: ComputeProfile
    public var defaultRetention: ComputeRetentionMode
    public var allowLocalModel: Bool
    public var concurrencyLimit: Int
    public var workspaceByteLimit: Int64
    public var workspaceFileLimit: Int
    public var runtimeLimitSeconds: Int
    public var activeWorkspaces: Int
    public var queuedJobs: Int
    public var totalJobs: Int
    public var zeroRetentionCount: Int
    public var retainedCount: Int
    /// Terminal counts over the retained records (bounded by the record ring),
    /// so the health report can compute rates without paging the job cards,
    /// which are capped at 24.
    public var completedJobs: Int
    public var failedJobs: Int
    public var cancelledJobs: Int
    /// Wall-clock average over terminal records that carry both `startedAt` and
    /// `finishedAt`; nil when nothing terminal has timestamps yet.
    public var averageDurationSeconds: Double?
    public var workers: [ComputeWorkerCard]
    public var jobs: [ComputeJobCard]
    public var erasures: [ComputeErasureReceipt]
    public var lastProbe: ComputeProbeCard?
    public var boundary: String
    public var memoryPressure: String
    /// Newest last, capped like the erasure ledger. Filled by the hardened
    /// sandbox once each task's key is zeroized and its directory re-measured.
    public var hardenedProofs: [ZeroResidueProof]
    public var sandboxBoundary: String
    /// True once `shutdown()` ran: the scheduler refuses new work for the rest
    /// of this process's life.
    public var shuttingDown: Bool
    /// What the boot journal check found (nil when the last stop was clean).
    public var recovery: ComputeRecoveryReport?

    public init(
        enabled: Bool,
        profile: ComputeProfile,
        defaultRetention: ComputeRetentionMode,
        allowLocalModel: Bool,
        concurrencyLimit: Int,
        workspaceByteLimit: Int64,
        workspaceFileLimit: Int,
        runtimeLimitSeconds: Int,
        activeWorkspaces: Int,
        queuedJobs: Int,
        totalJobs: Int,
        zeroRetentionCount: Int,
        retainedCount: Int,
        completedJobs: Int = 0,
        failedJobs: Int = 0,
        cancelledJobs: Int = 0,
        averageDurationSeconds: Double? = nil,
        workers: [ComputeWorkerCard],
        jobs: [ComputeJobCard],
        erasures: [ComputeErasureReceipt],
        lastProbe: ComputeProbeCard?,
        boundary: String,
        memoryPressure: String,
        hardenedProofs: [ZeroResidueProof] = [],
        sandboxBoundary: String = HardenedSandbox.boundary,
        shuttingDown: Bool = false,
        recovery: ComputeRecoveryReport? = nil
    ) {
        self.enabled = enabled
        self.profile = profile
        self.defaultRetention = defaultRetention
        self.allowLocalModel = allowLocalModel
        self.concurrencyLimit = concurrencyLimit
        self.workspaceByteLimit = workspaceByteLimit
        self.workspaceFileLimit = workspaceFileLimit
        self.runtimeLimitSeconds = runtimeLimitSeconds
        self.activeWorkspaces = activeWorkspaces
        self.queuedJobs = queuedJobs
        self.totalJobs = totalJobs
        self.zeroRetentionCount = zeroRetentionCount
        self.retainedCount = retainedCount
        self.completedJobs = completedJobs
        self.failedJobs = failedJobs
        self.cancelledJobs = cancelledJobs
        self.averageDurationSeconds = averageDurationSeconds
        self.workers = workers
        self.jobs = jobs
        self.erasures = erasures
        self.lastProbe = lastProbe
        self.boundary = boundary
        self.memoryPressure = memoryPressure
        self.hardenedProofs = hardenedProofs
        self.sandboxBoundary = sandboxBoundary
        self.shuttingDown = shuttingDown
        self.recovery = recovery
    }

    public static let boundary =
        "仅 127.0.0.1 回环 · 无 shell/Process Worker · 不读取工作区外文件 / loopback only · no shell or Process worker · nothing outside the workspace is read"

    public static func off(_ config: ComputeConfig, memoryPressure: String = "nominal") -> ComputeSnapshot {
        ComputeSnapshot(
            enabled: config.enabled,
            profile: config.profile,
            defaultRetention: config.defaultRetention,
            allowLocalModel: config.allowLocalModel,
            concurrencyLimit: config.profile.maximumConcurrentWorkspaces,
            workspaceByteLimit: config.profile.workspaceByteLimit,
            workspaceFileLimit: config.profile.fileLimit,
            runtimeLimitSeconds: config.profile.runtimeLimitSeconds,
            activeWorkspaces: 0,
            queuedJobs: 0,
            totalJobs: 0,
            zeroRetentionCount: 0,
            retainedCount: 0,
            workers: ComputeWorkerKind.allCases.map {
                ComputeWorkerCard(kind: $0, state: config.enabled ? "idle" : "off")
            },
            jobs: [],
            erasures: [],
            lastProbe: nil,
            boundary: boundary,
            memoryPressure: memoryPressure
        )
    }

    public static let disabled = ComputeSnapshot.off(.disabled)
}

/// The console's one control body. A fixed verb list plus the optional fields
/// each verb needs; the server rejects anything else before the manager sees it.
public struct ComputeControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var taskID: String?
    public var enabled: Bool?
    public var profile: String?
    public var retention: String?

    public init(
        verb: String,
        taskID: String? = nil,
        enabled: Bool? = nil,
        profile: String? = nil,
        retention: String? = nil
    ) {
        self.verb = verb
        self.taskID = taskID
        self.enabled = enabled
        self.profile = profile
        self.retention = retention
    }
}

/// One console control answer. `compute` is always the whole card so the page
/// can replace its copy with one assignment instead of patching fields.
public struct ComputeControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var outcome: String
    public var detail: String
    public var taskID: String?
    public var compute: ComputeSnapshot

    public init(
        ok: Bool,
        verb: String,
        outcome: String,
        detail: String,
        taskID: String? = nil,
        compute: ComputeSnapshot
    ) {
        self.ok = ok
        self.verb = verb
        self.outcome = outcome
        self.detail = detail
        self.taskID = taskID
        self.compute = compute
    }

    public static func refused(_ detail: String, verb: String, snapshot: ComputeSnapshot) -> ComputeControlReport {
        ComputeControlReport(ok: false, verb: verb, outcome: "refused", detail: detail, compute: snapshot)
    }
}

// MARK: - Receipts

/// The HMAC the cleanup path mints for every terminal workspace.
///
///   receipt = HMAC-SHA256(key, "compute.v1|taskID|mode|digest|removed|issuedAt")
///
/// The digest is over the file manifest before erasure, so the receipt names
/// exactly what was destroyed. The key lives in `vault/compute-approval.key`
/// (0600). This receipt is evidence, not an authorization: nothing in the node
/// accepts it to start a job.
public struct ComputeReceiptSigner: Sendable {
    public static let receiptLength = 32

    public let key: Data

    public init(key: Data) {
        self.key = key
    }

    public static func loadOrCreate(at url: URL) -> ComputeReceiptSigner {
        let data = (try? Data(contentsOf: url)) ?? Data()
        if data.count >= 16 { return ComputeReceiptSigner(key: data) }
        let fresh = ComputeReceiptSigner(key: PrivacyApprovalSigner.randomKey())
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? fresh.key.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return fresh
    }

    public func receipt(
        taskID: String,
        mode: ComputeRetentionMode,
        digest: String,
        removed: Bool,
        issuedAt: Date
    ) -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message(taskID: taskID, mode: mode, digest: digest, removed: removed, issuedAt: issuedAt).utf8),
            using: SymmetricKey(data: key)
        )
        return String(TextKit.base64URL(Data(mac)).prefix(Self.receiptLength))
    }

    public func validate(
        _ candidate: String,
        taskID: String,
        mode: ComputeRetentionMode,
        digest: String,
        removed: Bool,
        issuedAt: Date
    ) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return Digest.matches(
            trimmed,
            receipt(taskID: taskID, mode: mode, digest: digest, removed: removed, issuedAt: issuedAt)
        )
    }

    /// Wire format. Field order and separators are part of the contract.
    private func message(
        taskID: String,
        mode: ComputeRetentionMode,
        digest: String,
        removed: Bool,
        issuedAt: Date
    ) -> String {
        "compute.v1|\(taskID)|\(mode.rawValue)|\(digest)|\(removed ? "1" : "0")|\(Int(issuedAt.timeIntervalSince1970))"
    }
}
