//
//  SparkleUpdateModels.swift
//  PopopxMacNode — the Sparkle 2 policy, feed configuration and audit vocabulary.
//
//  The library never imports Sparkle. Everything here is the part of the
//  signed auto-update that can be proven without a network, an app bundle or a
//  release key: the three persisted policies, the feed/key validation that
//  precedes `SPUUpdater.start()`, the audit vocabulary the drain guard writes,
//  and the read model the console and the menu bar render.
//
//  Two rules carry the security posture:
//
//  * **Ed25519 is the anchor, HTTPS is the transport.** The feed URL must pass
//    `UpdateURLPolicy` (https, no credentials, default port, self-pinned
//    host); the public key must decode to exactly 32 raw bytes and must equal
//    the key baked into the host bundle's Info.plist, because that is the key
//    Sparkle actually verifies with. A runtime-only key would be a lie: the
//    app would render "configured" while Sparkle refuses every feed.
//  * **An unknown policy is not an upgrade to automation.** A document from a
//    newer build (or a corrupted string) decodes to `manual` — the strictest
//    behaviour — instead of guessing the owner opted into silent installs.
//

import Foundation

// MARK: - Policy

/// The three persisted update policies. `manual` is the default and the
/// decode fallback; `security_only` downloads critical items without a click;
/// `auto` downloads everything in the background and queues the relaunch
/// behind the execution-runtime drain guard.
public enum UpdatePolicy: String, Codable, Sendable, Equatable, CaseIterable {
    case manual
    case securityOnly = "security_only"
    case auto

    public var displayName: String {
        switch self {
        case .manual: return "手动确认 / manual"
        case .securityOnly: return "仅安全补丁自动下载 / security patches only"
        case .auto: return "低峰期自动下载并排队重启 / automatic"
        }
    }

    /// All three policies keep scheduled checks on; they differ only in what
    /// may be downloaded without the owner's click.
    public var automaticallyChecks: Bool { true }

    /// Whether an item may be downloaded without a click. Critical items are
    /// the only automatic downloads under `security_only`.
    public func automaticallyDownloads(criticalUpdate: Bool) -> Bool {
        switch self {
        case .manual: return false
        case .securityOnly: return criticalUpdate
        case .auto: return true
        }
    }

    /// Tolerant decode: an unknown raw value (newer build, corrupted document)
    /// reads as `manual` rather than throwing or widening automation.
    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = UpdatePolicy(rawValue: raw) ?? .manual
    }
}

// MARK: - Refusal

/// Why the Sparkle updater may not start. Each case is decided *before*
/// `SPUUpdater` is constructed, so an unconfigured or insecure feed can never
/// reach the network and a non-Ed25519 key can never pretend to verify.
public enum SparkleUpdateRefusal: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case missingFeedURL
    case invalidFeedURL(String)
    case insecureFeedURL(String)
    case missingPublicKey
    /// Includes the environment/Info.plist mismatch: Sparkle verifies with the
    /// bundle key, so a second key in the environment would be a lie.
    case invalidPublicKey(String)

    public var category: NodeErrorCategory {
        switch self {
        case .insecureFeedURL: return .securityViolation
        case .missingFeedURL, .invalidFeedURL, .missingPublicKey, .invalidPublicKey: return .userInput
        }
    }

    public var description: String {
        switch self {
        case .missingFeedURL:
            return "自动更新源未配置 / no SUFeedURL configured"
        case let .invalidFeedURL(detail):
            return "自动更新源不可用 / the update feed URL is invalid: \(detail)"
        case let .insecureFeedURL(detail):
            return "自动更新源必须为 https / the update feed must be https: \(detail)"
        case .missingPublicKey:
            return "更新公钥未随包发布 / SUPublicEDKey is not baked into the app bundle"
        case let .invalidPublicKey(detail):
            return "更新公钥无效 / the Ed25519 public key is unusable: \(detail)"
        }
    }
}

// MARK: - Feed configuration

/// The values Sparkle needs, resolved from the build environment first and the
/// host bundle's Info.plist second. The environment exists so CI can bake the
/// same values into the plist; runtime-only keys are refused because Sparkle
/// verifies with the bundle copy.
public struct SparkleUpdateFeedConfig: Sendable, Equatable {
    /// The official appcast for this repository's GitHub Releases.
    public static let officialFeedURL = "https://github.com/popopx-chat/popopx-mac-node/releases/latest/download/appcast.xml"
    public static let unknownBuildSHA = "unknown"

    public var feedURL: String
    public var publicKey: String
    public var buildSHA: String

    public init(
        feedURL: String = "",
        publicKey: String = "",
        buildSHA: String = SparkleUpdateFeedConfig.unknownBuildSHA
    ) {
        self.feedURL = feedURL
        self.publicKey = publicKey
        self.buildSHA = buildSHA
    }

    /// Environment keys win when set; otherwise the Info.plist values are used.
    /// `bundle` is injectable so tests can describe a plist without one.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: [String: Any]? = Bundle.main.infoDictionary
    ) -> SparkleUpdateFeedConfig {
        func env(_ key: String) -> String {
            (environment[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func plist(_ key: String) -> String {
            ((bundle?[key] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let feed = env("POPOPX_SU_FEED_URL").isEmpty ? plist("SUFeedURL") : env("POPOPX_SU_FEED_URL")
        let key = env("POPOPX_SU_PUBLIC_ED_KEY").isEmpty ? plist("SUPublicEDKey") : env("POPOPX_SU_PUBLIC_ED_KEY")
        let sha = env("POPOPX_BUILD_SHA").isEmpty ? plist("PopopxBuildSHA") : env("POPOPX_BUILD_SHA")

        return SparkleUpdateFeedConfig(
            feedURL: feed,
            publicKey: key,
            buildSHA: sha.isEmpty ? unknownBuildSHA : String(sha.prefix(64))
        )
    }

    public var feedHost: String {
        UpdateURLPolicy.host(of: feedURL) ?? ""
    }

    public var rawPublicKey: Data? {
        Self.decodeEDPublicKey(publicKey)
    }

    public var keyFingerprint: String {
        guard let raw = rawPublicKey else { return "" }
        return Digest.short(raw, length: 10)
    }

    /// Ed25519 keys are 32 raw bytes, shipped as standard or URL-safe base64.
    public static func decodeEDPublicKey(_ text: String) -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = Data(base64Encoded: trimmed), data.count == 32 { return data }
        if let data = TextKit.base64URLDecode(trimmed), data.count == 32 { return data }
        return nil
    }

    /// Decides whether the updater may start. `bundle` is the host bundle's
    /// Info.plist as seen by Sparkle; the effective key must match its
    /// `SUPublicEDKey` because that is the key verification actually uses.
    public func validate(bundle: [String: Any]? = Bundle.main.infoDictionary) -> Result<SparkleUpdateValidatedConfig, SparkleUpdateRefusal> {
        let feed = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !feed.isEmpty else { return .failure(.missingFeedURL) }

        guard let host = UpdateURLPolicy.host(of: feed), !host.isEmpty else {
            return .failure(.invalidFeedURL("no host"))
        }
        let url: URL
        do {
            url = try UpdateURLPolicy.validate(feed, pinnedHosts: [host])
        } catch let failure as UpdateURLPolicy.Failure {
            switch failure {
            case .unsupportedScheme:
                return .failure(.insecureFeedURL(failure.description))
            default:
                return .failure(.invalidFeedURL(failure.description))
            }
        } catch {
            return .failure(.invalidFeedURL(String(describing: error)))
        }

        let trimmedKey = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return .failure(.missingPublicKey) }
        guard let raw = Self.decodeEDPublicKey(trimmedKey) else {
            return .failure(.invalidPublicKey("not 32 bytes of base64 Ed25519 key material"))
        }

        let bundleKey = ((bundle?["SUPublicEDKey"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.decodeEDPublicKey(bundleKey) != nil else {
            return .failure(.missingPublicKey)
        }
        guard Self.decodeEDPublicKey(bundleKey) == raw else {
            return .failure(.invalidPublicKey("environment key differs from the Info.plist key Sparkle verifies with"))
        }

        return .success(SparkleUpdateValidatedConfig(
            feedURL: url,
            feedHost: host,
            publicKey: raw.base64EncodedString(),
            keyFingerprint: Digest.short(raw, length: 10),
            buildSHA: buildSHA.isEmpty ? Self.unknownBuildSHA : buildSHA
        ))
    }
}

/// What `validate()` hands to the updater once every precondition holds.
public struct SparkleUpdateValidatedConfig: Sendable, Equatable {
    public let feedURL: URL
    public let feedHost: String
    public let publicKey: String
    public let keyFingerprint: String
    public let buildSHA: String

    public init(feedURL: URL, feedHost: String, publicKey: String, keyFingerprint: String, buildSHA: String) {
        self.feedURL = feedURL
        self.feedHost = feedHost
        self.publicKey = publicKey
        self.keyFingerprint = keyFingerprint
        self.buildSHA = buildSHA
    }
}

// MARK: - Audit vocabulary

/// Every signed-update event the node writes into the sentinel audit stream.
/// The raw values are the sentinel `kind` strings; there is no rule for them in
/// `SentinelRule.standard`, so severity decides the action (critical blocks,
/// warning/notice alert, info logs) — a signature rejection is loud.
public enum SparkleUpdateEventKind: String, Codable, Sendable, Equatable, CaseIterable {
    case checkStarted = "sparkle_update_check"
    case found = "sparkle_update_found"
    case noUpdate = "sparkle_update_none"
    case downloadStarted = "sparkle_update_download"
    case downloadFinished = "sparkle_update_downloaded"
    case downloadFailed = "sparkle_update_download_failed"
    case signatureRejected = "sparkle_update_signature_rejected"
    case installDeferred = "sparkle_update_install_deferred"
    case installReleased = "sparkle_update_install_released"
    case installForced = "sparkle_update_install_forced"
    case installScheduled = "sparkle_update_install_scheduled"
    case installVetoed = "sparkle_update_install_vetoed"
    case checkFailed = "sparkle_update_check_failed"
    case refused = "sparkle_update_refused"

    public var severity: SentinelSeverity {
        switch self {
        case .signatureRejected:
            return .critical
        case .downloadFailed, .checkFailed, .installVetoed, .refused:
            return .warning
        case .installDeferred, .installForced, .installScheduled, .found:
            return .notice
        case .checkStarted, .noUpdate, .downloadStarted, .downloadFinished, .installReleased:
            return .info
        }
    }
}

/// One audit row as the console renders it. `severity` is the sentinel severity
/// verbatim so the app can forward it without a second mapping.
public struct SparkleUpdateAuditEvent: Codable, Sendable, Equatable {
    public var at: String
    public var kind: SparkleUpdateEventKind
    public var severity: SentinelSeverity
    public var detail: String
    public var evidence: [String: String]

    public init(
        at: String = PrivacyStamp.iso(Date()),
        kind: SparkleUpdateEventKind,
        severity: SentinelSeverity? = nil,
        detail: String,
        evidence: [String: String] = [:]
    ) {
        self.at = at
        self.kind = kind
        self.severity = severity ?? kind.severity
        self.detail = detail
        self.evidence = evidence
    }
}

// MARK: - Status

/// The read model behind the console card and the menu-bar item. It reports
/// what the node knows, including the honest boundary: `configured == false`
/// means no updater was ever started, and the unit-verified framework is not a
/// verified online release (that needs a signed, notarized package).
public struct SparkleUpdateStatus: Codable, Sendable, Equatable {
    public var assembled: Bool
    public var configured: Bool
    public var policy: String
    public var currentVersion: String
    public var bundleVersion: String
    public var buildSHA: String
    public var feedHost: String
    public var keyFingerprint: String
    public var refusal: String?
    public var checking: Bool
    public var lastCheckAt: String?
    public var lastOutcome: String?
    public var lastError: String?
    public var pendingVersion: String?
    public var installDeferred: Bool
    public var deferredSince: String?
    public var deferredTaskIDs: [String]
    public var activeTasks: Int
    public var runningTasks: Int
    public var awaitingApprovalTasks: Int
    public var forcedInstallArmed: Bool
    public var auditEvents: [SparkleUpdateAuditEvent]
    public var note: String

    public init(
        assembled: Bool,
        configured: Bool,
        policy: String,
        currentVersion: String,
        bundleVersion: String,
        buildSHA: String,
        feedHost: String,
        keyFingerprint: String,
        refusal: String? = nil,
        checking: Bool = false,
        lastCheckAt: String? = nil,
        lastOutcome: String? = nil,
        lastError: String? = nil,
        pendingVersion: String? = nil,
        installDeferred: Bool = false,
        deferredSince: String? = nil,
        deferredTaskIDs: [String] = [],
        activeTasks: Int = 0,
        runningTasks: Int = 0,
        awaitingApprovalTasks: Int = 0,
        forcedInstallArmed: Bool = false,
        auditEvents: [SparkleUpdateAuditEvent] = [],
        note: String
    ) {
        self.assembled = assembled
        self.configured = configured
        self.policy = policy
        self.currentVersion = currentVersion
        self.bundleVersion = bundleVersion
        self.buildSHA = buildSHA
        self.feedHost = feedHost
        self.keyFingerprint = keyFingerprint
        self.refusal = refusal
        self.checking = checking
        self.lastCheckAt = lastCheckAt
        self.lastOutcome = lastOutcome
        self.lastError = lastError
        self.pendingVersion = pendingVersion
        self.installDeferred = installDeferred
        self.deferredSince = deferredSince
        self.deferredTaskIDs = deferredTaskIDs
        self.activeTasks = activeTasks
        self.runningTasks = runningTasks
        self.awaitingApprovalTasks = awaitingApprovalTasks
        self.forcedInstallArmed = forcedInstallArmed
        self.auditEvents = auditEvents
        self.note = note
    }

    /// A node whose composition root has no Sparkle controller at all.
    public static let absent = SparkleUpdateStatus(
        assembled: false,
        configured: false,
        policy: UpdatePolicy.manual.rawValue,
        currentVersion: NodeVersion.current.semanticString,
        bundleVersion: "",
        buildSHA: SparkleUpdateFeedConfig.unknownBuildSHA,
        feedHost: "",
        keyFingerprint: "",
        refusal: nil,
        note: "本节点未装配签名自动更新 / this node has no signed auto-update controller"
    )
}
