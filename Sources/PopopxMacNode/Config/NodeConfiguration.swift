import Foundation

/// P1-06 configuration management: one taxonomy for every `settings.json` key,
/// a validator callers can run before applying a document, and a secret-free
/// export/import format.
///
/// The taxonomy is a scope per top-level key — user, system, engine, security or
/// runtime. The test suite pins it against the keys `NodeSettings` actually
/// encodes, so a new field without a scope turns the suite red instead of
/// slipping into the export unclassified.
public enum ConfigScope: String, CaseIterable, Sendable {
    /// The owner's own preferences (language, node name, opt-ins).
    case user
    /// Bookkeeping the node keeps for itself (console autostart, updates).
    case system
    /// Per-engine and per-connector configuration.
    case engine
    /// Sections whose switches decide what needs approval or signing.
    case security
    /// Values the running process writes back itself; never imported.
    case runtime
}

public struct ConfigurationIssue: Equatable, Sendable {
    public enum Severity: String, Sendable {
        case warning
        case error
    }

    public let severity: Severity
    public let key: String
    public let message: String

    public init(severity: Severity, key: String, message: String) {
        self.severity = severity
        self.key = key
        self.message = message
    }
}

public struct ConfigurationValidationReport: Equatable, Sendable {
    public let issues: [ConfigurationIssue]

    public init(issues: [ConfigurationIssue]) {
        self.issues = issues
    }

    public var errors: [ConfigurationIssue] { issues.filter { $0.severity == .error } }
    public var warnings: [ConfigurationIssue] { issues.filter { $0.severity == .warning } }
    public var isValid: Bool { errors.isEmpty }
}

public struct ConfigurationImportOutcome: Sendable {
    /// The settings this process should persist: imported values plus the local
    /// secrets the export never carried, stamped with the next local revision.
    public let settings: NodeSettings
    public let report: ConfigurationValidationReport
    /// Sensitive paths kept from the current document because an export never
    /// carries them.
    public let preservedLocalSecrets: [String]

    public init(
        settings: NodeSettings,
        report: ConfigurationValidationReport,
        preservedLocalSecrets: [String]
    ) {
        self.settings = settings
        self.report = report
        self.preservedLocalSecrets = preservedLocalSecrets
    }
}

public enum NodeConfigurationError: Error, Equatable, NodeStructuredError, CustomStringConvertible {
    case notAConfigurationDocument(String)
    case incompatibleSchema(found: Int, supported: Int)
    case invalid(ConfigurationValidationReport)
    case encodingFailed(String)

    public var category: NodeErrorCategory {
        switch self {
        case .notAConfigurationDocument, .invalid: return .userInput
        case .incompatibleSchema, .encodingFailed: return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case let .notAConfigurationDocument(detail):
            return "不是可导入的配置文件 / not an importable configuration document: \(detail)"
        case let .incompatibleSchema(found, supported):
            return "配置导出 schema v\(found) 高于本程序支持的 v\(supported)，拒绝导入 / newer configuration export schema v\(found) > supported v\(supported); import refused"
        case let .invalid(report):
            let first = report.errors.first.map { "\($0.key): \($0.message)" } ?? ""
            return "配置校验失败（\(report.errors.count) 项）/ configuration validation failed (\(report.errors.count) errors) — \(first)"
        case let .encodingFailed(detail):
            return "配置导出编码失败 / configuration export encoding failed: \(detail)"
        }
    }
}

public enum NodeConfiguration {
    public static let exportFormat = "popopx-node-config"
    public static let exportSchemaVersion = 1
    public static let maximumNodeNameLength = 64

    /// Values that must never appear in an export. The only current member is the
    /// webhook signing secret; Keychain-backed credentials already live outside
    /// `settings.json` and travel as references, which are not secrets.
    public static let sensitivePaths = ["sentinel.webhookSecret"]

    /// The classification of every top-level `NodeSettings` key. Pinned against
    /// the encoder's output by `NodeConfigurationTests`.
    public static let scopes: [String: ConfigScope] = [
        "language": .user,
        "nodeName": .user,
        "lightweight": .user,
        "videoChannelDeliveryMode": .user,
        "directChannelEnabled": .engine,
        "wizardCompletedAt": .runtime,
        "launchAtLogin": .user,

        "autoStartConsole": .system,
        "updates": .system,
        "discover": .system,

        "enginesEnabled": .engine,
        "mesh": .engine,
        "ark": .engine,
        "warroom": .engine,
        "morningTv": .engine,
        "studio": .engine,
        "health": .engine,
        "paywall": .engine,
        "shadowWorkspaces": .engine,
        "llmModelOverride": .engine,
        "godsEye": .engine,
        "assistant": .engine,
        "compute": .engine,
        "delistd": .engine,
        "cctvql": .engine,

        "sentinel": .security,
        "privacyBridges": .security,
        "hubBridges": .security,
        "externalIM": .security,

        "revision": .runtime,
        "updatedAt": .runtime
    ]

    // MARK: Validation

    /// Checks a document before it is applied or imported. Errors refuse the
    /// document; warnings are surfaced but let it through. Constructors clamp
    /// some of these values on the way in — the validator exists for documents
    /// that reach the store without passing through a constructor (imported
    /// JSON, hand-edited files).
    public static func validate(_ settings: NodeSettings) -> ConfigurationValidationReport {
        var issues: [ConfigurationIssue] = []
        func error(_ key: String, _ message: String) {
            issues.append(ConfigurationIssue(severity: .error, key: key, message: message))
        }
        func warning(_ key: String, _ message: String) {
            issues.append(ConfigurationIssue(severity: .warning, key: key, message: message))
        }

        let name = settings.nodeName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            error("nodeName", "节点名称不能为空 / node name must not be empty")
        } else if settings.nodeName.count > maximumNodeNameLength {
            error("nodeName", "节点名称超过 \(maximumNodeNameLength) 字符 / node name exceeds \(maximumNodeNameLength) characters")
        }

        if settings.mesh.maxMemoryGB < 4 {
            error("mesh.maxMemoryGB", "低于 4 GB 的共享内存下限 / below the 4 GB shared-memory floor")
        }
        if settings.mesh.maxConcurrentJobs < 1 {
            error("mesh.maxConcurrentJobs", "并发任务数必须至少为 1 / at least one concurrent job")
        }
        if settings.mesh.minFreeDiskGB < 10 {
            error("mesh.minFreeDiskGB", "低于 10 GB 的空闲磁盘下限 / below the 10 GB free-disk floor")
        }
        for (index, window) in settings.mesh.idleWindows.enumerated() {
            if !(0...23).contains(window.startHour) || !(0...23).contains(window.endHour) {
                error("mesh.idleWindows[\(index)]", "时段小时必须在 0–23 / hours must be 0–23")
            }
            if window.weekdays.contains(where: { !(1...7).contains($0) }) {
                error("mesh.idleWindows[\(index)].weekdays", "星期取值必须在 1–7 / weekdays must be 1–7")
            }
        }

        let sentinel = settings.sentinel
        if !sentinel.webhookURL.isEmpty {
            if let url = URL(string: sentinel.webhookURL),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https",
               url.host != nil {
                if sentinel.webhookSecret.isEmpty {
                    warning("sentinel.webhookSecret", "Webhook 已配置但未签名 / webhook is configured but unsigned")
                }
            } else {
                error("sentinel.webhookURL", "只接受 http(s) URL / only http(s) URLs are accepted")
            }
        }
        for path in sentinel.unmountPaths where !path.hasPrefix("/") {
            error("sentinel.unmountPaths", "卸载路径必须是绝对路径 / unmount paths must be absolute: \(path)")
        }

        if let godsEye = settings.godsEye {
            if !(1...65_535).contains(godsEye.port) {
                error("godsEye.port", "端口必须在 1–65535 / port must be 1–65535")
            }
        }

        if let cctvql = settings.cctvql {
            if cctvql.cameras.count > CctvQLConfig.maximumCameras {
                error("cctvql.cameras", "摄像头白名单超过 \(CctvQLConfig.maximumCameras) 项 / camera allowlist exceeds \(CctvQLConfig.maximumCameras)")
            }
            if !cctvql.approvalRequired {
                error("cctvql.approvalRequired", "审批门不可关闭 / the approval gate cannot be disabled")
            }
            if !cctvql.endpoint.isEmpty {
                let scheme = URL(string: cctvql.endpoint)?.scheme?.lowercased()
                if scheme != "http" && scheme != "https" {
                    error("cctvql.endpoint", "只接受 http(s) 端点 / only http(s) endpoints are accepted")
                }
            }
        }

        if let externalIM = settings.externalIM, !externalIM.approvalRequired {
            error("externalIM.approvalRequired", "审批门不可关闭 / the approval gate cannot be disabled")
        }

        let knownEngines = Set(EngineKind.allCases.map(\.rawValue))
        for key in settings.enginesEnabled.keys where !knownEngines.contains(key) {
            warning("enginesEnabled.\(key)", "未知引擎开关（将被忽略）/ unknown engine switch (ignored)")
        }

        return ConfigurationValidationReport(issues: issues)
    }

    // MARK: Export

    /// A portable document for the owner: format tag, schema version, timestamp,
    /// the list of values withheld, and the settings themselves with every
    /// `sensitivePaths` value blanked. A secret never enters the returned bytes —
    /// the export blanks the value rather than masking it.
    public static func exportDocument(_ settings: NodeSettings, at date: Date = Date()) throws -> Data {
        guard let encoded = NodeJSON.encodePretty(settings),
              var root = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw NodeConfigurationError.encodingFailed("settings did not encode to a JSON object")
        }
        var stripped: [String] = []
        if var sentinel = root["sentinel"] as? [String: Any] {
            let secret = sentinel["webhookSecret"] as? String ?? ""
            if !secret.isEmpty { stripped.append("sentinel.webhookSecret") }
            sentinel["webhookSecret"] = ""
            root["sentinel"] = sentinel
        }
        let envelope: [String: Any] = [
            "format": exportFormat,
            "schema_version": exportSchemaVersion,
            "exported_at": PrivacyStamp.iso(date),
            "secrets_stripped": stripped.sorted(),
            "settings": root
        ]
        guard JSONSerialization.isValidJSONObject(envelope) else {
            throw NodeConfigurationError.encodingFailed("envelope was not valid JSON")
        }
        do {
            return try JSONSerialization.data(withJSONObject: envelope, options: [.prettyPrinted, .sortedKeys])
        } catch {
            throw NodeConfigurationError.encodingFailed(String(describing: error))
        }
    }

    // MARK: Import

    /// Decodes an export into a `NodeSettings` this process may persist. Local
    /// sensitive values always win over the imported document (the document
    /// never carries them), and `revision`/`updatedAt` are restamped locally so
    /// an import from another machine cannot move this node's revision
    /// backwards or forge its update time.
    public static func importDocument(
        _ data: Data,
        into current: NodeSettings,
        at date: Date = Date()
    ) throws -> ConfigurationImportOutcome {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              root["format"] as? String == exportFormat else {
            throw NodeConfigurationError.notAConfigurationDocument("missing format \"\(exportFormat)\"")
        }
        guard let version = root["schema_version"] as? Int else {
            throw NodeConfigurationError.notAConfigurationDocument("missing schema_version")
        }
        guard version <= exportSchemaVersion else {
            throw NodeConfigurationError.incompatibleSchema(found: version, supported: exportSchemaVersion)
        }
        guard let settingsObject = root["settings"] as? [String: Any],
              let settingsData = try? JSONSerialization.data(withJSONObject: settingsObject),
              var imported = NodeJSON.decode(NodeSettings.self, from: settingsData) else {
            throw NodeConfigurationError.notAConfigurationDocument("settings did not decode")
        }

        var preserved: [String] = []
        if !current.sentinel.webhookSecret.isEmpty {
            preserved.append("sentinel.webhookSecret")
        }
        imported.sentinel.webhookSecret = current.sentinel.webhookSecret
        imported.revision = current.revision + 1
        imported.updatedAt = date

        let report = validate(imported)
        guard report.isValid else {
            throw NodeConfigurationError.invalid(report)
        }
        return ConfigurationImportOutcome(settings: imported, report: report, preservedLocalSecrets: preserved)
    }
}
