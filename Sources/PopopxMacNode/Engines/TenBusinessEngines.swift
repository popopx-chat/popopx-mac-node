//
//  TenBusinessEngines.swift
//  PopopxMacNode — 模块四: the ten local business engines.
//
//  Shape of this file
//  ------------------
//  One actor (`TenBusinessEngines`) owns all ten engines so that the SMP entry
//  point (`execute`) and the console button path (`invoke`) share exactly one
//  scheduler. The shared plumbing the engines run on (render gate, memory probe,
//  payload access, filesystem helpers, the Ollama client, FFmpeg synthesis,
//  feed parsing, plain HTTP) lives in `Engines/Support/`, one file per type,
//  extracted verbatim under P1-01. This file keeps the actor's state, the
//  shared plumbing it owns, and the routing/dispatch table; each engine's
//  methods live verbatim in `Engines/<Engine>/TenBusinessEngines+<Engine>.swift`
//  (P1-01 stage 2, 10 extensions). Engine members are internal so the
//  extensions can reach the shared helpers.
//  `ENGRenderGate` implements the brief's 并发锁防爆内存 requirement:
//  at most one heavy video render is resident at a time, light jobs get a small
//  separate allowance, and every admission re-samples projected free memory
//  before a model or an encoder is allowed to allocate.
//
//  `phantom_sentinel` deliberately bypasses the gate, the language model and any
//  suspension that could block on inference. A lockdown has to land in
//  milliseconds even while an LTX render is mid-frame, which is the whole point
//  of calling it a deterministic state machine.
//
//  Privacy red line: every path handed to the bridge, the console or an event
//  payload goes through `AppPaths.anonymise` first, so no home directory can
//  leak into an exported artifact, log line or SMP card.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

// MARK: - The ten business engines

/// 模块四. All ten subscription businesses, executed locally, behind one actor.
public actor TenBusinessEngines: NodeEngines {
    // MARK: Stored state

    let settings: SettingsStore
    let hub: ConsoleEventHub
    let gate: ENGRenderGate
    /// The one-shot gate a lockdown redeems before an irreversible step. Set by
    /// the composition root through `attachSentinelApprovalGate`; while it is
    /// nil the engine fails closed (destructive steps are deferred, never run).
    var sentinelApprovalGate: OneShotApprovalGate?
    /// The sentinel's webhook signing secret, once migration has moved it out
    /// of the settings document. A document that still carries a value wins
    /// (rollback or bare run); this store only fills the gap after migration.
    let sentinelSecrets: (any HubSecretStoring)?
    /// Answers "is this key on the paired-device whitelist *right now*". The
    /// bridge already admits only paired contacts, but the engine re-asks so a
    /// hand-built `NodeCommand` cannot skip the second gate.
    let pairedDeviceAllowlist: (@Sendable (String) async -> Bool)?
    /// Where engine ledgers live. Defaults to `AppPaths.ledger`; tests point it
    /// at a temporary directory so a lockdown drill never writes into the
    /// owner's real audit trail.
    let ledgerDirectory: URL
    var runtimeState: [String: EngineRuntime] = [:]
    var cachedProfile: MacHardwareProfile?
    var cachedPlan: ModelPlan?
    var ffmpegCapability: ENGFFmpeg.Capability?
    var chainRate: ENGHashChain.Rate?
    var bootstrapped = false
    let processStart = Date()
    /// P1-02 execution registry, shared by every handle. `engineHandle()` returns
    /// a fresh handle per call, so a cancel has to reach an execution started
    /// through a different handle (the console mints an id at invoke and may
    /// cancel from another request) — hence node-level state.
    var inflightExecutions: [UUID: InflightExecution] = [:]
    /// Ids cancelled while in flight. A cancelled run reports cancellation even
    /// if the engine steps had already produced a success result.
    var cancelledExecutions: Set<UUID> = []
    /// P4-03: every finished direct call, content-free (identity + outcome +
    /// duration). Persisted through the agent ledger discipline; the in-memory
    /// copy keeps serving reads when the document is read-only.
    var executionLedger: AgentJSONLedger<EngineExecutionDocument>?
    var executionHistory = EngineExecutionDocument.empty
    var executionLedgerWarning: String?
    var executionLedgerReadOnly = false
    /// P4-09 counter tap, attached by the composition root after the metrics
    /// center exists. Counts executions that produced a receipt.
    var metricsTap: NodeMetricsTapping?

    /// One registered run. `ownerKey` is the paired sender that started it, or
    /// nil when the console minted the id; the phone cancel grammar can only
    /// reach the sender's own runs, never a console one.
    struct InflightExecution {
        let task: Task<CommandResult, Never>
        let ownerKey: String?
        let engine: EngineKind
    }

    var runtimeLedgerURL: URL { ledgerDirectory.appendingPathComponent("engines.json") }
    var executionLedgerURL: URL { ledgerDirectory.appendingPathComponent("engine-executions.json") }
    var paywallLedgerURL: URL { ledgerDirectory.appendingPathComponent("paywall.json") }
    var meshInboxURL: URL { ledgerDirectory.appendingPathComponent("mesh_inbox.json") }
    var lockdownLedgerURL: URL { ledgerDirectory.appendingPathComponent("lockdown.json") }
    var vaultLedgerURL: URL { ledgerDirectory.appendingPathComponent("vaults.json") }

    /// One authorised file the Shadow Chief of Staff may quote.
    struct WorkspaceFile {
        let url: URL
        let display: String
        let bytes: Int64
        let modified: Date
    }

    /// Measured wall time of one deterministic step, surfaced in the lockdown
    /// receipt so an operator can see which syscall was slow.
    struct StepTiming {
        let name: String
        let milliseconds: Int
        let outcome: String
    }

    /// Monotonic stop-clock. `ContinuousClock` cannot be suspended or stepped by
    /// the wall clock, so a lockdown's elapsed time stays truthful even if the
    /// user changes the system date mid-panic.
    struct Stopwatch {
        let started = ContinuousClock.now
        var elapsedMs: Int {
            let duration = started.duration(to: .now)
            return Int(duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000)
        }
    }

    /// One mounted volume, as reported by `diskutil`.
    struct Volume {
        let device: String
        let mount: String
        let name: String
        let removable: Bool
    }

    public init(
        settings: SettingsStore = .shared,
        hub: ConsoleEventHub = .shared,
        gate: OneShotApprovalGate? = nil,
        pairedDeviceAllowlist: (@Sendable (String) async -> Bool)? = nil,
        ledgerDirectory: URL? = nil,
        sentinelSecrets: (any HubSecretStoring)? = nil
    ) {
        self.settings = settings
        self.hub = hub
        self.gate = ENGRenderGate(maxLightConcurrent: 2)
        self.sentinelApprovalGate = gate
        self.pairedDeviceAllowlist = pairedDeviceAllowlist
        self.ledgerDirectory = ledgerDirectory ?? AppPaths.ledger
        self.sentinelSecrets = sentinelSecrets
    }

    /// Installs the gate the sentinel redeems before an irreversible step. Kept
    /// separate from `init` because the gate's notifier needs the signalling
    /// stack, which is assembled around this engine.
    public func attachSentinelApprovalGate(_ gate: OneShotApprovalGate) async {
        sentinelApprovalGate = gate
    }

    /// Installs the P4-09 counter tap. Separate from `init` for the same
    /// reason the sentinel gate is: the metrics center is assembled around
    /// this engine, not before it.
    public func attachMetricsTap(_ tap: NodeMetricsTapping) {
        metricsTap = tap
    }

    // MARK: Bootstrap

    /// Lazy, idempotent, and deliberately not in `init` — an actor
    /// initialiser cannot await, and reading the settings document or the
    /// engine ledger off disk is blocking I/O.
    func bootstrap() async {
        if bootstrapped { return }
        bootstrapped = true
        _ = try? AppPaths.ensureLayout()
        let document = await settings.current()
        var stored = ENGFiles.readJSON([String: EngineRuntime].self, at: runtimeLedgerURL) ?? [:]
        for kind in EngineKind.displayOrder {
            var runtime = stored[kind.rawValue] ?? EngineRuntime(kind: kind, enabled: document.isEnabled(kind))
            // The settings document is the authority on the switch; the ledger
            // only carries counters, and must never resurrect a disabled engine.
            runtime.enabled = document.isEnabled(kind)
            runtime.busy = false
            stored[kind.rawValue] = runtime
        }
        runtimeState = stored

        let ledger = AgentJSONLedger(
            url: executionLedgerURL,
            schemaVersion: 1,
            makeEmpty: { EngineExecutionDocument.empty }
        )
        let loaded = ledger.load()
        executionLedger = ledger
        executionHistory = loaded.state
        executionLedgerWarning = loaded.warning
        executionLedgerReadOnly = loaded.readOnly
    }

    func persistRuntimes() {
        _ = ENGFiles.writeJSON(runtimeState, to: runtimeLedgerURL)
    }

    // MARK: NodeEngines

    public func descriptors() async -> [EngineDescriptor] {
        await bootstrap()
        return EngineKind.displayOrder.enumerated().map { index, kind in
            EngineDescriptor(kind: kind, order: index + 1)
        }
    }

    public func runtimes() async -> [EngineRuntime] {
        await bootstrap()
        let document = await settings.current()
        return EngineKind.displayOrder.map { kind in
            var runtime = runtimeState[kind.rawValue] ?? EngineRuntime(kind: kind, enabled: document.isEnabled(kind))
            runtime.enabled = document.isEnabled(kind)
            return runtime
        }
    }

    public func runtime(for kind: EngineKind) async -> EngineRuntime? {
        await bootstrap()
        let document = await settings.current()
        guard var runtime = runtimeState[kind.rawValue] else { return nil }
        runtime.enabled = document.isEnabled(kind)
        return runtime
    }

    /// P4-03: newest-first history of finished direct calls. Content-free by
    /// construction — identity, outcome, duration, nothing the engine said.
    public func recentExecutions(engine: EngineKind? = nil, limit: Int = 20) async -> [EngineExecutionRecord] {
        await bootstrap()
        return executionHistory.recent(engine: engine?.rawValue, limit: limit)
    }

    /// Whether the history document loaded cleanly and still accepts writes.
    public func executionLedgerStatus() async -> EngineExecutionLedgerStatus {
        await bootstrap()
        return EngineExecutionLedgerStatus(
            recordCount: executionHistory.records.count,
            warning: executionLedgerWarning,
            readOnly: executionLedgerReadOnly
        )
    }

    /// Flips the switch in the durable settings document, not merely in memory,
    /// so a restart cannot silently re-enable 算力共享.
    public func setEnabled(_ kind: EngineKind, enabled: Bool) async {
        await bootstrap()
        _ = await settings.setEngine(kind, enabled: enabled)
        var runtime = runtimeState[kind.rawValue] ?? EngineRuntime(kind: kind, enabled: enabled)
        runtime.enabled = enabled
        if !enabled { runtime.busy = false }
        runtimeState[kind.rawValue] = runtime
        persistRuntimes()
        await emit(
            .settings,
            "\(kind.displayNameEn) \(enabled ? "已启用 enabled" : "已停用 disabled")",
            level: enabled ? .success : .warning,
            payload: [
                "engine": .string(kind.rawValue),
                "enabled": .bool(enabled),
                "deterministic": .bool(kind.isDeterministic)
            ]
        )
    }

    /// The SMP entry point.
    ///
    /// The deterministic lock is routed here first so it never depends on
    /// `serviceId` resolution or anything that could await a model. That is a
    /// routing decision, not an authorization: `performSentinelLockdown` still
    /// runs ① engine switch → ② paired allowlist → ③ debounce/approval before
    /// it touches a single local resource, and the pairing gate is no longer
    /// skipped for this path.
    ///
    /// A dispatched run registers in the node-level execution registry under
    /// its sender's key, so the same paired phone can stop it with the
    /// reserved `cancel_execution` action (answered below, before routing).
    /// The lockdown funnel is deliberately not registered: it is an
    /// authorization that must complete, not cancellable work.
    public func execute(_ command: NodeCommand) async -> CommandResult {
        // The reserved cancel spelling wins over the lock-trigger scan and
        // every service route: an action that says "cancel" must never be
        // reinterpreted as a lockdown or as business work.
        if Self.isCancellationAction(command.action) {
            return await cancelInFlightRun(for: command)
        }
        await bootstrap()
        if command.isDeterministicLock {
            let document = await settings.current()
            let result = await tracked(
                .phantomSentinel,
                action: "lockdown",
                commandID: command.id,
                origin: .pairedDevice(fingerprint: EngineCallOrigin.fingerprint(of: command.senderPublicKey))
            ) {
                await self.performSentinelLockdown(
                    SentinelLockdownInvocation(
                        trigger: command.action.isEmpty ? "🔒" : command.action,
                        caller: .pairedDevice(publicKey: command.senderPublicKey),
                        authenticated: command.authenticated,
                        payload: command.jsonPayload,
                        commandID: command.id
                    ),
                    document: document
                )
            }
            var stamped = result
            stamped.deterministic = true
            stamped.metrics["modelInvolved"] = JSONValue.bool(false)
            return stamped
        }

        guard let kind = Self.engine(for: command.serviceId) else {
            await emit(
                .engine,
                "未知 serviceId “\(command.serviceId.prefix(32))” — no such engine",
                level: .warning,
                payload: ["serviceId": .string(command.serviceId)]
            )
            // `CommandResult` must name an engine; attribute the refusal to the
            // first engine in display order rather than inventing a wire value.
            return CommandResult.failure(
                EngineKind.displayOrder.first ?? .shadowCos,
                "Unknown service identifier “\(command.serviceId)”. Known ids: \(EngineKind.displayOrder.map(\.rawValue).joined(separator: ", "))",
                commandID: command.id,
                category: EngineError.invalidInput("unknown service identifier").category
            )
        }

        let document = await settings.current()
        guard document.isEnabled(kind) else {
            return disabledResult(kind, commandID: command.id, revision: document.revision)
        }
        guard command.authenticated else {
            // The bridge enforces the pairing whitelist; this is the second
            // gate so a hand-injected console command cannot drive an engine
            // that the owner never paired.
            return CommandResult(
                commandID: command.id,
                engine: kind,
                ok: false,
                headline: "Refused: the sender key is not on the paired-device whitelist.",
                body: String(describing: NodeFailure.unpairedSender(command.senderPublicKey)),
                metrics: ["errorCategory": .string(EngineError.senderNotWhitelisted.category.rawValue)]
            )
        }
        let executionID = UUID()
        return await runRegistered(
            executionID: executionID,
            engine: kind,
            ownerKey: command.senderPublicKey
        ) {
            await self.tracked(
                kind,
                action: command.action,
                commandID: command.id,
                origin: .pairedDevice(fingerprint: EngineCallOrigin.fingerprint(of: command.senderPublicKey)),
                executionID: executionID
            ) {
                await self.dispatch(
                    kind,
                    action: command.action,
                    payload: command.jsonPayload,
                    commandID: command.id,
                    caller: .pairedDevice(publicKey: command.senderPublicKey)
                )
            }
        }
    }

    /// Whether this action spelling is the reserved cancel grammar. Uses the
    /// same folding as `dispatch`, so `Cancel_Execution` cannot sneak past.
    /// Public because the composition root's router and the SMP bridge both
    /// need the same answer to let a cancel overtake the run it targets.
    public static func isCancellationAction(_ raw: String) -> Bool {
        normalisedAction(raw) == NodeWire.cancelExecutionAction
    }

    /// Answers `::popopx_sys::NODE_CMD::{serviceId}::cancel_execution::{}`.
    /// Every dispatched run through this entry point was sender-authenticated
    /// (the gate above refuses the rest), so the sender key is the owner and
    /// only that key's runs on this service are reachable. The engine switch
    /// is not consulted: cancelling must keep working even when the owner
    /// flipped the engine off while it was running.
    private func cancelInFlightRun(for command: NodeCommand) async -> CommandResult {
        guard let kind = Self.engine(for: command.serviceId) else {
            await emit(
                .engine,
                "未知 serviceId “\(command.serviceId.prefix(32))” — no such engine",
                level: .warning,
                payload: ["serviceId": .string(command.serviceId)]
            )
            return CommandResult.failure(
                EngineKind.displayOrder.first ?? .shadowCos,
                "Unknown service identifier “\(command.serviceId)”.",
                commandID: command.id,
                category: EngineError.invalidInput("unknown service identifier").category
            )
        }
        guard command.authenticated else {
            return CommandResult(
                commandID: command.id,
                engine: kind,
                ok: false,
                headline: "Refused: the sender key is not on the paired-device whitelist.",
                body: String(describing: NodeFailure.unpairedSender(command.senderPublicKey)),
                metrics: ["errorCategory": .string(EngineError.senderNotWhitelisted.category.rawValue)]
            )
        }
        let outcome = cancelOwnedExecutions(ownerKey: command.senderPublicKey, engine: kind)
        switch outcome {
        case .cancelled:
            return CommandResult(
                commandID: command.id,
                engine: kind,
                ok: true,
                headline: "已取消在飞执行 · in-flight execution cancelled.",
                body: "This sender's run on \(kind.rawValue) was cancelled; its own reply arrives as a cancelled result.",
                metrics: [
                    "cancelOutcome": .string(outcome.rawValue),
                    "executionCancelled": JSONValue.bool(true)
                ]
            )
        default:
            // A cancel that races completion is a definitive answer, not an
            // error — the same distinction the console route makes.
            return CommandResult(
                commandID: command.id,
                engine: kind,
                ok: true,
                headline: "没有在飞的执行 · nothing in flight.",
                body: "No run started by this sender is executing on \(kind.rawValue); it may have just finished.",
                metrics: ["cancelOutcome": .string(EngineCancellationOutcome.notInFlight.rawValue)]
            )
        }
    }

    /// The protocol requirement: the console button path, dictionary payload.
    public func invoke(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        await invoke(kind, action: action, payload: payload, origin: .localConsole)
    }

    /// Same routing with an explicit origin and execution id. `origin` names
    /// the caller for the execution receipt; the handle passes `.agent` or
    /// `.localConsole` through.
    public func invoke(
        _ kind: EngineKind,
        action: String,
        payload: [String: JSONValue],
        origin: EngineCallOrigin,
        executionID: UUID? = nil
    ) async -> CommandResult {
        await bootstrap()
        let document = await settings.current()
        if kind == .phantomSentinel, Self.isSentinelLockdown(action) {
            // A route, not an authorization — the one funnel re-checks the
            // engine switch first, then the console principal, then the
            // debounce and the approval gate.
            return await tracked(
                kind,
                action: "lockdown",
                commandID: nil,
                origin: origin,
                executionID: executionID
            ) {
                await self.performSentinelLockdown(
                    SentinelLockdownInvocation(
                        trigger: action.isEmpty ? "🔒" : action,
                        caller: .localConsole,
                        authenticated: true,
                        payload: .object(payload),
                        commandID: nil
                    ),
                    document: document
                )
            }
        }
        guard document.isEnabled(kind) else {
            return disabledResult(kind, commandID: nil, revision: document.revision)
        }
        return await tracked(
            kind,
            action: action,
            commandID: nil,
            origin: origin,
            executionID: executionID
        ) {
            await self.dispatch(
                kind,
                action: action,
                payload: .object(payload),
                commandID: nil,
                caller: .localConsole
            )
        }
    }

    public func meshSummary() async -> MeshSummary {
        await bootstrap()
        return await buildMeshSummary()
    }

    public func recentLockdowns() async -> [LockdownReceipt] {
        await bootstrap()
        return readLockdownLedger(limit: 24)
    }

    public func recentVaults() async -> [TimelockEnvelope] {
        await bootstrap()
        return readVaultLedger(limit: 32)
    }

    // MARK: Routing

    /// Maps the wire `serviceId` onto an engine. The extra aliases exist because
    /// the iOS build shipped two ids before the frozen `EngineKind` raw values
    /// settled; unknown ids return `nil` so the caller can emit a readable card.
    /// The serviceId → engine mapping every surface folds through (the phone
    /// router, the engine handles and the console's engine routes). Public so
    /// the composition root can name the engine before it converges a command
    /// through the unified execution funnel.
    public static func engine(for serviceId: String) -> EngineKind? {
        let normalised = serviceId
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        if let direct = EngineKind(rawValue: normalised) { return direct }
        switch normalised {
        case "warroom", "zero_trust", "gop_watermark": return .zeroTrustWarroom
        case "studio", "zero_trace": return .zerotraceStudio
        case "solo", "autopilot": return .soloAutopilot
        case "mesh", "edge_mesh", "compute_mesh": return .edgeComputeMesh
        case "tv", "morning": return .morningTv
        case "sentinel", "lockdown": return .phantomSentinel
        case "ark", "time_lock": return .chronoArk
        case "health": return .healthSentinel
        case "paywall", "creator": return .creatorPaywallHub
        case "cos", "chief_of_staff": return .shadowCos
        default: return nil
        }
    }

    static func normalisedAction(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.replacingOccurrences(of: " ", with: "_")
    }

    /// Spellings that mean "lock everything down". `drill` is the console's
    /// button label for a real receipt-producing run; it goes through the exact
    /// same gate stack as a panic trigger.
    static func isSentinelLockdown(_ raw: String) -> Bool {
        let action = normalisedAction(raw)
        return ["", "lockdown", "lock", "lock_all", "sentinel", "drill", "🔒"].contains(action)
    }

    /// One lockdown trigger, from either entry point, after the transport has
    /// said who sent it.
    struct SentinelLockdownInvocation {
        let trigger: String
        let caller: SentinelCaller
        /// `true` only when the bridge verified the sender key. The engine never
        /// infers it from `caller`.
        let authenticated: Bool
        let payload: JSONValue
        let commandID: String?
    }

    func disabledResult(_ kind: EngineKind, commandID: String?, revision: Int) -> CommandResult {
        CommandResult(
            commandID: commandID,
            engine: kind,
            ok: false,
            headline: "引擎已关闭 · \(kind.displayNameEn) is switched off.",
            body: "Turn it on in wizard step 3 (settings revision \(revision)). Nothing was executed.",
            metrics: [
                "engineDisabled": .bool(true),
                "settingsRevision": .int(revision),
                "errorCategory": .string(EngineError.disabled(kind.rawValue).category.rawValue)
            ]
        )
    }

    func unsupported(_ kind: EngineKind, _ action: String, _ allowed: [String]) -> CommandResult {
        CommandResult(
            engine: kind,
            ok: false,
            headline: "未知动作 · unknown action “\(action.isEmpty ? "∅" : action)” for \(kind.rawValue).",
            body: "Supported actions: \(allowed.joined(separator: ", "))",
            metrics: [
                "unknownAction": .bool(true),
                "errorCategory": .string(EngineError.invalidInput("unknown action").category.rawValue)
            ]
        )
    }

    /// Single routing table shared by `execute` and `invoke`.
    private func dispatch(
        _ kind: EngineKind,
        action raw: String,
        payload: JSONValue,
        commandID: String?,
        caller: SentinelCaller
    ) async -> CommandResult {
        let action = Self.normalisedAction(raw)
        switch kind {
        case .shadowCos:
            switch action {
            case "", "briefing", "brief", "run", "daily", "daily_brief", "generate":
                return await shadowBriefing(payload: payload, commandID: commandID)
            case "negotiation_prompt", "negotiation", "tactics", "prompt":
                return await shadowNegotiation(payload: payload, commandID: commandID)
            default:
                return unsupported(kind, action, ["briefing", "negotiation_prompt"])
            }
        case .zeroTrustWarroom:
            switch action {
            case "assign", "register", "queue_assign":
                return await warroomAssign(payload: payload, commandID: commandID)
            case "embed", "mark", "distribute":
                return await warroomEmbed(payload: payload, commandID: commandID)
            case "trace", "extract", "identify", "decode":
                return await warroomTrace(payload: payload, commandID: commandID)
            case "registry", "status":
                return await warroomRegistry(commandID: commandID)
            default:
                return unsupported(kind, action, ["assign", "embed", "trace", "registry"])
            }
        case .zerotraceStudio:
            switch action {
            case "", "process", "run", "ingest", "sanitize", "sanitise":
                return await studioProcess(payload: payload, commandID: commandID)
            case "strip", "clean", "metadata":
                return await studioStrip(payload: payload, commandID: commandID)
            case "anchor", "briefing_clip", "broadcast":
                return await studioAnchor(payload: payload, commandID: commandID)
            case "shred", "destroy":
                return await studioShred(payload: payload, commandID: commandID)
            default:
                return unsupported(kind, action, ["process", "strip", "anchor", "shred"])
            }
        case .soloAutopilot:
            switch action {
            case "", "run", "generate", "video", "clip":
                return await soloPipeline(payload: payload, commandID: commandID)
            case "script", "copy":
                return await soloScript(payload: payload, commandID: commandID)
            default:
                return unsupported(kind, action, ["run", "script"])
            }
        case .edgeComputeMesh:
            switch action {
            case "", "status", "summary":
                return await meshStatusResult(commandID: commandID)
            case "offer", "accept", "execute", "run":
                return await meshAccept(payload: payload, commandID: commandID)
            case "poll", "drain":
                return await meshPoll(commandID: commandID)
            case "enable", "sharing":
                return await meshSharing(payload: payload, commandID: commandID)
            case "settle":
                return await meshSettle(commandID: commandID)
            default:
                return unsupported(kind, action, ["status", "offer", "poll", "enable", "settle"])
            }
        case .morningTv:
            switch action {
            case "", "broadcast", "run", "tv":
                return await morningBroadcast(payload: payload, commandID: commandID, forced: true)
            case "digest", "headlines", "feeds":
                return await morningDigest(payload: payload, commandID: commandID)
            case "scheduled", "fire", "on_time":
                return await morningBroadcast(payload: payload, commandID: commandID, forced: false)
            case "schedule", "next":
                return await morningSchedule(commandID: commandID)
            default:
                return unsupported(kind, action, ["broadcast", "digest", "scheduled", "schedule"])
            }
        case .phantomSentinel:
            let document = await settings.current()
            switch action {
            case "", "lockdown", "lock", "lock_all", "sentinel", "🔒":
                return await performSentinelLockdown(
                    SentinelLockdownInvocation(
                        trigger: raw.isEmpty ? "🔒" : raw,
                        caller: caller,
                        authenticated: true,
                        payload: payload,
                        commandID: commandID
                    ),
                    document: document
                )
            case "status", "probe":
                return await sentinelStatus(document: document, commandID: commandID)
            default:
                return unsupported(kind, action, ["lockdown", "status"])
            }
        case .chronoArk:
            switch action {
            case "seal", "lock", "store":
                return await arkSeal(payload: payload, commandID: commandID)
            case "", "list", "vaults", "status":
                return await arkList(commandID: commandID)
            case "unseal", "open", "recover":
                return await arkUnseal(payload: payload, commandID: commandID)
            case "heartbeat", "ping", "alive":
                return await arkHeartbeat(commandID: commandID)
            case "check", "watch", "release_check":
                return await arkCheck(commandID: commandID)
            case "reveal", "dir", "folder":
                return await arkReveal(commandID: commandID)
            default:
                return unsupported(kind, action, ["seal", "list", "unseal", "heartbeat", "check", "reveal"])
            }
        case .healthSentinel:
            switch action {
            case "", "read", "report", "parse", "interpret":
                return await healthRead(payload: payload, commandID: commandID)
            case "binaural", "tone", "sleep", "wav":
                return await healthBinaural(payload: payload, commandID: commandID)
            default:
                return unsupported(kind, action, ["read", "binaural"])
            }
        case .creatorPaywallHub:
            switch action {
            case "", "verify", "ticket", "admit":
                return await paywallVerify(payload: payload, commandID: commandID)
            case "grant", "deliver", "drop", "distribute":
                return await paywallDeliver(payload: payload, commandID: commandID)
            case "claim", "red_packet", "redpacket":
                return await paywallClaim(payload: payload, commandID: commandID)
            case "status", "ledger":
                return await paywallStatus(commandID: commandID)
            default:
                return unsupported(kind, action, ["verify", "grant", "claim", "status"])
            }
        }
    }

    // MARK: Run tracking

    /// Wraps every engine call: marks the runtime busy, mirrors the start and
    /// finish onto the event hub the web console renders live from, keeps the
    /// counters, stamps a measured duration, and appends the content-free
    /// execution receipt (P4-03).
    func tracked(
        _ kind: EngineKind,
        action: String,
        commandID: String?,
        origin: EngineCallOrigin = .localConsole,
        executionID: UUID? = nil,
        _ body: () async -> CommandResult
    ) async -> CommandResult {
        let clock = ContinuousClock()
        let began = clock.now
        let startedAt = Date()
        var opening = runtimeState[kind.rawValue] ?? EngineRuntime(kind: kind, enabled: true)
        opening.busy = true
        runtimeState[kind.rawValue] = opening
        let label = action.isEmpty ? "run" : Self.normalisedAction(action)
        await emit(
            .engine,
            "▶ \(kind.displayNameZh) · \(label)",
            level: .info,
            payload: ["engine": .string(kind.rawValue), "action": .string(label), "modelInLoop": .bool(kind.usesModelInLoop)]
        )
        if kind == .edgeComputeMesh || kind == .phantomSentinel {
            await emit(
                kind == .edgeComputeMesh ? .mesh : .sentinel,
                "\(kind.rawValue).\(label) started",
                level: .notice,
                payload: ["engine": .string(kind.rawValue)]
            )
        }

        var result = await body()
        let elapsed = Self.milliseconds(from: began.duration(to: clock.now))
        result.durationMs = max(result.durationMs, elapsed)
        if result.commandID == nil { result.commandID = commandID }
        if kind.isDeterministic { result.deterministic = true }

        var closing = runtimeState[kind.rawValue] ?? EngineRuntime(kind: kind, enabled: true)
        closing.busy = false
        closing.runs += 1
        if !result.ok { closing.failures += 1 }
        closing.lastRunAt = Date()
        closing.lastDurationMs = result.durationMs
        closing.lastSummary = TextKit.truncate(result.headline, to: 140)
        closing.artifactsProduced += result.artifacts.count
        runtimeState[kind.rawValue] = closing
        persistRuntimes()

        recordExecution(
            kind: kind,
            action: label,
            origin: origin,
            executionID: executionID,
            commandID: commandID,
            startedAt: startedAt,
            result: result
        )

        await emit(
            .engine,
            "\(result.ok ? "✓" : "✕") \(kind.displayNameEn) · \(TextKit.truncate(result.headline, to: 90)) · \(result.durationMs) ms",
            level: result.ok ? .success : .warning,
            payload: [
                "engine": .string(kind.rawValue),
                "ok": .bool(result.ok),
                "durationMs": .int(result.durationMs),
                "artifacts": .int(result.artifacts.count),
                "deterministic": .bool(result.deterministic)
            ]
        )
        if kind == .edgeComputeMesh || kind == .phantomSentinel {
            await emit(
                kind == .edgeComputeMesh ? .mesh : .sentinel,
                "\(kind.rawValue).\(label) finished ok=\(result.ok)",
                level: result.ok ? .notice : .error,
                payload: ["durationMs": .int(result.durationMs), "ok": .bool(result.ok)]
            )
        }
        return result
    }

    /// Appends one content-free receipt and persists it. A failed persist keeps
    /// the in-memory history serving and surfaces the warning; a read-only
    /// document is never overwritten.
    func recordExecution(
        kind: EngineKind,
        action: String,
        origin: EngineCallOrigin,
        executionID: UUID?,
        commandID: String?,
        startedAt: Date,
        result: CommandResult
    ) {
        let category: String?
        if case let .string(text)? = result.metrics["errorCategory"] {
            category = text
        } else {
            category = nil
        }
        let record = EngineExecutionRecord(
            executionID: executionID?.uuidString,
            engine: kind.rawValue,
            action: action,
            source: origin.label,
            caller: origin.caller,
            commandID: commandID,
            startedAt: startedAt,
            endedAt: Date(),
            durationMs: result.durationMs,
            ok: result.ok,
            errorCategory: category,
            artifacts: result.artifacts.count,
            deterministic: result.deterministic
        )
        executionHistory.append(record)
        metricsTap?.recordEngineInvocation()
        guard let ledger = executionLedger else { return }
        guard !executionLedgerReadOnly else {
            executionLedgerWarning = "engine-executions.json is read-only; new receipts stay in memory only"
            return
        }
        do {
            try ledger.save(executionHistory)
        } catch {
            executionLedgerWarning = "engine-executions.json write failed: \(error)"
        }
    }

    func emit(
        _ channel: ConsoleEvent.Channel,
        _ text: String,
        level: EventLevel = .info,
        payload: [String: JSONValue] = [:]
    ) async {
        await hub.publish(channel, text, level: level, payload: payload)
    }

    static func milliseconds(from duration: Duration) -> Int {
        let seconds = duration.components.seconds
        let attoseconds = duration.components.attoseconds
        return Int(seconds * 1_000 + attoseconds / 1_000_000_000_000_000)
    }

    // MARK: Shared plumbing

    /// Hardware profile assembled from `sysctl` and the boot volume. The
    /// dedicated probe in 模块一 owns the wizard-facing version of this; the
    /// engines need only the memory ladder, so they derive the same
    /// `ModelPlan` from the same kernel numbers instead of importing that type.
    func hardwareProfile() async -> MacHardwareProfile {
        if let cachedProfile { return cachedProfile }
        let memory = ByteCount(Int64(Sysctl.memorySize))
        let root = URL(fileURLWithPath: "/")
        let values = try? root.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ])
        let free = ByteCount(Int64(values?.volumeAvailableCapacityForImportantUsage ?? 0))
        let total = ByteCount(Int64(values?.volumeTotalCapacity ?? 0))
        let serial = Sysctl.string("IOPlatformUUID") ?? Sysctl.modelIdentifier ?? "unknown"
        let volumeName = AppPaths.fileManager.displayName(atPath: root.path)
        let profile = MacHardwareProfile(
            chipName: Sysctl.chipName ?? "Apple Silicon",
            modelIdentifier: Sysctl.modelIdentifier ?? "Mac",
            cpuArchitecture: Sysctl.string("hw.machine") ?? "arm64",
            logicalCPUCount: Sysctl.logicalCPUCount,
            physicalCPUCount: Sysctl.physicalCPUCount,
            performanceCoreCount: Sysctl.performanceCores,
            efficiencyCoreCount: Sysctl.efficiencyCores,
            memoryTotal: memory,
            freeDisk: free,
            totalDisk: total,
            systemVolumeName: volumeName.isEmpty ? "Macintosh HD" : volumeName,
            operatingSystem: Sysctl.operatingSystemVersion,
            kernelVersion: Sysctl.kernelVersion ?? "",
            // The real serial never leaves this process: the console shows a
            // keyed digest so two nodes can still be told apart.
            serialMasked: TextKit.fingerprint(serial, length: 10)
        )
        cachedProfile = profile
        cachedPlan = ModelPlan.recommend(for: profile)
        return profile
    }

    /// The tier ladder, re-drawn around whatever model the owner selected. The
    /// render gate reserves against `expectedResidentGB`, so a 20 GB model pinned on
    /// a 16 GB machine is admitted at the machine's ceiling and refused by the
    /// catalog's swap verdict — not silently allowed to page the desktop to death.
    func modelPlan() async -> ModelPlan {
        let profile = await hardwareProfile()
        let tierPlan = cachedPlan ?? ModelPlan.recommend(for: profile)
        let pinned = await settings.current().llmModelOverride
        return tierPlan.applying(selection: pinned, memoryGB: profile.memoryGB)
    }

    /// The mesh memory ceiling recomputed from the same 0.55 factor
    /// `MacHardwareProfile.meshMemoryCeilingGB` uses, so the engines do not have
    /// to import 模块一 to stay inside the owner's headroom.
    func meshMemoryCeilingGB() async -> Int {
        let profile = await hardwareProfile()
        return profile.meshMemoryCeilingGB
    }

    func ffmpeg() async -> ENGFFmpeg.Capability {
        if let ffmpegCapability { return ffmpegCapability }
        let capability = await ENGFFmpeg.probe()
        ffmpegCapability = capability
        return capability
    }

    /// GB a job asks the gate to have free before it may start. Half the
    /// resident stack is enough for a heavy render because the weights are
    /// mapped read-only and pageable; text work asks for a flat floor.
    ///
    /// When the selected model's own catalog verdict is `swapWarning`, this returns
    /// one GB more than the machine has, which is the single value `ENGRenderGate`
    /// already turns into an immediate `nil` reservation instead of a queue that
    /// never drains. The engines then reach their existing `memoryRefusal` path: an
    /// honest "this Mac cannot hold it" beats paging the desktop to a hang.
    func requirementGB(for weight: ENGRenderGate.Weight, plan: ModelPlan) -> Int {
        if let option = ModelCatalog.option(matching: plan.llmRef),
           !option.admission(memoryGB: ENGSysMemory.totalGB).permitsLocalLoad {
            return ENGSysMemory.totalGB + 1
        }
        switch weight {
        case .light: return 4
        case .heavy: return max(6, min(24, plan.expectedResidentGB / 2))
        }
    }

    /// Resolves a user-supplied path and refuses anything that lives inside the
    /// node's own protected store: an iOS command must not be able to point the
    /// shredder at the sealed vault.
    ///
    /// The lexical prefix check is not enough — a symlink anywhere along the
    /// path can land inside a protected tree — so the final URL is the fully
    /// resolved one, and the check runs on that. The returned URL is resolved
    /// as well, so the caller's later `open`/`Process` argument names the same
    /// inode the check approved (a swap between check and use remains a
    /// best-effort window; the shredder additionally opens with `O_NOFOLLOW`).
    func resolveInput(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let url = AppPaths.resolve(userPath: trimmed) else { return nil }
        guard ENGFiles.exists(url) else { return nil }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard !Self.isProtectedInput(resolved) else { return nil }
        return resolved
    }

    /// True when `url` (after resolving every symlink) is at or below one of
    /// the protected roots. `protectedRoots` exists so tests can exercise the
    /// mechanism without touching the real vault.
    nonisolated static func isProtectedInput(_ url: URL, protectedRoots: [URL]? = nil) -> Bool {
        let roots = protectedRoots ?? [AppPaths.sealed, AppPaths.vault, AppPaths.sandboxes, AppPaths.pairing]
        let target = url.resolvingSymlinksInPath().standardizedFileURL.path
        return roots.contains { root in
            let prefix = root.resolvingSymlinksInPath().standardizedFileURL.path
            return target == prefix || target.hasPrefix(prefix + "/")
        }
    }

    func prepared(_ directory: URL) -> URL {
        try? AppPaths.fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Bilingual copy switch driven by the console language setting, so an
    /// English console never sees half-translated cards.
    func bi(_ document: NodeSettings, zh: String, en: String) -> String {
        document.language.text(zh: zh, en: en)
    }

    /// The sentence a generated-text prompt carries on top of its template.
    /// The templates are written in two languages because that is all the node
    /// proof-read, while the phone offers seventeen regions — so for the other
    /// fifteen the model is told directly which language to answer in, and for
    /// the two curated ones the template already says it and is not repeated.
    static func languageTail(_ language: ConsoleLanguage) -> String {
        language.resolved.isCurated ? "" : " " + language.modelLanguageDirective
    }

    /// One place where a generated-text system prompt is assembled, so no
    /// engine can ship a prompt that silently ignores the owner's language.
    static func systemTemplate(_ language: ConsoleLanguage, zh: String, en: String) -> String {
        language.text(zh: zh, en: en) + languageTail(language)
    }

    func missingField(_ key: String, _ kind: EngineKind, commandID: String?) -> CommandResult {
        ENGPayload.missing(key, engine: kind, commandID: commandID)
    }

    func modelRefusal(_ kind: EngineKind, model: String, commandID: String?) async -> CommandResult {
        let installed = await ENGOllama.installedModels()
        let hint = installed.isEmpty
            ? "No local models are installed — run the one-click installer in wizard step 1."
            : "Installed: \(installed.prefix(6).joined(separator: ", "))."
        return CommandResult(
            commandID: commandID,
            engine: kind,
            ok: false,
            headline: "本地模型不可用 · local model \(model) is unreachable.",
            body: "Ollama on \(ENGOllama.host) did not answer. \(hint)\nNothing left this machine; the request was made to 127.0.0.1 only.",
            metrics: [
                "ollamaHost": .string(ENGOllama.host),
                "model": .string(model),
                "installed": .int(installed.count),
                "errorCategory": .string(EngineError.dependencyUnavailable("ollama").category.rawValue)
            ]
        )
    }

    /// Refusal when the gate says this machine can never fit the job.
    func memoryRefusal(
        _ kind: EngineKind,
        neededGB: Int,
        commandID: String?,
        extra: [String: JSONValue] = [:]
    ) async -> CommandResult {
        let state = await gate.state()
        var metrics = extra
        metrics["neededGB"] = .int(neededGB)
        metrics["freeGB"] = state["freeGB"] ?? .int(0)
        metrics["reservedGB"] = state["reservedGB"] ?? .int(0)
        metrics["queued"] = state["queued"] ?? .int(0)
        metrics["memoryGuardTripped"] = .bool(true)
        metrics["errorCategory"] = .string(EngineError.resourceExhausted("memory guard").category.rawValue)
        return CommandResult(
            commandID: commandID,
            engine: kind,
            ok: false,
            headline: "内存闸门拒绝 · memory guard refused the job.",
            body: "Projected free memory is \(state["freeGB"]?.intValue ?? 0) GB with "
                + "\(state["reservedGB"]?.intValue ?? 0) GB already reserved by \(state["lightActive"]?.intValue ?? 0) light and "
                + "\(state["heavyActive"]?.boolValue == true ? 1 : 0) heavy job(s). Lower the mesh memory cap or wait for the active render to finish.",
            metrics: metrics
        )
    }

}






