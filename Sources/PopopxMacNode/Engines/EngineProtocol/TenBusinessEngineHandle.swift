//
//  TenBusinessEngineHandle.swift
//  PopopxMacNode — one `NodeEngine` per business engine (P1-02).
//
//  The handle is an actor, not a copy of the engine: it holds the shared
//  `TenBusinessEngines` actor and a `EngineKind`, and every `execute` goes
//  through the actor's existing `invoke` entry point. The ten engines keep
//  their own business flows untouched (upprompt1207.md: do not force every
//  engine through one flow); what changes is that a caller now talks to an
//  interface that names its identity, capabilities, health and lifecycle
//  instead of switching on `EngineKind` by hand.
//
//  The lockdown is reachable through `execute` exactly like the console
//  button: `invoke` routes it into `performSentinelLockdown`, which re-checks
//  the engine switch, the paired allowlist, the cooldown and the one-shot
//  owner approval. The handle adds no shortcut around that funnel.
//
//  Retirement (`shutdown`) is handle-local on purpose. The process-wide
//  shutdown belongs to the composition root (P1-08); a handle going away must
//  not disable the engine for every other caller of the node.
//

import Foundation

public actor TenBusinessEngineHandle: NodeEngine {
    private let node: TenBusinessEngines
    private let engineKind: EngineKind
    private var retired = false

    /// Public so a composition root can mint a handle synchronously inside a
    /// provider closure; `engineHandle(_:)` remains the alias-folding entry.
    public init(node: TenBusinessEngines, kind: EngineKind) {
        self.node = node
        self.engineKind = kind
    }

    // MARK: NodeEngine

    public func identity() async -> EngineIdentity {
        EngineCapabilityCatalog.identity(for: engineKind)
    }

    public func capabilities() async -> [EngineCapability] {
        EngineCapabilityCatalog.capabilities(for: engineKind)
    }

    /// Flips the durable engine switch and reports the settings revision that
    /// now carries it. A read-only settings document refuses the write instead
    /// of pretending the toggle landed (the node itself may still run on
    /// defaults; that is a document problem the caller has to see).
    public func configure(_ configuration: EngineConfiguration) async throws -> EngineConfigurationReport {
        let identity = EngineCapabilityCatalog.identity(for: engineKind)
        if retired {
            throw EngineError.executionFailed("\(engineKind.rawValue): handle is retired, nothing was configured")
        }
        if await node.settings.readOnly {
            let warning = await node.settings.loadWarning ?? "unknown reason"
            throw PersistenceError.readOnly("settings.json is read-only (\(warning)); engine switch not changed")
        }
        await node.setEnabled(engineKind, enabled: configuration.enabled)
        let document = await node.settings.current()
        return EngineConfigurationReport(
            identity: identity,
            enabled: document.isEnabled(engineKind),
            settingsRevision: document.revision,
            appliedAt: Date()
        )
    }

    /// Answers "what would `execute` do with this call" without running
    /// anything. Reports the wire-budget verdict as the wire parser would see
    /// it; the local console path skips the budget, and the reason text says so.
    public func validate(action: String, payload: [String: JSONValue]) async -> EngineValidationReport {
        let identity = EngineCapabilityCatalog.identity(for: engineKind)
        if retired {
            return EngineValidationReport(
                identity: identity,
                canonicalAction: nil,
                verdict: .refused,
                reasons: ["handle is retired"]
            )
        }

        let rawAction = action.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let capability = EngineCapabilityCatalog.capability(for: engineKind, action: rawAction) else {
            let known = EngineCapabilityCatalog.capabilities(for: engineKind).map(\.action)
            return EngineValidationReport(
                identity: identity,
                canonicalAction: nil,
                verdict: .refused,
                reasons: [
                    "unknown action \"\(rawAction.prefix(32))\" for \(engineKind.rawValue)",
                    "known actions: \(known.joined(separator: ", "))"
                ]
            )
        }

        var verdict: EngineValidationReport.Verdict = .ready
        var reasons: [String] = []

        if let data = NodeJSON.encodeLine(JSONValue.object(payload)),
           let json = String(data: data, encoding: .utf8) {
            let used = engineKind.rawValue.count + rawAction.count + 2
            let budget = NodeWire.maxSignalPayloadCharacters - used
            if json.count > budget {
                verdict = .refused
                reasons.append(
                    "payload is \(json.count) graphemes but the wire budget is \(budget): the SMP line "
                        + "would be rejected at parse; the local console path would still run it"
                )
            }
        } else {
            verdict = .refused
            reasons.append("payload is not JSON-encodable (a non-finite number cannot cross the wire)")
        }

        let document = await node.settings.current()
        if verdict == .ready, !document.isEnabled(engineKind) {
            verdict = .engineDisabled
            reasons.append("engine switch is off in the settings document (revision \(document.revision))")
        }
        if verdict == .ready, capability.requiresOwnerApproval {
            verdict = .requiresOwnerApproval
            reasons.append(
                "routable, but the node performs \(capability.action) only after an owner approval on the paired phone"
            )
        }
        if reasons.isEmpty {
            reasons.append("routable to \(engineKind.rawValue)::\(capability.action)")
        }
        return EngineValidationReport(
            identity: identity,
            canonicalAction: capability.action,
            verdict: verdict,
            reasons: reasons
        )
    }

    /// Delegates to the node's console entry point. Refusals (disabled engine,
    /// unknown action, failed gate) arrive as `CommandResult.ok == false`, the
    /// same contract every existing caller already handles.
    public func execute(action: String, payload: [String: JSONValue]) async -> CommandResult {
        await execute(action: action, payload: payload, executionID: UUID(), origin: .agent)
    }

    /// Same as `execute(action:payload:)`, but the caller keeps the id it
    /// minted and can later call `cancel(executionID:)` with it.
    public func execute(action: String, payload: [String: JSONValue], executionID: UUID) async -> CommandResult {
        await execute(action: action, payload: payload, executionID: executionID, origin: .agent)
    }

    /// The origin-carrying variant: the console facade passes `.localConsole`,
    /// everything else is `.agent`. The receipt records what the caller said
    /// here; the gates ahead of the engine do not consult it.
    public func execute(
        action: String,
        payload: [String: JSONValue],
        executionID: UUID,
        origin: EngineCallOrigin
    ) async -> CommandResult {
        if retired {
            return CommandResult(
                engine: engineKind,
                ok: false,
                headline: "引擎句柄已退役 · \(engineKind.displayNameEn) handle is retired.",
                body: "Nothing was executed. Build a fresh handle from the node.",
                metrics: ["retired": .bool(true)]
            )
        }
        return await runRegistered(executionID: executionID) {
            await self.node.invoke(
                self.engineKind,
                action: action,
                payload: payload,
                origin: origin,
                executionID: executionID
            )
        }
    }

    /// The execution registry lives on the node, not on this handle: a cancel
    /// may arrive through a different handle (the console mints the id at
    /// invoke and cancels from another request). Internal for tests that need
    /// a gated operation; production goes through `execute`.
    func runRegistered(
        executionID: UUID,
        operation: @escaping @Sendable () async -> CommandResult
    ) async -> CommandResult {
        await node.runRegistered(executionID: executionID, engine: engineKind, operation: operation)
    }

    /// Cancels a run started through `execute(…executionID:)` on any handle of
    /// this node. The engine's child processes (ffmpeg, ffprobe, shell steps)
    /// observe the cancellation and are terminated; purely in-memory steps
    /// cannot be pre-empted and are reported cancelled rather than allowed to
    /// claim success.
    public func cancel(executionID: UUID) async -> EngineCancellationOutcome {
        if retired { return .retired }
        return await node.cancelExecution(executionID)
    }

    public func healthCheck() async -> EngineHealthReport {
        let identity = EngineCapabilityCatalog.identity(for: engineKind)
        let runtime = await node.runtime(for: engineKind) ?? EngineRuntime(kind: engineKind, enabled: false)
        let row = EngineHealthMonitor.rows(from: [runtime]).first
        return EngineHealthReport(
            identity: identity,
            state: retired ? "retired" : (row?.state ?? "off"),
            enabled: row?.enabled ?? false,
            busy: row?.busy ?? false,
            runs: row?.runs ?? 0,
            failures: row?.failures ?? 0,
            successRate: row?.successRate,
            lastRunAt: row?.lastRunAt,
            lastDurationMs: row?.lastDurationMs,
            checkedAt: Date()
        )
    }

    public func shutdown() async {
        retired = true
    }
}

// MARK: - Handles on the shared actor

public extension TenBusinessEngines {
    /// A handle for one engine, resolved with the same alias folding the wire
    /// uses (`"ark"`, `"time-lock"`, …). Unknown ids return `nil`.
    func engineHandle(_ serviceId: String) -> TenBusinessEngineHandle? {
        guard let kind = Self.engine(for: serviceId) else { return nil }
        return TenBusinessEngineHandle(node: self, kind: kind)
    }

    /// One handle per business engine, in the console's display order.
    func engineHandles() -> [TenBusinessEngineHandle] {
        EngineKind.displayOrder.map { TenBusinessEngineHandle(node: self, kind: $0) }
    }

    // MARK: - Execution registry (P1-02)

    /// Runs `operation` under `executionID` with the registry entry live while
    /// it awaits, so `cancelExecution(_:)` can reach the task no matter which
    /// handle started it. `ownerKey` is the paired sender for bridge-dispatched
    /// runs (`execute(NodeCommand)` passes it); console-minted ids leave it nil
    /// and are only reachable by id.
    func runRegistered(
        executionID: UUID,
        engine: EngineKind,
        ownerKey: String? = nil,
        operation: @escaping @Sendable () async -> CommandResult
    ) async -> CommandResult {
        let task = Task { await operation() }
        inflightExecutions[executionID] = InflightExecution(task: task, ownerKey: ownerKey, engine: engine)
        let result = await task.value
        inflightExecutions[executionID] = nil
        guard cancelledExecutions.remove(executionID) != nil else { return result }
        return cancelledExecutionResult(engine: engine, executionID: executionID)
    }

    /// The cancel road every handle shares. A cancelled run never reads as
    /// `ok`, even if the engine steps had already produced a success result.
    func cancelExecution(_ executionID: UUID) -> EngineCancellationOutcome {
        guard let entry = inflightExecutions.removeValue(forKey: executionID) else { return .notInFlight }
        cancelledExecutions.insert(executionID)
        entry.task.cancel()
        return .cancelled
    }

    /// Cancels every in-flight run this sender started on `engine`. The phone
    /// never learns a node-minted execution id, so its cancel names the service
    /// instead; runs registered without an owner (console) are not reachable
    /// here, and a different sender key is not either.
    func cancelOwnedExecutions(ownerKey: String, engine: EngineKind) -> EngineCancellationOutcome {
        let matches = inflightExecutions.filter {
            $0.value.ownerKey == ownerKey && $0.value.engine == engine
        }
        guard !matches.isEmpty else { return .notInFlight }
        for (id, entry) in matches {
            inflightExecutions.removeValue(forKey: id)
            cancelledExecutions.insert(id)
            entry.task.cancel()
        }
        return .cancelled
    }

    /// Ids currently awaiting an engine result. Internal until the console
    /// grows a "running now" surface; tests use it to gate on registration.
    var inflightExecutionIDs: [UUID] {
        Array(inflightExecutions.keys)
    }
}

/// One synthesized answer for every cancelled run — declared once so the
/// handle path and the node-level registry cannot drift apart.
private func cancelledExecutionResult(engine: EngineKind, executionID: UUID) -> CommandResult {
    CommandResult(
        commandID: executionID.uuidString,
        engine: engine,
        ok: false,
        headline: "已取消 · execution cancelled.",
        body: "The owner cancelled this execution. Running child processes were terminated; steps that had already finished before the cancel may have left artifacts, so this run is reported as cancelled even if it reached its last step.",
        metrics: [
            "executionCancelled": .bool(true),
            "errorCategory": .string(EngineError.cancelled.category.rawValue)
        ]
    )
}
