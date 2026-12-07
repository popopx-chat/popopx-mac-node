//
//  NodeEngineProtocol.swift
//  PopopxMacNode — P1-02: the stable engine interface.
//
//  Every engine the node runs is reachable through one protocol instead of a
//  switch statement over `EngineKind`. The protocol deliberately stops at the
//  boundary of the existing engines: `execute` delegates to the same entry
//  point the console and the SMP bridge already use, so splitting the engines
//  into ten separate objects (P1-01 stage 2) does not fork the business logic.
//  What the protocol adds is what callers previously had to know by hand:
//  identity, capabilities, validation, structured errors, health and a
//  lifecycle state.
//
//  Honesty notes, because each of these is a behaviour a caller can observe:
//  - `configure` controls the one per-engine setting this node actually has at
//    engine granularity: the durable on/off switch. Knobs that already live on
//    `NodeSettings` (mesh windows, schedules, sentinel config) keep their
//    existing home; this protocol does not invent a second configuration
//    channel that engines would silently ignore.
//  - `cancel(executionID:)` answers from the node-wide execution registry
//    (P1-02): a registered in-flight run is cancelled cooperatively — shell
//    steps terminate their child process, and the result is masked as a
//    cancellation failure rather than a success. Pure in-memory steps cannot
//    be pre-empted; the answer says so instead of pretending.
//  - `execute` never throws. Engine failures are domain results
//    (`CommandResult.ok == false`), the same contract the bridge and console
//    already consume; protocol misuse (retired handle, unwritable settings)
//    throws the structured errors from `Errors/NodeErrorTaxonomy.swift`.
//
//  The capability table is hand-written to match `dispatch(_:…)` in
//  `TenBusinessEngines.swift`; `EngineProtocolTests` parses that switch and
//  fails on any drift, so the table cannot quietly describe a different
//  routing than the node performs.
//

import Foundation

// MARK: - Value types

/// Stable identity of one engine. `version` is the node's version: the engines
/// ship inside this binary and have no lifecycle of their own.
public struct EngineIdentity: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let version: String
    /// `true` when the engine is barred from calling a language model.
    public let deterministic: Bool
    public let modelInLoop: Bool
    public let substrate: String

    public init(
        id: String,
        name: String,
        version: String,
        deterministic: Bool,
        modelInLoop: Bool,
        substrate: String
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.deterministic = deterministic
        self.modelInLoop = modelInLoop
        self.substrate = substrate
    }
}

/// One routable action, as `dispatch` accepts it. `aliases` excludes the
/// canonical spelling and the empty spelling: an empty action is a wire error,
/// not a capability.
public struct EngineCapability: Codable, Sendable, Equatable, Hashable {
    public let action: String
    public let aliases: [String]
    /// An action whose effect the node cannot take back (files destroyed,
    /// physical lockdown). Advertised so a caller can ask for confirmation
    /// before the call, not to change what the engine does.
    public let destructive: Bool
    /// `true` when the node only performs the action after an owner approval
    /// on the paired phone (the sentinel redemption funnel).
    public let requiresOwnerApproval: Bool

    public init(action: String, aliases: [String], destructive: Bool, requiresOwnerApproval: Bool) {
        self.action = action
        self.aliases = aliases
        self.destructive = destructive
        self.requiresOwnerApproval = requiresOwnerApproval
    }

    /// Canonical spelling plus every accepted alias.
    public var spellings: [String] { [action] + aliases }
}

/// The engine-level settings a caller may change through the protocol. Kept a
/// struct so adding an engine-scoped knob later does not change the method.
public struct EngineConfiguration: Codable, Sendable, Equatable {
    public var enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }
}

/// What the settings document looked like after `configure` succeeded.
public struct EngineConfigurationReport: Codable, Sendable, Equatable {
    public var identity: EngineIdentity
    public var enabled: Bool
    /// Revision of the settings document that now carries the switch.
    public var settingsRevision: Int
    public var appliedAt: Date

    public init(identity: EngineIdentity, enabled: Bool, settingsRevision: Int, appliedAt: Date) {
        self.identity = identity
        self.enabled = enabled
        self.settingsRevision = settingsRevision
        self.appliedAt = appliedAt
    }
}

/// The answer `validate` gives without running anything.
public struct EngineValidationReport: Codable, Sendable, Equatable {
    public enum Verdict: String, Codable, Sendable {
        /// `execute` would reach the engine's own dispatch.
        case ready
        /// Routable, but the engine only performs it through the owner-approval
        /// funnel on the paired phone.
        case requiresOwnerApproval
        /// The shape is wrong (unknown action, unencodable payload, over the
        /// wire budget) or the handle is retired.
        case refused
        /// The action is routable, but the durable switch is off.
        case engineDisabled
    }

    public var identity: EngineIdentity
    /// Canonical action when the spelling resolved, `nil` for an unknown action.
    public var canonicalAction: String?
    public var verdict: Verdict
    /// Human-readable facts behind the verdict. Never contains payload values.
    public var reasons: [String]

    public init(identity: EngineIdentity, canonicalAction: String?, verdict: Verdict, reasons: [String]) {
        self.identity = identity
        self.canonicalAction = canonicalAction
        self.verdict = verdict
        self.reasons = reasons
    }
}

/// The honest answer to a cancellation request. `.unsupported` means the
/// caller's facade has no execution registry to ask (a fake or a console
/// adapter); the node itself cancels registered in-flight executions (P1-02).
public enum EngineCancellationOutcome: String, Codable, Sendable {
    case cancelled
    case notInFlight
    case unsupported
    case retired
}

/// Per-engine health, reusing the P1-07 projection so the console, the health
/// report and this protocol cannot disagree about what `degraded` means.
public struct EngineHealthReport: Codable, Sendable, Equatable {
    public var identity: EngineIdentity
    /// `off` | `idle` | `busy` | `degraded` from `EngineHealthMonitor`, or
    /// `retired` once this handle has been shut down.
    public var state: String
    public var enabled: Bool
    public var busy: Bool
    public var runs: Int
    public var failures: Int
    public var successRate: Double?
    public var lastRunAt: Date?
    public var lastDurationMs: Int?
    public var checkedAt: Date

    public init(
        identity: EngineIdentity,
        state: String,
        enabled: Bool,
        busy: Bool,
        runs: Int,
        failures: Int,
        successRate: Double?,
        lastRunAt: Date?,
        lastDurationMs: Int?,
        checkedAt: Date
    ) {
        self.identity = identity
        self.state = state
        self.enabled = enabled
        self.busy = busy
        self.runs = runs
        self.failures = failures
        self.successRate = successRate
        self.lastRunAt = lastRunAt
        self.lastDurationMs = lastDurationMs
        self.checkedAt = checkedAt
    }
}

// MARK: - The protocol

/// The stable engine interface (upprompt1207.md P1-02). Conforming types are
/// actors: engine state is actor-isolated, the protocol is `Sendable`, and
/// every member is `async` so the same shape fits a future out-of-process
/// engine without changing callers.
public protocol NodeEngine: Sendable {
    func identity() async -> EngineIdentity
    func capabilities() async -> [EngineCapability]
    func configure(_ configuration: EngineConfiguration) async throws -> EngineConfigurationReport
    func validate(action: String, payload: [String: JSONValue]) async -> EngineValidationReport
    func execute(action: String, payload: [String: JSONValue]) async -> CommandResult
    /// Executes under a caller-minted id so `cancel(executionID:)` can target
    /// this run. The plain overload above is the fire-and-forget form.
    func execute(action: String, payload: [String: JSONValue], executionID: UUID) async -> CommandResult
    func cancel(executionID: UUID) async -> EngineCancellationOutcome
    func healthCheck() async -> EngineHealthReport
    func shutdown() async
}

public extension NodeEngine {
    /// Conformers that cannot track executions keep the old contract: the id
    /// is ignored and the run is simply not cancellable.
    func execute(action: String, payload: [String: JSONValue], executionID: UUID) async -> CommandResult {
        await execute(action: action, payload: payload)
    }
}

// MARK: - Capability catalog

/// The routing table in data form, mirrored from `dispatch(_:…)` in
/// `TenBusinessEngines.swift:418-558`. Every spelling `dispatch` accepts has a
/// row here and `EngineProtocolTests.testCatalogMatchesTheDispatchSwitch`
/// proves it by parsing the switch itself.
public enum EngineCapabilityCatalog {
    struct Group {
        let canonical: String
        let aliases: [String]
        let destructive: Bool
        let ownerApproval: Bool
    }

    static let spec: [EngineKind: [Group]] = [
        .shadowCos: [
            Group(canonical: "briefing", aliases: ["brief", "run", "daily", "daily_brief", "generate"], destructive: false, ownerApproval: false),
            Group(canonical: "negotiation_prompt", aliases: ["negotiation", "tactics", "prompt"], destructive: false, ownerApproval: false)
        ],
        .zeroTrustWarroom: [
            Group(canonical: "assign", aliases: ["register", "queue_assign"], destructive: false, ownerApproval: false),
            Group(canonical: "embed", aliases: ["mark", "distribute"], destructive: false, ownerApproval: false),
            Group(canonical: "trace", aliases: ["extract", "identify", "decode"], destructive: false, ownerApproval: false),
            Group(canonical: "registry", aliases: ["status"], destructive: false, ownerApproval: false)
        ],
        .zerotraceStudio: [
            Group(canonical: "process", aliases: ["run", "ingest", "sanitize", "sanitise"], destructive: false, ownerApproval: false),
            Group(canonical: "strip", aliases: ["clean", "metadata"], destructive: false, ownerApproval: false),
            Group(canonical: "anchor", aliases: ["briefing_clip", "broadcast"], destructive: false, ownerApproval: false),
            Group(canonical: "shred", aliases: ["destroy"], destructive: true, ownerApproval: false)
        ],
        .soloAutopilot: [
            Group(canonical: "run", aliases: ["generate", "video", "clip"], destructive: false, ownerApproval: false),
            Group(canonical: "script", aliases: ["copy"], destructive: false, ownerApproval: false)
        ],
        .edgeComputeMesh: [
            Group(canonical: "status", aliases: ["summary"], destructive: false, ownerApproval: false),
            Group(canonical: "offer", aliases: ["accept", "execute", "run"], destructive: false, ownerApproval: false),
            Group(canonical: "poll", aliases: ["drain"], destructive: false, ownerApproval: false),
            Group(canonical: "enable", aliases: ["sharing"], destructive: false, ownerApproval: false),
            Group(canonical: "settle", aliases: [], destructive: false, ownerApproval: false)
        ],
        .morningTv: [
            Group(canonical: "broadcast", aliases: ["run", "tv"], destructive: false, ownerApproval: false),
            Group(canonical: "digest", aliases: ["headlines", "feeds"], destructive: false, ownerApproval: false),
            Group(canonical: "scheduled", aliases: ["fire", "on_time"], destructive: false, ownerApproval: false),
            Group(canonical: "schedule", aliases: ["next"], destructive: false, ownerApproval: false)
        ],
        .phantomSentinel: [
            // `drill` is the console button's spelling; `isSentinelLockdown`
            // intercepts it before `dispatch`, so it is part of the funnel the
            // protocol must describe even though the switch arm does not list it.
            Group(canonical: "lockdown", aliases: ["lock", "lock_all", "sentinel", "drill", "🔒"], destructive: true, ownerApproval: true),
            Group(canonical: "status", aliases: ["probe"], destructive: false, ownerApproval: false)
        ],
        .chronoArk: [
            Group(canonical: "seal", aliases: ["lock", "store"], destructive: false, ownerApproval: false),
            Group(canonical: "list", aliases: ["vaults", "status"], destructive: false, ownerApproval: false),
            Group(canonical: "unseal", aliases: ["open", "recover"], destructive: false, ownerApproval: false),
            Group(canonical: "heartbeat", aliases: ["ping", "alive"], destructive: false, ownerApproval: false),
            Group(canonical: "check", aliases: ["watch", "release_check"], destructive: false, ownerApproval: false),
            Group(canonical: "reveal", aliases: ["dir", "folder"], destructive: false, ownerApproval: false)
        ],
        .healthSentinel: [
            Group(canonical: "read", aliases: ["report", "parse", "interpret"], destructive: false, ownerApproval: false),
            Group(canonical: "binaural", aliases: ["tone", "sleep", "wav"], destructive: false, ownerApproval: false)
        ],
        .creatorPaywallHub: [
            Group(canonical: "verify", aliases: ["ticket", "admit"], destructive: false, ownerApproval: false),
            Group(canonical: "grant", aliases: ["deliver", "drop", "distribute"], destructive: false, ownerApproval: false),
            Group(canonical: "claim", aliases: ["red_packet", "redpacket"], destructive: false, ownerApproval: false),
            Group(canonical: "status", aliases: ["ledger"], destructive: false, ownerApproval: false)
        ]
    ]

    public static func identity(for kind: EngineKind) -> EngineIdentity {
        EngineIdentity(
            id: kind.rawValue,
            name: kind.displayNameEn,
            version: NodeVersion.current.semanticString,
            deterministic: kind.isDeterministic,
            modelInLoop: kind.usesModelInLoop,
            substrate: kind.substrate
        )
    }

    public static func capabilities(for kind: EngineKind) -> [EngineCapability] {
        (spec[kind] ?? []).map {
            EngineCapability(
                action: $0.canonical,
                aliases: $0.aliases,
                destructive: $0.destructive,
                requiresOwnerApproval: $0.ownerApproval
            )
        }
    }

    /// Resolves a wire action spelling onto its capability, using the same
    /// folding as `dispatch` (`normalisedAction`: trim, lowercase, spaces to
    /// underscores).
    public static func capability(for kind: EngineKind, action raw: String) -> EngineCapability? {
        let action = TenBusinessEngines.normalisedAction(raw)
        for group in spec[kind] ?? [] where group.canonical == action || group.aliases.contains(action) {
            return EngineCapability(
                action: group.canonical,
                aliases: group.aliases,
                destructive: group.destructive,
                requiresOwnerApproval: group.ownerApproval
            )
        }
        return nil
    }
}
