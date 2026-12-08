//
//  NodeBackupModels.swift
//  PopopxMacNode — P4-08: backup snapshot vocabulary.
//
//  A snapshot is one JSON document in `backups/`. Every included file travels
//  as base64 with its byte count and SHA-256, so a restore can verify the
//  whole set *before* the first byte is written. The catalog of restorable
//  identifiers is fixed in code — a document can never name a path this node
//  did not decide to back up. Secrets (vault keys, the node key, the console
//  token) and SQLite indexes are excluded by construction, and the device
//  allowlist is excluded on purpose: a restore must never resurrect a
//  revocation.
//

import Foundation

public enum NodeBackupLimits {
    public static let documentName = "popopx-node-backup"
    public static let schemaVersion = 1
    public static let maximumSnapshots = 20
    public static let maximumItemBytes = 32 * 1_048_576
    public static let maximumTotalBytes = 128 * 1_048_576
    public static let maximumNameLength = 128
    public static let snapshotPrefix = "backup-"
}

/// One member of the fixed restore catalog. `identifier` is what a snapshot
/// document names; `url` is where this node resolves it, decided here and
/// nowhere else.
public struct BackupCatalogItem: Sendable, Equatable {
    public let identifier: String
    public let kind: String
    public let url: URL

    public init(identifier: String, kind: String, url: URL) {
        self.identifier = identifier
        self.kind = kind
        self.url = url
    }

    public static func defaultCatalog() -> [BackupCatalogItem] {
        [
            BackupCatalogItem(identifier: "ledger/agent-tasks.json", kind: "ledger",
                              url: AppPaths.agentTaskLedgerFile),
            BackupCatalogItem(identifier: "ledger/agent-idempotency.json", kind: "ledger",
                              url: AppPaths.agentIdempotencyLedgerFile),
            BackupCatalogItem(identifier: "ledger/agent-tools.json", kind: "ledger",
                              url: AppPaths.agentToolRegistryFile),
            BackupCatalogItem(identifier: "ledger/agent-capabilities.json", kind: "ledger",
                              url: AppPaths.agentCapabilityLedgerFile),
            BackupCatalogItem(identifier: "ledger/workflow-definitions.json", kind: "ledger",
                              url: AppPaths.workflowDefinitionsFile),
            BackupCatalogItem(identifier: "ledger/workflow-runs.json", kind: "ledger",
                              url: AppPaths.workflowRunsFile),
            BackupCatalogItem(identifier: "ledger/knowledge-documents.json", kind: "ledger",
                              url: AppPaths.knowledgeLedgerFile),
            BackupCatalogItem(identifier: "ledger/notifications.json", kind: "ledger",
                              url: AppPaths.notificationsFile),
            BackupCatalogItem(identifier: "ledger/metrics.json", kind: "ledger",
                              url: AppPaths.metricsFile),
            BackupCatalogItem(identifier: "ledger/lockdown.json", kind: "ledger",
                              url: AppPaths.lockdownLedgerFile),
            BackupCatalogItem(identifier: "config/settings.json", kind: "config",
                              url: AppPaths.settingsFile),
            BackupCatalogItem(identifier: "config/device_registry.json", kind: "config",
                              url: AppPaths.deviceRegistryFile),
            BackupCatalogItem(identifier: "config/resource_policy.json", kind: "config",
                              url: AppPaths.resourcePolicyFile),
        ]
    }

    /// The exclusions, stated once, carried inside every snapshot document.
    public static let excludedCategories: [String] = [
        "vault/*.key（全部签名/审批密钥 / all signing keys）",
        "pairing/node.key（节点私钥 / the node private key）",
        "pairing/devices.json（设备白名单：恢复不得复活已撤销设备 / revocations must never be undone）",
        "console-token（每次启动现签 / per-launch token）",
        "assistant.sqlite3、assistant-rag.sqlite3（加密索引 / encrypted indexes）",
        "engine 权重、工作区与日志 / engine weights, workspaces and logs",
        "mesh/keys（mesh 身份种子 / mesh identity seed）",
    ]
}

public struct BackupItemEntry: Codable, Sendable, Equatable {
    public var identifier: String
    public var kind: String
    public var schemaVersion: Int?
    public var bytes: Int
    public var sha256: String
    public var payloadBase64: String

    enum CodingKeys: String, CodingKey {
        case identifier, kind, bytes, sha256
        case schemaVersion = "schema_version"
        case payloadBase64 = "payload_base64"
    }
}

public struct BackupSnapshotDocument: Codable, Sendable, Equatable {
    public var document: String
    public var schemaVersion: Int
    public var createdAt: Date
    public var items: [BackupItemEntry]
    public var excluded: [String]

    enum CodingKeys: String, CodingKey {
        case document, items, excluded
        case schemaVersion = "schema_version"
        case createdAt = "created_at"
    }
}

public struct BackupSnapshotSummary: Codable, Sendable, Equatable {
    public var name: String
    public var createdAt: Date
    public var itemCount: Int
    public var totalBytes: Int

    public init(name: String, createdAt: Date, itemCount: Int, totalBytes: Int) {
        self.name = name
        self.createdAt = createdAt
        self.itemCount = itemCount
        self.totalBytes = totalBytes
    }
}

public struct BackupControlRequest: Codable, Sendable {
    public var verb: String
    public var snapshot: String?
    public var confirm: Bool?

    public init(verb: String, snapshot: String? = nil, confirm: Bool? = nil) {
        self.verb = verb
        self.snapshot = snapshot
        self.confirm = confirm
    }
}

public struct BackupControlReport: Codable, Sendable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var snapshots: [BackupSnapshotSummary]
    public var snapshot: BackupSnapshotSummary?
    public var identifiers: [String]
    public var warnings: [String]
    public var requiresRestart: Bool

    public init(
        ok: Bool,
        verb: String,
        detail: String,
        snapshots: [BackupSnapshotSummary] = [],
        snapshot: BackupSnapshotSummary? = nil,
        identifiers: [String] = [],
        warnings: [String] = [],
        requiresRestart: Bool = false
    ) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.snapshots = snapshots
        self.snapshot = snapshot
        self.identifiers = identifiers
        self.warnings = warnings
        self.requiresRestart = requiresRestart
    }

    public static func unavailable(verb: String) -> BackupControlReport {
        BackupControlReport(
            ok: false, verb: verb,
            detail: "本节点未装配备份服务 / the backup service is not assembled")
    }
}

public enum BackupError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidRequest(String)
    case unknownSnapshot(String)
    case corrupted(String)
    case futureSchema(String)
    case limitExceeded(String)
    case persistence(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest, .unknownSnapshot: return .userInput
        case .corrupted, .futureSchema: return .securityViolation
        case .limitExceeded: return .resourceExhausted
        case .persistence: return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case .invalidRequest(let detail): return detail
        case .unknownSnapshot(let name): return "未知备份 / unknown snapshot: \(name)"
        case .corrupted(let detail): return detail
        case .futureSchema(let detail): return detail
        case .limitExceeded(let detail): return detail
        case .persistence(let detail): return detail
        }
    }
}
