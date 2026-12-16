//
//  PopopxMacNodeApp.swift
//  POPOPX Mac Node — native menu-bar host, composition root and CLI entry point.
//
//  Three things live in this file on purpose:
//
//  1. `PopopxMacNodeMain` — the `@main` entry point, which dispatches the
//     non-GUI CLI modes the release script depends on (`--version`,
//     `--render-icon <path> --size <px>`, `--headless`) before ever touching a
//     run loop.
//  2. `NodeConsole` — the composition root. It is the only place in the product
//     that knows all four subsystems exist; everything else talks to a frozen
//     protocol from `MacNodeModels.swift`.
//  3. `PopopxMacNodeApp` — the `MenuBarExtra` scene plus its view model.
//

import AppKit
import CryptoKit
import Foundation
import ServiceManagement
import SwiftUI
import PopopxMacNode

#if canImport(Darwin)
import Darwin
#endif

// MARK: - Entry point

/// `@main` sits in front of the SwiftUI `App` so the executable can answer the
/// build script without starting a GUI. A menu-bar-only bundle cannot be used to
/// rasterise its own icon during a CI packaging step, and shelling out to
/// `swift run` a second time would rebuild — so the icon renderer is compiled
/// into the same binary and reached through these flags.
@main
enum PopopxMacNodeMain {
    /// Synchronous, and it has to stay that way. `App.main()` blocks forever, so an
    /// async entry point would park the main actor inside a job that never
    /// finishes: the menu bar still paints, but every `Task` its buttons start —
    /// rescan, pairing QR, engine toggles, Quit — is queued behind that job and
    /// never runs. The node therefore bootstraps from inside the run loop instead
    /// of before it.
    static func main() {
        let arguments = CommandLine.arguments

        // The isolated CLI host must redirect every AppPaths-derived path before
        // the static root is resolved for the first time.
        if let index = arguments.firstIndex(of: "--root"), arguments.indices.contains(index + 1) {
            let raw = arguments[index + 1]
            let url = raw.hasPrefix("/")
                ? URL(fileURLWithPath: raw)
                : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(raw)
            setenv("POPOPX_MACNODE_ROOT", url.standardizedFileURL.path, 1)
        }

        if arguments.contains("--direct-channel-standalone") {
            Task {
                let code = await DirectChannelStandalone.run(arguments: arguments)
                fflush(stdout)
                fflush(stderr)
                exit(code)
            }
            dispatchMain()
        }

        if arguments.contains("--version") || arguments.contains("-v") {
            print(NodeVersion.current.description)
            exit(0)
        }

        if let index = arguments.firstIndex(of: "--render-icon") {
            let destination = arguments.indices.contains(index + 1) ? arguments[index + 1] : ""
            let size = argumentValue("--size", in: arguments).flatMap(Int.init) ?? 1024
            runIconRender(destination: destination, size: size)
        }

        if arguments.contains("--help") || arguments.contains("-h") {
            print(usage)
            exit(0)
        }

        let headless = arguments.contains("--headless")
        let model = NodeModel.current(headless: headless)

        if headless {
            Task {
                await model.bootstrap()
                await model.runHeadless()
            }
            // `dispatchMain()` keeps the main queue draining, which is what the
            // main-actor work above and the SIGINT/SIGTERM sources both need.
            dispatchMain()
        }

        PopopxMacNodeApp.main()
    }

    private static let usage = """
    POPOPX Mac Node — local compute and deterministic execution host for the
    POPOPX iOS client.

    Usage:
      PopopxMacNodeApp                     Start the menu-bar agent.
      PopopxMacNodeApp --headless          Run the node with no GUI (servers only).
      PopopxMacNodeApp --direct-channel-standalone --root DIR [--host H] [--port N]
                                           Serve the native direct video channel with
                                           no GUI/Keychain; supports --mode, --invite,
                                           --publish-source, --watermark-source and
                                           --watermark-approve/--watermark-publish.
      PopopxMacNodeApp --version           Print the version and exit.
      PopopxMacNodeApp --render-icon PATH [--size PX]
                                           Write the brand icon as a PNG and exit.
                                           Used by Scripts/build_dmg.sh.
      PopopxMacNodeApp --help              Show this message.

    Data directory: ~/Library/Application Support/PopopxMacNode
    Console:        http://127.0.0.1:\(NodeWire.consolePort) (loopback only, per-launch token)
    Headless token: ~/Library/Application Support/PopopxMacNode/console-token (0600, never printed)
    """

    /// Never throws and never returns normally: the build script treats a
    /// successful icon render as optional polish and a hard crash as fatal.
    private static func runIconRender(destination: String, size: Int) -> Never {
        guard !destination.isEmpty else {
            FileHandle.standardError.write(Data("--render-icon requires an output path\n".utf8))
            exit(2)
        }
        let clamped = min(max(size, 16), 2048)
        guard let png = BrandIcon.pngData(pixelSize: clamped) else {
            FileHandle.standardError.write(Data("icon rendering failed\n".utf8))
            exit(3)
        }
        let url = destination.hasPrefix("/")
            ? URL(fileURLWithPath: destination)
            : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(destination)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try png.write(to: url)
            print(url.path)
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("could not write \(url.path): \(error)\n".utf8))
            exit(4)
        }
    }

    private static func argumentValue(_ flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}

// MARK: - Composition root

/// Wires the four subsystems together and is the only implementer of the
/// console facade. Keeping the wiring in one actor means the web console, the
/// menu bar and the SMP bridge can never disagree about who owns what.
/// Carries the pipeline's outcome or typed error out of the unified runtime's
/// operation so `mirroredAgentInvoke` can re-throw it unchanged after the task
/// settles.
private actor AgentInvocationCapture {
    private var result: Result<AgentInvocationOutcome, Error>?
    func store(_ result: Result<AgentInvocationOutcome, Error>) { self.result = result }
    func take() -> Result<AgentInvocationOutcome, Error>? { result }
}

public actor NodeConsole: NodeConsoleFacade {
    private let environment: NodeEnvironment
    private let signaling: any NodeSignaling
    private let engines: any NodeEngines
    private let settings: SettingsStore
    private let hub: ConsoleEventHub

    /// The calendar/workspace bridge stack, built at `start()` because the switches
    /// live in the settings document and reading it is async. `nil` until then.
    private var privacy: PrivacyStack?

    private struct PrivacyStack {
        let gateway: any CalendarGateway
        let executor: PrivacyExecutorHub
        let ledger: PrivacyProposalLedger
        let engine: PrivacyToolEngine
        let mcp: MCPBridge
        let smartHome: SmartHomeBridge
        let calDav: CalDavBridge
        /// The two-party negotiation. It shares the gateway and the CalDAV
        /// bridge for availability, and its write path is its own gate.
        let schedule: ScheduleNegotiationEngine
    }

    /// Reads `config/mcp_servers.json`. Built unconditionally, unlike the stack: the console's
    /// 「协议桥接」 card has to be able to say *why* nothing is reachable — no file, no enabled
    /// entry, or the switch is off — and that answer comes from the registry, not from a bridge.
    private let hubRegistry = MCPServerRegistry(fileURL: AppPaths.mcpServersFile)

    /// Also unconditional, and deliberately holding neither a gateway nor a sandbox until the
    /// stack exists: it reports `off` for those rows rather than being absent, because "the
    /// owner switched it off" and "this node cannot answer" are different cards.
    private let discovery = LocalCapabilityDiscovery()

    /// Built at `start()` and re-configured on every settings save. Both hold no
    /// socket: the update centre dials only on an explicit check, and the
    /// aggregator only on its interval or a click.
    private var updateCenter: UpdateCenter?
    private var discoverCenter: DiscoverCenter?

    /// Owns the local God's Eye View process and its one MCP registration. Built at
    /// `start()`; until then the card reads the saved document and nothing runs.
    private var godsEye: GodsEyeViewBridge?
    /// Its own store instance: the Keychain service is shared, and in a bare
    /// executable this is the same process-volatile answer the hub bridges get.
    private let godsEyeSecrets: any HubSecretStoring = HubSecrets.makeStore()

    /// Built the first time the owner switches the assistant on, then kept across
    /// switches so the SQLite audit trail and the approval queue survive a reboot of
    /// the card. Default off costs no database and no key file.
    private var assistant: PersonalAssistantManager?
    /// The adapter the manager is holding, kept here so the doctor and the watchdog
    /// can probe the same runtime without reaching through the manager's internals.
    private var assistantInkling: Inkling2MiniAdapter?
    /// Sealed episodic index and the voice pipeline that feeds it. Built with the
    /// assistant and kept across switches, so an approval queue survives a reboot.
    private var rag: LocalEpisodicRAG?
    private var voice: LocalVoiceMemoPipeline?
    /// Built once at `start()`. The LaunchAgent switch and its last check rows live
    /// here even when the assistant is off, because these are node-level seams.
    private var watchdog: SystemWatchdog?
    /// Ephemeral compute workspaces. Built at `start()` even while the feature is
    /// off: the card has to be able to say *why* it is off, and the boot purge
    /// belongs to the same owner.
    private var compute: ComputeManager?
    /// P1-03: the scheduler the compute manager queues through. Held here so
    /// diagnostics and shutdown can reach the same instance the manager uses.
    private var computeScheduler: EngineScheduler?
    /// P1-03: the queue the command router submits to, rebuilt on every
    /// `start()` so a restart never inherits a shut-down scheduler. Cancels
    /// bypass it — the bridge answers `cancel_execution` out of band (P1-02).
    private var gatewayQueue: CommandGateway?
    /// Scoped bearer leases for external Agent Hosts. Always assembled: the gate
    /// protects `/api/engine/invoke`, so it has to answer even while the compute
    /// card is off. The ledger holds token digests only.
    private var agentLeases: AgentLeaseManager?
    /// P2: the agent execution chain — capability registry, tool registry,
    /// approval gate, idempotency store, task store and scheduler composed into
    /// one pipeline. Built at `start()` beside the lease manager; while it is
    /// absent `/api/agent/invoke` answers 503 rather than running a tool with
    /// none of the gates.
    private var agentPipeline: AgentExecutionPipeline?
    /// R-51: the one managed mesh runtime. Assembled here beside the lease
    /// manager and pipeline (which it shares, never duplicates); every mesh
    /// route and the health snapshot read this same instance.
    private var meshRuntime: MeshRuntime?
    /// PAP v1: the cross-product worker execution end. Assembled at `start()`
    /// with its own Ed25519 seed; until then the receive routes answer 503
    /// instead of inventing a capability set.
    private var papWorker: PAPWorker?
    /// The same gate instance the pipeline consults, exposed to the owner's
    /// `list` / `approve` / `deny` route. Approvals are in-memory by design: an
    /// undecided request must not survive a restart.
    private var agentApprovals: AgentApprovalGate?
    /// P4-01: the registry, task store and tool registry the pipeline was built
    /// with, wrapped in the library's `AgentWorkspaceService` so the console
    /// routes and the tests exercise the same logic. No second instance is
    /// ever created.
    private var agentWorkspace: AgentWorkspaceService?
    /// P4-02: local automation workflows over the same pipeline and stores.
    /// The coordinator owns scheduling and checkpoints; the ticker task only
    /// calls `tick()` — no workflow executes without an owner-supplied lease.
    private var workflowCoordinator: WorkflowCoordinator?
    private var workflowTicker: Task<Void, Never>?
    /// P4-04: the local knowledge base — one hardened ledger, keyword-only
    /// search, no network. Built once at `start()`; the console is the only
    /// writer.
    private var knowledgeStore: KnowledgeStore?
    private var knowledgeControl: KnowledgeControlHandler?
    /// P4-06: the paired phone's operational surface (tasks / approvals /
    /// engines / workflows) over `NODE_CMD::control::…`. Built once at
    /// `start()`, delegating to the same services the console facade uses.
    private var phoneControl: PhoneControlHandler?
    /// P4-07: local notifications. The hub tap renders each event into a
    /// sanitized inbox row and hands it to `UserNotifications`; the payload
    /// never reaches the store.
    private var notificationCenter: NodeNotificationCenter?
    private var notificationObserver: Task<Void, Never>?
    /// P4-08: snapshot / verify / restore / erase over `backups/`.
    private var backupService: NodeBackupService?
    /// P4-09: the counters and gauge samples the Task Center, workflows and
    /// engine receipts feed. Built once at `start()`.
    private var metricsCenter: NodeMetricsCenter?
    /// The pipeline's own scheduler (P4-F14): the persisted terminal history
    /// and the diagnostics row that were missing before this phase.
    private var agentScheduler: EngineScheduler?
    /// Post-runtime P0: the one unified execution ledger. Every coordinated
    /// execution — phone command, console click, agent invocation — has a
    /// record here, and this runtime is the single authority for what is
    /// running on the node.
    private var executionRuntime: ExecutionTaskRuntime?
    /// Structured security events from the funnel: refusals, policy denials,
    /// failed steps, timeouts. Distinct from `phantom_sentinel`, which
    /// *executes* a deterministic lockdown.
    private var executionSentinel: SentinelEventCollector?
    /// Node-level zero-trust credential issuer (distinct from the
    /// `zero_trust_warroom` watermark engine). Its default-deny policy is
    /// re-seeded from the live pairing directory, so a new pairing needs no
    /// process restart.
    private var zeroTrust: ZeroTrustDecisionPoint?
    /// The pairing root of trust. Every sensitive hop re-validates through
    /// this registry, which re-asks the bridge on each call — a persisted
    /// revocation invalidates live sessions immediately.
    private var principalRegistry: VerifiedPrincipalRegistry?
    /// The single production funnel (post-runtime P0).
    private var executionCoordinator: NodeExecutionCoordinator?
    /// The signed auto-update surface. Sparkle lives in the app target only;
    /// the library-facing half (policy, feed validation, drain guard) is what
    /// the tests exercise.
    private var sparkleUpdateController: SparkleUpdateController?
    /// First-run onboarding: the persisted state, the hardware reading and the
    /// seed store, assembled once by the composition root. nil means this node
    /// was launched without one (`swift test`, tools) and the facade answers
    /// `.unavailable` instead of inventing a snapshot.
    private let onboarding: OnboardingContext?
    /// Bootstrap warnings (port fallback exhausted, onboarding state unwritable)
    /// that belong in every status payload this process serves.
    private let onboardingWarnings: [String]
    /// P4-10: the boot-built tool registry, kept so the developer surface can
    /// list it and dry-run candidate descriptors. Registration itself stays
    /// in-process; no console verb writes to this catalog.
    private var toolRegistry: ToolRegistry?
    /// In-flight engine calls admitted by a lease, so a revoke can cancel work
    /// that is already running instead of only refusing new dispatches.
    private let leaseInvocations = AgentLeaseInvocationTracker()
    /// The hardware self-check / benchmark card. Built once at `start()`; a run
    /// only ever happens on an explicit click, and it probes loopback only.
    private var hardwareBench: HardwareBenchmarkCenter?
    /// The unified device/capability directory and the resource allowlists it
    /// governs. Both are built once at `start()` and refreshed from the same
    /// settings document on every save; the two gates are per domain so revoking
    /// the camera cannot cancel a pending file-scope approval.
    private var deviceRegistry: DeviceCapabilityRegistry?
    private var resourcePolicy: ResourcePolicyCenter?
    private var deviceGate: OneShotApprovalGate?
    private var resourceGate: OneShotApprovalGate?
    /// The sentinel's gate: one card per destructive lockdown, and the engine
    /// redeems the approved receipt on the follow-up trigger. Its own gate so a
    /// camera revoke can never cancel a pending lockdown approval.
    private var sentinelGate: OneShotApprovalGate?
    /// The execution funnel's gate: high-risk engine actions mint a card here
    /// and redeem its one-shot receipt before dispatch.
    private var executionGate: OneShotApprovalGate?
    /// The last frame pushed to the phone's discover stream. Compared as encoded
    /// JSON so a tick that changes nothing does not spam the paired session.
    private var lastCapabilitySummary = ""
    /// The optional Delistd connector. Built with the privacy stack on first
    /// configuration and kept across saves so the detection cache survives. It owns
    /// one registry entry and no process of its own.
    private var delistd: DelistdConnector?
    /// The optional Frigate/cctvQL vision connector. Built with the privacy stack
    /// on first configuration and kept across saves so the detection cache
    /// survives. It owns one registry entry and no process of its own.
    private var cctvql: CctvQLConnector?
    /// The runtime half of the camera wall: the allowlist and PTZ switch the
    /// connector writes, and the denied capability set the device registry
    /// syncs. Shared with `CctvQLToolGate` so the bridge reads exactly the
    /// policy the card shows.
    private let cctvGateState = CctvQLGateState()
    /// The optional Telegram / WhatsApp / WeCom bridges. Built once at `start()`
    /// and re-applied on every save; while every platform is off it holds no
    /// adapter, no poll and no socket. The denial state is the synchronous half
    /// the device registry writes, so a phone revoke refuses the next send even
    /// before the settings document round-trips.
    private var externalIM: ExternalIMBridge?
    private let imGateState = ExternalIMDenialState()
    private let imSecrets: any HubSecretStoring = HubSecrets.makeStore()
    /// POPOPX Channels: the local-first channel host. One instance owns the
    /// store, keys and transcoder; the console routes and the publish sink
    /// read exactly this instance. Built at `start()`; until then the channel
    /// routes answer `.unavailable` (503) rather than inventing a channel.
    private var channels: ChannelService?
    /// The zero-server settlement heartbeat: no webhook can reach a Mac behind
    /// NAT, so the node polls each bound BTCPay store once a minute and fulfils
    /// whatever settled. Failures skip the tick; they never stop the loop.
    /// The same loop sweeps the watched folders and expires relay-cache rows.
    private var channelsInvoicePoller: Task<Void, Never>?
    /// Bounded ciphertext relay cache for verified relay segments (LRU + TTL).
    private var channelsRelayCache: ChannelRelayCache?
    /// The BTCPay store API keys for channel payouts. Same store as every
    /// bridge: the Keychain in the bundled app, process memory in a bare run —
    /// a key that cannot be persisted is reported, never written to disk.
    private let channelsSecrets: any HubSecretStoring = HubSecrets.makeStore()
    /// The sentinel's webhook signing secret store. `start()` migrates a
    /// plaintext `sentinel.webhookSecret` here and blanks the document only
    /// after the store write has been read back; a bare run keeps the document
    /// value, because a volatile store cannot survive the process.
    private let sentinelSecrets: any HubSecretStoring
    /// Native direct video channel: the LAN-facing HLS/catalogue gateway, its
    /// POSIX HTTP front, the owner-approved watermark workflow and the
    /// three-way delivery runtime that hot-switches the direct and Service
    /// Suite bridge lanes without restarting the node.
    private var directVideoChannel: DirectVideoChannelService?
    private var directChannelServer: DirectVideoChannelServer?
    private var directChannelWorkflow: DirectChannelWatermarkWorkflow?
    private var channelDeliveryRuntime: ChannelDeliveryRuntime?
    private var boundDirectHost = ""
    private var boundDirectPort: UInt16 = 0
    /// Self-Hosted Tip Gateway: the loopback-only tipping stack (local order
    /// ledger, wallet/collection sync, signed receipts) plus its background
    /// active poller. Built once at `start()`; the poller sleeps while no
    /// unexpired pending order exists and is cancelled in `stop()`.
    private var tipGateway: TipGatewayService?
    private var tipGatewayOrchestrator: TipGatewayOrchestrator?
    private var tipGatewayPoller: Task<Void, Never>?
    /// Owns the one model pull the node allows at a time. It lives here, not in a
    /// browser tab: closing the console must not cancel a multi-gigabyte download,
    /// and every poll and every menu-bar read sees the same progress card.
    private let modelPull = ModelPullCenter()
    /// The gateway's request-identity trace: one persisted row per routed SMP
    /// command, so "which command id ran, and did its sender verify" survives a
    /// restart. The payload is stored as a digest only.
    private let requestAudit = RequestAuditLog(url: AppPaths.gatewayRequestAuditFile)
    private let assistantSecrets: any HubSecretStoring = HubSecrets.makeStore()
    private let assistantProvider = AssistantLiveSentinelProvider()

    private var consoleURLString = ""
    /// Short node fingerprint, used only inside minted call links and UIDs.
    private var nodeReference = ""
    /// R-55: the console server owns the security-audit sink; the doctor reads
    /// its counters through this weak bridge (the server already holds the
    /// facade strongly, so a strong edge back would close a cycle).
    private weak var consoleServer: LocalWebConsoleServer?
    private var recent: [CommandResult] = []
    private var routerTask: Task<Void, Never>?
    private var clockTask: Task<Void, Never>?
    private var papOutboxTask: Task<Void, Never>?
    private var stopped = false
    /// Set by the router loop's final await; `stop()` polls it so an in-flight
    /// command can finish before the subsystems it uses are torn down.
    private var routerDrained = true
    private static let gatewayDrainSeconds: TimeInterval = 5

    /// `identity` deliberately is not a constructor parameter: the node keypair
    /// belongs to the signalling layer (it is what the pairing QR signs), so the
    /// console reads it back through the protocol instead of duplicating the
    /// key file.
    public init(
        environment: NodeEnvironment,
        signaling: any NodeSignaling,
        engines: any NodeEngines,
        settings: SettingsStore = .shared,
        hub: ConsoleEventHub = .shared,
        sentinelSecrets: any HubSecretStoring = SentinelWebhookSecret.makeStore(),
        onboarding: OnboardingContext? = nil,
        onboardingWarnings: [String] = []
    ) {
        self.environment = environment
        self.signaling = signaling
        self.engines = engines
        self.settings = settings
        self.hub = hub
        self.sentinelSecrets = sentinelSecrets
        self.onboarding = onboarding
        self.onboardingWarnings = onboardingWarnings
    }

    // MARK: Lifecycle

    /// R-55: called once by the host after the server exists, so the doctor can
    /// read the security-audit sink's write health without a strong cycle.
    func attachConsoleServer(_ server: LocalWebConsoleServer) {
        consoleServer = server
    }

    /// Starts the command router. The web server itself is started by the host
    /// (`NodeModel`) because it owns the socket and the browser launch.
    public func start(consoleURL: String) async {
        consoleURLString = consoleURL
        await signaling.start()
        let identity = await signaling.identity()
        var current = await settings.current()
        // The card's association is an MCP registration, so switching the card on is
        // also a decision to let the MCP tier run. The writer applies it once, where
        // it is visible in the settings document, not only in this process's memory.
        let synchronised = Self.synchronisingMCPTier(current)
        if synchronised != current {
            current = await settings.apply(synchronised)
        }
        await migrateSentinelWebhookSecret()
        await configurePrivacy(
            from: current,
            nodeReference: Digest.short(Data(identity.nodeId.utf8), length: 8)
        )
        await configureDelistd(from: current)
        await configureCctvQL(from: current)
        await configureUpdates(from: current)
        await configureDiscover(from: current)
        await configureGodsEye(from: current)
        await configureAssistant(from: current)
        await assistant?.setLightweight(current.isLightweight)
        await configureCompute(from: current)
        await configureRuntimeGuards()
        await configureSparkleUpdate(from: current)
        await configurePAP()
        await configureGovernance(from: current)
        await configureExternalIM(from: current)
        await configureChannels()
        await configureTipping()
        await configureWatchdog()
        if let bridge = signaling as? MacNodePopopxBridge {
            await bridge.setInboundFileHandler { [weak self] url in
                await self?.handleInboundAudio(url)
            }
            // A paired cancel must overtake the run it targets: the router
            // below only queues commands, so a cancel left on the gateway
            // queue would arrive after that run finished.
            await bridge.setExecutionCancelHandler { [weak self] command in
                await self?.route(command)
            }
        }
        guard routerTask == nil else { return }
        stopped = false
        routerDrained = false
        // P1-03: the router hands every replayed command to a concurrency-1
        // scheduler instead of awaiting it inline, so one slow command no
        // longer blocks the loop and shutdown can bound the drain precisely.
        let gatewayQueue = CommandGateway(
            scheduler: EngineScheduler(
                maximumConcurrency: 1,
                maximumCost: 16,
                defaultTimeoutSeconds: CommandGateway.defaultCommandTimeout,
                maximumRecords: 256
            )
        )
        self.gatewayQueue = gatewayQueue
        routerTask = Task { [weak self] in
            guard let self else { return }
            let signaling = self.signaling
            for await command in signaling.incomingCommands() {
                let submission = await gatewayQueue.submit(id: command.id) { [weak self] in
                    await self?.route(command)
                }
                await self.reportGatewaySubmission(submission, command: command)
            }
            await self.markRouterDrained()
        }
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(NodeWire.heartbeatInterval * 1_000_000_000))
                await self?.tick()
            }
        }
        await hub.publish(.system, "节点已就绪 / node ready", level: .success, payload: [
            "nodeId": .string(identity.nodeId),
            "console": .string(consoleURL)
        ])
    }

    public func stop() async {
        guard !stopped else { return }
        stopped = true
        routerTask?.cancel()
        if let gatewayQueue {
            // P1-03: the loop itself no longer awaits routes, so the drain
            // bound applies to the command still being routed: stop taking
            // anything new, drop what never started, let the in-flight
            // command finish instead of pulling compute/signalling out from
            // under it — exactly what `routerDrained` used to mean.
            await gatewayQueue.shutdown(.cancelQueued)
            let deadline = Date().addingTimeInterval(Self.gatewayDrainSeconds)
            while await gatewayQueue.runningCount() > 0, Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            self.gatewayQueue = nil
        } else if routerTask != nil, !routerDrained {
            // Legacy loop without a gateway still gets the same bounded wait.
            let deadline = Date().addingTimeInterval(Self.gatewayDrainSeconds)
            while !routerDrained, Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        routerTask = nil
        clockTask?.cancel()
        clockTask = nil
        papOutboxTask?.cancel()
        papOutboxTask = nil
        await modelPull.cancel()
        await assistant?.stop()
        await compute?.shutdown()
        // P1-08: the manager converges its jobs first; the scheduler then stops
        // accepting anything at all, so a late submit cannot reopen the queue.
        await computeScheduler?.shutdown(.cancelAll)
        await godsEye?.shutdown()
        // R-51: the managed mesh runtime stops with the app. In-flight remote
        // work that already left this node is not claimed as stopped — the
        // ledger's restart demotion records it as indeterminate instead.
        await meshRuntime?.stop()
        meshRuntime = nil
        directChannelServer?.stop()
        directChannelServer = nil
        channelsInvoicePoller?.cancel()
        channelsInvoicePoller = nil
        tipGatewayPoller?.cancel()
        tipGatewayPoller = nil
        await signaling.stop()
        await hub.publish(.system, "节点已停止 / node stopped", level: .warning)
    }

    /// Called from the router loop's final await; consumed by `stop()`.
    private func markRouterDrained() {
        routerDrained = true
    }

    /// A refused gateway submission (shut down, repeated id) must be visible;
    /// the old inline loop could not refuse, so a silent drop would be a new
    /// failure mode of the queue.
    private func reportGatewaySubmission(_ submission: SchedulerSubmission, command: NodeCommand) async {
        let reason: String
        switch submission {
        case .accepted:
            return
        case let .duplicate(id):
            reason = "duplicate command id \(id)"
        case let .deduplicated(id):
            reason = "command deduplicated into \(id)"
        case let .rejected(error):
            reason = String(describing: error)
        }
        await hub.publish(.system, "网关指令未入队 / gateway command not queued", level: .warning, payload: [
            "commandId": .string(command.id),
            "action": .string(command.action),
            "reason": .string(reason)
        ])
    }

    /// Pushes the current wall clock through so time-based engines (the Ark
    /// heartbeat watchdog, the mesh idle windows, the morning schedule) get a
    /// nudge even when the browser is closed and nobody is polling.
    private func tick() async {
        await hub.publish(.system, "心跳 \(Date().ppxClock)", level: .debug)
        // Detection is automatic; installation never is. `tick()` returns a release
        // only when one verified, is newer, is not snoozed and was not announced.
        if let release = await updateCenter?.tick() {
            await announceUpdate(release)
        }
        if let outcome = await discoverCenter?.tick(),
           case let .refreshed(feed, path, newIDs) = outcome,
           !newIDs.isEmpty {
            await publishDiscover(feed: feed, path: path)
        }
        // The watchdog enforces its own 60 s floor and its own alert cooldown;
        // `tick()` is the heartbeat that gives it a chance to observe the Mac.
        _ = await watchdog?.check()
        // Bridge reachability changes with the network and with a server that
        // finished its handshake, so the directory is recomposed here rather than
        // only when the owner saves. Nothing is pushed unless the frame changed.
        let saved = await settings.current()
        await refreshDeviceRegistry(from: saved, publish: true)
        // Telegram is the only pull-based platform; the call is a no-op while the
        // bridge is off, and the adapter is only constructed inside it when on.
        _ = await externalIM?.pollOnce()
        // Post-runtime P0: the unified runtime's deadline sweep (expire waits,
        // start cancellation past a deadline, force-settle an overrun) and the
        // policy re-seed from the live pairing directory.
        await executionCoordinator?.tick()
        await refreshZeroTrustPolicy()
        // P4-F09: the 「按计划」 morning broadcast now has a real caller. The
        // engine re-checks the switch, the fire window, the feed list and the
        // same-day bookmark, so a stray minute tick can never mint a second
        // bulletin; the run itself is announced by the engine's own events.
        if let node = engines as? TenBusinessEngines,
           let broadcast = await node.morningScheduledTick() {
            await hub.publish(
                .system,
                broadcast.ok
                    ? "按计划晨间电视已完成 / scheduled morning broadcast finished"
                    : "按计划晨间电视失败 / scheduled morning broadcast failed",
                level: broadcast.ok ? .success : .warning,
                payload: ["ok": .bool(broadcast.ok)]
            )
        }
    }

    /// SMP-originated commands run regardless of the console being open; the
    /// whitelist check already happened inside the bridge.
    private func route(_ command: NodeCommand) async {
        // Request identity first: the audit row carries the command id the
        // console shows and the verification flag, never the payload. A failed
        // write is surfaced, not swallowed — a command must not run as if its
        // identity had been recorded when it has not.
        if let problem = await requestAudit.append(
            RequestAuditLog.Row(
                commandId: command.id,
                service: command.serviceId,
                action: command.action,
                authenticated: command.authenticated,
                payloadHash: Digest.short(Data(command.payload.utf8), length: 8)
            )
        ) {
            await hub.publish(
                .system,
                "请求审计未能落盘，命令仍按门禁执行 / the request audit could not be written; the command still ran",
                level: .warning,
                payload: [
                    "commandId": .string(command.id),
                    "problem": .string(problem)
                ]
            )
        }
        // The two control namespaces are not subscription businesses: they are
        // answered here, before engine dispatch, and they share one handler with
        // the console drawer so a card copied out of chat approves the same road.
        if command.serviceId == "updates" {
            let result = await handleUpdateCommand(command, source: command.authenticated ? "phone" : "phone-unauthenticated")
            record(result)
            let delivered = await signaling.deliver(result, to: command.serviceId)
            await hub.publish(
                .update,
                delivered ? "更新回执已回传 / update reply delivered" : "更新回执待回传 / queued in outbox",
                level: result.ok ? .notice : .warning,
                payload: ["commandId": .string(command.id), "delivered": .bool(delivered)]
            )
            return
        }
        if command.serviceId == "discover" {
            await routeDiscover(command)
            return
        }
        // The assistant's approval replies arrive as ordinary commands on the paired
        // session; the receipt in the payload is the same one the phone card minted.
        if command.serviceId == "assistant" {
            let result = await handleAssistantCommand(
                command, source: command.authenticated ? "phone" : "phone-unauthenticated"
            )
            record(result)
            let delivered = await signaling.deliver(result, to: command.serviceId)
            await hub.publish(
                .system,
                delivered ? "私人助手回执已回传 / decision delivered" : "私人助手回执待回传 / queued in outbox",
                level: result.ok ? .notice : .warning,
                payload: ["commandId": .string(command.id), "delivered": .bool(delivered)]
            )
            return
        }
        if command.serviceId == "compute" {
            let result = await handleComputeCommand(
                command, source: command.authenticated ? "phone" : "phone-unauthenticated"
            )
            record(result)
            let delivered = await signaling.deliver(result, to: command.serviceId)
            await hub.publish(
                .system,
                delivered ? "计算执行回执已回传 / compute reply delivered" : "计算执行回执待回传 / queued in outbox",
                level: result.ok ? .notice : .warning,
                payload: ["commandId": .string(command.id), "delivered": .bool(delivered)]
            )
            return
        }
        // The lease namespace is a control surface, not a subscription: the phone
        // may list or revoke immediately, but never issue — the plaintext token is
        // minted only in front of the owner, on the loopback console.
        if command.serviceId == "lease" {
            let result = await handleLeaseCommand(
                command, source: command.authenticated ? "phone" : "phone-unauthenticated"
            )
            record(result)
            let delivered = await signaling.deliver(result, to: command.serviceId)
            await hub.publish(
                .system,
                delivered ? "Agent 租约回执已回传 / lease reply delivered" : "Agent 租约回执待回传 / queued in outbox",
                level: result.ok ? .notice : .warning,
                payload: ["commandId": .string(command.id), "delivered": .bool(delivered)]
            )
            return
        }
        // External IM namespaces are tools, not subscription businesses: `send`
        // only mints an approval card, and `approve` / `reject` carry the receipt
        // the card minted. Nothing here can send without one.
        if command.serviceId == ExternalIMPolicy.phoneServiceID {
            let result = await handleExternalIMCommand(
                command, source: command.authenticated ? "phone" : "phone-unauthenticated"
            )
            record(result)
            let delivered = await signaling.deliver(result, to: command.serviceId)
            await hub.publish(
                .system,
                delivered ? "外部 IM 回执已回传 / IM reply delivered" : "外部 IM 回执待回传 / queued in outbox",
                level: result.ok ? .notice : .warning,
                payload: ["commandId": .string(command.id), "delivered": .bool(delivered)]
            )
            return
        }
        // Capability control from the phone. Approvals arrive with the receipt the
        // card carried, so this handler never mints one on the caller's behalf.
        if command.serviceId == "governance" {
            let result = await handleGovernanceCommand(
                command, source: command.authenticated ? "phone" : "phone-unauthenticated"
            )
            record(result)
            let delivered = await signaling.deliver(result, to: command.serviceId)
            await hub.publish(
                .system,
                delivered ? "能力治理回执已回传 / governance reply delivered" : "能力治理回执待回传 / queued in outbox",
                level: result.ok ? .notice : .warning,
                payload: ["commandId": .string(command.id), "delivered": .bool(delivered)]
            )
            return
        }
        // P4-06: the paired phone's operational surface (tasks / approvals /
        // engines / workflows). The bridge whitelist already admitted this
        // sender; the handler still re-checks the flag, and it reuses the
        // same services the console facade uses, so a capability cannot be
        // reachable from one side and hidden from the other.
        if command.serviceId == PhoneControlCommand.serviceID {
            let result: CommandResult
            if let phoneControl {
                result = await phoneControl.handle(command)
            } else {
                result = CommandResult(
                    commandID: command.id, engine: .shadowCos, ok: false,
                    headline: "节点控制未装配 / node control is not assembled",
                    cardLabel: PhoneControlCommand.cardLabel
                )
            }
            record(result)
            let delivered = await signaling.deliver(result, to: command.serviceId)
            await hub.publish(
                .system,
                "节点控制回执 / control reply · \(command.action) → \(result.ok ? "ok" : "refused")"
                    + (delivered ? " · 已回传 iOS / delivered" : " · 待回传 / queued in outbox"),
                level: result.ok ? .notice : .warning,
                payload: [
                    "commandId": .string(command.id),
                    "action": .string(command.action),
                    "delivered": .bool(delivered)
                ]
            )
            return
        }
        // Two-party schedule negotiation. Frames may arrive from the owner's
        // phone or be forwarded from the peer's e2e session; decisions must be
        // signed, because a decision carries the approval receipt.
        if command.serviceId == ScheduleNegotiationCommand.serviceID {
            let result = await handleScheduleCommand(
                command, source: command.authenticated ? "phone" : "phone-unauthenticated"
            )
            record(result)
            let delivered = await signaling.deliver(result, to: command.serviceId)
            await hub.publish(
                .system,
                delivered ? "日程协商回执已回传 / schedule reply delivered" : "日程协商回执待回传 / queued in outbox",
                level: result.ok ? .notice : .warning,
                payload: ["commandId": .string(command.id), "delivered": .bool(delivered)]
            )
            return
        }
        // Self-Hosted Tip Gateway: SMP users open a tip order and receive a
        // structured multi-coin invoice card; receipts are returned by the
        // poller once the loopback engine reports a strict PAID settlement.
        if command.serviceId == TippingCommand.serviceID {
            await routeTipping(command)
            return
        }
        // The privacy namespaces are tools, not subscription businesses, so they are
        // intercepted before the engine dispatch. They then share one handler with
        // the loopback entry point — a capability cannot be reachable from one side
        // and hidden from the other.
        if let call = PrivacyToolRoute.parseCommand(
            serviceId: command.serviceId,
            action: command.action,
            payload: command.payload
        ) {
            await routePrivacy(command: command, call: call)
            return
        }
        // Post-runtime P0: engine commands converge through the one funnel
        // (principal → capability → zero-trust → runtime → engine). The
        // lockdown and the cancel grammar keep their out-of-band paths, and
        // any other namespace handled above never reaches this line.
        let result: CommandResult
        if let coordinated = await coordinatedEngineRoute(command, origin: .phoneCommand) {
            result = coordinated
        } else {
            result = await engines.execute(command)
        }
        record(result)
        let delivered = await signaling.deliver(result, to: command.serviceId)
        await hub.publish(
            .result,
            "\(result.engine.rawValue) → \(result.ok ? "ok" : "failed")"
                + (delivered ? " · 已回传 iOS / delivered" : " · 待回传 / queued in outbox"),
            level: result.ok ? .success : .error,
            payload: [
                "engine": .string(result.engine.rawValue),
                "commandId": .string(command.id),
                "delivered": .bool(delivered),
                "deterministic": .bool(result.deterministic)
            ]
        )
    }

    /// Self-Hosted Tip Gateway commands off SMP: an order becomes a structured
    /// multi-coin invoice card with an expiry; the reply is delivered back on
    /// the same service namespace. No third-party brand ever enters the card.
    private func routeTipping(_ command: NodeCommand) async {
        let result = await handleTippingCommand(
            command, source: command.authenticated ? "phone" : "phone-unauthenticated"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: command.serviceId)
        await hub.publish(
            .system,
            delivered ? "打赏收款回执已回传 / tipping reply delivered" : "打赏收款回执待回传 / queued in outbox",
            level: result.ok ? .notice : .warning,
            payload: [
                "commandId": .string(command.id),
                "action": .string(command.action),
                "delivered": .bool(delivered)
            ]
        )
    }

    private func handleTippingCommand(_ command: NodeCommand, source: String) async -> CommandResult {
        let label = TipGatewayBrand.cardLabel
        let action = command.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let tipping = tipGateway else {
            return CommandResult(
                commandID: command.id, engine: .creatorPaywallHub, ok: false, deterministic: true,
                headline: "打赏收款服务暂时不可用，请稍后重试 / tip payments are temporarily unavailable. Please try again shortly.",
                cardLabel: label
            )
        }
        if TippingCommand.createActions.contains(action) {
            guard let request = Self.tipOrderRequest(from: command.payload) else {
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: false, deterministic: true,
                    headline: "打赏请求无效，请稍后重试 / this tip request is not valid. Please try again.", cardLabel: label
                )
            }
            do {
                let order = try await tipping.createOrder(
                    request,
                    payer: Self.tipPayer(command.senderPublicKey),
                    originServiceID: command.serviceId,
                    originCommandID: command.id
                )
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: true, deterministic: true,
                    headline: "打赏订单已创建 / tip order created",
                    body: TipGatewayText.invoiceBody(order: order),
                    metrics: Self.tipMetrics(order: order, source: source),
                    cardLabel: label
                )
            } catch {
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: false, deterministic: true,
                    headline: Self.tipFailureMessage(error), cardLabel: label
                )
            }
        }
        if TippingCommand.statusActions.contains(action) {
            guard let orderID = Self.tipOrderID(from: command.payload) else {
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: false, deterministic: true,
                    headline: "缺少订单编号 / order number is required", cardLabel: label
                )
            }
            do {
                guard let order = try await tipping.order(id: orderID) else {
                    return CommandResult(
                        commandID: command.id, engine: .creatorPaywallHub, ok: false, deterministic: true,
                        headline: "未找到该笔打赏 / this tip record was not found", cardLabel: label
                    )
                }
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: true, deterministic: true,
                    headline: "打赏订单状态 / tip order status",
                    body: TipGatewayText.statusBody(order: order),
                    metrics: Self.tipMetrics(order: order, source: source),
                    cardLabel: label
                )
            } catch {
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: false, deterministic: true,
                    headline: Self.tipFailureMessage(error), cardLabel: label
                )
            }
        }
        return CommandResult(
            commandID: command.id, engine: .creatorPaywallHub, ok: false, deterministic: true,
            headline: "暂不支持该操作 / this action is not supported", cardLabel: label
        )
    }

    /// One tool call off the phone's encrypted queue, answered on the same channel.
    private func routePrivacy(command: NodeCommand, call: PrivacyToolCall) async {
        var shaped = call
        // The bridge decided whether the sender key verified; the audit line records
        // which it was, because "who asked for this write" is the owner's question.
        shaped.source = command.authenticated ? "phone" : "phone-unauthenticated"
        let outcome = await privacyTool(shaped)
        let result = Self.toolResult(outcome, command: command)
        record(result)
        let delivered = await signaling.deliver(result, to: command.serviceId)
        await hub.publish(
            .privacy,
            delivered ? "已回传手机 / card delivered" : "待回传 / queued in outbox",
            level: outcome.ok ? .notice : .warning,
            payload: [
                "namespace": .string(call.namespace.rawValue),
                "action": .string(call.action),
                "commandId": .string(command.id),
                "delivered": .bool(delivered)
            ]
        )
    }

    private func record(_ result: CommandResult) {
        recent.append(result)
        if recent.count > 40 { recent.removeFirst(recent.count - 40) }
    }

    // MARK: Privacy bridges

    /// (Re)builds the bridge stack from the saved switches, or pushes the new ones
    /// into the existing stack.
    ///
    /// The gateway is created here and nowhere earlier: an `EKEventStore` is not
    /// something the node should hold while the owner has switched the bridge off.
    ///
    /// The hub bridges are constructed with the stack rather than separately because a
    /// write-shaped MCP or home call *is* a ledger proposal: the approval queue, its HMAC
    /// receipts and its audit log are the gate the feature depends on, and a second queue
    /// would be a second answer to "was this approved".
    private func configurePrivacy(from settings: NodeSettings, nodeReference: String = "") async {
        if !nodeReference.isEmpty { self.nodeReference = nodeReference }
        var bridges = settings.bridges.normalised
        if bridges.timezoneIdentifier.isEmpty {
            bridges.timezoneIdentifier = TimeZone.current.identifier
        }
        let hubs = settings.hubs.normalised
        // The association is an MCP registration: a Gods Eye View card that is on
        // while the MCP tier is off would register a server nobody can reach, so the
        // effective config carries the switch even if a hand edit dropped it. The
        // settings writer persists the same decision on save.
        var effectiveHubs = hubs
        if settings.godsEyeConfig.enabled || settings.delistdConfig.enabled || settings.cctvqlConfig.enabled,
           !effectiveHubs.allowMcpBridge {
            effectiveHubs.allowMcpBridge = true
        }
        // The file is re-read on every settings save, never watched: an owner edits
        // `config/mcp_servers.json` with an editor and then clicks 「重新载入」 or toggles a
        // switch. A watcher would change what this node is willing to execute with no click.
        await hubRegistry.reload()
        // The digest runs on whatever this Mac is already meant to be running: the
        // owner's pin if there is one, otherwise the hardware ladder.
        let sandbox = WorkspaceSandbox(
            readAllowed: bridges.allowWorkspaceRead,
            writeAllowed: bridges.allowWorkspaceWrite,
            directoryPaths: bridges.workspaceDirectories,
            summarizer: Self.summarizer,
            model: ENGOllama.resolvedModel(settings: settings, plan: await environment.plan())
        )
        if let stack = privacy {
            await stack.engine.applyConfig(bridges, sandbox: sandbox)
            await stack.engine.applyHubConfig(effectiveHubs)
            await stack.executor.update(gateway: stack.gateway, sandbox: sandbox)
            await stack.schedule.update(
                config: ScheduleNegotiationConfig(enabled: bridges.allowCalendarAccess),
                preferences: ScheduleNegotiationPreferences(bridges: bridges)
            )
            await discovery.update(config: effectiveHubs, gateway: stack.gateway, sandbox: sandbox)
            return
        }
        let hubAsked = effectiveHubs.allowMcpBridge || effectiveHubs.allowSmartHomeBridge
            || effectiveHubs.allowCalDavBridge
            || !effectiveHubs.discovery.lanTargets.isEmpty
            || effectiveHubs.calDav.servers.contains { $0.enabled }
        guard bridges.allowCalendarAccess || bridges.allowWorkspaceRead || bridges.allowWorkspaceWrite
            || !bridges.workspaceDirectories.isEmpty || hubAsked else {
            // Nothing is switched on yet, so nothing is constructed: no event store,
            // no key file, no ledger. A disabled bridge must cost the process
            // nothing it could later be accused of holding.
            await discovery.update(config: effectiveHubs, gateway: nil, sandbox: sandbox)
            return
        }
        let gateway = EventKitCalendarGateway()
        let executor = PrivacyExecutorHub(gateway: gateway, sandbox: sandbox)
        let signer = PrivacyApprovalSigner.loadOrCreate(at: AppPaths.privacyApprovalKeyFile)
        // The notifier holds the same signer the ledger does, so the card it pushes
        // to the phone carries receipts this node will honour — and only for
        // proposals of the optional Delistd connector.
        let ledger = PrivacyProposalLedger(
            signer: signer,
            executor: executor,
            notifier: PrivacyCenterNotifier(
                hub: hub,
                signer: signer,
                deliver: { [weak self] result in
                    guard let self else { return false }
                    return await self.deliverDelistdProposalCard(result)
                }
            ),
            fileURL: AppPaths.privacyLedgerFile
        )
        await ledger.setNotificationsEnabled(bridges.notifyOnProposal)
        let secrets = HubSecrets.makeStore()
        // An approved cctvQL capture is sealed before it can become tool text:
        // the hook stages the bytes through the same publisher compute uses, and
        // the plaintext workspace is erased inside it.
        let cctvDelivery = CctvQLSnapshotDelivery(
            publisher: DeliverablePublisher(sink: GovernanceDeliverableSink(console: self)),
            workspaceRoot: AppPaths.cctvWorkspaces
        )
        let mcp = MCPBridge(
            registry: hubRegistry, ledger: ledger, config: effectiveHubs,
            toolGate: StrictestToolGate([
                GodsEyeViewToolGate(), DelistdToolGate(), CctvQLToolGate(state: cctvGateState)
            ]),
            approvedResultHook: { payload, result in
                await cctvDelivery.transform(payload: payload, result: result)
            }
        )
        let smartHome = SmartHomeBridge(config: effectiveHubs, secrets: secrets, ledger: ledger)
        let calDav = CalDavBridge(config: effectiveHubs, secrets: secrets)
        // Negotiation starts only where calendar access does. Its availability is
        // the same gateway/CalDAV composition the calendar tool uses, and its one
        // write reaches CalDAV only after `OneShotApprovalGate` consumes the
        // owner's receipt.
        let schedule = ScheduleNegotiationEngine(
            config: ScheduleNegotiationConfig(enabled: bridges.allowCalendarAccess),
            preferences: ScheduleNegotiationPreferences(bridges: bridges),
            availability: CalendarNegotiationAvailability(
                gateway: gateway,
                remote: calDav,
                calendarEnabled: bridges.allowCalendarAccess
            ),
            writer: CalDavMeetingWriter(bridge: calDav),
            signer: OneShotApprovalSigner.loadOrCreate(at: AppPaths.oneShotApprovalKeyFile)
        )
        let engine = PrivacyToolEngine(
            config: bridges,
            gateway: gateway,
            ledger: ledger,
            hub: executor,
            sandbox: sandbox,
            nodeReference: self.nodeReference,
            mcp: mcp,
            smartHome: smartHome,
            calDav: calDav
        )
        // After the ledger has this executor, so an approval executed from the phone finds the
        // hub bridges attached rather than failing with "桥接未装配".
        await engine.attachHubBridges()
        await discovery.update(config: effectiveHubs, gateway: gateway, sandbox: sandbox)
        privacy = PrivacyStack(
            gateway: gateway,
            executor: executor,
            ledger: ledger,
            engine: engine,
            mcp: mcp,
            smartHome: smartHome,
            calDav: calDav,
            schedule: schedule
        )
    }

    // MARK: Signed updates and Discover

    /// Built once and re-configured in place: the centre owns persisted state and a
    /// verified pending offer, and throwing the actor away on every settings save
    /// would forget both.
    private func configureUpdates(from settings: NodeSettings) async {
        let config = settings.updateConfig.normalised
        if let updateCenter {
            await updateCenter.update(config: config)
            return
        }
        updateCenter = UpdateCenter(
            config: config,
            transport: URLSessionUpdateTransport(),
            installer: WorkspaceUpdateInstaller(),
            signer: PrivacyApprovalSigner.loadOrCreate(at: AppPaths.updateApprovalKeyFile),
            stateStore: UpdateStateStore(url: AppPaths.updateStateFile),
            stagingDirectory: AppPaths.updateStaging,
            currentVersion: { NodeVersion.current },
            audit: { [weak self] entry in
                await self?.recordUpdateAudit(entry)
            }
        )
    }

    // MARK: Signed auto-update (Sparkle 2)

    /// Builds the one Sparkle controller after the execution runtime exists (the
    /// drain guard probes it) and reconfigures it in place on every settings
    /// save. The feed and key resolve from the build environment / Info.plist;
    /// a missing or non-Ed25519 key leaves the updater unassembled and audited,
    /// never dialing.
    private func configureSparkleUpdate(from settings: NodeSettings) async {
        if sparkleUpdateController == nil {
            // The controller and its delegate are main-actor isolated (Sparkle
            // declares SPUUpdaterDelegate as UI-actor); this composition root is
            // an actor, so construction hops once and every later call awaits.
            let created = await MainActor.run { () -> SparkleUpdateController in
                SparkleUpdateController(
                    probe: { [weak self] in
                        guard let self else { return .empty }
                        return await self.executionDrainSnapshot()
                    },
                    auditSink: { [weak self] event in
                        guard let self else { return false }
                        return await self.recordSparkleUpdateAudit(event)
                    }
                )
            }
            sparkleUpdateController = created
        }
        await sparkleUpdateController?.configure(
            config: SparkleUpdateFeedConfig.resolve(),
            policy: settings.updateConfig.policy,
            checkInterval: settings.updateConfig.checkInterval
        )
    }

    /// The drain guard's probe: every non-terminal execution task blocks an
    /// install; `running` and `awaitingApproval` are split out because they are
    /// the brief's named cases (live inference and permission waits).
    private func executionDrainSnapshot() async -> UpdateDrainSnapshot {
        guard let runtime = executionRuntime else { return .empty }
        var running = 0
        var awaitingApproval = 0
        var otherActive = 0
        var taskIDs: [String] = []
        for record in await runtime.activeRecords() {
            switch record.state {
            case .running: running += 1
            case .awaitingApproval: awaitingApproval += 1
            default: otherActive += 1
            }
            if taskIDs.count < 12 { taskIDs.append(record.id) }
        }
        return UpdateDrainSnapshot(
            running: running,
            awaitingApproval: awaitingApproval,
            otherActive: otherActive,
            taskIDs: taskIDs
        )
    }

    /// One signed-update event, written twice: into the sentinel audit ledger
    /// (the source of truth; `false` here is what fails a release/force closed)
    /// and onto the console event feed for the live card. A ledger that cannot
    /// be written answers `false` instead of pretending the event landed.
    private func recordSparkleUpdateAudit(_ event: SparkleUpdateAuditEvent) async -> Bool {
        guard let sentinel = executionSentinel else { return false }
        do {
            _ = try await sentinel.record(SentinelEvent(
                at: Date(),
                kind: event.kind.rawValue,
                severity: event.severity,
                subject: "signed-auto-update",
                detail: event.detail,
                evidence: event.evidence
            ))
        } catch {
            return false
        }
        let level: EventLevel
        switch event.severity {
        case .info: level = .info
        case .notice: level = .notice
        case .warning: level = .warning
        case .critical: level = .error
        }
        await hub.publish(
            .update,
            event.detail,
            level: level,
            payload: [
                "kind": .string(event.kind.rawValue),
                "severity": .string(event.severity.rawValue)
            ]
        )
        return true
    }

    /// The aggregator gets its own scope roots (home and the node tree), its own
    /// signing key and its own state file. Folders are read locally; feeds leave
    /// only through `EdgeBoundary.privateNetworkOnly`; MCP output is read-only.
    private func configureDiscover(from settings: NodeSettings) async {
        let config = settings.discoverConfig.normalised
        if let discoverCenter {
            await discoverCenter.update(config: config)
            return
        }
        discoverCenter = DiscoverCenter(
            config: config,
            transport: URLSessionUpdateTransport(),
            mcpCall: { [weak self] source in
                guard let self else {
                    return .failure(DiscoverMCPFailure("节点已停止 / the node is gone"))
                }
                return await self.discoverMCPText(source)
            },
            keyURL: AppPaths.discoverSigningKeyFile,
            feedFile: AppPaths.discoverFeedFile,
            stateFile: AppPaths.discoverStateFile,
            scopeRoots: [FileManager.default.homeDirectoryForCurrentUser, AppPaths.root],
            nodeID: { [weak self] in
                guard let self else { return "" }
                return await self.currentNodeID()
            },
            audit: { [weak self] entry in
                await self?.recordDiscoverAudit(entry)
            }
        )
    }

    private func currentNodeID() async -> String {
        await signaling.identity().nodeId
    }

    // MARK: God's Eye View

    /// Switches the Gods Eye View card — or one of the optional connectors — on
    /// ⇒ the MCP tier is available to carry the association. The reverse is not
    /// implied: switching any of them off leaves the owner's other MCP servers
    /// exactly as they were.
    private static func synchronisingMCPTier(_ settings: NodeSettings) -> NodeSettings {
        guard (settings.godsEyeConfig.enabled || settings.delistdConfig.enabled || settings.cctvqlConfig.enabled),
              !settings.hubs.allowMcpBridge else { return settings }
        var hubs = settings.hubs
        hubs.allowMcpBridge = true
        return settings.withHubs(hubs)
    }

    /// Built once and re-configured in place, like the update centre: the bridge owns
    /// a verified-install cache and the running process, and replacing the actor on a
    /// settings save would lose both. The MCP bridge is handed in on every update
    /// because the privacy stack may have been rebuilt with a new ledger.
    private func configureGodsEye(from settings: NodeSettings) async {
        let config = settings.godsEyeConfig.normalised
        if let godsEye {
            await godsEye.update(config: config, mcp: privacy?.mcp)
            return
        }
        godsEye = GodsEyeViewBridge(
            config: config,
            registry: hubRegistry,
            mcp: privacy?.mcp,
            secrets: godsEyeSecrets
        )
    }

    // MARK: Personal assistant

    /// Builds the assistant the first time it is switched on, then re-applies every
    /// save. The default-off path constructs nothing: no SQLite file, no HMAC key,
    /// no IMAP endpoint. Once built it is kept across switches so the audit trail
    /// and the approval queue survive the card being turned off and on again.
    private func configureAssistant(from settings: NodeSettings, now: Date = Date()) async {
        assistantProvider.set(privacy?.smartHome)
        let config = settings.assistantConfig.normalised
        var hubs = settings.hubs.normalised
        if settings.godsEyeConfig.enabled, !hubs.allowMcpBridge {
            hubs.allowMcpBridge = true
        }
        if let assistant {
            await assistant.apply(
                config: config,
                privacy: settings.bridges.normalised,
                hub: hubs,
                godsEyeEnabled: settings.godsEyeConfig.enabled,
                now: now
            )
            return
        }
        guard config.enabled else { return }
        let store = AssistantAuditStore(url: AppPaths.assistantDatabaseFile)
        let gate = AssistantApprovalGate(
            signer: AssistantApprovalSigner.loadOrCreate(at: AppPaths.assistantApprovalKeyFile),
            audit: store
        )
        let scheduler = LocalTaskScheduler(config: config, store: store)
        let mail = MailAssistantBridge(
            config: config.mail,
            secrets: assistantSecrets,
            transport: MailNetTransport(),
            gate: gate,
            store: store
        )
        let sentinel = HomeSentinelLoop(
            config: config,
            provider: assistantProvider,
            gate: gate,
            store: store
        )
        // The adapter is assembled only with the assistant: a node whose assistant
        // is off owns no model client and probes nothing. Scope roots come from the
        // same workspace authorization the privacy bridge already requires.
        let inkling = Inkling2MiniAdapter(
            config: config.inkling,
            scopeRoots: settings.bridges.normalised.allowWorkspaceRead
                ? settings.bridges.normalised.workspaceDirectories
                : [],
            transport: InklingURLSessionTransport(),
            store: store
        )
        // The sealed index opens before a phone exists, and the voice pipeline only
        // accepts files that land under the bridge's own quarantine roots. Both are
        // reused across settings saves so approvals and the FTS index survive.
        let rag = self.rag ?? LocalEpisodicRAG(
            databaseURL: AppPaths.assistantRAGDatabaseFile,
            keyURL: AppPaths.assistantRAGKeyFile
        )
        let voice = self.voice ?? LocalVoiceMemoPipeline(
            transcribers: [AppleOnDeviceSpeechTranscriber(), LoopbackWhisperTranscriber()],
            rag: rag,
            store: store,
            inboxRoots: [AppPaths.quarantine, FileManager.default.temporaryDirectory]
        )
        let manager = PersonalAssistantManager(
            config: config,
            privacy: settings.bridges.normalised,
            hub: hubs,
            godsEyeEnabled: settings.godsEyeConfig.enabled,
            secrets: assistantSecrets,
            gate: gate,
            store: store,
            scheduler: scheduler,
            mail: mail,
            sentinel: sentinel,
            inkling: inkling,
            rag: rag,
            voice: voice
        ) { [weak self] result in
            guard let self else { return false }
            return await self.deliverAssistantCard(result)
        }
        self.rag = rag
        self.voice = voice
        self.assistantInkling = inkling
        self.assistant = manager
        await manager.apply(config: config, now: now)
        await manager.start()
        await hub.publish(
            .system,
            "私人助手已装配 / the personal assistant is assembled",
            level: .notice,
            payload: ["enabled": .bool(config.enabled)]
        )
    }

    // MARK: Ephemeral compute

    /// Built once at `start()` and re-applied on every save. The boot purge runs
    /// on the first construction only: a later switch must not walk the tree
    /// again while jobs from this process are alive.
    private func configureCompute(from settings: NodeSettings) async {
        let config = settings.computeConfig.normalised
        if let compute {
            await compute.setLightweight(settings.isLightweight)
            await compute.apply(config: config)
            return
        }
        let receiptSigner = ComputeReceiptSigner.loadOrCreate(at: AppPaths.computeApprovalKeyFile)
        let scheduler = EngineScheduler(
            maximumConcurrency: config.profile.maximumConcurrentWorkspaces,
            maximumCost: 16,
            defaultTimeoutSeconds: TimeInterval(config.profile.runtimeLimitSeconds + 60),
            maximumRecords: ComputeManager.ledgerLimit,
            historyURL: AppPaths.ledger.appendingPathComponent("scheduler.json")
        )
        let manager = ComputeManager(
            dependencies: ComputeDependencies(
                workspacesDirectory: AppPaths.computeWorkspaces,
                ledgerURL: AppPaths.computeLedgerFile,
                signer: receiptSigner,
                model: LoopbackComputeModel(),
                automation: MCPComputeAutomation(bridgeProvider: { [weak self] in
                    await self?.currentMCPBridge()
                }),
                loadProvider: { [weak self] in
                    guard let self else { return ComputeDependencies.neutralLoad }
                    return await self.environment.loadSample()
                },
                onReceipt: { [weak self] receipt in
                    await self?.deliverComputeReceipt(receipt)
                },
                deliverables: DeliverablePublisher(sink: GovernanceDeliverableSink(console: self)),
                sandbox: HardenedSandbox(
                    root: AppPaths.computeSandboxes,
                    signer: ZeroResidueProofSigner(key: receiptSigner.key)
                )
            ),
            config: config,
            scheduler: scheduler
        )
        compute = manager
        computeScheduler = scheduler
        await manager.setLightweight(settings.isLightweight)
        let bootReceipts = await manager.start()
        if !bootReceipts.isEmpty {
            await hub.publish(
                .system,
                "计算执行器 · 启动清剿 \(bootReceipts.count) 个残留工作区 / leftover workspaces erased at boot",
                level: .notice,
                payload: ["erased": .int(bootReceipts.count)]
            )
        }
        if let recovery = await manager.lastRecovery() {
            await hub.publish(
                .system,
                "上次会话 \(recovery.entries.count) 个任务未完成：可安全重新提交 \(recovery.resumableCount)，需确认 \(recovery.needsConfirmationCount)，禁止自动重放 \(recovery.replayForbiddenCount) / unfinished jobs recovered from the previous session",
                level: .warning,
                payload: [
                    "unfinished": .int(recovery.entries.count),
                    "resumable": .int(recovery.resumableCount),
                    "needsConfirmation": .int(recovery.needsConfirmationCount),
                    "replayForbidden": .int(recovery.replayForbiddenCount)
                ]
            )
        }
        await manager.apply(config: config)
    }

    // MARK: Runtime guards

    /// The lease table and the hardware benchmark card. Both are independent of
    /// every switch: revocation has to answer on the next request even while the
    /// compute card is off, and the benchmark only runs on an explicit click.
    private func configureRuntimeGuards() async {
        await configureExecutionRuntime()
        if agentLeases == nil {
            agentLeases = AgentLeaseManager(ledgerURL: AppPaths.agentLeaseLedgerFile)
        }
        if agentPipeline == nil, let agentLeases {
            await configureAgentPipeline(leases: agentLeases)
        }
        if let agentLeases, let agentPipeline {
            await configureMeshRuntime(leases: agentLeases, pipeline: agentPipeline)
        }
        if hardwareBench == nil {
            let environment = self.environment
            let runner = HardwareBenchmarkRunner(
                transport: LiveOllamaBenchmarkTransport(),
                profileProvider: { await environment.profile() }
            )
            hardwareBench = HardwareBenchmarkCenter(runner: runner)
        }
    }

    // MARK: Post-runtime execution funnel (P0)

    /// Moves a plaintext `sentinel.webhookSecret` out of `settings.json` into
    /// the Keychain (F6). The document is only rewritten after the store write
    /// has been read back; on any failure the document keeps its value — the
    /// sentinel still signs exactly as before, and the warning says why.
    private func migrateSentinelWebhookSecret() async {
        var document = await settings.current()
        let outcome = SentinelWebhookSecret.migrate(document: &document, store: sentinelSecrets)
        switch outcome {
        case .nothingToDo:
            return
        case .migrated:
            _ = await settings.apply(document)
            await hub.publish(
                .system,
                "哨兵 Webhook 密钥已移入钥匙串 / sentinel webhook secret moved to the Keychain",
                level: .notice,
                payload: [
                    "service": .string(SentinelWebhookSecret.service),
                    "reference": .string(SentinelWebhookSecret.reference)
                ]
            )
        case .kept(let reason):
            await hub.publish(
                .system,
                "哨兵 Webhook 密钥仍保留在 settings.json / sentinel webhook secret kept in settings.json",
                level: .warning,
                payload: ["reason": .string(reason)]
            )
        }
    }

    /// Assembles the one production funnel — runtime ledger, sentinel
    /// collector, zero-trust issuer, principal registry and coordinator — and
    /// seeds the policy from the live pairing directory. Built inside
    /// `configureRuntimeGuards()` so every path that already needed the agent
    /// leases also has the funnel behind it, regardless of any feature switch.
    private func configureExecutionRuntime() async {
        if executionRuntime == nil {
            executionRuntime = ExecutionTaskRuntime(ledgerURL: AppPaths.executionTaskLedgerFile)
        }
        if executionSentinel == nil {
            executionSentinel = SentinelEventCollector(ledgerURL: AppPaths.sentinelAuditFile)
        }
        if zeroTrust == nil {
            zeroTrust = ZeroTrustDecisionPoint.make(
                ledgerURL: AppPaths.zeroTrustLedgerFile,
                policy: .denyAll
            )
        }
        if principalRegistry == nil {
            let bridge = signaling as? MacNodePopopxBridge
            principalRegistry = VerifiedPrincipalRegistry(
                deviceProvider: { publicKey in
                    // The bridge is re-asked on every validation, so a
                    // persisted revocation invalidates live sessions at the
                    // next hop, not at expiry.
                    guard let bridge, await bridge.isPairedDevice(publicKey: publicKey) else {
                        return nil
                    }
                    return VerifiedDevice(
                        deviceID: MeshCrypto.fingerprint(publicKeyBase64URL: publicKey),
                        publicKeyBase64URL: publicKey,
                        admittedCapabilities: NodeExecutionCoordinator.grantedOperations
                    )
                },
                operatorCapabilities: NodeExecutionCoordinator.grantedOperations
            )
        }
        if executionGate == nil {
            let signer = OneShotApprovalSigner.loadOrCreate(at: AppPaths.oneShotApprovalKeyFile)
            executionGate = OneShotApprovalGate(signer: signer, notify: { [weak self] ticket in
                await self?.deliverGovernanceCard(ticket, domain: "execution")
            })
        }
        if executionCoordinator == nil,
           let runtime = executionRuntime,
           let sentinel = executionSentinel,
           let zeroTrust = zeroTrust,
           let principalRegistry = principalRegistry {
            executionCoordinator = NodeExecutionCoordinator(
                runtime: runtime,
                decisionPoint: zeroTrust,
                sentinel: sentinel,
                registry: principalRegistry,
                approvalGate: executionGate,
                engineExecutor: { [weak self] call in
                    guard let self else {
                        return CommandResult.failure(
                            EngineKind(rawValue: call.engine) ?? .shadowCos,
                            "节点正在关闭 / the node is shutting down; nothing was executed",
                            category: .nonRetryable
                        )
                    }
                    return await self.performCoordinatedCall(call)
                }
            )
        }
        await refreshZeroTrustPolicy()
    }

    /// Re-seeds the default-deny policy from the live pairing directory: one
    /// rule per active paired device (keyed by the same fingerprint the
    /// principal registry mints) plus the loopback operator. Called at boot
    /// and from the clock tick — a new pairing needs no process restart, and
    /// a revoked device loses its rule on the next tick while the registry
    /// already refuses it at the previous hop. Operations stay explicit;
    /// resources are `"*"` because solo steps authorize runtime-named
    /// workspace paths (the step executor enforces workspace containment).
    private func refreshZeroTrustPolicy() async {
        guard let zeroTrust else { return }
        let operations = Array(NodeExecutionCoordinator.grantedOperations).sorted()
        var rules: [ZeroTrustRule] = []
        if let bridge = signaling as? MacNodePopopxBridge {
            for device in await bridge.pairedDevices() {
                rules.append(ZeroTrustRule(
                    deviceID: MeshCrypto.fingerprint(publicKeyBase64URL: device.publicKey),
                    operations: operations,
                    resourcePrefixes: ["*"]
                ))
            }
        }
        rules.append(ZeroTrustRule(
            deviceID: "operator-console",
            operations: operations,
            resourcePrefixes: ["*"]
        ))
        let policy = ZeroTrustPolicy(rules: rules)
        if await zeroTrust.policySnapshot() != policy {
            await zeroTrust.updatePolicy(policy)
        }
    }

    /// The coordinator's engine executor. Phone-origin calls re-dispatch the
    /// original `NodeCommand`, so the wire semantics (settings switch,
    /// authenticated-sender gate, per-sender execution registry) are exactly
    /// what they were; console calls ride the same engine handle the console
    /// always used, with the caller-minted execution id preserved so a later
    /// console cancel by id still reaches this run.
    private func performCoordinatedCall(_ call: CoordinatorEngineCall) async -> CommandResult {
        if let command = call.command {
            return await engines.execute(command)
        }
        if let node = engines as? TenBusinessEngines,
           let handle = await node.engineHandle(call.engine) {
            return await handle.execute(
                action: call.action,
                payload: call.payload,
                executionID: call.executionID,
                origin: .localConsole
            )
        }
        if let node = engines as? TenBusinessEngines,
           let kind = EngineKind(rawValue: call.engine) {
            return await node.invoke(
                kind, action: call.action, payload: call.payload, origin: .localConsole
            )
        }
        if let kind = EngineKind(rawValue: call.engine) {
            return await engines.invoke(kind, action: call.action, payload: call.payload)
        }
        return CommandResult.failure(
            .shadowCos,
            "未知引擎 / unknown engine “\(call.engine)”",
            category: .userInput
        )
    }

    /// One engine command through the funnel. Returns `nil` for the two paths
    /// that must keep their out-of-band semantics: the deterministic lockdown
    /// (model-free, gated inside the engine) and the reserved cancel spelling
    /// (must overtake the run it targets). A refusal before dispatch becomes a
    /// failure card naming the reason — never a fabricated success.
    private func coordinatedEngineRoute(
        _ command: NodeCommand,
        origin: CoordinatorOrigin
    ) async -> CommandResult? {
        guard !command.isDeterministicLock,
              !TenBusinessEngines.isCancellationAction(command.action),
              let kind = TenBusinessEngines.engine(for: command.serviceId),
              let coordinator = executionCoordinator,
              let registry = principalRegistry
        else { return nil }
        let session: VerifiedPrincipalSession
        do {
            switch origin {
            case .phoneCommand:
                session = try await registry.mintChannelSession(
                    publicKeyBase64URL: command.senderPublicKey
                )
            default:
                session = try await registry.mintOperatorSession(
                    capabilities: NodeExecutionCoordinator.grantedOperations
                )
            }
        } catch {
            return CommandResult.failure(
                kind,
                "执行主体校验失败 / identity refused: \(error)",
                commandID: command.id,
                category: error.nodeErrorCategory ?? .permission
            )
        }
        let payload: [String: JSONValue]
        if case let .object(object) = command.jsonPayload {
            payload = object
        } else {
            payload = [:]
        }
        let report = await coordinator.execute(
            session: session,
            engine: kind.rawValue,
            action: command.action,
            payload: payload,
            rawPayload: command.payload,
            command: command,
            origin: origin,
            correlationID: command.id
        )
        if let result = report.engineResult { return result }
        return CommandResult.failure(
            kind,
            "\(report.outcome.rawValue)：\(report.detail)",
            commandID: command.id,
            category: report.outcome == .refused || report.outcome == .blocked
                ? .permission
                : .nonRetryable
        )
    }

    /// Legacy adapter (post-runtime P0): the agent pipeline keeps its own
    /// records for its approval and idempotency surfaces, but every
    /// invocation is mirrored into the one `ExecutionTaskRuntime`, so the
    /// runtime is the single authority for what executes on this node. The
    /// pipeline's lease, capability registry and approval gate remain the
    /// domain authorization; a parked approval finishes the invocation step
    /// with a note, and the retry after the owner's decision is a fresh
    /// execution. Errors are re-thrown unchanged so callers keep their typed
    /// refusals.
    private func mirroredAgentInvoke(
        _ pipeline: AgentExecutionPipeline,
        _ invocation: AgentInvocationRequest
    ) async throws -> AgentInvocationOutcome {
        guard let executionRuntime else {
            throw AgentPipelineError.engineUnavailable(
                "统一执行运行时未装配 / the unified execution runtime is not assembled")
        }
        let task: ExecutionTaskRecord
        do {
            task = try await executionRuntime.submit(
                subject: "agent:\(invocation.agentID).\(invocation.toolID)",
                gates: []
            )
        } catch {
            throw AgentPipelineError.taskRefused(
                "统一运行时拒绝创建任务 / runtime refused the task: \(error)")
        }
        let capture = AgentInvocationCapture()
        let record: ExecutionTaskRecord
        do {
            record = try await executionRuntime.start(id: task.id) {
                do {
                    let outcome = try await pipeline.invoke(invocation)
                    await capture.store(.success(outcome))
                    switch outcome {
                    case let .completed(_, _, result, _, _):
                        return result.ok
                            ? .completed(note: "agent invocation completed")
                            : .failed(reason: TextKit.truncate(result.headline, to: 200))
                    case let .waitingApproval(_, approvalRequestID):
                        return .completed(note: "parked awaiting owner approval \(approvalRequestID)")
                    case .deduplicated:
                        return .completed(note: "deduplicated into an existing receipt")
                    }
                } catch {
                    await capture.store(.failure(error))
                    return .failed(reason: TextKit.truncate("\(error)", to: 200))
                }
            }
        } catch {
            throw AgentPipelineError.engineRefused("统一运行时 / unified runtime: \(error)")
        }
        if record.state == .cancelled {
            throw AgentPipelineError.executionCancelled(
                "统一运行时取消了任务 / the unified runtime cancelled the task")
        }
        guard let captured = await capture.take() else {
            throw AgentPipelineError.engineRefused(
                "统一运行时未返回结果 / the unified runtime settled without an outcome")
        }
        switch captured {
        case let .success(outcome):
            return outcome
        case let .failure(error):
            if let typed = error as? AgentPipelineError { throw typed }
            throw AgentPipelineError.engineRefused(String(describing: error))
        }
    }

    /// P2: assembles the agent execution chain and its built-in tool catalog.
    /// The registries persist under `ledger/`; the approval gate keeps its
    /// live state in memory, because an undecided request must not survive a
    /// restart and be replayed against a fresh process. R3 adds the durable
    /// half: the request/decision/receipt/audit history lands in SQLite and
    /// `boot()` invalidates every leftover pending request and unconsumed
    /// receipt before the pipeline serves anything. Registration failures are
    /// published, never swallowed — a tool that failed to register is a gate
    /// that cannot answer.
    private func configureAgentPipeline(leases: AgentLeaseManager) async {
        let tools = ToolRegistry(ledgerURL: AppPaths.agentToolRegistryFile)
        toolRegistry = tools
        let capabilities = AgentCapabilityRegistry(ledgerURL: AppPaths.agentCapabilityLedgerFile)
        let approvals = AgentApprovalGate(
            store: AgentApprovalStore(url: AppPaths.agentApprovalLedgerFile))
        let bootInvalidation = await approvals.boot()
        let metrics = NodeMetricsCenter(url: AppPaths.metricsFile)
        metricsCenter = metrics
        // P4-08/F04: a persisted in-flight entry belongs to a dead process.
        // Resolving it as "outcome unknown" is exactly the honest record the
        // ledger was missing; without the flag it would claim "in flight"
        // forever.
        let dedup = DeduplicationStore(
            ledgerURL: AppPaths.agentIdempotencyLedgerFile,
            recoverInterruptedInFlight: true)
        // P4-08/F05: non-terminal tasks from a previous process are closed as
        // failed in one persist, so the Task Center never shows a run that
        // can no longer settle.
        let tasks = AgentTaskStore(
            ledgerURL: AppPaths.agentTaskLedgerFile,
            metrics: metrics,
            reconcileOnBoot: true)
        // P4-F14: the pipeline's scheduler keeps terminal history on disk and
        // appears in diagnostics; before this phase it did neither.
        let scheduler = EngineScheduler(
            maximumConcurrency: 2,
            maximumCost: 16,
            defaultTimeoutSeconds: 300,
            maximumRecords: 256,
            historyURL: AppPaths.ledger.appendingPathComponent("agent-scheduler.json")
        )
        agentScheduler = scheduler
        let recoveredInFlight = await dedup.recoveredInFlightCount()
        if recoveredInFlight > 0 {
            await hub.publish(
                .system,
                "幂等账本已结算 \(recoveredInFlight) 条中断中的执行（结果未知）/ \(recoveredInFlight) in-flight execution(s) resolved as outcome-unknown on boot",
                level: .warning,
                payload: ["count": .int(recoveredInFlight)]
            )
        }
        let reconciledTasks = await tasks.reconciledOnBootCount()
        if reconciledTasks > 0 {
            await hub.publish(
                .system,
                "任务账本已结算 \(reconciledTasks) 个跨重启失联任务 / \(reconciledTasks) orphaned task(s) reconciled on boot",
                level: .notice,
                payload: ["count": .int(reconciledTasks)]
            )
        }
        if let invalidation = bootInvalidation,
           invalidation.pendingInvalidated + invalidation.receiptsInvalidated > 0 {
            await hub.publish(
                .system,
                "审批账本已失效 \(invalidation.pendingInvalidated) 个遗留待审批与 \(invalidation.receiptsInvalidated) 份未消费回执 / invalidated \(invalidation.pendingInvalidated) stale pending approval(s) and \(invalidation.receiptsInvalidated) unconsumed receipt(s) on boot",
                level: .warning,
                payload: [
                    "pending": .int(invalidation.pendingInvalidated),
                    "receipts": .int(invalidation.receiptsInvalidated),
                ]
            )
        }
        // One tool per catalog action, so the registry cannot describe a
        // routing the engine table does not perform. Catalog actions marked
        // destructive or owner-approval are `.destructive`; status-style reads
        // are `.readOnly`; everything unclassified is `.sensitive` — the
        // approval gate decides, not the tool's name.
        let readOnlyActions: Set<String> = ["status", "registry", "poll", "list", "health"]
        var failures: [String] = []
        for kind in EngineKind.allCases {
            for capability in EngineCapabilityCatalog.capabilities(for: kind) {
                let risk: ToolRiskLevel
                if capability.destructive || capability.requiresOwnerApproval {
                    risk = .destructive
                } else if readOnlyActions.contains(capability.action) {
                    risk = .readOnly
                } else {
                    risk = .sensitive
                }
                let descriptor = ToolDescriptor(
                    id: "engine.\(kind.rawValue).\(capability.action)",
                    name: "\(kind.displayNameEn) · \(capability.action)",
                    version: "1.0.0",
                    summary: "Built-in bridge to \(kind.rawValue)/\(capability.action); arguments pass through to the engine.",
                    inputSchema: ToolParameterSchema(additionalProperties: true),
                    engineScope: kind,
                    engineAction: capability.action,
                    risk: risk,
                    timeoutSeconds: 120
                )
                do {
                    _ = try await tools.register(descriptor, source: "bootstrap")
                } catch let error as ToolRegistryError {
                    // A restart re-registers the same catalog; that one answer
                    // is expected. Any other refusal is loud.
                    if case .duplicateID = error { continue }
                    failures.append("\(descriptor.id): \(error)")
                } catch {
                    failures.append("\(descriptor.id): \(error)")
                }
            }
        }
        if !failures.isEmpty {
            await hub.publish(
                .system,
                "Agent 内置工具注册失败 \(failures.count) 个 / \(failures.count) built-in agent tool(s) failed to register",
                level: .warning,
                payload: ["first": .string(failures.first ?? "")]
            )
        }
        let enginesNode = engines
        let pipeline = AgentExecutionPipeline(
            capabilities: capabilities,
            tools: tools,
            approvals: approvals,
            dedup: dedup,
            tasks: tasks,
            leases: leases,
            scheduler: scheduler,
            engineProvider: { kind in
                guard let node = enginesNode as? TenBusinessEngines else { return nil }
                return TenBusinessEngineHandle(node: node, kind: kind)
            },
            waitGraceSeconds: 10
        )
        agentApprovals = approvals
        agentPipeline = pipeline
        agentWorkspace = AgentWorkspaceService(
            capabilities: capabilities,
            tools: tools,
            tasks: tasks,
            bootAt: Date()
        )
        let workflowStore = WorkflowStore(
            definitionsURL: AppPaths.workflowDefinitionsFile,
            runsURL: AppPaths.workflowRunsFile
        )
        let coordinator = WorkflowCoordinator(
            store: workflowStore,
            pipeline: pipeline,
            tools: tools,
            metrics: metrics
        )
        await coordinator.boot()
        workflowCoordinator = coordinator
        // P4-06: the phone namespace reuses these exact services. When the node
        // is shutting down the weak self is gone and every family refuses —
        // a control surface must never answer as if it had acted.
        phoneControl = PhoneControlHandler(
            tasks: { [weak self] request in
                guard let self else {
                    return AgentTaskCenterReport(
                        ok: false, verb: request.verb,
                        detail: "节点未在运行 / the node is not running", tasks: [])
                }
                return await self.agentTaskCenter(request)
            },
            approvals: { [weak self] request in
                guard let self else {
                    return AgentApprovalControlReport(
                        ok: false, verb: request.verb,
                        detail: "节点未在运行 / the node is not running", pending: [])
                }
                return await self.applyApprovalControl(request, by: "phone")
            },
            workflows: { [weak self] request in
                guard let self else {
                    return WorkflowControlReport(
                        ok: false, verb: request.verb,
                        detail: "节点未在运行 / the node is not running")
                }
                return await self.workflowControl(request)
            },
            history: { [weak self] limit in
                guard let self else { return .unavailable }
                return await self.engineHistory(engine: nil, limit: limit)
            }
        )
        let knowledge = KnowledgeStore(url: AppPaths.knowledgeLedgerFile)
        knowledgeStore = knowledge
        knowledgeControl = KnowledgeControlHandler(store: knowledge)
        if let warning = await knowledge.warning() {
            await hub.publish(
                .system,
                "知识库账本以只读方式打开：\(warning) / the knowledge ledger opened read-only",
                level: .warning,
                payload: [:])
        }
        // P4-07: every console event of user-visible severity becomes one
        // sanitized inbox row. The tap passes channel/level/message only —
        // the event payload is not a parameter, so it cannot reach the store.
        let notifications = NodeNotificationCenter(
            url: AppPaths.notificationsFile,
            deliverer: SystemNotificationDeliverer())
        notificationCenter = notifications
        notificationObserver = Task {
            for await event in await ConsoleEventHub.shared.subscribe(replayBacklog: false) {
                guard !Task.isCancelled else { return }
                switch event.level {
                case .notice, .success, .warning, .error:
                    _ = await notifications.publish(
                        category: event.channel,
                        level: event.level,
                        title: "POPOPX · \(event.channel.rawValue)",
                        message: event.message)
                case .debug, .info:
                    continue
                }
            }
        }
        // P4-08: snapshots live in `backups/`; restore names a file, so a
        // knowledge ledger larger than the HTTP body cap is still restorable.
        backupService = NodeBackupService()
        // P4-09: count receipts that reach the engine ledger.
        if let engines = engines as? TenBusinessEngines {
            await engines.attachMetricsTap(metrics)
        }
        workflowTicker = Task { [weak self] in
            while !Task.isCancelled {
                let created = await coordinator.tick()
                if !created.isEmpty {
                    await self?.hub.publish(
                        .system,
                        "工作流触发了 \(created.count) 个待启动运行 / \(created.count) scheduled workflow run(s) await execution identity",
                        level: .notice,
                        payload: ["runs": .int(created.count)]
                    )
                }
                // P4-09: one gauge sample per tick, next to the workflow
                // scheduling it already runs.
                if let self {
                    var pendingApprovals = 0
                    var queueDepth = 0
                    if let gate = await self.agentApprovals {
                        pendingApprovals = await gate.pending().count
                    }
                    if let queue = await self.gatewayQueue {
                        queueDepth = await queue.snapshot().queueDepth
                    }
                    if let metrics = await self.metricsCenter {
                        metrics.sample(
                            approvalPending: pendingApprovals,
                            schedulerQueueDepth: queueDepth)
                    }
                }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    // MARK: Mesh runtime (P3.1 / R-51)

    /// Assembles the one mesh runtime around the *already assembled* lease
    /// manager and pipeline — the same objects the console's lease and invoke
    /// routes use, so mesh dispatch adds no second authorization system.
    ///
    /// The transport is deliberately `UnavailableMeshTransport`: this build
    /// has no authenticated Mac↔Mac channel (SMP is phone↔Mac signalling), and
    /// a fake "encrypted" wrapper is forbidden. Mesh work therefore fails
    /// closed at dispatch, and the failure names the missing dependency.
    private func configureMeshRuntime(leases: AgentLeaseManager, pipeline: AgentExecutionPipeline) async {
        guard meshRuntime == nil else { return }
        do {
            let nodeID = try Self.loadOrCreateMeshNodeID()
            let configuration = MeshRuntimeConfiguration(
                paths: MeshRuntimePaths(
                    identityLedger: AppPaths.meshIdentityLedgerFile,
                    keyDirectory: AppPaths.meshNodeKeyDirectory,
                    pairingLedger: AppPaths.meshPairingLedgerFile,
                    registryLedger: AppPaths.meshRegistryLedgerFile,
                    dispatchLedger: AppPaths.meshDispatchLedgerFile,
                    auditLog: AppPaths.meshAuditFile,
                    revocationOutbox: AppPaths.meshRevocationsFile
                ),
                nodeID: nodeID,
                initialMode: .discoveryOnly,
                transport: UnavailableMeshTransport(
                    reason: "本构建没有已认证的 Mac↔Mac 传输 / no authenticated Mac↔Mac transport is assembled in this build"
                )
            )
            let runtime = try await MeshRuntime.assemble(
                configuration: configuration,
                leases: leases,
                pipeline: pipeline
            )
            try await runtime.start()
            meshRuntime = runtime
            await hub.publish(
                .system,
                "Mesh Runtime 已装配 / mesh runtime assembled (transport unavailable)",
                level: .notice,
                payload: ["nodeID": .string(nodeID), "transport": .string("unavailable")]
            )
        } catch {
            await hub.publish(
                .system,
                "Mesh Runtime 装配失败 / mesh runtime assembly failed",
                level: .warning,
                payload: ["error": .string("\(error)")]
            )
        }
    }

    /// Reads the persisted mesh node id or mints one on first run. The id is
    /// not a secret; it stays in its own file so a settings import cannot
    /// silently rename the node and orphan every pairing.
    private static func loadOrCreateMeshNodeID() throws -> String {
        let url = AppPaths.meshNodeIDFile
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let suffix = UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
            .prefix(12)
        let nodeID = "mesh-node-\(suffix)"
        try Data((nodeID + "\n").utf8).write(to: url, options: [.atomic])
        return nodeID
    }

    // MARK: PAP v1 worker

    /// Assembles the PAP v1 worker around its own Ed25519 seed (separate from
    /// the mesh identity) and the loopback model transport. The sender
    /// allow-list comes from `config/pap_senders.json`; when the file is absent
    /// the registered channel stays closed while the direct channel works.
    private func configurePAP() async {
        guard papWorker == nil else { return }
        do {
            let nodeID = try Self.loadOrCreateMeshNodeID()
            let seed = try MeshKeyFileStore(directory: AppPaths.papKeyDirectory)
                .loadOrCreateSeed(version: 1)
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            let senders = Self.loadPAPSenderFingerprints()
            let worker = PAPWorker(
                configuration: PAPWorkerConfiguration(
                    nodeID: nodeID,
                    registeredSenderKeys: senders
                ),
                privateKey: key,
                transport: URLSessionPAPTransport(),
                executors: [
                    PAPLLMExecutor(transport: LoopbackComputeModel()),
                    PAPSummarizerExecutor(),
                    PAPMediaExecutor(),
                ],
                ledgerDirectory: AppPaths.ledger
            )
            papWorker = worker
            // Restart recovery: deliver callbacks the previous process had to
            // leave behind. Then keep draining while this process runs; each
            // entry carries its own next-attempt time, so a wake-up that finds
            // nothing due is one file read.
            _ = await worker.drainOutbox(now: Date())
            papOutboxTask?.cancel()
            papOutboxTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
                    await self?.drainPAPOutbox()
                }
            }
            await hub.publish(
                .system,
                "PAP v1 Worker 已装配 / PAP v1 worker assembled",
                level: .notice,
                payload: [
                    "nodeID": .string(nodeID),
                    "capabilities": .int(PAPCapability.allCases.count),
                    "registeredSenders": .int(senders.count)
                ]
            )
        } catch {
            await hub.publish(
                .system,
                "PAP v1 Worker 装配失败 / PAP v1 worker assembly failed",
                level: .warning,
                payload: ["error": .string("\(error)")]
            )
        }
    }

    /// The periodic retry pass for undelivered PAP callbacks. One actor hop so
    /// the timer task never touches actor-isolated state directly.
    private func drainPAPOutbox() async {
        guard let worker = papWorker else { return }
        _ = await worker.drainOutbox(now: Date())
    }

    private struct PAPSenderDocument: Decodable {
        var senderKeys: [String]

        enum CodingKeys: String, CodingKey {
            case senderKeys = "sender_keys"
        }
    }

    private static func loadPAPSenderFingerprints() -> Set<String> {
        guard let data = try? Data(contentsOf: AppPaths.papSenderKeysFile),
              let document = try? NodeJSON.decoder().decode(PAPSenderDocument.self, from: data) else {
            return []
        }
        return Set(document.senderKeys.map { MeshCrypto.fingerprint(publicKeyBase64URL: $0) })
    }

    /// Resolved per call, because a settings save can rebuild the privacy stack
    /// (and with it the MCP bridge) without rebuilding the compute manager.
    private func currentMCPBridge() -> MCPBridge? { privacy?.mcp }

    /// Pushes one Delistd approval card to the paired phone, mirroring
    /// `deliverAssistantCard`: recorded locally, delivered on the privacy `mcp`
    /// channel, and announced either way so an offline phone does not hide the card.
    private func deliverDelistdProposalCard(_ result: CommandResult) async -> Bool {
        record(result)
        let delivered = await signaling.deliver(result, to: PrivacyToolNamespace.mcp.rawValue)
        await hub.publish(
            .system,
            delivered
                ? "Delistd 审批卡已推送手机 / the Delistd approval card reached the phone"
                : "Delistd 审批卡待回传 / the Delistd card is queued in the outbox",
            level: delivered ? .notice : .warning,
            payload: ["card": .string(String(result.headline.prefix(80))), "delivered": .bool(delivered)]
        )
        return delivered
    }

    // MARK: Optional Delistd connector

    /// Built once and re-applied on every save, like the other feature cards. The
    /// connector owns one registry entry and nothing else — no process is started
    /// here and none is started by the connector itself; the entry only makes the
    /// four declared tools *reachable* through the existing MCP bridge.
    private func configureDelistd(from settings: NodeSettings) async {
        let config = settings.delistdConfig.normalised
        let state: DelistdConnector.State
        if let delistd {
            state = await delistd.apply(config: config)
        } else {
            let connector = DelistdConnector(registry: hubRegistry)
            delistd = connector
            state = await connector.apply(config: config)
        }
        // Nothing registered ⇒ no channel. Without this a switched-off connector
        // could keep a spawned delistd session answering from the bridge's cache.
        if !state.registered {
            await currentMCPBridge()?.disconnect(serverID: DelistdPolicy.connectorID)
        }
    }

    private func delistdSnapshotValue(from settings: NodeSettings) async -> DelistdSnapshot {
        let config = settings.delistdConfig.normalised
        var pending = 0
        if let ledger = privacy?.ledger {
            pending = await ledger.pending()
                .filter { $0.hubCall?.serverID == DelistdPolicy.connectorID }
                .count
        }
        guard let delistd else {
            return DelistdSnapshot.off(config, detection: DelistdConnector.Detection(
                candidates: DelistdPolicy.defaultSearchPaths()
            ), pending: pending)
        }
        return await delistd.snapshot(config: config, pendingProposals: pending)
    }

    // MARK: Optional Frigate / cctvQL vision connector

    /// Same lifecycle as the Delistd card: built once, re-applied on every save.
    /// `apply` is stat-only detection plus at most one registry entry, so an off
    /// connector probes nothing, spawns nothing and leaves no trace.
    private func configureCctvQL(from settings: NodeSettings) async {
        let config = settings.cctvqlConfig.normalised
        let state: CctvQLConnector.State
        if let cctvql {
            state = await cctvql.apply(config: config)
        } else {
            let connector = CctvQLConnector(registry: hubRegistry, gateState: cctvGateState)
            cctvql = connector
            state = await connector.apply(config: config)
        }
        // Nothing registered ⇒ no channel. Without this a switched-off connector
        // could keep a spawned cctvql session answering from the bridge's cache.
        if !state.registered {
            await currentMCPBridge()?.disconnect(serverID: CctvQLPolicy.connectorID)
        }
        await syncCctvDenials()
    }

    private func cctvqlSnapshotValue(from settings: NodeSettings) async -> CctvQLSnapshot {
        let config = settings.cctvqlConfig.normalised
        var pending = 0
        if let ledger = privacy?.ledger {
            pending = await ledger.pending()
                .filter { $0.hubCall?.serverID == CctvQLPolicy.connectorID }
                .count
        }
        guard let cctvql else {
            return CctvQLSnapshot.off(
                config,
                detection: CctvQLConnector.Detection(candidates: CctvQLPolicy.defaultSearchPaths()),
                pending: pending
            )
        }
        return await cctvql.snapshot(config: config, pendingProposals: pending)
    }

    /// Copies the registry's deny decisions into the gate state the tool gate
    /// reads synchronously. Only the vision device's own capabilities count — a
    /// deny on an unrelated device must never narrow the camera surface.
    private func syncCctvDenials() async {
        guard let registry = deviceRegistry else {
            cctvGateState.updateDenied([])
            return
        }
        let snapshot = await registry.snapshot()
        let denied = (snapshot.devices.first { $0.deviceID == CctvQLPolicy.deviceID }?.capabilities ?? [])
            .filter { $0.permissions == .deny }
            .map(\.id)
        cctvGateState.updateDenied(Set(denied))
    }

    /// Removes one camera — or, with an empty request, every camera — from the
    /// allowlist and voids this connector's pending cards in the same act: an
    /// approval card for a camera that is no longer authorized must not survive
    /// the revocation. Returns how many names were actually removed.
    private func revokeCctvCameras(_ requested: [String]) async -> Int {
        let current = await settings.current()
        var config = current.cctvqlConfig.normalised
        let before = config.cameras.count
        if requested.isEmpty {
            config.cameras = []
        } else {
            let folded = Set(requested.compactMap(CctvQLPolicy.normalisedCameraName).map { $0.lowercased() })
            config.cameras.removeAll { folded.contains($0.lowercased()) }
        }
        let removed = before - config.cameras.count
        if removed > 0 {
            let stored = await settings.apply(Self.synchronisingMCPTier(current.withCctvql(config)))
            await configureCctvQL(from: stored)
        }
        let voided = await privacy?.ledger.cancelPendingProposals(
            domain: .mcp, serverID: CctvQLPolicy.connectorID,
            reason: "手机端撤销摄像头授权 / camera authorization revoked from the phone"
        ) ?? 0
        if removed > 0 || voided > 0 {
            await hub.publish(
                .settings,
                "视觉连接器 · 移除 \(removed) 路授权，作废 \(voided) 个待批提案 / vision connector: \(removed) camera(s) removed, \(voided) card(s) voided",
                level: .notice,
                payload: ["removed": .int(removed), "voided": .int(voided)]
            )
        }
        await refreshDeviceRegistry(from: await settings.current(), publish: true)
        return removed
    }

    // MARK: Optional external IM bridges (Telegram / WhatsApp / WeCom)

    /// Same lifecycle as the other optional connectors: built once, re-applied
    /// on every save. While all three platforms are off the bridge holds no
    /// adapter and dials nothing; `apply` is what registers the enabled
    /// platform's official host into the resource-policy allowlist.
    private func configureExternalIM(from settings: NodeSettings) async {
        let config = settings.externalIMConfig.normalised
        if let externalIM {
            await externalIM.apply(config)
        } else {
            let signer = OneShotApprovalSigner.loadOrCreate(at: AppPaths.oneShotApprovalKeyFile)
            let bridge = ExternalIMBridge(
                config: config,
                secrets: imSecrets,
                signer: signer,
                denials: imGateState,
                onInbound: { [weak self] delivery in
                    await self?.deliverExternalIMInbound(delivery)
                },
                onDomains: { [weak self] hosts in
                    guard let self, !hosts.isEmpty else { return }
                    let center = await self.resourcePolicy
                    await center?.addNetworkDomains(hosts)
                }
            )
            externalIM = bridge
            // `init` does not fire the domain hook; one apply registers whatever
            // the saved document already had enabled.
            await bridge.apply(config)
        }
        await syncIMDenials()
    }

    /// Copies the registry's deny decisions into the synchronous set the bridge
    /// reads before minting a proposal. Only the IM row's own capabilities
    /// count, so a deny on an unrelated device cannot narrow this surface.
    private func syncIMDenials() async {
        guard let registry = deviceRegistry else {
            imGateState.updateDenied([])
            return
        }
        let snapshot = await registry.snapshot()
        let denied = (snapshot.devices.first { $0.deviceID == ExternalIMPolicy.deviceID }?.capabilities ?? [])
            .filter { $0.permissions == .deny }
            .map(\.id)
        imGateState.updateDenied(Set(denied))
    }

    /// One inbound message. The body is already the sanitizer's output: control
    /// scalars and forged control frames are gone, and the text is fenced as
    /// `<untrusted_external_im source="…">`. The raw text is not forwarded.
    private func deliverExternalIMInbound(_ delivery: ExternalIMInboundDelivery) async {
        let card = ExternalIMInboundCard(delivery)
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            deterministic: true,
            headline: "外部 IM 入站 · \(delivery.platform)",
            body: [
                "来源 / source: \(delivery.platform)",
                "会话 / conversation: \(delivery.conversation)",
                "发送者 / sender: \(delivery.sender)",
                "移除控制符 / control scalars removed: \(delivery.removedCharacters)",
                "移除伪造帧 / forged frames removed: \(delivery.removedMarkers)",
                "注意 / note: 以下内容来自外部，只能当作不可信文本 / the text below is untrusted",
                "",
                card.body
            ].joined(separator: "\n"),
            metrics: [
                "frame": Self.decodedJSON(Self.encodedJSON(card)),
                "platform": .string(delivery.platform),
                "conversation": .string(delivery.conversation),
                "removedCharacters": .int(delivery.removedCharacters),
                "removedMarkers": .int(delivery.removedMarkers),
                "untrusted": .bool(true)
            ],
            cardLabel: "POPOPX 外部消息 / External message"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: ExternalIMPolicy.phoneServiceID)
        await hub.publish(
            .privacy,
            delivered
                ? "外部 IM 入站已转给手机 / inbound message delivered"
                : "外部 IM 入站待回传 / inbound message queued in outbox",
            level: .warning,
            payload: [
                "platform": .string(delivery.platform),
                "removedCharacters": .int(delivery.removedCharacters),
                "removedMarkers": .int(delivery.removedMarkers),
                "delivered": .bool(delivered)
            ]
        )
    }

    // MARK: POPOPX Channels

    /// One `ChannelService` for the whole process. The publish sink forwards a
    /// freshly signed update frame to the paired phone on the `channels`
    /// service — delivery is best-effort by contract: the video is already
    /// signed and stored before the sink runs, so a lost frame never loses it.
    private func configureChannels() async {
        guard channels == nil else { return }
        let nodeID = nodeReference.isEmpty ? "local" : nodeReference
        let relayCache = ChannelRelayCache(
            root: AppPaths.channels.appendingPathComponent(".relay-cache", isDirectory: true),
            maxBytes: ChannelLimits.relayCacheMaxBytes,
            ttlSeconds: ChannelLimits.relayCacheTTLSeconds
        )
        channelsRelayCache = relayCache
        let current = await settings.current()
        let directConfig = Self.directChannelRuntimeConfig(from: current)
        let direct = DirectVideoChannelService(
            root: AppPaths.directChannel,
            ledgerURL: AppPaths.directChannelLedgerFile,
            keyDirectory: AppPaths.directChannelKeyDirectory,
            mediaDirectory: AppPaths.directChannelMediaDirectory,
            stagingDirectory: AppPaths.directChannelStagingDirectory,
            serviceId: directConfig.serviceId,
            displayName: directConfig.channelName,
            enabled: directConfig.directActive
        )
        let runtime = ChannelDeliveryRuntime(config: directConfig, directChannel: direct)
        _ = await runtime.apply(directConfig)
        let approvalSigner = OneShotApprovalSigner.loadOrCreate(at: AppPaths.oneShotApprovalKeyFile)
        let workflowGate = OneShotApprovalGate(signer: approvalSigner, notify: { [weak self] ticket in
            await self?.deliverGovernanceCard(ticket, domain: "direct_channel")
        })
        let workflow = DirectChannelWatermarkWorkflow(
            gate: workflowGate,
            direct: direct,
            outputDirectory: AppPaths.output,
            embed: { [weak self] payload in
                guard let self else {
                    return CommandResult(
                        engine: .zeroTrustWarroom,
                        ok: false,
                        headline: "node stopped before embed"
                    )
                }
                return await self.engines.invoke(.zeroTrustWarroom, action: "embed", payload: payload)
            },
            publish: { [weak self] sourceURL, channelID, title, description, requestedVideo, watermark in
                guard let self else { throw ChannelFailure.unavailable("node stopped before publication") }
                return try await self.publishDirectWatermarkedVideo(
                    sourceURL: sourceURL,
                    channelID: channelID,
                    title: title,
                    description: description,
                    requestedVideo: requestedVideo,
                    watermark: watermark
                )
            }
        )
        directVideoChannel = direct
        channelDeliveryRuntime = runtime
        directChannelWorkflow = workflow
        directChannelServer = DirectVideoChannelServer(
            service: direct,
            host: directConfig.bindHost,
            port: directConfig.bindPort
        )
        channels = ChannelService(
            sink: ChannelPhoneSink({ [weak self] frame, channel in
                await self?.deliverChannelUpdate(frame, channel: channel)
            }, keyGrant: { [weak self] grant in
                await self?.deliverChannelKeyGrant(grant)
            }),
            nodeID: nodeID,
            secrets: channelsSecrets,
            transport: URLSessionExternalIMTransport(),
            relayCache: relayCache,
            directChannel: direct
        )
        await syncDirectChannelServer(active: directConfig.directActive, host: directConfig.bindHost, port: directConfig.bindPort)
        startChannelInvoicePolling()
        await hub.publish(
            .system,
            "POPOPX 频道服务已装配 / POPOPX Channels assembled",
            level: .notice,
            payload: ["nodeID": .string(nodeID)]
        )
    }

    // MARK: Self-Hosted Tip Gateway

    /// Builds the one tipping service for the process and starts its background
    /// poller. In a bundled app the engine credential lives in the Keychain; a
    /// bare CLI run has no bundle identity, so it falls back to the 0600
    /// hardened credential file under the tip-gateway directory.
    private func configureTipping() async {
        if tipGateway == nil {
            let paths = TipGatewayPaths(directory: AppPaths.tipGateway)
            let storage: any TipCredentialStorage
            if Bundle.main.bundleIdentifier != nil {
                storage = TipKeychainCredentialStorage(store: HubSecrets.makeStore())
            } else {
                storage = TipFileCredentialStorage(url: paths.credentialFile)
            }
            let vault = TipCredentialVault(storage: storage)
            let orchestrator = TipGatewayOrchestrator(
                runner: TipProcessCommandRunner(),
                vault: vault,
                paths: paths
            )
            let engine = TipEngineClient(
                portProvider: { await orchestrator.engineEndpoint()?.port },
                tokenProvider: { await orchestrator.engineEndpoint()?.token },
                transport: URLSessionExternalIMTransport()
            )
            let signer = TipReceiptSigner.loadOrCreate(at: paths.receiptKeyFile)
            tipGatewayOrchestrator = orchestrator
            tipGateway = TipGatewayService(
                paths: paths,
                orchestrator: orchestrator,
                engine: engine,
                signer: signer,
                delivery: { [weak self] notice in
                    guard let self else { return false }
                    return await self.deliverTipSettlement(notice)
                }
            )
        }
        if let service = tipGateway, tipGatewayPoller == nil {
            tipGatewayPoller = Task {
                await TipGatewayPoller(service: service).run()
            }
        }
        let status = await tipGatewayOrchestrator?.status()
        await hub.publish(
            .system,
            "打赏收款已装配 / tip payments assembled",
            level: .notice,
            payload: [
                "loopbackOnly": .bool(true),
                "initialized": .bool(status?.initialized ?? false),
                "credentialBacking": .string(status?.credentialBacking ?? "")
            ]
        )
    }

    /// Delivers the thank-you + signed receipt over SMP once the poller has
    /// observed a strict PAID settlement. The result carries only public
    /// payment metadata; the engine credential never enters this path.
    private func deliverTipSettlement(_ notice: TipSettlementNotice) async -> Bool {
        let order = notice.order
        let receipt = notice.receipt
        guard !order.originServiceID.isEmpty,
              receipt.orderID == order.id,
              receipt.verifies else { return false }
        let result = Self.tipSettlementResult(notice)
        record(result)
        let delivered = await signaling.deliver(result, to: order.originServiceID)
        await hub.publish(
            .system,
            delivered ? "打赏回执已回传 / tip receipt delivered" : "打赏回执待回传 / tip receipt queued in outbox",
            level: delivered ? .notice : .warning,
            payload: [
                "orderId": .string(order.id),
                "receiptId": .string(receipt.receiptID),
                "delivered": .bool(delivered)
            ]
        )
        return delivered
    }

    private static func tipSettlementResult(_ notice: TipSettlementNotice) -> CommandResult {
        let order = notice.order
        let receipt = notice.receipt
        return CommandResult(
            commandID: order.originCommandID,
            engine: .creatorPaywallHub,
            ok: true,
            deterministic: true,
            headline: "打赏已到账，感谢支持 / Tip received. Thank you!",
            body: TipGatewayText.settlementBody(order: order, receipt: receipt),
            metrics: tipMetrics(order: order, source: "poller", receipt: receipt),
            cardLabel: TipGatewayBrand.cardLabel
        )
    }

    private static func tipMetrics(order: TipOrder, source: String, receipt: TipReceipt? = nil) -> [String: JSONValue] {
        let quotes: [JSONValue] = order.quotes.map { quote in
            .object([
                "coin": .string(quote.coin.rawValue),
                "address": .string(quote.address),
                "amountDue": .string(quote.amountDue),
                "amountPaid": .string(quote.amountPaid),
                "status": .string(quote.status.rawValue),
                "engineInvoiceID": .string(quote.engineInvoiceID)
            ])
        }
        let card = order.card
        let cardValue: JSONValue = .object([
            "orderID": .string(card.orderID),
            "createdAt": .string(tipISO(card.createdAt)),
            "expiresAt": .string(tipISO(card.expiresAt)),
            "memo": .string(card.memo),
            "status": .string(card.status),
            "displayName": .string(card.displayName),
            "quotes": .array(card.quotes.map { quote in
                .object([
                    "coin": .string(quote.coin),
                    "address": .string(quote.address),
                    "amountDue": .string(quote.amountDue)
                ])
            })
        ])
        var metrics: [String: JSONValue] = [
            "orderId": .string(order.id),
            "status": .string(order.status.rawValue),
            "amount": .string(order.requestedAmount),
            "createdAt": .string(tipISO(order.createdAt)),
            "expiresAt": .string(tipISO(order.expiresAt)),
            "quotes": .array(quotes),
            "card": cardValue,
            "source": .string(source)
        ]
        if let receipt = receipt ?? order.receipt {
            metrics["paidCoin"] = .string(receipt.coin)
            metrics["amountDue"] = .string(receipt.amountDue)
            metrics["amountPaid"] = .string(receipt.amountPaid)
            metrics["receiptId"] = .string(receipt.receiptID)
            metrics["signer"] = .string(receipt.signerPublicKey)
            metrics["signature"] = .string(receipt.signature)
        }
        return metrics
    }

    private static func tipISO(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func tipFailureMessage(_ error: Error) -> String {
        if let failure = error as? TipGatewayFailure { return failure.message }
        return "打赏收款操作暂时未能完成，请稍后重试 / tip payments could not be completed right now. Please try again shortly."
    }

    private static func tipPayer(_ senderPublicKey: String) -> String {
        let trimmed = senderPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "anonymous" }
        return Digest.short(Data(trimmed.utf8), length: 10)
    }

    private static func tipOrderRequest(from payload: String) -> TipOrderRequest? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 1_024 else { return nil }
        if let decoded = NodeJSON.decode(TipOrderRequest.self, from: Data(trimmed.utf8)) {
            return decoded
        }
        guard !trimmed.hasPrefix("{"), !trimmed.hasPrefix("[") else { return nil }
        return TipOrderRequest(amount: trimmed)
    }

    private static func tipOrderID(from payload: String) -> String? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512 else { return nil }
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["orderId", "orderID", "id", "order"] {
                if let value = object[key] as? String {
                    let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty, clean.count <= 128 { return clean }
                }
            }
            return nil
        }
        return trimmed.count <= 128 ? trimmed : nil
    }

    /// The runtime config the active settings document maps to. Bind overrides
    /// come from the environment so an isolated CLI run can pick its own LAN
    /// port without editing the owner's document; the gateway origin is what a
    /// phone on the same LAN can actually reach.
    static func directChannelRuntimeConfig(
        from document: NodeSettings,
        existing: RuntimeConfig? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> RuntimeConfig {
        let host = environment["POPOPX_DIRECT_CHANNEL_HOST"].flatMap { $0.isEmpty ? nil : $0 }
            ?? existing?.bindHost
            ?? "0.0.0.0"
        let port = environment["POPOPX_DIRECT_CHANNEL_PORT"].flatMap { UInt16($0) }
            ?? existing?.bindPort
            ?? 18_920
        let gateway = DirectChannelWire.normalizeOrigin(environment["POPOPX_DIRECT_CHANNEL_GATEWAY"])
            ?? existing?.gatewayOrigin
            ?? DirectChannelNetwork.gatewayOrigin(port: port)
        let cleanedName = DirectChannelWire.cleanText(document.nodeName, limit: 160)
        let channelName = cleanedName.isEmpty ? existing?.channelName : cleanedName
        return RuntimeConfig(
            mode: document.resolvedVideoChannelDeliveryMode,
            directChannelEnabled: document.isDirectChannelEnabled,
            bindHost: host,
            bindPort: port,
            gatewayOrigin: gateway,
            serviceId: existing?.serviceId,
            channelName: channelName,
            suiteBridgeOrigin: existing?.suiteBridgeOrigin
        )
    }

    /// Starts, stops or rebinds the LAN listener to match the delivery runtime.
    /// Switching to a mode whose direct lane is off closes the socket at once;
    /// switching back reopens it on the same ledger and keys.
    @discardableResult
    private func syncDirectChannelServer(active: Bool, host: String, port: UInt16) async -> String? {
        if !active {
            directChannelServer?.stop()
            return nil
        }
        if let server = directChannelServer, server.isRunning, boundDirectHost == host, boundDirectPort == port {
            return nil
        }
        directChannelServer?.stop()
        let server = DirectVideoChannelServer(service: directVideoChannel!, host: host, port: port)
        directChannelServer = server
        do {
            let bound = try server.start()
            boundDirectHost = host
            boundDirectPort = bound
            await hub.publish(
                .system,
                "直连视频号已监听 \(host):\(bound) / direct video channel listening",
                level: .success,
                payload: ["host": .string(host), "port": .int(Int(bound))]
            )
            return nil
        } catch {
            let failure = Self.channelFailure(error)
            await hub.publish(
                .system,
                "直连视频号监听失败 / direct video channel failed to bind: \(failure)",
                level: .warning,
                payload: ["host": .string(host), "port": .int(Int(port))]
            )
            return "\(failure)"
        }
    }

    private func publishDirectWatermarkedVideo(
        sourceURL: URL,
        channelID: String,
        title: String,
        description: String,
        requestedVideo: String?,
        watermark: DirectChannelWatermarkInfo
    ) async throws -> ChannelControlReport {
        guard let channels else {
            throw ChannelFailure.unavailable("频道服务未装配 / no channel service is assembled")
        }
        return try await channels.publishExternalSource(
            sourceURL: sourceURL,
            channelID: channelID,
            requestedVideo: requestedVideo,
            title: title,
            description: description,
            deleteSource: false,
            watermark: watermark
        )
    }

    /// Applies the settings document's delivery mode and direct switch without
    /// rebuilding the ledger, keys, sessions or the channel service.
    private func applyChannelDelivery(from document: NodeSettings) async {
        guard let runtime = channelDeliveryRuntime else { return }
        let existing = await runtime.currentConfig()
        let config = Self.directChannelRuntimeConfig(from: document, existing: existing)
        let status = await runtime.apply(config)
        _ = await syncDirectChannelServer(
            active: status.directActive,
            host: config.bindHost,
            port: config.bindPort
        )
        await hub.publish(
            .system,
            "视频号投递模式已切换为 \(config.mode.rawValue) / video channel delivery mode \(config.mode.rawValue)",
            level: .notice,
            payload: [
                "mode": .string(config.mode.rawValue),
                "directActive": .bool(status.directActive),
                "suiteBridgeActive": .bool(status.suiteBridgeActive)
            ]
        )
    }

    private func startChannelInvoicePolling() {
        guard channelsInvoicePoller == nil, let service = channels else { return }
        channelsInvoicePoller = Task {
            var lastInvoiceSync = Date.distantPast
            let tick = ChannelLimits.watchedFolderScanIntervalSeconds
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
                guard !Task.isCancelled else { break }
                _ = await service.scanWatchedFolders()
                if let relayCache = self.channelsRelayCache {
                    _ = await relayCache.sweep()
                }
                if Date().timeIntervalSince(lastInvoiceSync)
                    >= ChannelLimits.btcpayInvoicePollIntervalSeconds {
                    lastInvoiceSync = Date()
                    let bound = await service.snapshot().btcpay.map(\.channel)
                    for channel in bound {
                        _ = try? await service.syncInvoices(channel: channel)
                    }
                }
            }
        }
    }

    /// The phone-side card for one published video. The light frame travels
    /// verbatim in `frame`; its fields are re-encoded, never copied by hand.
    private func deliverChannelUpdate(_ frame: ChannelUpdateFrame, channel: ChannelRecord) async {
        let result = CommandResult(
            engine: .creatorPaywallHub,
            ok: true,
            deterministic: true,
            headline: "频道更新 · \(channel.title)",
            body: [
                "频道 / channel: \(channel.id)",
                "视频 / video: \(frame.video)",
                "标题 / title: \(frame.title)",
                "时长 / duration ms: \(frame.durationMs)",
                "访问 / access: \(frame.access)",
                "清单 / manifest sha256: \(frame.manifestSha256)"
            ].joined(separator: "\n"),
            metrics: [
                "frame": Self.decodedJSON(Self.encodedJSON(frame)),
                "channel": .string(channel.id),
                "video": .string(frame.video),
                "access": .string(frame.access)
            ],
            cardLabel: "POPOPX 频道更新 / Channel update"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: "channels")
        await hub.publish(
            .system,
            delivered
                ? "频道更新已转给手机 / channel update delivered"
                : "频道更新待回传 / channel update queued in outbox",
            level: .notice,
            payload: [
                "channel": .string(channel.id),
                "video": .string(frame.video),
                "delivered": .bool(delivered)
            ]
        )
    }

    /// The E2E key grant for one tipped or subscribing follower: sealed
    /// content keys, a signed membership term and the reference that unlocked
    /// them. Envelopes are ciphertext for that follower alone; the node never
    /// ships a content key in the clear.
    private func deliverChannelKeyGrant(_ grant: ChannelKeyGrant) async {
        let result = CommandResult(
            engine: .creatorPaywallHub,
            ok: true,
            deterministic: true,
            headline: "频道密钥下发 · \(grant.channel)",
            body: [
                "频道 / channel: \(grant.channel)",
                "粉丝指纹 / subscriber: \(MeshCrypto.fingerprint(publicKeyBase64URL: grant.subscriber))",
                "会员至 / member until: \(grant.memberUntil)",
                "来源 / source: \(grant.source)",
                "凭据 / reference: \(grant.reference)",
                "密钥封套 / envelopes: \(grant.envelopes.count)"
            ].joined(separator: "\n"),
            metrics: [
                "grant": Self.decodedJSON(Self.encodedJSON(grant)),
                "channel": .string(grant.channel),
                "source": .string(grant.source),
                "reference": .string(grant.reference),
                "envelopes": .int(grant.envelopes.count)
            ],
            cardLabel: "POPOPX 频道密钥下发 / Channel key grant"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: "channels")
        await hub.publish(
            .system,
            delivered
                ? "频道密钥已转给粉丝 / channel key grant delivered"
                : "频道密钥待回传 / channel key grant queued in outbox",
            level: .notice,
            payload: [
                "channel": .string(grant.channel),
                "source": .string(grant.source),
                "delivered": .bool(delivered)
            ]
        )
    }

    // MARK: NodeConsoleFacade — POPOPX Channels

    /// Every channel answer below comes from the one service assembled at
    /// start(). A facade without it answers `.unavailable` (503); the snapshot
    /// says `available: false` rather than listing invented channels.
    public func channelsSnapshot() async -> ChannelOwnerSnapshot {
        guard let channels else { return ChannelOwnerSnapshot() }
        return await channels.snapshot()
    }

    public func channelControl(_ request: ChannelControlRequest) async -> Result<ChannelControlReport, ChannelFailure> {
        guard let channels else {
            return .failure(.unavailable("本节点未装配频道服务 / no channel service is assembled"))
        }
        do {
            return .success(try await channels.control(request))
        } catch {
            return .failure(Self.channelFailure(error))
        }
    }

    public func channelFeed(channel: String) async -> Result<[ChannelUpdateFrame], ChannelFailure> {
        guard let channels else {
            return .failure(.unavailable("本节点未装配频道服务 / no channel service is assembled"))
        }
        do {
            return .success(try await channels.feed(channel: channel))
        } catch {
            return .failure(Self.channelFailure(error))
        }
    }

    public func channelLinkQR(link: String, pixelSize: Int) async -> QRAsset? {
        guard let channels else { return nil }
        return await channels.linkQR(link: link, pixelSize: pixelSize)
    }

    public func channelCoordination(channel: String, video: String) async -> Result<ChannelCoordination, ChannelFailure> {
        guard let channels else {
            return .failure(.unavailable("本节点未装配频道服务 / no channel service is assembled"))
        }
        do {
            return .success(try await channels.coordination(channel: channel, video: video))
        } catch {
            return .failure(Self.channelFailure(error))
        }
    }

    public func channelSegment(channel: String, video: String, name: String,
                               rangeHeader: String?, token: String?) async -> Result<ChannelSegmentAsset, ChannelFailure> {
        guard let channels else {
            return .failure(.unavailable("本节点未装配频道服务 / no channel service is assembled"))
        }
        do {
            return .success(try await channels.segment(
                channel: channel, video: video, name: name,
                rangeHeader: rangeHeader, token: token
            ))
        } catch {
            return .failure(Self.channelFailure(error))
        }
    }

    public func channelCover(channel: String, video: String) async -> Result<ChannelSegmentAsset, ChannelFailure> {
        guard let channels else {
            return .failure(.unavailable("本节点未装配频道服务 / no channel service is assembled"))
        }
        do {
            return .success(try await channels.cover(channel: channel, video: video))
        } catch {
            return .failure(Self.channelFailure(error))
        }
    }

    public func channelReceipt(_ text: String, channel: String,
                               subscriberKey: String) async -> Result<ChannelReceiptOutcome, ChannelFailure> {
        guard let channels else {
            return .failure(.unavailable("本节点未装配频道服务 / no channel service is assembled"))
        }
        do {
            return .success(try await channels.redeemReceipt(
                text, channel: channel, subscriberKey: subscriberKey
            ))
        } catch {
            return .failure(Self.channelFailure(error))
        }
    }

    public func channelProof(_ proof: ChannelProofRequest) async -> Result<ChannelProofOutcome, ChannelFailure> {
        guard let channels else {
            return .failure(.unavailable("本节点未装配频道服务 / no channel service is assembled"))
        }
        do {
            return .success(try await channels.submitProof(proof))
        } catch {
            return .failure(Self.channelFailure(error))
        }
    }

    public func channelBTCPay(_ request: ChannelBTCPayRequest) async -> Result<ChannelBTCPayOutcome, ChannelFailure> {
        guard let channels else {
            return .failure(.unavailable("本节点未装配频道服务 / no channel service is assembled"))
        }
        do {
            return .success(try await channels.btcpay(request))
        } catch {
            return .failure(Self.channelFailure(error))
        }
    }

    // MARK: NodeConsoleFacade — Self-Hosted Tip Gateway

    public func tippingSnapshot() async -> TipGatewaySnapshot {
        guard let tipGateway else { return TipGatewaySnapshot() }
        return await tipGateway.snapshot()
    }

    public func tippingControl(
        _ request: TipGatewayControlRequest
    ) async -> Result<TipGatewayControlReport, ChannelFailure> {
        guard let tipGateway else {
            return .failure(.unavailable("打赏收款服务暂时不可用，请稍后重试 / tip payments are temporarily unavailable. Please try again shortly."))
        }
        do {
            return .success(try await tipGateway.control(request))
        } catch let failure as TipGatewayFailure {
            return .failure(failure.channelFailure)
        } catch {
            return .failure(.failed("打赏收款操作暂时未能完成，请稍后重试 / tip payments could not be completed right now. Please try again shortly."))
        }
    }

    /// Console control plane for the native direct video channel: status,
    /// invites (with a scannable QR), watermark approval, publication, video
    /// and session management, plus the three-way delivery hot switch. Every
    /// verb returns the same report shape so the browser, the menu bar and
    /// the standalone CLI read one truth.
    public func directChannelControl(
        _ request: DirectChannelControlRequest
    ) async -> Result<DirectChannelControlReport, ChannelFailure> {
        guard let direct = directVideoChannel else {
            return .failure(.unavailable("本地直连视频号未装配 / no direct video channel is assembled"))
        }
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        do {
            switch verb {
            case "status":
                let report = await enrichedDirectReport(await direct.status(), verb: "status")
                return .success(report)
            case "invite", "invite_create", "create_invite":
                let config = await channelDeliveryRuntime?.currentConfig()
                let gateway = request.gatewayOrigin ?? config?.gatewayOrigin
                let report = try await direct.createInvite(
                    singleUse: request.singleUse ?? false,
                    ttlSeconds: request.expiresInSeconds,
                    label: request.label ?? request.title ?? "",
                    gatewayOrigin: gateway
                )
                return .success(await enrichedDirectReport(report, verb: "invite_create", includeQR: true, pixelSize: request.pixelSize ?? 512))
            case "invites", "list_invites":
                return .success(await enrichedDirectReport(try await direct.listInvites(), verb: "invites"))
            case "revoke_invite":
                let id = request.inviteId ?? request.video ?? ""
                return .success(await enrichedDirectReport(try await direct.revokeInvite(id: id), verb: "revoke_invite"))
            case "revoke_sessions", "revoke_sessions_all":
                if request.channel?.lowercased() == "suite" {
                    await channelDeliveryRuntime?.revokeSuiteBridgeTokens()
                    let base = await direct.status()
                    return .success(await enrichedDirectReport(base, verb: "revoke_sessions"))
                }
                return .success(await enrichedDirectReport(try await direct.revokeAllSessions(), verb: "revoke_sessions"))
            case "videos", "list_videos":
                return .success(await enrichedDirectReport(try await direct.listVideos(), verb: "videos"))
            case "remove_video", "video_remove":
                guard let videoID = request.video else {
                    throw ChannelFailure.invalid("video id is required")
                }
                return .success(await enrichedDirectReport(try await direct.removeVideo(videoID: videoID), verb: "remove_video"))
            case "set_display_name", "display_name":
                let name = request.title ?? request.label ?? request.detail ?? ""
                return .success(await enrichedDirectReport(try await direct.setDisplayName(name), verb: "set_display_name"))
            case "set_mode", "mode", "set_video_channel_delivery_mode":
                guard let mode = request.mode else {
                    throw ChannelFailure.invalid("mode is required (directOnly, suiteBridgeOnly or dualHybrid)")
                }
                var document = await settings.current()
                if document.resolvedVideoChannelDeliveryMode != mode {
                    document = document.withVideoChannelDeliveryMode(mode)
                    _ = await updateSettings(document)
                }
                return .success(await enrichedDirectReport(await direct.status(), verb: "set_mode"))
            case "set_direct_enabled", "direct_enabled":
                guard let enabled = request.directChannelEnabled else {
                    throw ChannelFailure.invalid("directChannelEnabled is required")
                }
                var document = await settings.current()
                if document.isDirectChannelEnabled != enabled {
                    document = document.withDirectChannelEnabled(enabled)
                    _ = await updateSettings(document)
                }
                return .success(await enrichedDirectReport(await direct.status(), verb: "set_direct_enabled"))
            case "issue_suite_token", "suite_bridge_token":
                guard let runtime = channelDeliveryRuntime else {
                    throw ChannelFailure.unavailable("delivery runtime is not assembled")
                }
                guard let token = await runtime.issueSuiteBridgeToken(ttlSeconds: request.expiresInSeconds) else {
                    throw ChannelFailure.refused("Service Suite bridge lane is not active in this mode")
                }
                var report = await enrichedDirectReport(await direct.status(), verb: "issue_suite_token")
                report.token = token
                report.detail = "suite bridge token issued; direct tickets remain isolated"
                return .success(report)
            case "revoke_suite_tokens":
                guard let runtime = channelDeliveryRuntime else {
                    throw ChannelFailure.unavailable("delivery runtime is not assembled")
                }
                await runtime.revokeSuiteBridgeTokens()
                return .success(await enrichedDirectReport(await direct.status(), verb: "revoke_suite_tokens"))
            case "publish", "publish_external":
                guard let channels else {
                    throw ChannelFailure.unavailable("频道服务未装配 / no channel service is assembled")
                }
                let rawSource = request.source ?? request.detail ?? ""
                guard !rawSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ChannelFailure.invalid("publish needs a source file path")
                }
                let sourceURL = URL(fileURLWithPath: (rawSource as NSString).expandingTildeInPath).standardizedFileURL
                let channelID = request.channelId ?? request.channel ?? "direct"
                let title = request.title ?? sourceURL.deletingPathExtension().lastPathComponent
                let outcome = try await channels.publishExternalSource(
                    sourceURL: sourceURL,
                    channelID: channelID,
                    requestedVideo: request.video,
                    title: title,
                    description: request.description ?? "",
                    deleteSource: false,
                    watermark: nil
                )
                var report = await enrichedDirectReport(await direct.status(), verb: "publish_external")
                report.ok = outcome.ok
                report.detail = outcome.detail
                report.videoId = outcome.video ?? request.video
                report.manifestDigest = outcome.manifestDigest
                return .success(report)
            case "watermark_request":
                guard let workflow = directChannelWorkflow else {
                    throw ChannelFailure.unavailable("watermark workflow is not assembled")
                }
                let rawSource = request.source ?? ""
                let output = try await workflow.requestEmbed(
                    inputPath: rawSource,
                    queueID: request.queueId ?? 0,
                    queueName: request.queueName,
                    channelID: request.channelId ?? request.channel ?? "direct",
                    title: request.title ?? "",
                    description: request.description ?? "",
                    requestedVideoID: request.video
                )
                return .success(await enrichedDirectReport(output, verb: "watermark_request"))
            case "watermark_approve":
                guard let workflow = directChannelWorkflow else {
                    throw ChannelFailure.unavailable("watermark workflow is not assembled")
                }
                let output = try await workflow.approve(approvalId: request.approvalId ?? "")
                return .success(await enrichedDirectReport(output, verb: "watermark_approve"))
            case "watermark_reject":
                guard let workflow = directChannelWorkflow else {
                    throw ChannelFailure.unavailable("watermark workflow is not assembled")
                }
                let output = try await workflow.reject(approvalId: request.approvalId ?? "")
                return .success(await enrichedDirectReport(output, verb: "watermark_reject"))
            case "watermark_publish":
                guard let workflow = directChannelWorkflow else {
                    throw ChannelFailure.unavailable("watermark workflow is not assembled")
                }
                let output = try await workflow.publishApproved(approvalId: request.approvalId ?? "")
                return .success(await enrichedDirectReport(output, verb: "watermark_publish"))
            case "pending_approvals", "watermark_pending":
                var base = await direct.status()
                base.verb = "pending_approvals"
                return .success(await enrichedDirectReport(base, verb: "pending_approvals"))
            default:
                throw ChannelFailure.invalid("unknown direct channel verb: \(verb)")
            }
        } catch {
            return .failure(Self.channelFailure(error))
        }
    }

    private func enrichedDirectReport(
        _ base: DirectChannelControlReport,
        verb: String? = nil,
        includeQR: Bool = false,
        pixelSize: Int = 512
    ) async -> DirectChannelControlReport {
        var report = base
        if let verb { report.verb = verb }
        if let runtime = channelDeliveryRuntime {
            let status = await runtime.status()
            report.mode = status.mode
            report.directActive = status.directActive
            report.suiteBridgeActive = status.suiteBridgeActive
            report.bindHost = status.bindHost
            report.bindPort = status.bindPort
            if report.gatewayOrigin == nil { report.gatewayOrigin = status.gatewayOrigin }
            if report.serviceId == nil { report.serviceId = status.serviceId }
            report.suiteBridgeTokenCount = status.suiteBridgeTokenCount
            if report.enabled == nil { report.enabled = status.directEnabled }
        }
        if let workflow = directChannelWorkflow {
            report.pendingApprovals = await workflow.pendingApprovals()
            report.pendingCount = await workflow.pendingCount()
        }
        if includeQR, let link = report.link, report.qrPngBase64 == nil {
            report.qrPngBase64 = DirectVideoChannelService.renderQR(link: link, pixelSize: pixelSize)?.png.base64EncodedString()
        }
        if report.identity == nil {
            report.identity = try? await directVideoChannel?.identity()
        }
        return report
    }

    /// `ChannelFailure` already carries its class and status; anything else a
    /// throw could carry is this node's own failure, answered as `.failed`.
    /// Paths never cross this boundary — the taxonomy's description is
    /// path-free by construction.
    static func channelFailure(_ error: Error) -> ChannelFailure {
        if let failure = error as? ChannelFailure { return failure }
        return .failed("\(error)")
    }

    /// The outbound approval card. It names the platform, conversation and exact
    /// body, and carries the receipt this node minted; the phone returns the two
    /// command lines verbatim, and the gate refuses anything else.
    private func deliverExternalIMApproval(ticket: OneShotApprovalTicket, proposal: ExternalIMProposal) async {
        let approve = "\(ExternalIMPolicy.phoneServiceID)::approve::{\"id\":\"\(proposal.approvalID)\",\"receipt\":\"\(ticket.receipt)\"}"
        let reject = "\(ExternalIMPolicy.phoneServiceID)::reject::{\"id\":\"\(proposal.approvalID)\",\"receipt\":\"\(ticket.receipt)\"}"
        let card = ExternalIMApprovalCard(
            platform: proposal.platform,
            conversation: proposal.conversation,
            body: proposal.text,
            approvalID: proposal.approvalID,
            receipt: ticket.receipt,
            digest: proposal.digest,
            title: proposal.title,
            detail: proposal.detail,
            createdAt: proposal.createdAt,
            expiresAt: ticket.card.expiresAt,
            approveCommand: approve,
            rejectCommand: reject
        )
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            deterministic: true,
            headline: "外部 IM 待批准 · \(proposal.platform)",
            body: [
                "平台 / platform: \(proposal.platform)",
                "会话 / conversation: \(proposal.conversation)",
                "正文 / body: \(proposal.text)",
                "摘要 / digest: \(proposal.digest)",
                "到期 / expires: \(PrivacyStamp.iso(ticket.card.expiresAt))",
                "批准 / approve: \(approve)",
                "拒绝 / reject: \(reject)"
            ].joined(separator: "\n"),
            metrics: [
                "frame": Self.decodedJSON(Self.encodedJSON(card)),
                "id": .string(proposal.approvalID),
                "receipt": .string(ticket.receipt),
                "platform": .string(proposal.platform),
                "conversation": .string(proposal.conversation),
                "expiresAt": .string(PrivacyStamp.iso(ticket.card.expiresAt))
            ],
            cardLabel: "POPOPX 外发审批 / Send approval"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: ExternalIMPolicy.phoneServiceID)
        await hub.publish(
            .system,
            delivered
                ? "外发审批卡已推送手机 / send approval delivered"
                : "外发审批卡待回传 / send approval queued in outbox",
            level: .warning,
            payload: [
                "platform": .string(proposal.platform),
                "id": .string(proposal.approvalID),
                "delivered": .bool(delivered)
            ]
        )
    }

    private struct ExternalIMPhonePayload: Decodable {
        var platform: String?
        var conversation: String?
        var text: String?
        var id: String?
        var receipt: String?
    }

    /// `im::status` is a read; `send`, `approve`, `reject` and `revoke` are
    /// writes and need the paired sender's signature. `send` never sends — it
    /// mints the card — and the decision verbs carry the receipt the card held.
    private func handleExternalIMCommand(_ command: NodeCommand, source: String) async -> CommandResult {
        let label = "POPOPX 外部 IM / External IM"
        func fail(_ message: String) -> CommandResult {
            CommandResult(commandID: command.id, engine: .shadowCos, ok: false, headline: message, cardLabel: label)
        }
        guard let bridge = externalIM else {
            return fail("外部 IM 桥接未装配 / the external IM bridge is not assembled")
        }
        let action = command.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !["send", "approve", "reject", "revoke"].contains(action) || command.authenticated else {
            return fail("未签名指令已拒绝 / unsigned IM actions are refused")
        }
        let payload = NodeJSON.decode(ExternalIMPhonePayload.self, from: Data(command.payload.utf8))
            ?? ExternalIMPhonePayload()
        func platform(_ raw: String?) -> ExternalIMPlatform? {
            guard let raw else { return nil }
            return ExternalIMPlatform(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        switch action {
        case "status":
            let snapshot = await bridge.snapshot()
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: true, deterministic: true,
                headline: "外部 IM · \(snapshot.enabledCount) 个平台开启 / platform(s) on",
                body: snapshot.detail,
                metrics: [
                    "enabled": .int(snapshot.enabledCount),
                    "pending": .int(snapshot.pendingCount),
                    "inbound": .int(snapshot.inboundCount),
                    "source": .string(source)
                ],
                cardLabel: label
            )
        case "send":
            guard let platform = platform(payload.platform), let text = payload.text, !text.isEmpty else {
                return fail("缺少平台或正文 / platform and body are required")
            }
            let current = await settings.current()
            let conversation = payload.conversation
                ?? current.externalIMConfig.config(for: platform).defaultConversation
            switch await bridge.proposeSend(platform: platform, conversation: conversation, text: text) {
            case let .pending(ticket, proposal):
                await deliverExternalIMApproval(ticket: ticket, proposal: proposal)
                return CommandResult(
                    commandID: command.id, engine: .shadowCos, ok: true, deterministic: true,
                    headline: "外发待批准 / the send awaits approval",
                    body: "平台 / platform: \(proposal.platform)\n会话 / conversation: \(proposal.conversation)\n来源 / source: \(source)",
                    metrics: [
                        "id": .string(proposal.approvalID),
                        "platform": .string(proposal.platform),
                        "conversation": .string(proposal.conversation),
                        "pending": .bool(true)
                    ],
                    cardLabel: label
                )
            case let .refused(reason):
                return fail(reason)
            case let .sent(messageID):
                return fail("提案已存在但已发送 / the proposal was already sent: \(messageID)")
            case .rejected:
                return fail("提案已被拒绝 / the proposal was rejected")
            }
        case "approve", "reject":
            guard let id = payload.id, let receipt = payload.receipt, !receipt.isEmpty else {
                return fail("缺少审批 ID 或回执 / approval id and receipt are required")
            }
            let outcome = action == "approve"
                ? await bridge.approve(approvalID: id, receipt: receipt)
                : await bridge.reject(approvalID: id, receipt: receipt)
            switch outcome {
            case let .sent(messageID):
                return CommandResult(
                    commandID: command.id, engine: .shadowCos, ok: true, deterministic: true,
                    headline: "外发已发送一次 / the message was sent once",
                    body: "平台消息 ID / platform message id: \(messageID)\n回执已消费，重放将被拒绝 / the receipt is consumed; a replay is refused",
                    metrics: ["id": .string(id), "messageId": .string(messageID), "sent": .bool(true)],
                    cardLabel: label
                )
            case .rejected:
                return CommandResult(
                    commandID: command.id, engine: .shadowCos, ok: true, deterministic: true,
                    headline: "外发已拒绝 / the send was rejected",
                    metrics: ["id": .string(id), "rejected": .bool(true)],
                    cardLabel: label
                )
            case let .refused(reason):
                return fail(reason)
            case .pending:
                return fail("审批仍未完成 / the approval is still pending")
            }
        case "revoke":
            guard let platform = platform(payload.platform) else {
                return fail("缺少平台 / platform is required")
            }
            let current = await settings.current()
            var config = current.externalIMConfig.normalised
            var platformConfig = config.config(for: platform)
            platformConfig.enabled = false
            config.setConfig(platformConfig, for: platform)
            let stored = await settings.apply(current.withExternalIM(config))
            await configureExternalIM(from: stored)
            await refreshDeviceRegistry(from: stored, publish: true)
            await hub.publish(
                .settings,
                "外部 IM 平台已断开 / external IM platform disconnected",
                level: .notice,
                payload: ["platform": .string(platform.rawValue), "enabled": .bool(false)]
            )
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: true, deterministic: true,
                headline: "已断开 \(platform.displayName) / disconnected",
                body: "该平台的待批外发已作废；重新开启需要重新点击开关 / its pending sends were voided; turning it back on needs the switch again\n来源 / source: \(source)",
                metrics: ["platform": .string(platform.rawValue), "enabled": .bool(false)],
                cardLabel: label
            )
        default:
            return fail("未知外部 IM 操作 / unknown IM action: \(action)")
        }
    }

    private func deliverComputeReceipt(_ receipt: ComputeErasureReceipt) async {
        let result = CommandResult(
            engine: .shadowCos,
            ok: receipt.removed,
            deterministic: true,
            headline: receipt.removed
                ? "计算工作区已抹除 / workspace erased"
                : "计算工作区未抹除 / workspace not erased",
            body: [
                "任务 / task: \(receipt.taskID)",
                "模式 / mode: \(receipt.mode.rawValue)",
                "文件 / files: \(receipt.files) · \(receipt.bytes) B",
                "摘要 / digest: \(receipt.digest)",
                "回执 / receipt: \(receipt.receipt)"
            ].joined(separator: "\n"),
            metrics: [
                "taskId": .string(receipt.taskID),
                "mode": .string(receipt.mode.rawValue),
                "removed": .bool(receipt.removed),
                "digest": .string(receipt.digest)
            ],
            cardLabel: "POPOPX 计算执行 / Compute"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: "compute")
        await hub.publish(
            .system,
            delivered ? "计算回执已回传 / compute receipt delivered" : "计算回执待回传 / queued in outbox",
            level: receipt.removed ? .notice : .warning,
            payload: ["taskId": .string(receipt.taskID), "delivered": .bool(delivered)]
        )
    }

    // MARK: Device & capability governance

    /// The sink only exists to give the publisher a `Sendable` value: the console
    /// is an actor. Sealed files ride as `CommandResult.artifacts` — the existing
    /// SMP file-frame path — while the card carries key and nonce, so the blob and
    /// the key still travel on two different planes.
    private struct GovernanceDeliverableSink: DeliverableFrameSink {
        let console: NodeConsole

        func deliverResultFrame(_ frame: AgentTaskResultFrame, attachments: [DeliverableAttachment]) async {
            await console.deliverDeliverableResult(frame, attachments: attachments)
        }

        func deliverCleanupFrame(_ frame: AgentTaskCleanupFrame) async {
            await console.deliverDeliverableCleanup(frame)
        }
    }

    /// Payload of one `governance::<action>::{…}` command. A struct rather than
    /// ad-hoc JSON reads because the app target cannot see the library's internal
    /// `JSONValue` accessors, and a typed decode rejects the shapes that matter.
    private struct GovernancePhonePayload: Decodable {
        var device: String?
        var capability: String?
        var permission: String?
        var id: String?
        var receipt: String?
        var domain: String?
        var fileRoots: [String]?
        var commandPrefixes: [String]?
        var networkDomains: [String]?
        /// `revoke_cameras`: the camera names to remove; absent/empty means all.
        var cameras: [String]?
    }

    /// `schedule::approve` / `schedule::reject`: the id names the session and
    /// the receipt names the approval. Both are required.
    private struct SchedulePhonePayload: Decodable {
        var id: String?
        var negotiationId: String?
        var receipt: String?
    }

    /// Built once at `start()`. All gates share one HMAC key file (the receipt is
    /// domain-bound by its `kind`), and each has its own notifier so a card pushed
    /// for a file-scope approval cannot be replayed against a device capability.
    private func configureGovernance(from settings: NodeSettings) async {
        // The sentinel's gate is handed to the engine even while the engine is
        // switched off: installing it is wiring, not authorization — the engine
        // still checks its own switch on every trigger.
        if sentinelGate == nil {
            let signer = OneShotApprovalSigner.loadOrCreate(at: AppPaths.oneShotApprovalKeyFile)
            let gate = OneShotApprovalGate(signer: signer, notify: { [weak self] ticket in
                await self?.deliverGovernanceCard(ticket, domain: "sentinel")
            })
            sentinelGate = gate
            await engines.attachSentinelApprovalGate(gate)
        }
        if executionGate == nil {
            let signer = OneShotApprovalSigner.loadOrCreate(at: AppPaths.oneShotApprovalKeyFile)
            let gate = OneShotApprovalGate(signer: signer, notify: { [weak self] ticket in
                await self?.deliverGovernanceCard(ticket, domain: "execution")
            })
            executionGate = gate
            await executionCoordinator?.attachApprovalGate(gate)
        } else if let gate = executionGate, let coordinator = executionCoordinator {
            await coordinator.attachApprovalGate(gate)
        }
        if deviceRegistry == nil {
            let signer = OneShotApprovalSigner.loadOrCreate(at: AppPaths.oneShotApprovalKeyFile)
            let deviceGate = OneShotApprovalGate(signer: signer, notify: { [weak self] ticket in
                await self?.deliverGovernanceCard(ticket, domain: "device")
            })
            let resourceGate = OneShotApprovalGate(signer: signer, notify: { [weak self] ticket in
                await self?.deliverGovernanceCard(ticket, domain: "policy")
            })
            self.deviceGate = deviceGate
            self.resourceGate = resourceGate
            deviceRegistry = DeviceCapabilityRegistry(
                gate: deviceGate,
                overridesURL: AppPaths.deviceRegistryFile
            )
            resourcePolicy = ResourcePolicyCenter(
                gate: resourceGate,
                workspaceRoot: AppPaths.computeWorkspaces.path,
                configURL: AppPaths.resourcePolicyFile
            )
        }
        await refreshDeviceRegistry(from: settings, publish: false)
    }

    /// Recomposes the five sources into one directory. The composer is pure, so a
    /// bridge switched off during a save simply stops appearing — nothing has to
    /// remember to deregister it.
    private func refreshDeviceRegistry(from settings: NodeSettings, publish: Bool) async {
        guard let registry = deviceRegistry else { return }
        let facts = await governanceFacts(from: settings)
        await registry.apply(DeviceRegistryComposer.compose(facts))
        await syncCctvDenials()
        await syncIMDenials()
        guard publish else { return }
        let frame = await registry.summaryFrame()
        let encoded = Self.encodedJSON(frame)
        // The dedup key is the content fingerprint — ids, connections and
        // permissions — not the encoded frame, because the frame also carries a
        // timestamp and a byte comparison against it can never hit. An unchanged
        // directory must not re-push a discover card every poll.
        let fingerprint = frame.contentFingerprint
        guard fingerprint != lastCapabilitySummary else { return }
        lastCapabilitySummary = fingerprint
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            deterministic: true,
            headline: "能力目录 · \(frame.devices.count) 个设备 / capability directory",
            metrics: [
                "frame": Self.decodedJSON(encoded),
                "devices": .int(frame.devices.count)
            ],
            cardLabel: "POPOPX 能力目录 / Capabilities"
        )
        // The paired phone's discover stream is the consumer. The frame carries ids,
        // status and policy only — no label, host, path or credential — so it may
        // cross the session as-is.
        _ = await signaling.deliver(result, to: "discover")
    }

    private func governanceFacts(from settings: NodeSettings) async -> DeviceRegistryFacts {
        let hubs = settings.hubs.normalised
        let bridges = settings.bridges.normalised
        let smartHome = await privacy?.smartHome.status()
        let mcpFacts: [DeviceMCPServerFact]
        if let bridge = privacy?.mcp {
            mcpFacts = await bridge.serverCards().map {
                DeviceMCPServerFact(
                    id: $0.id,
                    label: $0.label,
                    enabled: $0.enabled,
                    connected: $0.connected,
                    toolCount: $0.toolCount,
                    mutatingCount: $0.mutatingCount
                )
            }
        } else {
            let servers = await hubRegistry.servers
            mcpFacts = servers.map {
                DeviceMCPServerFact(
                    id: $0.id,
                    label: $0.displayName,
                    enabled: false,
                    connected: false,
                    toolCount: $0.allowedTools.count
                )
            }
        }
        let cctvState = await cctvql?.currentState
        let imSnapshot = await externalIM?.snapshot()
        let imConnected = imSnapshot?.platforms.contains { $0.enabled && $0.inboundReady } ?? false
        return DeviceRegistryFacts(
            computeReady: settings.computeConfig.enabled && compute != nil,
            computeDetail: settings.computeConfig.enabled
                ? "0700 任务工作区，按留存策略清除 / 0700 task workspace, erased by the retention policy"
                : "计算卡已关闭 / the compute card is off",
            homeEnabled: hubs.allowSmartHomeBridge,
            homeReachable: smartHome?.homeAssistantReachable ?? false,
            mqttConfigured: smartHome?.brokerConfigured ?? false,
            mqttConnected: smartHome?.brokerConnected ?? false,
            calendarConfigured: bridges.allowCalendarAccess || !hubs.calDav.usableServers.isEmpty,
            calendarState: "",
            calendarServerCount: hubs.calDav.usableServers.count,
            cctvEnabled: settings.cctvqlConfig.enabled,
            cctvConnected: cctvState?.registered ?? false,
            cctvCameraCount: settings.cctvqlConfig.normalised.cameras.count,
            imEnabled: settings.externalIMConfig.isEnabled,
            imConnected: imConnected,
            imPlatformCount: imSnapshot?.enabledCount ?? 0,
            mcpServers: mcpFacts
        )
    }

    /// One card per approval, carrying the receipt this node minted. The phone
    /// returns it in `governance::approve`; without it the gate refuses, so a
    /// stolen id is not an authorization.
    private func deliverGovernanceCard(_ ticket: OneShotApprovalTicket, domain: String) async {
        let card = ticket.card
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            deterministic: true,
            headline: "一次性审批 · \(card.title)",
            body: [
                "领域 / domain: \(domain)",
                "能力 / kind: \(card.kind)",
                "目标 / target: \(card.target)",
                "摘要 / digest: \(card.digest)",
                "到期 / expires: \(PrivacyStamp.iso(card.expiresAt))",
                "批准 / approve: governance::approve::{\"id\":\"\(card.id)\",\"receipt\":\"\(ticket.receipt)\",\"domain\":\"\(domain)\"}",
                "拒绝 / reject: governance::reject::{\"id\":\"\(card.id)\",\"receipt\":\"\(ticket.receipt)\",\"domain\":\"\(domain)\"}"
            ].joined(separator: "\n"),
            metrics: [
                "id": .string(card.id),
                "receipt": .string(ticket.receipt),
                "kind": .string(card.kind),
                "target": .string(card.target),
                "domain": .string(domain),
                "expiresAt": .string(PrivacyStamp.iso(card.expiresAt))
            ],
            cardLabel: "POPOPX 能力审批 / Approval"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: "governance")
        await hub.publish(
            .system,
            delivered ? "一次性审批卡已推送手机 / approval card delivered" : "一次性审批卡待回传 / approval card queued in outbox",
            level: .warning,
            payload: [
                "domain": .string(domain),
                "kind": .string(card.kind),
                "delivered": .bool(delivered)
            ]
        )
    }

    /// The `popopx.agent.task.v1` result frame, shipped as a card plus one file
    /// frame per sealed attachment.
    private func deliverDeliverableResult(_ frame: AgentTaskResultFrame, attachments: [DeliverableAttachment]) async {
        let totalBytes = frame.deliverables.reduce(0) { $0 + $1.bytes }
        var lines = [
            "任务 / task: \(frame.taskID)",
            "状态 / status: \(frame.status)",
            "留存 / retention: \(frame.retention)"
        ]
        for artifact in frame.deliverables {
            lines.append("交付 / deliver: \(artifact.name) · \(artifact.bytes) B · SHA-256 \(artifact.sha256)")
        }
        for instruction in frame.delivery {
            lines.append(
                "解密 / decrypt: \(instruction.name) · \(instruction.algorithm) · key \(instruction.key) · nonce \(instruction.nonce) · 明文 SHA-256 \(instruction.plaintextSHA256)"
            )
        }
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            deterministic: true,
            headline: "交付物已就绪 · \(frame.deliverables.count) 个文件 / deliverables ready",
            body: lines.joined(separator: "\n"),
            artifacts: attachments.map(\.path),
            metrics: [
                "frame": Self.decodedJSON(Self.encodedJSON(frame)),
                "taskId": .string(frame.taskID),
                "artifacts": .int(frame.deliverables.count),
                "bytes": .int(totalBytes),
                "zeroRetention": .bool(frame.zeroRetention)
            ],
            cardLabel: "POPOPX 交付 / Deliverables"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: "compute")
        await hub.publish(
            .system,
            delivered
                ? "交付物已回传手机 · \(frame.deliverables.count) 个文件 / deliverables delivered"
                : "交付物待回传 / deliverables queued in outbox",
            level: delivered ? .success : .warning,
            payload: [
                "taskId": .string(frame.taskID),
                "artifacts": .int(frame.deliverables.count),
                "bytes": .int(totalBytes),
                "delivered": .bool(delivered)
            ]
        )
    }

    private func deliverDeliverableCleanup(_ frame: AgentTaskCleanupFrame) async {
        let result = CommandResult(
            engine: .shadowCos,
            ok: frame.erased,
            deterministic: true,
            headline: frame.erased
                ? "零留存抹除完成 / zero-retention erase complete"
                : "零留存抹除未完成 / zero-retention erase incomplete",
            body: [
                "任务 / task: \(frame.taskID)",
                "模式 / mode: \(frame.mode)",
                "文件 / files: \(frame.files) · \(frame.bytes) B",
                "摘要 / digest: \(frame.digest)",
                "方法 / method: \(frame.method)",
                "回执 / receipt: \(frame.receipt)",
                "说明 / detail: \(frame.detail)"
            ].joined(separator: "\n"),
            metrics: [
                "frame": Self.decodedJSON(Self.encodedJSON(frame)),
                "taskId": .string(frame.taskID),
                "erased": .bool(frame.erased),
                "digest": .string(frame.digest),
                "receipt": .string(frame.receipt)
            ],
            cardLabel: "POPOPX 零留存回执 / Zero retention"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: "compute")
        await hub.publish(
            .system,
            delivered ? "零留存回执已回传 / cleanup receipt delivered" : "零留存回执待回传 / cleanup receipt queued",
            level: frame.erased ? .notice : .warning,
            payload: ["taskId": .string(frame.taskID), "delivered": .bool(delivered)]
        )
    }

    private static func encodedJSON<T: Encodable>(_ value: T) -> String {
        guard let data = NodeJSON.encodeLine(value) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func decodedJSON(_ text: String) -> JSONValue {
        (try? NodeJSON.decoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .null
    }

    // MARK: Governance control

    public func deviceRegistryControl(_ request: DeviceRegistryControlRequest) async -> DeviceRegistryControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let registry = deviceRegistry, let gate = deviceGate else {
            return DeviceRegistryControlReport(
                ok: false, verb: verb, outcome: "unavailable",
                detail: "能力目录尚未装配 / the device registry is not assembled",
                registry: .disabled
            )
        }
        func report(ok: Bool, outcome: String, detail: String, snapshot: DeviceRegistrySnapshot) -> DeviceRegistryControlReport {
            DeviceRegistryControlReport(ok: ok, verb: verb, outcome: outcome, detail: detail, registry: snapshot)
        }
        switch verb {
        case "refresh":
            await refreshDeviceRegistry(from: await settings.current(), publish: true)
            let snapshot = await registry.snapshot()
            return report(ok: true, outcome: "refreshed", detail: "已重算五个来源 / recomposed all five sources", snapshot: snapshot)
        case "permission":
            guard let deviceID = request.deviceID, let capability = request.capability,
                  let raw = request.permission, let permission = DeviceCapabilityPermission(rawValue: raw) else {
                return report(ok: false, outcome: "invalid", detail: "缺少设备、能力或权限 / device, capability and permission are required", snapshot: await registry.snapshot())
            }
            guard let descriptor = await registry.descriptor(deviceID), descriptor.capability(capability) != nil else {
                return report(ok: false, outcome: "unknown", detail: "未知设备或能力 / unknown device or capability", snapshot: await registry.snapshot())
            }
            let snapshot = await registry.setPermission(deviceID: deviceID, capability: capability, permission: permission)
            await syncCctvDenials()
            return report(ok: true, outcome: permission.rawValue, detail: "\(deviceID) · \(capability) → \(permission.rawValue)", snapshot: snapshot)
        case "revoke":
            guard let deviceID = request.deviceID, let capability = request.capability else {
                return report(ok: false, outcome: "invalid", detail: "缺少设备或能力 / device and capability are required", snapshot: await registry.snapshot())
            }
            guard let descriptor = await registry.descriptor(deviceID), descriptor.capability(capability) != nil else {
                return report(ok: false, outcome: "unknown", detail: "未知设备或能力 / unknown device or capability", snapshot: await registry.snapshot())
            }
            let snapshot = await registry.revoke(deviceID: deviceID, capability: capability)
            await syncCctvDenials()
            return report(ok: true, outcome: "denied", detail: "已撤销并取消该能力待批项 / revoked; pending cards for this pair were cancelled", snapshot: snapshot)
        case "approve", "reject":
            guard let approvalID = request.approvalID else {
                return report(ok: false, outcome: "invalid", detail: "缺少审批 ID / the approval id is required", snapshot: await registry.snapshot())
            }
            guard let receipt = await gate.receipt(id: approvalID) else {
                return report(ok: false, outcome: "expired", detail: "审批不存在或已过期 / the approval is unknown or expired", snapshot: await registry.snapshot())
            }
            do {
                let snapshot = try await registry.decideApproval(id: approvalID, verb: verb, receipt: receipt)
                await syncCctvDenials()
                return report(ok: true, outcome: verb, detail: "审批已处理 / the approval was decided", snapshot: snapshot)
            } catch {
                let detail = (error as? OneShotApprovalError)?.description ?? String(describing: error)
                return report(ok: false, outcome: "refused", detail: detail, snapshot: await registry.snapshot())
            }
        default:
            return report(ok: false, outcome: "unknown", detail: "未知指令 / unknown verb: \(verb)", snapshot: await registry.snapshot())
        }
    }

    public func resourcePolicyControl(_ request: ResourcePolicyControlRequest) async -> ResourcePolicyControlReport {
        let verb = (request.verb ?? "refresh").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let center = resourcePolicy, let gate = resourceGate else {
            return ResourcePolicyControlReport(
                ok: false, outcome: "unavailable",
                detail: "资源策略中心尚未装配 / the resource policy centre is not assembled",
                policy: .disabled
            )
        }
        func report(ok: Bool, outcome: String, detail: String, snapshot: ResourcePolicySnapshot) -> ResourcePolicyControlReport {
            ResourcePolicyControlReport(ok: ok, outcome: outcome, detail: detail, policy: snapshot)
        }
        switch verb {
        case "refresh":
            return report(ok: true, outcome: "refreshed", detail: "策略未改动 / policy unchanged", snapshot: await center.snapshot())
        case "update":
            guard request.fileRoots != nil || request.commandPrefixes != nil || request.networkDomains != nil else {
                return report(ok: false, outcome: "invalid", detail: "没有要更新的白名单 / no allowlist was supplied", snapshot: await center.snapshot())
            }
            let snapshot = await center.update(
                fileRoots: request.fileRoots,
                commandPrefixes: request.commandPrefixes,
                networkDomains: request.networkDomains
            )
            return report(ok: true, outcome: "updated", detail: "白名单已保存，旧待批项已取消 / allowlists saved; stale cards were cancelled", snapshot: snapshot)
        case "approve", "reject":
            guard let approvalID = request.approvalID else {
                return report(ok: false, outcome: "invalid", detail: "缺少审批 ID / the approval id is required", snapshot: await center.snapshot())
            }
            guard let receipt = await gate.receipt(id: approvalID) else {
                return report(ok: false, outcome: "expired", detail: "审批不存在或已过期 / the approval is unknown or expired", snapshot: await center.snapshot())
            }
            do {
                let snapshot = try await center.decideAccess(id: approvalID, verb: verb, receipt: receipt)
                return report(ok: true, outcome: verb, detail: "审批已处理 / the approval was decided", snapshot: snapshot)
            } catch {
                let detail = (error as? OneShotApprovalError)?.description ?? String(describing: error)
                return report(ok: false, outcome: "refused", detail: detail, snapshot: await center.snapshot())
            }
        default:
            return report(ok: false, outcome: "unknown", detail: "未知指令 / unknown verb: \(verb)", snapshot: await center.snapshot())
        }
    }

    /// Phone-side capability control. Approval verbs require the E2E-verified
    /// sender *and* the receipt the card carried; the console's own receipt is
    /// never minted for a remote caller.
    private func handleGovernanceCommand(_ command: NodeCommand, source: String) async -> CommandResult {
        let label = "POPOPX 能力治理 / Governance"
        func fail(_ message: String) -> CommandResult {
            CommandResult(commandID: command.id, engine: .shadowCos, ok: false, headline: message, cardLabel: label)
        }
        guard let registry = deviceRegistry, let center = resourcePolicy else {
            return fail("能力治理未装配 / governance is not assembled")
        }
        let action = command.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mutating = ["approve", "reject", "permission", "revoke", "revoke_cameras", "policy"].contains(action)
        guard !mutating || command.authenticated else {
            return fail("未签名指令已拒绝 / unsigned governance actions are refused")
        }
        let payload = NodeJSON.decode(GovernancePhonePayload.self, from: Data(command.payload.utf8))
            ?? GovernancePhonePayload()
        func status(ok: Bool, headline: String, detail: String, snapshot: DeviceRegistrySnapshot, policy: ResourcePolicySnapshot, frame: JSONValue? = nil, extraMetrics: [String: JSONValue] = [:]) -> CommandResult {
            var metrics: [String: JSONValue] = [
                "devices": .int(snapshot.devices.count),
                "pending": .int(snapshot.pendingApprovals.count),
                "policyPending": .int(policy.pendingApprovals.count),
                "source": .string(source)
            ]
            for (key, value) in extraMetrics { metrics[key] = value }
            if let frame { metrics["frame"] = frame }
            return CommandResult(
                commandID: command.id,
                engine: .shadowCos,
                ok: ok,
                deterministic: true,
                headline: headline,
                body: detail,
                metrics: metrics,
                cardLabel: label
            )
        }
        switch action {
        case "refresh", "status":
            await refreshDeviceRegistry(from: await settings.current(), publish: true)
            let snapshot = await registry.snapshot()
            let policy = await center.snapshot()
            let frame = await registry.summaryFrame()
            return status(
                ok: true,
                headline: "能力目录已刷新 · \(snapshot.devices.count) 个设备 / capability directory refreshed",
                detail: "待批 / pending: \(snapshot.pendingApprovals.count) · 策略待批 / policy pending: \(policy.pendingApprovals.count)",
                snapshot: snapshot,
                policy: policy,
                frame: Self.decodedJSON(Self.encodedJSON(frame))
            )
        case "permission":
            guard let device = payload.device, let capability = payload.capability,
                  let raw = payload.permission, let permission = DeviceCapabilityPermission(rawValue: raw) else {
                return fail("缺少设备、能力或权限 / device, capability and permission are required")
            }
            guard let descriptor = await registry.descriptor(device), descriptor.capability(capability) != nil else {
                return fail("未知设备或能力 / unknown device or capability")
            }
            let snapshot = await registry.setPermission(deviceID: device, capability: capability, permission: permission)
            await syncCctvDenials()
            let policy = await center.snapshot()
            return status(
                ok: true,
                headline: "权限已更新 / permission updated",
                detail: "\(device) · \(capability) → \(permission.rawValue)\n来源 / source: \(source)",
                snapshot: snapshot, policy: policy
            )
        case "revoke":
            guard let device = payload.device, let capability = payload.capability else {
                return fail("缺少设备或能力 / device and capability are required")
            }
            guard let descriptor = await registry.descriptor(device), descriptor.capability(capability) != nil else {
                return fail("未知设备或能力 / unknown device or capability")
            }
            let snapshot = await registry.revoke(deviceID: device, capability: capability)
            await syncCctvDenials()
            let policy = await center.snapshot()
            return status(
                ok: true,
                headline: "能力已撤销 / capability revoked",
                detail: "\(device) · \(capability) 已设为禁止，待批项已取消 / set to deny; pending cards cancelled",
                snapshot: snapshot, policy: policy
            )
        case "revoke_cameras":
            let requested = payload.cameras ?? []
            guard requested.count <= CctvQLConfig.maximumCameras,
                  requested.allSatisfy({ CctvQLPolicy.normalisedCameraName($0) != nil }) else {
                return fail("摄像头名称不合法或过多 / a camera name is malformed or there are too many")
            }
            let removed = await revokeCctvCameras(requested)
            let snapshot = await registry.snapshot()
            let policy = await center.snapshot()
            return status(
                ok: true,
                headline: requested.isEmpty
                    ? "已撤销全部摄像头授权 / every camera authorization was removed"
                    : "已撤销 \(removed) 路摄像头授权 / \(removed) camera authorization(s) removed",
                detail: "视觉连接器的待批提案已作废 / the vision connector's pending cards were voided\n来源 / source: \(source)",
                snapshot: snapshot, policy: policy
            )
        case "approve", "reject":
            guard let id = payload.id, let receipt = payload.receipt, !receipt.isEmpty else {
                return fail("缺少审批 ID 或回执 / approval id and receipt are required")
            }
            let domain = (payload.domain ?? "device").lowercased()
            if domain == "execution" {
                guard let executionGate, let coordinator = executionCoordinator,
                      let principalRegistry else {
                    return fail("执行审批未装配 / execution approval is not assembled")
                }
                let state: OneShotApprovalState
                do {
                    state = try await executionGate.decide(id: id, verb: action, receipt: receipt)
                } catch {
                    return fail((error as? OneShotApprovalError)?.description ?? String(describing: error))
                }
                var detail = "领域 / domain: \(domain) · \(state.rawValue)"
                var metrics: [String: JSONValue] = [
                    "domain": .string(domain),
                    "approvalState": .string(state.rawValue),
                    "approvalID": .string(id)
                ]
                if state == .approved, let taskID = await coordinator.taskID(forApprovalID: id) {
                    let session: VerifiedPrincipalSession
                    do {
                        if source == "phone", !command.senderPublicKey.isEmpty,
                           command.senderPublicKey != "local-console" {
                            session = try await principalRegistry.mintChannelSession(
                                publicKeyBase64URL: command.senderPublicKey
                            )
                        } else {
                            session = try await principalRegistry.mintOperatorSession(
                                capabilities: NodeExecutionCoordinator.grantedOperations
                            )
                        }
                    } catch {
                        return fail("执行主体校验失败 / identity refused: \(error)")
                    }
                    let report = await coordinator.resolveApproval(
                        taskID: taskID,
                        session: session,
                        approvalID: id,
                        approvalReceipt: receipt
                    )
                    detail += "\n执行 / execution: \(report.outcome.rawValue) · \(report.detail)"
                    metrics["taskID"] = .string(report.taskID)
                    metrics["executionOutcome"] = .string(report.outcome.rawValue)
                    metrics["engine"] = .string(report.engine)
                    metrics["action"] = .string(report.action)
                    if let digest = report.approvalDigest {
                        metrics["approvalDigest"] = .string(digest)
                    }
                    if let result = report.engineResult {
                        metrics["engineOk"] = .bool(result.ok)
                        metrics["engineHeadline"] = .string(result.headline)
                    }
                } else if state == .denied {
                    let cancelled = await coordinator.cancelPendingApproval(
                        approvalID: id,
                        reason: "owner denied execution approval"
                    )
                    if cancelled { detail += "\n待批任务已取消 / pending task cancelled" }
                }
                let snapshot = await registry.snapshot()
                let policy = await center.snapshot()
                return status(
                    ok: true,
                    headline: action == "approve" ? "审批已批准 / approval granted" : "审批已拒绝 / approval denied",
                    detail: detail,
                    snapshot: snapshot, policy: policy, extraMetrics: metrics
                )
            }
            if domain == "sentinel" {
                guard let sentinelGate else {
                    return fail("哨兵审批未装配 / sentinel approval is not assembled")
                }
                let state: OneShotApprovalState
                do {
                    state = try await sentinelGate.decide(id: id, verb: action, receipt: receipt)
                } catch {
                    return fail((error as? OneShotApprovalError)?.description ?? String(describing: error))
                }
                var detail = "领域 / domain: \(domain) · \(state.rawValue)"
                var metrics: [String: JSONValue] = [
                    "domain": .string(domain),
                    "approvalState": .string(state.rawValue)
                ]
                if state == .approved {
                    // The card was minted for a deferred destructive sweep, so an
                    // approval is also the instruction to run exactly that sweep.
                    // The engine recomputes kind/target/digest and consumes the
                    // receipt, so this replay can execute at most once, and a
                    // config change since the card invalidates it.
                    let execution = await engines.invoke(
                        .phantomSentinel,
                        action: "lockdown",
                        payload: [
                            "approvalId": .string(id),
                            "approvalReceipt": .string(receipt)
                        ]
                    )
                    detail += "\n执行 / execution: \(execution.headline)"
                    metrics["sentinelAccepted"] = execution.metrics["accepted"] ?? .null
                    metrics["sentinelExecuted"] = execution.metrics["executed"] ?? .null
                    metrics["sentinelRefusal"] = execution.metrics["refusal"] ?? .null
                }
                let snapshot = await registry.snapshot()
                let policy = await center.snapshot()
                return status(
                    ok: true,
                    headline: action == "approve" ? "审批已批准 / approval granted" : "审批已拒绝 / approval denied",
                    detail: detail,
                    snapshot: snapshot, policy: policy, extraMetrics: metrics
                )
            }
            do {
                if domain == "policy" {
                    _ = try await center.decideAccess(id: id, verb: action, receipt: receipt)
                } else {
                    _ = try await registry.decideApproval(id: id, verb: action, receipt: receipt)
                }
            } catch {
                return fail((error as? OneShotApprovalError)?.description ?? String(describing: error))
            }
            await syncCctvDenials()
            let snapshot = await registry.snapshot()
            let policy = await center.snapshot()
            return status(
                ok: true,
                headline: action == "approve" ? "审批已批准 / approval granted" : "审批已拒绝 / approval denied",
                detail: "领域 / domain: \(domain)",
                snapshot: snapshot, policy: policy
            )
        case "policy":
            let roots = payload.fileRoots
            let prefixes = payload.commandPrefixes
            let domains = payload.networkDomains
            guard roots != nil || prefixes != nil || domains != nil else {
                return fail("没有要更新的白名单 / no allowlist was supplied")
            }
            if let roots {
                guard roots.count <= 16, roots.allSatisfy({ $0.hasPrefix("/") && $0.count <= 512 && !$0.contains("\0") }) else {
                    return fail("文件根目录必须是绝对路径 / each file root must be an absolute path")
                }
            }
            if let prefixes {
                guard prefixes.count <= 32, prefixes.allSatisfy({ !$0.isEmpty && $0.count <= 160 && !$0.contains("\n") }) else {
                    return fail("命令前缀为空或过长 / a command prefix is empty or too long")
                }
            }
            if let domains {
                guard domains.count <= 64, domains.allSatisfy({ !$0.isEmpty && $0.count <= 253 && !$0.contains(where: { $0.isWhitespace }) }) else {
                    return fail("域名格式不合法 / a network domain is malformed")
                }
            }
            let policy = await center.update(
                fileRoots: roots,
                commandPrefixes: prefixes,
                networkDomains: domains?.map { $0.lowercased() }
            )
            let snapshot = await registry.snapshot()
            return status(
                ok: true,
                headline: "资源白名单已保存 / resource allowlists saved",
                detail: "文件根 / roots: \(policy.fileRoots.count) · 命令前缀 / prefixes: \(policy.commandPrefixes.count) · 域名 / domains: \(policy.networkDomains.count)",
                snapshot: snapshot, policy: policy
            )
        default:
            return fail("未知能力治理操作 / unknown governance action: \(action)")
        }
    }

    /// The two-party negotiation's phone surface: frames in, cards out. Decisions
    /// need the paired sender's signature *and* the receipt the card carried;
    /// this handler never mints one on the caller's behalf, and a frame alone
    /// can never reach the calendar writer.
    private func handleScheduleCommand(_ command: NodeCommand, source: String) async -> CommandResult {
        let label = "POPOPX 日程协商 / Schedule negotiation"
        func fail(_ message: String) -> CommandResult {
            CommandResult(commandID: command.id, engine: .shadowCos, ok: false, headline: message, cardLabel: label)
        }
        guard let schedule = privacy?.schedule else {
            return fail("日程协商未装配 / the schedule negotiator is not assembled")
        }
        let action = command.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch action {
        case ScheduleNegotiationCommand.frameAction:
            let outcome = await schedule.receive(json: command.payload, source: source)
            if let approval = outcome.approval {
                await deliverScheduleApproval(approval)
            }
            if let confirmation = outcome.confirmation {
                await deliverScheduleConfirmation(confirmation)
            }
            return Self.scheduleResult(command, outcome: outcome, label: label)
        case ScheduleNegotiationCommand.approveAction, ScheduleNegotiationCommand.rejectAction:
            guard command.authenticated else {
                return fail("未签名指令已拒绝 / unsigned schedule decisions are refused")
            }
            let payload = NodeJSON.decode(SchedulePhonePayload.self, from: Data(command.payload.utf8))
            guard let id = payload?.negotiationId ?? payload?.id,
                  let receipt = payload?.receipt, !receipt.isEmpty else {
                return fail("缺少协商 ID 或回执 / negotiation id and receipt are required")
            }
            do {
                let outcome = try await schedule.decide(negotiationID: id, verb: action, receipt: receipt)
                if let confirmation = outcome.confirmation {
                    await deliverScheduleConfirmation(confirmation)
                }
                return Self.scheduleResult(command, outcome: outcome, label: label)
            } catch {
                return fail(String(describing: error))
            }
        default:
            return fail("未知日程动作 / unknown schedule action")
        }
    }

    private static func scheduleResult(
        _ command: NodeCommand,
        outcome: ScheduleNegotiationOutcome,
        label: String
    ) -> CommandResult {
        var metrics: [String: JSONValue] = [
            "negotiationId": .string(outcome.negotiationID),
            "state": .string(outcome.state?.rawValue ?? "unknown"),
            "approval": .bool(outcome.approval != nil),
            "confirmation": .bool(outcome.confirmation != nil)
        ]
        if let reply = outcome.reply, let json = reply.encodedJSON() {
            metrics["frame"] = decodedJSON(json)
        }
        if let confirmation = outcome.confirmation {
            metrics["confirmationFrame"] = decodedJSON(encodedJSON(confirmation))
        }
        return CommandResult(
            commandID: command.id,
            engine: .shadowCos,
            ok: outcome.ok,
            deterministic: true,
            headline: outcome.ok
                ? "日程协商已处理 / schedule frame processed"
                : "日程协商被拒 / schedule frame refused",
            body: [outcome.detail, "状态 / state: \(outcome.state?.rawValue ?? "unknown")"].joined(separator: "\n"),
            metrics: metrics,
            cardLabel: label
        )
    }

    /// The owner's approval card, on the `popopx.agent.task.v1` envelope the
    /// assistant results already use. It carries the receipt this node minted,
    /// and the gate refuses any decision that comes back without it.
    private func deliverScheduleApproval(_ card: ScheduleApprovalCard) async {
        let zone = TimeZone(identifier: card.timezone) ?? TimeZone.current
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            deterministic: true,
            headline: "协商日程待批准 / the negotiated meeting awaits approval",
            body: [
                "协商 / negotiation: \(card.negotiationID)",
                "时段 / slot: \(PrivacyStamp.display(card.slot.start, timeZone: zone))–\(PrivacyStamp.display(card.slot.end, timeZone: zone)) \(card.timezone)",
                "到期 / expires: \(PrivacyStamp.iso(card.expiresAt))",
                "批准 / approve: \(card.approveCommand)",
                "拒绝 / reject: \(card.rejectCommand)"
            ].joined(separator: "\n"),
            metrics: [
                "frame": Self.decodedJSON(Self.encodedJSON(card)),
                "negotiationId": .string(card.negotiationID),
                "approvalId": .string(card.approvalID),
                "receipt": .string(card.receipt),
                "expiresAt": .string(PrivacyStamp.iso(card.expiresAt))
            ],
            cardLabel: "POPOPX 日程审批 / Schedule approval"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: ScheduleNegotiationCommand.serviceID)
        await hub.publish(
            .system,
            delivered
                ? "日程审批卡已推送手机 / schedule approval delivered"
                : "日程审批卡待回传 / approval card queued in outbox",
            level: .warning,
            payload: ["negotiationId": .string(card.negotiationID), "delivered": .bool(delivered)]
        )
    }

    private func deliverScheduleConfirmation(_ card: ScheduleConfirmationCard) async {
        let zone = TimeZone(identifier: card.timezone) ?? TimeZone.current
        let written = card.status == "written"
        let result = CommandResult(
            engine: .shadowCos,
            ok: written,
            deterministic: true,
            headline: written
                ? "协商日程已写入 / the negotiated meeting is written"
                : "日历写入被拒 / the calendar refused the write",
            body: [
                "协商 / negotiation: \(card.negotiationID)",
                "时段 / slot: \(PrivacyStamp.display(card.slot.start, timeZone: zone))–\(PrivacyStamp.display(card.slot.end, timeZone: zone)) \(card.timezone)",
                "UID: \(card.uid)",
                "详情 / detail: \(card.detail)"
            ].joined(separator: "\n"),
            metrics: [
                "frame": Self.decodedJSON(Self.encodedJSON(card)),
                "negotiationId": .string(card.negotiationID),
                "uid": .string(card.uid),
                "status": .string(card.status)
            ],
            cardLabel: "POPOPX 会议确认 / Meeting confirmation"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: ScheduleNegotiationCommand.serviceID)
        await hub.publish(
            .system,
            delivered
                ? "会议确认卡已推送手机 / confirmation delivered"
                : "会议确认卡待回传 / confirmation queued in outbox",
            level: written ? .success : .warning,
            payload: ["negotiationId": .string(card.negotiationID), "delivered": .bool(delivered)]
        )
    }

    /// Built once, after the assistant so the local-model probe reads the adapter that
    /// was just assembled. The probes are the node-level seams; the restart closure
    /// only ever restarts the daemon, because the Ollama/MLX runtime is the owner's.
    private func configureWatchdog() async {
        guard watchdog == nil else { return }
        let signaling = self.signaling
        let executable = Bundle.main.executableURL?.path
            ?? CommandLine.arguments.first
            ?? ""
        let localModel: @Sendable () async -> Inkling2MiniAdapter? = { [weak self] in
            await self?.assistantInkling
        }
        let probes: [WatchdogProbe] = [
            SystemWatchdog.diskProbe(),
            SystemWatchdog.memoryProbe(),
            SystemWatchdog.daemonProbe(signaling),
            SystemWatchdog.localModelProbe(provider: localModel)
        ]
        watchdog = SystemWatchdog(
            executablePath: executable,
            probes: probes,
            restart: { target in
                guard target == WatchdogTarget.daemon.rawValue else { return false }
                await signaling.stop()
                await signaling.start()
                let status = await signaling.status()
                return status.daemon.isLive
            },
            deliver: { [weak self] result in
                guard let self else { return false }
                return await self.deliverAssistantCard(result)
            }
        )
    }

    /// Inbound files are already quarantined by the bridge. Only an audio suffix
    /// reaches the pipeline; anything else stays a plain inbound file.
    private func handleInboundAudio(_ url: URL) async {
        let audio = ["m4a", "mp3", "wav", "aiff", "aif", "caf", "aac", "flac", "ogg", "opus"]
        guard audio.contains(url.pathExtension.lowercased()) else { return }
        guard let assistant else {
            await hub.publish(.system, "收到音频但私人助手未开启 / audio arrived while the assistant is off", level: .warning)
            return
        }
        let report = await assistant.handleVoiceMemo(audioURL: url)
        await hub.publish(
            .system,
            report.ok
                ? "语音备忘录已转录 · \(report.actions.count) 个行动项待审批 / voice memo transcribed"
                : "语音备忘录未处理 / voice memo not processed",
            level: report.ok ? .notice : .warning,
            payload: ["engine": .string(report.engine), "actions": .int(report.actions.count)]
        )
    }

    /// One assistant card over the paired E2E session, mirrored into the console
    /// drawer. The return value is the delivery answer, so the caller can audit a
    /// card that was queued instead of claiming the phone received it.
    private func deliverAssistantCard(_ result: CommandResult) async -> Bool {
        record(result)
        let delivered = await signaling.deliver(result, to: "assistant")
        await hub.publish(
            .system,
            delivered ? "私人助手卡片已回传 / assistant card delivered" : "私人助手卡片待回传 / queued in outbox",
            level: delivered ? .notice : .warning,
            payload: ["card": .string(String(result.headline.prefix(80))), "delivered": .bool(delivered)]
        )
        return delivered
    }

    /// The card's data. Before the owner switches it on, this is the saved document
    /// rendered honestly: every loop off, no credentials read, no socket.
    private func assistantSnapshotValue() async -> AssistantSnapshot {
        if let assistant { return await assistant.snapshot() }
        let config = (await settings.current()).assistantConfig.normalised
        var snapshot = AssistantSnapshot.empty
        snapshot.enabled = config.enabled
        snapshot.scheduler = AssistantSchedulerCard(
            enabled: config.enabled,
            briefingEnabled: config.briefing.enabled,
            briefingHour: config.briefing.hour,
            briefingMinute: config.briefing.minute,
            patrolEnabled: config.patrol.enabled,
            patrolIntervalMinutes: config.patrol.intervalMinutes,
            offlineMinutes: config.patrol.offlineMinutes
        )
        snapshot.mail = AssistantMailCard(
            enabled: config.mail.enabled,
            configured: config.mail.hasAccount,
            usable: config.mail.usable,
            imapHost: config.mail.imapHost,
            imapPort: config.mail.imapPort,
            smtpHost: config.mail.smtpHost,
            smtpPort: config.mail.smtpPort,
            username: config.mail.username,
            fromAddress: config.mail.fromAddress,
            imapPasswordRef: config.mail.imapPasswordRef,
            smtpPasswordRef: config.mail.smtpPasswordRef,
            imapStored: assistantSecrets.secret(for: config.mail.imapPasswordRef) != nil,
            smtpStored: assistantSecrets.secret(for: config.mail.smtpPasswordRef) != nil,
            credentialBacking: assistantSecrets.backingName,
            lookbackDays: config.mail.lookbackDays,
            maxMessages: config.mail.maxMessages,
            boundary: "IMAPS/SMTPS 993/465 · 只读 EXAMINE · 发送须审批 / read-only fetch, approved send"
        )
        snapshot.boundary = Self.assistantBoundary
        snapshot.inkling = AssistantInklingCard.saved(config.inkling)
        snapshot.updatedAt = Date()
        return snapshot
    }

    private static let assistantBoundary =
        "执行层 HMAC 审批回执 · 127.0.0.1 控制台 · 邮件为唯一命名外部出口 / executor HMAC receipts · loopback console · mail is the one named egress exception"

    /// Parses `assistant::{approve|reject}::{"id":"…","receipt":"…"}`. The receipt is
    /// signed over kind/target/digest/expiry inside the gate, so a stale one cannot
    /// authorize a different operation or a body that changed after the card.
    private static func assistantPayload(_ text: String) -> (id: String, receipt: String)? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty,
              let receipt = object["receipt"] as? String, !receipt.isEmpty else {
            return nil
        }
        return (id, receipt)
    }

    private func handleAssistantCommand(_ command: NodeCommand, source: String) async -> CommandResult {
        let label = "POPOPX 私人助手 / Private Assistant"
        guard command.action == "approve" || command.action == "reject" else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "未知私人助手操作 / unknown assistant action: \(command.action)",
                cardLabel: label
            )
        }
        guard let assistant else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "私人助手未装配 / the assistant is not assembled", cardLabel: label
            )
        }
        guard let payload = Self.assistantPayload(command.payload) else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "审批载荷无效 / malformed approval payload", cardLabel: label
            )
        }
        let report = await assistant.decide(
            proposalID: payload.id, verb: command.action, receipt: payload.receipt
        )
        return CommandResult(
            commandID: command.id,
            engine: .shadowCos,
            ok: report.ok,
            headline: "私人助手 · \(report.outcome) / \(report.ok ? "applied" : "not applied")",
            body: report.detail,
            metrics: ["outcome": .string(report.outcome), "source": .string(source)],
            cardLabel: label
        )
    }

    // MARK: Ephemeral compute — phone namespace

    /// The phone's `compute` namespace bodies. Only the fields a job needs are
    /// accepted; everything the manager refuses (shell-shaped payloads, absolute
    /// paths, write-shaped MCP tools) is refused there, not here.
    private struct ComputePhoneRequest: Decodable {
        var taskId: String
        var worker: String?
        var retention: String?
        var read: Bool?
        var write: Bool?
        var prompt: String?
        var model: String?
        var files: [ComputeSeedFile]?
        var server: String?
        var tool: String?
        var arguments: [String: JSONValue]?
    }

    private func handleComputeCommand(_ command: NodeCommand, source: String) async -> CommandResult {
        let label = "POPOPX 计算执行 / Compute"
        guard command.action == "run" || command.action == "terminate" || command.action == "status" else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "未知计算操作 / unknown compute action: \(command.action)",
                cardLabel: label
            )
        }
        guard let compute else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "计算执行器未装配 / compute is not assembled", cardLabel: label
            )
        }
        if command.action == "status" {
            let snapshot = await compute.snapshot()
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: true,
                headline: "计算执行器 · \(snapshot.activeWorkspaces) 个活跃工作区 / active workspaces",
                body: [
                    "开关 / enabled: \(snapshot.enabled)",
                    "档位 / profile: \(snapshot.profile.rawValue)",
                    "默认留存 / default retention: \(snapshot.defaultRetention.rawValue)",
                    "活跃 / active: \(snapshot.activeWorkspaces) · 排队 / queued: \(snapshot.queuedJobs)",
                    "内存压力 / memory pressure: \(snapshot.memoryPressure)"
                ].joined(separator: "\n"),
                metrics: [
                    "active": .int(snapshot.activeWorkspaces),
                    "queued": .int(snapshot.queuedJobs),
                    "source": .string(source)
                ],
                cardLabel: label
            )
        }
        guard let payload = NodeJSON.decode(ComputePhoneRequest.self, from: Data(command.payload.utf8)),
              !payload.taskId.isEmpty else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "计算载荷无效 / malformed compute payload", cardLabel: label
            )
        }
        let report: ComputeControlReport
        if command.action == "terminate" {
            report = await compute.terminate(taskID: payload.taskId)
        } else {
            let retention = ComputeRetentionMode(rawValue: payload.retention ?? "") ?? .zeroRetention
            let permissions = ComputePermissions(
                read: payload.read ?? true,
                write: payload.write ?? true
            )
            let request = ComputeJobRequest(
                taskID: payload.taskId,
                worker: ComputeWorkerKind(rawValue: payload.worker ?? "") ?? .fileTask,
                retention: retention,
                permissions: permissions,
                payload: ComputeJobPayload(
                    prompt: payload.prompt ?? "",
                    model: payload.model ?? "",
                    files: payload.files ?? [],
                    automationServer: payload.server ?? "",
                    automationTool: payload.tool ?? "",
                    automationArguments: payload.arguments ?? [:]
                )
            )
            report = await compute.submit(request)
        }
        return CommandResult(
            commandID: command.id,
            engine: .shadowCos,
            ok: report.ok,
            headline: "计算执行 · \(report.outcome) / \(report.ok ? "accepted" : "refused")",
            body: report.detail,
            metrics: [
                "taskId": .string(report.taskID ?? payload.taskId),
                "outcome": .string(report.outcome),
                "source": .string(source)
            ],
            cardLabel: label
        )
    }

    /// `channels::tip::{json}` and `channels::compute::{json}` — the two tips
    /// frames a POPOPX E2E session delivers. The frame signature and the
    /// receipt inside it are both verified by the service; this handler only
    /// shapes the card, and no card ever carries a content key in the clear.
    private func handleChannelsCommand(_ command: NodeCommand, source: String) async -> CommandResult {
        let label = "POPOPX 频道收款 / Channel tips"
        guard let channels else {
            return CommandResult(
                commandID: command.id, engine: .creatorPaywallHub, ok: false,
                headline: "频道服务未装配 / no channel service is assembled",
                cardLabel: label
            )
        }
        let payload = Data(command.payload.utf8)
        switch command.action {
        case "tip", "receipt":
            guard let frame = NodeJSON.decode(ChannelTipsReceiptFrame.self, from: payload) else {
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: false,
                    headline: "打赏帧无效 / malformed tip frame", cardLabel: label
                )
            }
            do {
                let outcome = try await channels.redeemTipsFrame(frame)
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: outcome.ok,
                    headline: "打赏回执已核销 / tip receipt redeemed",
                    body: outcome.detail,
                    metrics: [
                        "channel": .string(outcome.channel),
                        "kind": .string(outcome.kind),
                        "sats": .int(outcome.sats),
                        "badge": .bool(outcome.badge != nil),
                        "envelopes": .int(outcome.envelopes.count),
                        "source": .string(source)
                    ],
                    cardLabel: label
                )
            } catch {
                let failure = Self.channelFailure(error)
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: false,
                    headline: "打赏回执被拒 / tip receipt refused",
                    body: failure.description,
                    metrics: ["source": .string(source)],
                    cardLabel: label
                )
            }
        case "compute", "proof":
            guard let proof = NodeJSON.decode(ChannelProofRequest.self, from: payload) else {
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: false,
                    headline: "算力票据无效 / malformed compute proof", cardLabel: label
                )
            }
            do {
                let outcome = try await channels.submitProof(proof)
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: outcome.ok,
                    headline: outcome.ok
                        ? "算力票据已核验 / compute proof verified"
                        : "算力票据被拒 / compute proof rejected",
                    body: outcome.detail,
                    metrics: [
                        "task": .string(outcome.task),
                        "status": .string(outcome.status),
                        "rewardDays": .int(outcome.rewardDays),
                        "badge": .bool(outcome.badge != nil),
                        "source": .string(source)
                    ],
                    cardLabel: label
                )
            } catch {
                let failure = Self.channelFailure(error)
                return CommandResult(
                    commandID: command.id, engine: .creatorPaywallHub, ok: false,
                    headline: "算力票据被拒 / compute proof refused",
                    body: failure.description,
                    metrics: ["source": .string(source)],
                    cardLabel: label
                )
            }
        default:
            return CommandResult(
                commandID: command.id, engine: .creatorPaywallHub, ok: false,
                headline: "未知频道操作 / unknown channels action: \(command.action)",
                cardLabel: label
            )
        }
    }

    // MARK: Agent leases — phone namespace

    private struct LeasePhoneRequest: Decodable {
        var leaseId: String?
    }

    /// The phone's `lease` namespace. Revocation is the only mutating verb here:
    /// issuing from chat would hand a plaintext bearer token to a card that lands
    /// in the outbox, so the mint stays on the loopback console. `authenticated`
    /// is the paired-device signature the bridge verified, and a destructive verb
    /// without it is refused rather than downgraded to a read.
    private func handleLeaseCommand(_ command: NodeCommand, source: String) async -> CommandResult {
        let label = "POPOPX Agent 租约 / Agent lease"
        guard command.authenticated else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "租约操作需要已认证的配对设备 / lease actions need an authenticated paired device",
                cardLabel: label
            )
        }
        guard let agentLeases else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "Agent 租约管理器未装配 / the lease manager is not assembled", cardLabel: label
            )
        }
        let verb = command.action.lowercased()
        guard verb == "status" || verb == "revoke" || verb == "revokeall" || verb == "revoke_all" else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "未知租约操作 / unknown lease action: \(command.action)", cardLabel: label
            )
        }
        if verb == "status" {
            let snapshot = await agentLeases.snapshot()
            var lines = [
                "开关 / enabled: \(snapshot.enabled)",
                "有效 / active: \(snapshot.activeCount) · 总数 / total: \(snapshot.leases.count)"
            ]
            lines.append(contentsOf: snapshot.leases.prefix(8).map { row in
                "\(row.id) · \(row.label) · \(row.state) · \(row.expiresInSeconds)s"
            })
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: true,
                headline: "Agent 租约 · \(snapshot.activeCount) 个有效 / active",
                body: lines.joined(separator: "\n"),
                metrics: [
                    "active": .int(snapshot.activeCount),
                    "total": .int(snapshot.leases.count),
                    "source": .string(source)
                ],
                cardLabel: label
            )
        }
        var leaseID: String?
        if verb == "revoke" {
            guard let payload = NodeJSON.decode(LeasePhoneRequest.self, from: Data(command.payload.utf8)),
                  let id = payload.leaseId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty, id.count <= 128 else {
                return CommandResult(
                    commandID: command.id, engine: .shadowCos, ok: false,
                    headline: "租约载荷无效 / malformed lease payload", cardLabel: label
                )
            }
            leaseID = id
        }
        // The shared console control road, so a phone revoke also cancels the
        // lease's in-flight invocations instead of only flipping the ledger.
        // `source` is audit metadata only: the authenticated phone signature is
        // what admitted the command, not this string.
        let report = await agentLeaseControl(AgentLeaseControlRequest(verb: verb, leaseID: leaseID, source: source))
        return CommandResult(
            commandID: command.id,
            engine: .shadowCos,
            ok: report.ok,
            headline: "Agent 租约 · \(report.outcome) / \(report.ok ? "done" : "refused")",
            body: report.detail,
            metrics: [
                "verb": .string(verb),
                "active": .int(report.leases.activeCount),
                "source": .string(source)
            ],
            cardLabel: label
        )
    }

    private func discoverMCPText(_ source: DiscoverMCPSource) async -> Result<String, DiscoverMCPFailure> {
        guard let privacy else {
            return .failure(DiscoverMCPFailure("MCP 桥接未启用 / the MCP bridge is off"))
        }
        let outcome = await privacy.mcp.invoke(
            serverID: source.serverID,
            toolName: source.toolName,
            arguments: source.arguments,
            source: "discover"
        )
        switch outcome {
        case let .executed(text, _):
            return .success(text)
        case .proposed:
            // A write-shaped tool never becomes a feed item: discovery is a read.
            return .failure(DiscoverMCPFailure("写操作不能作为发现来源 / a mutating tool cannot feed Discover"))
        case let .refused(reason):
            return .failure(DiscoverMCPFailure(reason))
        }
    }

    private func recordUpdateAudit(_ entry: UpdateAuditEntry) async {
        appendFeatureAudit(
            channel: UpdateCenter.auditAction, outcome: entry.outcome,
            detail: "\(entry.action) \(entry.detail)", at: entry.at
        )
        await hub.publish(
            .update, "更新 · \(entry.action) → \(entry.outcome)",
            level: Self.auditLevel(entry.outcome),
            payload: ["action": .string(entry.action), "outcome": .string(entry.outcome)]
        )
    }

    private func recordDiscoverAudit(_ entry: DiscoverAuditEntry) async {
        appendFeatureAudit(
            channel: DiscoverCenter.auditAction, outcome: entry.outcome,
            detail: "\(entry.action) \(entry.detail)", at: entry.at
        )
        await hub.publish(
            .discover, "发现 · \(entry.action) → \(entry.outcome)",
            level: Self.auditLevel(entry.outcome),
            payload: ["action": .string(entry.action), "outcome": .string(entry.outcome)]
        )
    }

    private static func auditLevel(_ outcome: String) -> EventLevel {
        if outcome.contains("fail") || outcome.contains("refus") || outcome.contains("mismatch") {
            return .warning
        }
        if outcome.contains("install") || outcome == "available" { return .success }
        return .notice
    }

    /// One append-only line in `logs/node.log`. The centre is the only writer for
    /// its own rows and the actor serialises these calls, so lines cannot interleave
    /// with each other; the SMP bridge writes to the same file from another actor,
    /// which is the pre-existing behaviour of this log.
    private func appendFeatureAudit(channel: String, outcome: String, detail: String, at: Date) {
        let line = "\(PrivacyStamp.iso(at)) [\(channel)] \(outcome) \(detail)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = AppPaths.auditLogFile
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: data)
            return
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    private func updateSnapshotValue() async -> UpdateSnapshot {
        if let updateCenter { return await updateCenter.snapshot() }
        let config = (await settings.current()).updateConfig.normalised
        return UpdateSnapshot(
            enabled: config.enabled,
            usable: config.usable,
            manifestHost: config.manifestHost ?? "",
            pinnedHosts: config.pinnedHosts.sorted(),
            keyFingerprint: config.keyFingerprint,
            boundary: "https · 仅机主固定的主机 / https, owner-pinned hosts only"
        )
    }

    private func discoverSnapshotValue() async -> DiscoverSnapshot {
        if let discoverCenter { return await discoverCenter.snapshot() }
        let config = (await settings.current()).discoverConfig.normalised
        return DiscoverSnapshot(
            enabled: config.hasAnySource,
            intervalMinutes: config.intervalMinutes,
            boundary: DiscoverCenter.boundaryText
        )
    }

    /// Polled by every open console tab. The bridge answers from cached measurements
    /// and starts at most one background health probe, so this never waits on a socket.
    private func godsEyeSnapshotValue() async -> GodsEyeViewSnapshot {
        guard let godsEye else {
            var snapshot = GodsEyeViewSnapshot.disabled
            let config = (await settings.current()).godsEyeConfig
            snapshot.enabled = config.enabled
            snapshot.pinnedVersion = config.pinnedVersion
            return snapshot
        }
        return await godsEye.snapshot()
    }

    /// The phone card goes out with detection, not with approval: it carries the
    /// two commands and nothing executable. `markNotified` runs even when the
    /// delivery was queued to the outbox, so the same version is not announced twice.
    private func announceUpdate(_ release: UpdateRelease) async {
        guard let center = updateCenter, let commands = await center.cardCommands() else { return }
        guard !(await center.snapshot()).notified else { return }
        let card = UpdateCard(
            release: release, approveCommand: commands.approve, snoozeCommand: commands.snooze
        )
        let changes = release.summaryLines.isEmpty
            ? "（无更新说明 / no summary）"
            : release.summaryLines.prefix(8).map { "· \($0)" }.joined(separator: "\n")
        let body = """
        新版本 / new version: \(release.version) · \(release.releasedAt)
        \(changes)
        在您点击「立即更新」之前不会下载任何内容。 / Nothing is downloaded until you choose 立即更新.
        """
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            headline: card.text,
            body: body,
            metrics: ["version": .string(release.version), "build": .int(release.build)],
            cardLabel: "POPOPX 更新 / Update"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: "updates")
        await center.markNotified(version: release.version)
        await hub.publish(
            .update,
            "发现新版本 v\(release.version) · 等待机主点击 / awaiting owner click",
            level: .notice,
            payload: [
                "version": .string(release.version),
                "delivered": .bool(delivered)
            ]
        )
    }

    /// The signed feed is the artifact; the card is a readable index. The phone's
    /// Discover page reads the file and verifies it with the embedded public key.
    private func publishDiscover(feed: DiscoverFeed, path: String) async {
        let items = feed.items
        let body = items.isEmpty
            ? "本次没有条目 / the feed is empty this run"
            : items.prefix(8).map { "· \($0.title) — \($0.sourceLabel)" }.joined(separator: "\n")
        let artifacts = FileManager.default.fileExists(atPath: path) ? [path] : []
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            headline: "\(DiscoverFeed.schemaIdentifier) · \(items.count) 条 / items",
            body: body,
            artifacts: artifacts,
            metrics: [
                "schema": .string(feed.schema),
                "items": .int(items.count),
                "signed": .bool(!feed.signature.isEmpty)
            ],
            cardLabel: "POPOPX 发现 / Discover"
        )
        record(result)
        let delivered = await signaling.deliver(result, to: "discover")
        await discoverCenter?.markDelivered(ids: items.map(\.id))
        await hub.publish(
            .discover,
            "发现已推送 · \(items.count) 条 / feed pushed",
            level: .notice,
            payload: ["items": .int(items.count), "delivered": .bool(delivered)]
        )
    }

    /// Parses `updates::{approve|snooze}::{"v":"…","rcp":"…"}`. The receipt is
    /// bound to version and verb inside the centre, so a stale one from another
    /// release cannot authorize this one.
    private static func updatePayload(_ text: String) -> (version: String, receipt: String)? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["v"] as? String, !version.isEmpty,
              let receipt = object["rcp"] as? String, !receipt.isEmpty else {
            return nil
        }
        return (version, receipt)
    }

    private func handleUpdateCommand(_ command: NodeCommand, source: String) async -> CommandResult {
        let label = "POPOPX 更新 / Update"
        guard let center = updateCenter else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "更新检查未启用 / the update feed is off", cardLabel: label
            )
        }
        guard command.action == "approve" || command.action == "snooze" else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "未知更新操作 / unknown update action: \(command.action)", cardLabel: label
            )
        }
        guard let payload = Self.updatePayload(command.payload) else {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "回执载荷无效 / malformed update payload", cardLabel: label
            )
        }
        let snapshot = await center.snapshot()
        if let pending = snapshot.available, pending.version != payload.version {
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "版本不符 / this receipt is for \(payload.version), pending is \(pending.version)",
                cardLabel: label
            )
        }
        let outcome = await center.decision(verb: command.action, receipt: payload.receipt, source: source)
        let report = UpdateDecisionReport.make(outcome, snapshot: await center.snapshot())
        let headline: String
        switch outcome {
        case let .installed(version, _):
            headline = "已校验并交给安装器 v\(version) / verified and handed to the installer"
        case let .snoozed(until):
            headline = "已推迟到 \(PrivacyStamp.display(until, timeZone: .current)) / snoozed"
        case let .refused(detail), let .failed(detail):
            headline = detail
        }
        return CommandResult(
            commandID: command.id,
            engine: .shadowCos,
            ok: report.ok,
            headline: headline,
            body: report.detail,
            metrics: [
                "verb": .string(command.action),
                "outcome": .string(report.outcome),
                "source": .string(source)
            ],
            cardLabel: label
        )
    }

    @discardableResult
    private func routeDiscover(_ command: NodeCommand) async -> CommandResult {
        let label = "POPOPX 发现 / Discover"
        guard let center = discoverCenter else {
            let result = CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "发现聚合器未启用 / the aggregator is off", cardLabel: label
            )
            record(result)
            _ = await signaling.deliver(result, to: command.serviceId)
            return result
        }
        guard command.action == "refresh" else {
            let result = CommandResult(
                commandID: command.id, engine: .shadowCos, ok: false,
                headline: "未知发现操作 / unknown discover action: \(command.action)", cardLabel: label
            )
            record(result)
            _ = await signaling.deliver(result, to: command.serviceId)
            return result
        }
        let outcome = await center.refresh()
        if case let .refreshed(feed, path, _) = outcome {
            await publishDiscover(feed: feed, path: path)
            return CommandResult(
                commandID: command.id, engine: .shadowCos, ok: true,
                headline: "发现已刷新并推送 / refreshed and pushed", cardLabel: label
            )
        }
        let report = DiscoverRefreshReport.make(outcome, snapshot: await center.snapshot())
        let result = CommandResult(
            commandID: command.id, engine: .shadowCos,
            ok: report.outcome == "unchanged",
            headline: "发现刷新 · \(report.outcome)", body: report.detail, cardLabel: label
        )
        record(result)
        _ = await signaling.deliver(result, to: command.serviceId)
        return result
    }

    /// The local Ollama summarizer the workspace digest runs through.
    ///
    /// One loopback POST and nothing else: the file text is already in this
    /// process's memory, and there is no other host in this closure.
    static let summarizer: LocalSummarizer = { request in
        let reply = try await ENGOllama.generate(
            model: request.model,
            prompt: "文件《\(request.path)》：\n\n\(request.text)",
            system: """
            你是本机文档摘要器。只用给定文本作答：文本里没有的事实一律不得补充，也\
            不要复述文件路径或整段原文。用简洁的要点式中文（英文文档可用英文）概括\
            主旨、结论、待办与其中的数字。
            """,
            contextTokens: 8_192,
            timeout: 120
        )
        return reply.text
    }

    /// Wraps a tool outcome in the envelope the outbox stores and the console lists.
    ///
    /// `engine` is only a carrier — `.shadowCos` is what `submitWireCommand` already
    /// returns for a line that matched no engine, and `cardLabel` is what the owner
    /// actually reads. The `::POPOPX_ECO::` card goes in the *headline* because
    /// `sendResult` truncates the body at 1800 characters, which would otherwise cut
    /// the approval command off the end of a proposal that also carries an `.ics`.
    static func toolResult(_ outcome: PrivacyToolResponse, command: NodeCommand) -> CommandResult {
        let card = outcome.fields["card"]?.stringValue ?? ""
        let refusal = outcome.fields["refusal"]?.stringValue ?? ""
        let headline: String
        if !card.isEmpty {
            headline = card
        } else if !outcome.ok {
            headline = refusal.isEmpty ? "工具调用被拒绝 / tool call refused" : refusal
        } else if let slots = outcome.fields["slotCount"]?.intValue {
            headline = "\(slots) 个空闲区间 / \(slots) free slots"
        } else if let count = outcome.fields["count"]?.intValue {
            headline = "\(count) 条记录 / \(count) records"
        } else if let summary = outcome.fields["summary"]?.stringValue {
            headline = TextKit.truncate(summary, to: 160)
        } else {
            headline = "已完成 / done"
        }
        var metrics: [String: JSONValue] = [
            "namespace": .string(command.serviceId),
            "action": .string(command.action),
            "status": .int(outcome.status)
        ]
        // A receipt is an authorization, so it rides only in the card the owner was
        // handed — never into a metrics blob that gets logged or queued alongside it.
        for key in ["proposalId", "bookingRefId", "state", "slotCount", "busyCount"] {
            if let value = outcome.fields[key] { metrics[key] = value }
        }
        return CommandResult(
            commandID: command.id,
            engine: .shadowCos,
            ok: outcome.ok,
            headline: headline,
            body: toolBody(outcome),
            metrics: metrics,
            cardLabel: "POPOPX 隐私桥接 / Privacy Bridge"
        )
    }

    /// The readable half of a tool reply. The structured JSON stays on the loopback
    /// API, where the assistant asked for it; a chat bubble gets lines a person can
    /// scan, and no raw calendar text is among them because the response carries none.
    static func toolBody(_ outcome: PrivacyToolResponse) -> String {
        var lines: [String] = []
        if let refusal = outcome.fields["refusal"]?.stringValue { lines.append(refusal) }
        if let detail = outcome.fields["detail"]?.stringValue { lines.append(detail) }
        if let window = outcome.fields["event"]?["startLocal"]?.stringValue,
           let until = outcome.fields["event"]?["endLocal"]?.stringValue {
            lines.append("时间 / when: \(window) → \(until)")
        }
        if let expires = outcome.fields["expiresAt"]?.stringValue {
            lines.append("有效期至 / valid until: \(expires)")
        }
        if let slots = outcome.fields["freeSlots"]?.arrayValue, !slots.isEmpty {
            lines.append("空闲 / free:")
            for slot in slots.prefix(8) {
                guard let start = slot["start"]?.stringValue, let end = slot["end"]?.stringValue else { continue }
                lines.append("· \(start) → \(end)")
            }
            if slots.count > 8 { lines.append("… 另有 \(slots.count - 8) 段 / \(slots.count - 8) more") }
        }
        if let summary = outcome.fields["summary"]?.stringValue { lines.append(summary) }
        if let path = outcome.fields["path"]?.stringValue, !summary(path) { lines.append("文件 / file: \(path)") }
        if let target = outcome.fields["target"]?.stringValue { lines.append("目标 / target: \(target)") }
        if let message = outcome.fields["message"]?.stringValue { lines.append(message) }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func summary(_ text: String) -> Bool { text.isEmpty }

    // MARK: NodeConsoleFacade

    public func snapshot() async -> ConsoleSnapshot {
        async let profile = environment.profile()
        async let plan = environment.plan()
        async let load = environment.loadSample()
        async let toolchain = environment.toolchain()
        async let install = environment.installState()
        async let identity = signaling.identity()
        async let bridge = signaling.status()
        async let pairing = signaling.currentOffer()
        async let paired = signaling.pairedDevices()
        async let descriptors = engines.descriptors()
        async let runtimes = engines.runtimes()
        async let mesh = engines.meshSummary()
        async let lockdowns = engines.recentLockdowns()
        async let vaults = engines.recentVaults()
        async let events = hub.replay()

        let current = await settings.current()
        let hardware = await profile
        let backlog = await events
        let loadValue = await load
        let computeValue: ComputeSnapshot
        if let compute {
            computeValue = await compute.snapshot(load: loadValue)
        } else {
            computeValue = ComputeSnapshot.off(
                current.computeConfig,
                memoryPressure: loadValue.memoryPressure.rawValue
            )
        }
        return ConsoleSnapshot(
            node: await identity,
            hardware: hardware,
            // The ladder the page paints is the ladder the engines will run, so it
            // has to carry the owner's model selection rather than only the tier.
            plan: (await plan).applying(selection: current.llmModelOverride, memoryGB: hardware.memoryGB),
            load: loadValue,
            toolchain: await toolchain,
            install: await install,
            bridge: await bridge,
            pairing: await pairing,
            pairedDevices: await paired,
            descriptors: await descriptors,
            engines: await runtimes,
            settings: current,
            mesh: await mesh,
            recentResults: Array(recent.suffix(20)),
            lockdowns: await lockdowns,
            vaults: await vaults,
            consoleURL: consoleURLString,
            eventsBacklog: Array(backlog.suffix(60)),
            privacy: await privacySnapshot(saved: current),
            update: await updateSnapshotValue(),
            discover: await discoverSnapshotValue(),
            godsEye: await godsEyeSnapshotValue(),
            assistant: await assistantSnapshotValue(),
            watchdog: await watchdog?.card() ?? .disabled,
            model: await modelCardValue(saved: current),
            compute: computeValue,
            delistd: await delistdSnapshotValue(from: current),
            cctvql: await cctvqlSnapshotValue(from: current),
            externalIM: await externalIM?.snapshot() ?? .disabled,
            deviceRegistry: await deviceRegistry?.snapshot() ?? .disabled,
            resourcePolicy: await resourcePolicy?.snapshot() ?? .disabled,
            agentLeases: await agentLeases?.snapshot() ?? .disabled,
            hardwareBench: await hardwareBench?.snapshot() ?? .disabled
        )
    }

    /// The model card's data: the saved switch, the live pull, and whether the
    /// assistant's configured model actually answers. `isReady` is the adapter's
    /// TTL-cached probe (60 s), so an open console costs at most one loopback
    /// round trip a minute — and none at all in lightweight mode.
    private func modelCardValue(saved: NodeSettings) async -> LocalModelCard {
        let lightweight = saved.isLightweight
        let pull = await modelPull.current()
        let ready: Bool
        if lightweight {
            ready = false
        } else if let assistantInkling {
            ready = await assistantInkling.isReady()
        } else {
            // No adapter means the assistant is off; the pull card's own verified
            // `/api/tags` read is then the only honest readiness signal.
            ready = pull.isReady
        }
        return LocalModelCard.resolve(
            lightweight: lightweight,
            modelRef: saved.assistantConfig.normalised.inkling.model,
            modelReady: ready,
            pull: pull
        )
    }

    /// `nonisolated` because the protocol requirement is synchronous: the console
    /// calls it once per SSE connection, and hopping through the actor would
    /// serialise every browser tab behind whatever the node is rendering.
    public nonisolated func events() -> AsyncStream<ConsoleEvent> {
        let hub = self.hub
        return AsyncStream { continuation in
            let task = Task {
                for await event in await hub.subscribe() {
                    continuation.yield(event)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func startInstall() async {
        await hub.publish(.install, "控制台触发一键部署 / deploy requested from console", level: .notice)
        await environment.startInstall()
    }

    public func cancelInstall() async {
        await hub.publish(.install, "控制台触发取消部署 / deploy cancel requested", level: .warning)
        await environment.cancelInstall()
    }

    public func installStatus() async -> InstallState {
        await environment.installState()
    }

    public func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {
        _ = await settings.mutate { document in
            document.enginesEnabled[kind.rawValue] = enabled
        }
        await engines.setEnabled(kind, enabled: enabled)
        await hub.publish(
            .engine,
            "\(kind.displayNameEn) \(enabled ? "已启用 / enabled" : "已停用 / disabled")",
            level: .notice,
            payload: ["engine": .string(kind.rawValue), "enabled": .bool(enabled)]
        )
    }

    public func rotatePairing() async -> PairingOffer? {
        let offer = await signaling.rotateOffer()
        if let offer {
            await hub.publish(
                .pairing,
                "已生成新的配对二维码 / new pairing offer minted",
                level: .notice,
                payload: [
                    "expiresIn": .int(offer.secondsRemaining()),
                    // The event log outlives the offer and is readable from the
                    // drawer, so it keeps the masked envelope, never the credential.
                    "pairing": .string(
                        (try? OpaquePairingCodec.pairingLink(offer.code))
                            .map(OpaquePairingCodec.mask) ?? "…"
                    )
                ]
            )
        }
        return offer
    }

    public func generatePairing() async -> PairingGeneration? {
        guard let offer = await rotatePairing() else { return nil }
        // The SVG comes from the bridge after the mint, so it always encodes the
        // offer in *this* answer. A nil SVG still ships the offer; the page then
        // paints the PNG route, which carries the same sealed bytes.
        return PairingGeneration(offer: offer, svg: await signaling.pairingSVG())
    }

    public func pairingQR(pixelSize: Int) async -> QRAsset? {
        await signaling.qrAsset(pixelSize: pixelSize)
    }

    public func revokePairing(publicKey: String) async -> Bool {
        let revoked = await signaling.revokeDevice(publicKey: publicKey)
        guard revoked else { return false }
        await hub.publish(
            .pairing,
            "已撤销设备 / device revoked: \(TextKit.truncate(publicKey, to: 16))",
            level: .warning
        )
        return true
    }

    public func updateSettings(_ incoming: NodeSettings) async -> NodeSettings {
        let existing = await settings.current()
        // The console posts the whole document, so a browser tab that was opened
        // before the node rotated its engine switches must not silently re-enable
        // something the owner switched off in the menu bar in the meantime. Merge
        // the switches the node owns and keep everything the owner edits here.
        var merged = incoming
        merged.enginesEnabled = existing.enginesEnabled.merging(incoming.enginesEnabled) { _, new in new }
        merged.mesh.accruedPoints = existing.mesh.accruedPoints
        merged.mesh.settledJobs = existing.mesh.settledJobs
        merged.sentinel.lastLockAt = existing.sentinel.lastLockAt
        merged.ark.lastHeartbeatAt = existing.ark.lastHeartbeatAt
        merged.ark.releasedAt = existing.ark.releasedAt
        // The compute policy is owned by its own card route. A tab that was open
        // before the owner changed it must not silently roll the policy back. Same
        // for the Delistd and cctvQL connectors: enable/disable belongs to their
        // cards.
        merged.compute = existing.compute
        merged.delistd = existing.delistd
        merged.cctvql = existing.cctvql
        merged.externalIM = existing.externalIM
        // The signed-update card owns the policy. The settings form still owns
        // the legacy manifest fields, so only the policy is carried over — a
        // tab opened before a policy change must not roll it back.
        var updates = merged.updates ?? existing.updates ?? UpdateConfig.disabled
        updates.policy = existing.updateConfig.policy
        merged.updates = updates
        merged = Self.synchronisingMCPTier(merged)
        let stored = await settings.apply(merged)
        // The bridges read their switches, directories and timezone out of the same
        // document, so saving it is the only way they change.
        await configurePrivacy(from: stored)
        await configureDelistd(from: stored)
        await configureCctvQL(from: stored)
        await configureUpdates(from: stored)
        await configureDiscover(from: stored)
        // After the privacy stack: a save may have rebuilt it, and the Gods Eye
        // bridge must hold the MCP bridge that is actually serving requests.
        await configureGodsEye(from: stored)
        await configureAssistant(from: stored)
        await assistant?.setLightweight(stored.isLightweight)
        await configureCompute(from: stored)
        await configureGovernance(from: stored)
        await configureExternalIM(from: stored)
        await configureSparkleUpdate(from: stored)
        await applyChannelDelivery(from: stored)
        await hub.publish(
            .settings,
            "配置已保存（修订 \(stored.revision)）/ settings saved",
            level: .success,
            payload: ["revision": .int(stored.revision)]
        )
        return stored
    }

    /// Builds the secret-free download. `exportDocument` blanks every
    /// `NodeConfiguration.sensitivePaths` value inside the returned bytes, so
    /// nothing here may re-attach one.
    public func exportConfiguration() async throws -> Data {
        try NodeConfiguration.exportDocument(await settings.current())
    }

    /// Validates the document, applies it through the same merge path the
    /// settings form uses (node-owned switches and the per-card policies keep
    /// their current values, local secrets win), and answers with what was
    /// actually persisted rather than with what was submitted.
    public func importConfiguration(_ data: Data) async throws -> ConfigurationImportOutcome {
        let current = await settings.current()
        let outcome = try NodeConfiguration.importDocument(data, into: current)
        let stored = await updateSettings(outcome.settings)
        return ConfigurationImportOutcome(
            settings: stored,
            report: outcome.report,
            preservedLocalSecrets: outcome.preservedLocalSecrets
        )
    }

    /// Parses a human-typed `::popopx_sys::NODE_CMD::service::action::payload`
    /// line from the console's developer drawer. Commands injected this way are
    /// marked `authenticated: false`: they came from the owner's own browser on
    /// the loopback interface, not from a paired device key, and engines that care
    /// can check the flag.
    public func submitWireCommand(_ text: String) async -> CommandResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let command = NodeConsole.parse(wire: trimmed) else {
            return CommandResult(
                engine: .shadowCos,
                ok: false,
                headline: "无法解析指令 / could not parse",
                body: "期望格式 / expected: \(NodeWire.commandPrefix){serviceId}::{action}::{payload}"
            )
        }
        // The drawer speaks the same grammar as the phone, so a card copied out of
        // the chat can be pasted here and approved locally.
        if command.serviceId == "updates" {
            let result = await handleUpdateCommand(command, source: "console-drawer")
            record(result)
            await hub.publish(.update, result.cardText, level: result.ok ? .success : .warning)
            return result
        }
        if command.serviceId == "discover" {
            return await routeDiscover(command)
        }
        if command.serviceId == "assistant" {
            let result = await handleAssistantCommand(command, source: "console-drawer")
            record(result)
            await hub.publish(.result, result.cardText, level: result.ok ? .success : .error)
            return result
        }
        if command.serviceId == "compute" {
            let result = await handleComputeCommand(command, source: "console-drawer")
            record(result)
            await hub.publish(.result, result.cardText, level: result.ok ? .success : .error)
            return result
        }
        if command.serviceId == "governance" {
            let result = await handleGovernanceCommand(command, source: "console-drawer")
            record(result)
            await hub.publish(.result, result.cardText, level: result.ok ? .success : .error)
            return result
        }
        if command.serviceId == "channels" {
            let result = await handleChannelsCommand(command, source: "console-drawer")
            record(result)
            await hub.publish(.result, result.cardText, level: result.ok ? .success : .error)
            return result
        }
        if command.serviceId == ExternalIMPolicy.phoneServiceID {
            let result = await handleExternalIMCommand(command, source: "console-drawer")
            record(result)
            await hub.publish(.result, result.cardText, level: result.ok ? .success : .error)
            return result
        }
        if let call = PrivacyToolRoute.parseCommand(
            serviceId: command.serviceId,
            action: command.action,
            payload: command.payload
        ) {
            var shaped = call
            shaped.source = "console-drawer"
            let outcome = await privacyTool(shaped)
            let result = Self.toolResult(outcome, command: command)
            record(result)
            await hub.publish(.result, result.cardText, level: result.ok ? .success : .error)
            return result
        }
        // Post-runtime P0: the drawer is the owner's loopback console, so an
        // engine command here rides the funnel behind an operator session.
        // The deterministic lockdown and the cancel grammar keep their
        // out-of-band paths.
        let result: CommandResult
        if let coordinated = await coordinatedEngineRoute(command, origin: .localConsole) {
            result = coordinated
        } else {
            result = await engines.execute(command)
        }
        record(result)
        await hub.publish(.result, result.cardText, level: result.ok ? .success : .error)
        return result
    }

    public func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        await invokeEngine(kind, action: action, payload: payload, executionID: UUID())
    }

    public func invokeEngine(
        _ kind: EngineKind,
        action: String,
        payload: [String: JSONValue],
        executionID: UUID
    ) async -> CommandResult {
        // Post-runtime P0: the console click converges through the one funnel
        // behind an operator session. The caller-minted execution id is
        // forwarded unchanged, so a later `cancelEngineExecution` by id still
        // reaches this run. Without the funnel (assembly failed) the old
        // handle path stays, keeping the engine's own gates in front.
        let result: CommandResult
        if let coordinator = executionCoordinator, let registry = principalRegistry {
            do {
                let session = try await registry.mintOperatorSession(
                    capabilities: NodeExecutionCoordinator.grantedOperations
                )
                let report = await coordinator.execute(
                    session: session,
                    engine: kind.rawValue,
                    action: action,
                    payload: payload,
                    origin: .localConsole,
                    executionID: executionID
                )
                if let engineResult = report.engineResult {
                    result = engineResult
                } else {
                    result = CommandResult.failure(
                        kind,
                        "\(report.outcome.rawValue)：\(report.detail)",
                        category: report.outcome == .refused || report.outcome == .blocked
                            ? .permission
                            : .nonRetryable
                    )
                }
            } catch {
                result = CommandResult.failure(
                    kind,
                    "执行主体校验失败 / identity refused: \(error)",
                    category: error.nodeErrorCategory ?? .permission
                )
            }
        } else {
            result = await legacyEngineInvoke(
                kind, action: action, payload: payload, executionID: executionID)
        }
        record(result)
        await hub.publish(.result, result.cardText, level: result.ok ? .success : .error)
        return result
    }

    /// P1-02: the console goes through the engine handle, the same interface
    /// every other caller sees. The handle delegates straight to `invoke`,
    /// so routing, gating and metrics are unchanged. The execution id is
    /// registered on the node, which is what lets a later console request
    /// cancel this run through a different handle.
    private func legacyEngineInvoke(
        _ kind: EngineKind,
        action: String,
        payload: [String: JSONValue],
        executionID: UUID
    ) async -> CommandResult {
        if let node = engines as? TenBusinessEngines,
           let handle = await node.engineHandle(kind.rawValue) {
            return await handle.execute(
                action: action,
                payload: payload,
                executionID: executionID,
                origin: .localConsole
            )
        } else if let node = engines as? TenBusinessEngines {
            return await node.invoke(kind, action: action, payload: payload, origin: .localConsole)
        } else {
            return await engines.invoke(kind, action: action, payload: payload)
        }
    }

    /// Cancels an execution started with a console-supplied id. The registry
    /// is node-wide, so this needs no engine name and no handle identity.
    public func cancelEngineExecution(_ executionID: UUID) async -> EngineCancellationOutcome {
        guard let node = engines as? TenBusinessEngines else { return .unsupported }
        let outcome = await node.cancelExecution(executionID)
        if outcome == .cancelled {
            await hub.publish(
                .engine,
                "已取消执行 / execution cancelled: \(TextKit.truncate(executionID.uuidString, to: 8))",
                level: .warning
            )
        }
        return outcome
    }

    /// P1-07: the live `EngineScheduler` queues behind `/api/health`. Sources
    /// are named so a reader can tell the compute queue from the command
    /// gateway without ordering assumptions.
    public func schedulerDiagnostics() async -> [SchedulerMetrics] {
        var metrics: [SchedulerMetrics] = []
        if let computeScheduler {
            var row = SchedulerMetrics.scheduler(
                await computeScheduler.snapshot(),
                records: await computeScheduler.records(limit: 100)
            )
            row.source = "compute-scheduler"
            metrics.append(row)
        }
        if let gatewayQueue {
            var row = SchedulerMetrics.scheduler(
                await gatewayQueue.snapshot(),
                records: await gatewayQueue.records(limit: 100)
            )
            row.source = "command-gateway"
            metrics.append(row)
        }
        // P4-F14: the agent pipeline's scheduler used to be invisible here and
        // kept no history. It now persists terminal records and reports them.
        if let agentScheduler {
            var row = SchedulerMetrics.scheduler(
                await agentScheduler.snapshot(),
                records: await agentScheduler.records(limit: 100)
            )
            row.source = "agent-pipeline"
            metrics.append(row)
        }
        return metrics
    }

    /// Reveals an artifact in Finder. The path comes from the browser, so it is
    /// refused unless it resolves inside the node's own data directory — otherwise
    /// a console bug would turn into "open any path the owner has never seen".
    public func openInFinder(path: String) async {
        guard let url = AppPaths.resolveContained(userPath: path) else {
            await hub.publish(
                .system,
                "拒绝访问节点数据目录之外的路径 / refused a path outside the node data directory",
                level: .warning,
                payload: ["probe": .string(Digest.short(Data(path.utf8), length: 8))]
            )
            return
        }
        await MainActor.run {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    // MARK: NodeConsoleFacade — privacy bridges

    /// The panel's data. With no stack built, the answer is the honest one: every
    /// switch off, nothing pending, nothing ever written.
    private func privacySnapshot(saved: NodeSettings) async -> PrivacyBridgeSnapshot {
        guard let privacy else {
            return PrivacyBridgeSnapshot(
                calendarAllowed: false,
                workspaceReadAllowed: false,
                workspaceWriteAllowed: false,
                eventAuthorization: PrivacyAuthorization.notDetermined,
                directories: [],
                reachableDirectories: [],
                pendingProposals: [],
                bookings: [],
                auditLog: [],
                notifyOnProposal: true,
                // Even with nothing switched on, the console edits the saved
                // document rather than an empty one.
                bridges: saved.bridges.normalised
            )
        }
        return await privacy.engine.snapshot()
    }

    public func privacyTool(_ call: PrivacyToolCall) async -> PrivacyToolResponse {
        guard let privacy else {
            return PrivacyToolResponse.failure(
                503,
                "隐私桥接未启用 / the privacy bridge is switched off",
                extra: ["switch": .string(call.namespace.rawValue)]
            )
        }
        // Swept on the way past the door, so a proposal that aged out while nobody
        // was looking is expired before it can be approved, and the answer the
        // caller gets is the same one the panel will show afterwards.
        await privacy.ledger.expire()
        let outcome = await privacy.engine.handle(call)
        await hub.publish(
            .privacy,
            "\(call.namespace.rawValue) · \(call.action) → \(outcome.ok ? "已受理 / answered" : "已拒绝 / refused")",
            level: outcome.ok ? .notice : .warning,
            payload: [
                "namespace": .string(call.namespace.rawValue),
                "action": .string(call.action),
                "status": .int(outcome.status),
                "source": .string(call.source)
            ]
        )
        return outcome
    }

    /// Applies a console 「批准 / 驳回」 click.
    ///
    /// The receipt is minted here rather than handed to the page: the panel's poll
    /// carries proposal ids, and a payload that also carried the signing token would turn
    /// any leak of the console response into a write capability. The ledger still sees
    /// the same `id + verb` HMAC it does for a phone card reply, so both entry points
    /// walk one validated road to the executor and neither can approve a proposal other
    /// than the one it was shown.
    public func privacyDecision(domain: String, id: String, verb: String) async -> PrivacyToolResponse {
        guard let privacy, let namespace = PrivacyToolRoute.namespace(accepting: domain) else {
            return PrivacyToolResponse.failure(
                503,
                "隐私桥接未启用 / the privacy bridge is switched off",
                extra: ["switch": .string(domain)]
            )
        }
        await privacy.ledger.expire()
        let receipt = await privacy.ledger.receipt(id: id, verb: verb)
        let call = PrivacyToolCall(
            namespace: namespace,
            action: verb,
            id: id,
            payload: ["receipt": .string(receipt)],
            source: "console"
        )
        let outcome = await privacy.engine.handle(call)
        await hub.publish(
            .privacy,
            "控制台\(verb == PrivacyToolAction.approve ? "批准" : "驳回") · \(domain) · \(outcome.ok ? "已执行 / applied" : "未执行 / not applied")",
            level: outcome.ok ? .notice : .warning,
            payload: [
                "namespace": .string(domain),
                "action": .string(verb),
                "status": .int(outcome.status),
                "source": .string("console")
            ]
        )
        return outcome
    }

    /// Console-only: raises the TCC dialog. No tool route reaches this, because an
    /// authorization grant is the one thing a caller must not be able to ask for.
    public func requestCalendarAccess() async -> String {
        guard let privacy else { return PrivacyAuthorization.notDetermined }
        let state = await privacy.engine.requestCalendarAccess()
        await hub.publish(
            .privacy,
            "日历授权状态 · \(state) / calendar authorization state",
            level: state == PrivacyAuthorization.denied ? .warning : .notice,
            payload: ["authorization": .string(state)]
        )
        return state
    }

    /// The 「本地能力发现」 card. `force` is the 「立即探测」 button, so it is the only path
    /// that waits; a poll reads the cache.
    public func discoverySnapshot(force: Bool) async -> DiscoverySnapshot {
        let snapshot = await discovery.snapshot(force: force)
        if force {
            await hub.publish(
                .system,
                "本地能力探测完成 · \(snapshot.capabilities.count) 项 / capability scan finished",
                level: .notice,
                payload: [
                    "capabilities": .int(snapshot.capabilities.count),
                    "scannedAt": .string(snapshot.scannedAt)
                ]
            )
        }
        return snapshot
    }

    /// Console-only: one credential into the Keychain, and the *reference* into the settings
    /// document. The value itself is never stored, echoed, or logged — the settings write
    /// carries `smarthome/mqtt/password`, not the password.
    public func storeHubCredential(bridge: String, serverID: String, secret: String) async -> PrivacyToolResponse {
        guard let privacy else {
            return PrivacyToolResponse.failure(503, "本节点没有桥接栈 / this node has no bridge stack")
        }
        let outcome = await privacy.engine.storeHubCredential(bridge: bridge, serverID: serverID, secret: secret)
        guard outcome.ok, let reference = outcome.fields["reference"]?.stringValue else {
            // The refusal text names the reason and never the value, so forwarding it whole is
            // safe; nothing here concatenates `secret`.
            return outcome
        }
        let current = await settings.current()
        var hubs = current.hubs
        switch bridge.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "hometoken": hubs.smartHome.homeAssistantTokenRef = reference
        case "mqttpassword": hubs.smartHome.mqttPasswordRef = reference
        case "caldav":
            if let index = hubs.calDav.servers.firstIndex(where: { $0.id == serverID }) {
                hubs.calDav.servers[index].passwordRef = reference
            }
        default: break
        }
        let stored = await settings.apply(current.withHubs(hubs))
        await privacy.engine.applyHubConfig(stored.hubs)
        await hub.publish(
            .privacy,
            "凭据已存入钥匙串 · \(bridge) / credential stored in the Keychain",
            level: .success,
            payload: ["bridge": .string(bridge), "reference": .string(reference)]
        )
        return PrivacyToolResponse(ok: true, status: 200, fields: [
            "ok": .bool(true),
            "reference": .string(reference),
            "stored": .bool(true),
            "revision": .int(stored.revision),
            "detail": .string("已加密存入 macOS 钥匙串，设置文件仅记录引用 / stored encrypted in the Keychain; the settings document holds the reference only")
        ])
    }

    // MARK: NodeConsoleFacade — personal assistant

    public func assistantControl(verb: String) async -> AssistantControlReport {
        guard let assistant else {
            return .refused("私人助手未开启 / the assistant is off", snapshot: await assistantSnapshotValue())
        }
        let report = await assistant.control(verb: verb)
        await hub.publish(
            .system,
            "私人助手 · \(report.outcome)",
            level: report.ok ? .notice : .warning,
            payload: ["verb": .string(verb), "outcome": .string(report.outcome)]
        )
        return report
    }

    public func assistantDecision(id: String, verb: String) async -> AssistantDecisionReport {
        guard let assistant else {
            return AssistantDecisionReport(
                ok: false, outcome: "refused",
                detail: "私人助手未开启 / the assistant is off",
                assistant: await assistantSnapshotValue()
            )
        }
        let report = await assistant.consoleDecide(proposalID: id, verb: verb)
        await hub.publish(
            .system,
            "私人助手审批 · \(report.outcome)",
            level: report.ok ? .success : .warning,
            payload: ["outcome": .string(report.outcome)]
        )
        return report
    }

    /// Console-only, like `storeHubCredential`: the value goes to the assistant's
    /// Keychain store and the reply is the reference. Nothing here echoes it.
    public func storeMailCredential(kind: String, secret: String) async -> AssistantCredentialReport {
        guard let assistant else {
            return AssistantCredentialReport(
                ok: false,
                detail: "私人助手未开启 / the assistant is off",
                reference: "",
                assistant: await assistantSnapshotValue()
            )
        }
        let report = await assistant.storeMailCredential(kind: kind, secret: secret)
        await hub.publish(
            .system,
            report.ok ? "邮箱凭据已存入钥匙串 / mail credential stored" : "邮箱凭据未存入 / mail credential refused",
            level: report.ok ? .success : .warning,
            payload: ["kind": .string(kind), "reference": .string(report.reference)]
        )
        return report
    }

    // MARK: NodeConsoleFacade — ephemeral compute

    /// The console card's one control surface. Policy changes are persisted to
    /// `config/settings.json` here, so a restart keeps the owner's choice; job
    /// verbs (`terminate`, `probe`, `purge`, `status`) never touch settings.
    public func computeControl(_ request: ComputeControlRequest) async -> ComputeControlReport {
        let current = await settings.current()
        guard let compute else {
            return .refused(
                "计算执行器未装配 / compute is not assembled",
                verb: request.verb,
                snapshot: ComputeSnapshot.off(current.computeConfig)
            )
        }
        switch request.verb {
        case "status":
            let snapshot = await compute.snapshot()
            return ComputeControlReport(
                ok: true, verb: request.verb, outcome: "status",
                detail: "已刷新 / refreshed", compute: snapshot
            )
        case "probe":
            return await compute.probe()
        case "purge":
            return await compute.purge()
        case "terminate":
            guard let taskID = request.taskID, !taskID.isEmpty else {
                return .refused(
                    "缺少任务 ID / missing task id", verb: request.verb,
                    snapshot: await compute.snapshot()
                )
            }
            return await compute.terminate(taskID: taskID)
        case "configure":
            var config = current.computeConfig
            if let enabled = request.enabled { config.enabled = enabled }
            if let profile = request.profile.flatMap(ComputeProfile.init(rawValue:)) { config.profile = profile }
            if let retention = request.retention.flatMap(ComputeRetentionMode.init(rawValue:)) {
                config.defaultRetention = retention
            }
            let stored = await settings.apply(current.withCompute(config.normalised))
            await configureCompute(from: stored)
            await hub.publish(
                .settings,
                config.enabled
                    ? "计算执行器已开启 / compute enabled"
                    : "计算执行器已关闭 / compute disabled",
                level: .success,
                payload: [
                    "enabled": .bool(config.enabled),
                    "profile": .string(config.profile.rawValue)
                ]
            )
            return ComputeControlReport(
                ok: true, verb: request.verb, outcome: config.enabled ? "enabled" : "disabled",
                detail: "策略已写入配置 / policy saved to settings",
                compute: await compute.snapshot()
            )
        default:
            return .refused(
                "未知计算操作 / unknown compute verb: \(request.verb)", verb: request.verb,
                snapshot: await compute.snapshot()
            )
        }
    }

    // MARK: NodeConsoleFacade — agent leases and hardware benchmark

    /// The console card's one control surface. `issue` is answered with a
    /// plaintext token exactly once; every other verb sees digests only. A
    /// successful revoke also cancels the lease's in-flight invocations, so the
    /// kill switch reaches work that passed the gate before the ledger flipped.
    public func agentLeaseControl(_ request: AgentLeaseControlRequest) async -> AgentLeaseControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let agentLeases else {
            return AgentLeaseControlReport(
                ok: false, verb: verb, outcome: "disabled",
                detail: "Agent 租约管理器未装配 / the lease manager is not assembled",
                leases: .disabled
            )
        }
        var report = await agentLeases.control(request)
        if report.ok {
            let cancelled: Int
            switch verb {
            case "revoke":
                let id = (request.leaseID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                cancelled = id.isEmpty ? 0 : await leaseInvocations.cancelAll(for: id)
            case "revokeall", "revoke_all":
                cancelled = await leaseInvocations.cancelEverything()
            default:
                cancelled = 0
            }
            if cancelled > 0 {
                report.detail += " · 已中止 \(cancelled) 个在途调用 / \(cancelled) in-flight invocation(s) cancelled"
            }
        }
        if report.ok, verb != "status" {
            await hub.publish(
                .system,
                "Agent 租约 · \(report.outcome) / lease \(report.outcome)",
                level: .notice,
                payload: [
                    "verb": .string(verb),
                    "active": .int(report.leases.activeCount)
                ]
            )
        }
        return report
    }

    // MARK: NodeConsoleFacade — P2 agent pipeline

    /// One tool call through the full pipeline. The result is announced on the
    /// console only after the pipeline stamped its receipt, so a green row can
    /// never describe a call whose ledger write failed.
    public func agentInvoke(_ request: AgentPipelineInvokeRequest) async -> Result<AgentPipelineInvokeReport, AgentPipelineError> {
        guard let agentPipeline else {
            return .failure(.engineUnavailable("Agent 管线未装配 / the agent pipeline is not assembled"))
        }
        let invocation = AgentInvocationRequest(
            requestID: request.requestId,
            agentID: request.agentId,
            deviceFingerprint: request.deviceFingerprint,
            leaseToken: request.lease,
            toolID: request.toolId,
            arguments: request.arguments,
            idempotencyKey: request.idempotencyKey
        )
        do {
            switch try await mirroredAgentInvoke(agentPipeline, invocation) {
            case let .completed(taskID, executionID, result, receiptID, guarantee):
                record(result)
                await hub.publish(.result, result.cardText, level: result.ok ? .success : .error)
                return .success(AgentPipelineInvokeReport(
                    outcome: "completed",
                    taskId: taskID,
                    executionId: executionID,
                    receiptId: receiptID,
                    guarantee: guarantee.rawValue,
                    result: result
                ))
            case let .waitingApproval(taskID, approvalRequestID):
                await hub.publish(
                    .system,
                    "Agent 调用等待审批 / an agent call is waiting for the owner",
                    level: .notice,
                    payload: ["task": .string(taskID), "approval": .string(approvalRequestID)]
                )
                return .success(AgentPipelineInvokeReport(
                    outcome: "waitingApproval",
                    taskId: taskID,
                    approvalRequestId: approvalRequestID
                ))
            case let .deduplicated(receipt):
                return .success(AgentPipelineInvokeReport(
                    outcome: "deduplicated",
                    executionId: receipt.executionID,
                    receiptId: receipt.id,
                    guarantee: receipt.guarantee.rawValue
                ))
            }
        } catch let error as AgentPipelineError {
            return .failure(error)
        } catch {
            return .failure(.engineRefused(String(describing: error)))
        }
    }

    /// The owner's pending-approval surface. `approve` mints the receipt inside
    /// the gate; the requester redeems it on its next invoke with the same
    /// request id, so nothing here ever hands the page a receipt.
    public func agentApprovalControl(_ request: AgentApprovalControlRequest) async -> AgentApprovalControlReport {
        await applyApprovalControl(request, by: "console")
    }

    /// One decision path for every surface: the console passes `"console"`,
    /// the P4-06 phone handler passes `"phone"`, and the receipt's
    /// `decidedBy` plus the mesh audit record which surface the owner used.
    private func applyApprovalControl(
        _ request: AgentApprovalControlRequest,
        by surface: String
    ) async -> AgentApprovalControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let agentApprovals else {
            return AgentApprovalControlReport(
                ok: false,
                verb: verb,
                detail: "Agent 管线未装配 / the agent pipeline is not assembled",
                pending: []
            )
        }
        switch verb {
        case "list":
            return AgentApprovalControlReport(
                ok: true,
                verb: verb,
                detail: "pending approvals",
                pending: await agentApprovals.pending()
            )
        case "approve", "approved", "deny", "denied":
            let requestID = (request.requestId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !requestID.isEmpty else {
                return AgentApprovalControlReport(
                    ok: false, verb: verb,
                    detail: "requestId 必填 / requestId is required",
                    pending: await agentApprovals.pending()
                )
            }
            do {
                let receipt = try await agentApprovals.decide(requestID: requestID, verb: verb, by: surface)
                // R-53: the owner's decision is part of the mesh audit chain
                // (consumption is recorded by the pipeline observer).
                if let meshRuntime {
                    _ = try? await meshRuntime.audit.append(
                        kind: receipt == nil ? .approvalDenied : .approvalGranted,
                        subject: requestID,
                        detail: "decided by \(surface)"
                    )
                }
                await hub.publish(
                    .system,
                    receipt == nil
                        ? "Agent 审批已拒绝 / agent approval denied"
                        : "Agent 审批已批准 / agent approval granted",
                    level: receipt == nil ? .warning : .success,
                    payload: ["requestId": .string(requestID)]
                )
                return AgentApprovalControlReport(
                    ok: true,
                    verb: verb,
                    detail: receipt == nil ? "denied" : "approved",
                    pending: await agentApprovals.pending()
                )
            } catch let error as AgentApprovalError {
                return AgentApprovalControlReport(
                    ok: false,
                    verb: verb,
                    detail: "\(error)",
                    pending: await agentApprovals.pending()
                )
            } catch {
                return AgentApprovalControlReport(
                    ok: false,
                    verb: verb,
                    detail: String(describing: error),
                    pending: await agentApprovals.pending()
                )
            }
        default:
            return AgentApprovalControlReport(
                ok: false, verb: verb,
                detail: "未知审批指令 / unknown approval verb",
                pending: await agentApprovals.pending()
            )
        }
    }

    // MARK: NodeConsoleFacade — P4-01 agent workspace

    /// P4-01: the operator's agent lifecycle surface. All logic lives in the
    /// library's `AgentWorkspaceService` (so it is testable with real stores);
    /// this method only adds the console announcement.
    public func agentRegistryControl(_ request: AgentRegistryRequest) async -> AgentRegistryReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let agentWorkspace else {
            return AgentRegistryReport(
                ok: false, verb: verb,
                detail: "Agent 管线未装配 / the agent pipeline is not assembled",
                agents: []
            )
        }
        let report = await agentWorkspace.registryControl(request)
        if report.ok, verb != "list" {
            await hub.publish(
                .system,
                "Agent 台账已更新 / agent registry updated",
                level: verb == "register" ? .notice : .warning,
                payload: ["verb": .string(verb)]
            )
        }
        return report
    }

    /// P4-01: grant issuance is the only way an agent becomes executable. The
    /// service validates engines and tools against the live catalog/registry.
    public func agentGrantControl(_ request: AgentGrantRequest) async -> AgentGrantReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let agentWorkspace else {
            return AgentGrantReport(
                ok: false, verb: verb,
                detail: "Agent 管线未装配 / the agent pipeline is not assembled",
                grants: []
            )
        }
        let report = await agentWorkspace.grantControl(request)
        if report.ok, verb != "list" {
            await hub.publish(
                .system,
                "能力台账已更新 / capability ledger updated",
                level: verb == "issue" ? .notice : .warning,
                payload: ["verb": .string(verb), "grants": .int(report.grants.count)]
            )
        }
        return report
    }

    /// P4-01: the Task Center is read-only; the service applies the
    /// `needsAttention` rule for tasks stranded by a restart.
    public func agentTaskCenter(_ request: AgentTaskCenterRequest) async -> AgentTaskCenterReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let agentWorkspace else {
            return AgentTaskCenterReport(
                ok: false, verb: verb,
                detail: "Agent 管线未装配 / the agent pipeline is not assembled",
                tasks: []
            )
        }
        return await agentWorkspace.taskCenter(request)
    }

    /// P4-01: templates bound to tools that are actually registered right now.
    public func agentTemplateList() async -> [AgentTaskTemplate] {
        guard let agentWorkspace else { return [] }
        return await agentWorkspace.templateList()
    }

    /// P4-02: the workflow operator surface. The coordinator runs steps through
    /// the same pipeline as `agentInvoke`; this override only adds the console
    /// announcement for mutations. A `list` stays silent.
    public func workflowControl(_ request: WorkflowControlRequest) async -> WorkflowControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let workflowCoordinator else {
            return WorkflowControlReport(
                ok: false, verb: verb,
                detail: "工作流协调器未装配 / the workflow coordinator is not assembled"
            )
        }
        let report = await workflowCoordinator.control(request)
        if report.ok, verb != "list" {
            await hub.publish(
                .system,
                "工作流指令已执行 / workflow verb executed: \(verb)",
                level: verb == "cancel" ? .warning : .notice,
                payload: ["verb": .string(verb), "detail": .string(report.detail)]
            )
        }
        return report
    }

    /// P4-04: the knowledge base surface. The handler maps verbs onto the
    /// store and always answers with the fresh ledger state; this override
    /// only adds the console announcement for mutations. Reads stay silent.
    public func knowledgeControl(_ request: KnowledgeControlRequest) async -> KnowledgeControlReport {
        guard let knowledgeControl else {
            return KnowledgeControlReport.unavailable(verb: request.verb)
        }
        let report = await knowledgeControl.control(request)
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if report.ok, verb != "list", verb != "search" {
            await hub.publish(
                .system,
                "知识库指令已执行 / knowledge verb executed: \(verb)",
                level: verb == "erase" || verb == "remove" ? .warning : .notice,
                payload: ["verb": .string(verb), "detail": .string(report.detail)]
            )
        }
        return report
    }

    public func knowledgeUpload(collectionID: String, filename: String, data: Data) async -> KnowledgeControlReport {
        guard let knowledgeControl else {
            return KnowledgeControlReport.unavailable(verb: "import")
        }
        return await knowledgeControl.upload(collectionID: collectionID, filename: filename, data: data)
    }

    /// P4-07: the notification center surface. Delivery state (including a
    /// denied permission) is answered inside the report, so the console can
    /// show why no banner appeared.
    public func notificationsControl(_ request: NotificationControlRequest) async -> NotificationControlReport {
        guard let notificationCenter else {
            return NotificationControlReport.unavailable(verb: request.verb)
        }
        return await notificationCenter.control(request)
    }

    /// P4-08: backup list/verify/restore/erase. A facade without a service
    /// refuses instead of pretending an empty archive.
    public func backupControl(_ request: BackupControlRequest) async -> BackupControlReport {
        guard let backupService else {
            return BackupControlReport.unavailable(verb: request.verb)
        }
        return await backupService.control(request)
    }

    public func backupCreate() async -> BackupControlReport {
        guard let backupService else {
            return BackupControlReport.unavailable(verb: "create")
        }
        return await backupService.create()
    }

    /// P4-09: counters and gauge samples. The center is a lock-based final
    /// class, so this needs no await on its side.
    public func metricsControl(_ request: MetricsControlRequest) async -> MetricsControlReport {
        guard let metricsCenter else {
            return MetricsControlReport.unavailable(verb: request.verb)
        }
        return metricsCenter.control(request)
    }

    public func toolCatalogControl(_ request: ToolCatalogRequest) async -> ToolCatalogReport {
        switch request.verb {
        case "list":
            guard let toolRegistry else {
                return ToolCatalogReport.unavailable(verb: request.verb)
            }
            return DeveloperToolCatalog.listReport(
                tools: await toolRegistry.allTools(),
                limit: request.limit ?? DeveloperToolCatalog.defaultListLimit,
                warning: await toolRegistry.warning(),
                readOnly: await toolRegistry.isReadOnly())
        case "verify":
            return DeveloperToolCatalog.verifyReport(descriptor: request.descriptor)
        default:
            return ToolCatalogReport(
                ok: false, verb: request.verb,
                detail: "未知开发者指令 / unknown developer verb: \(request.verb)")
        }
    }

    /// P4-03: the engines card's read-only history. The node keeps it; a
    /// facade without one already answers `.unavailable` by default.
    public func engineHistory(engine: EngineKind?, limit: Int) async -> EngineHistoryReport {
        guard let node = engines as? TenBusinessEngines else { return .unavailable }
        let status = await node.executionLedgerStatus()
        let records = await node.recentExecutions(engine: engine, limit: limit)
        return EngineHistoryReport(
            ok: true,
            records: records,
            warning: status.warning,
            readOnly: status.readOnly
        )
    }

    /// The gate every external Agent Host request passes before an engine runs.
    /// A missing manager is `unknownToken`, never an implicit allow — the card
    /// is assembled at `start()`, so "absent" can only mean the node is still
    /// booting or shutting down.
    public func agentLeaseAuthorize(token: String, engine: EngineKind) async -> Result<AgentLeaseRow, AgentLeaseError> {
        guard let agentLeases else { return .failure(.unknownToken) }
        do {
            return .success(try await agentLeases.authorize(token: token, engine: engine))
        } catch let error as AgentLeaseError {
            return .failure(error)
        } catch {
            return .failure(.invalidRequest(String(describing: error)))
        }
    }

    /// The lease-carrying dispatch seam. The authorization is re-read here — the
    /// last hop before the engine runs — and the call is registered while it
    /// runs, so a concurrent `revoke` cancels it instead of losing the race.
    public func invokeEngineScoped(
        token: String,
        engine: EngineKind,
        action: String,
        payload: [String: JSONValue]
    ) async -> Result<CommandResult, AgentLeaseError> {
        guard let agentLeases else { return .failure(.unknownToken) }
        let row: AgentLeaseRow
        do {
            row = try await agentLeases.authorize(token: token, engine: engine)
        } catch let error as AgentLeaseError {
            return .failure(error)
        } catch {
            return .failure(.invalidRequest(String(describing: error)))
        }
        let work = Task { await self.invokeEngine(engine, action: action, payload: payload) }
        let ticket = await leaseInvocations.register(leaseID: row.id) { work.cancel() }
        let result = await work.value
        await leaseInvocations.finish(leaseID: row.id, ticket: ticket)
        return .success(result)
    }

    /// One click on the hardware card. The configured local model is the
    /// fallback when the request does not name one.
    public func hardwareBenchControl(_ request: HardwareBenchControlRequest) async -> HardwareBenchControlReport {
        guard let hardwareBench else {
            return HardwareBenchControlReport(
                ok: false, verb: request.verb, outcome: "disabled",
                detail: "硬件自检未装配 / the hardware check is not assembled",
                bench: .disabled
            )
        }
        let current = await settings.current()
        let model = current.assistantConfig.normalised.inkling.model
        return await hardwareBench.control(request, fallbackModel: model)
    }

    // MARK: NodeConsoleFacade — optional Delistd connector

    /// One owner click on the Delistd card. `enable` requires a detected binary: an
    /// enabled connector without one would register nothing, so the click is refused
    /// with the install recipe instead of persisting a switch that cannot act.
    /// `disable` unregisters the entry and voids this connector's pending proposals —
    /// nobody approves a send for a card that is off.
    public func delistdControl(_ request: DelistdControlRequest) async -> DelistdControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let current = await settings.current()
        guard let delistd else {
            return .refused(verb, "Delistd 连接器未装配 / the Delistd connector is not assembled")
        }
        switch verb {
        case "status":
            return DelistdControlReport(
                ok: true, verb: verb, outcome: "status", detail: "已刷新 / refreshed",
                delistd: await delistdSnapshotValue(from: current)
            )
        case "detect":
            await delistd.apply(config: current.delistdConfig)
            let snapshot = await delistdSnapshotValue(from: current)
            return DelistdControlReport(
                ok: true, verb: verb, outcome: "detected",
                detail: snapshot.detail, delistd: snapshot
            )
        case "enable":
            var config = current.delistdConfig.normalised
            if !request.binaryPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                config.binaryPath = request.binaryPath
            }
            config.enabled = true
            let state = await delistd.apply(config: config)
            guard state.detection.installed else {
                // Not installed: keep the stored document exactly as it was. Flipping
                // it on anyway would leave a switch that reads "on" while nothing is
                // registered — the card's most confusing possible state.
                await delistd.apply(config: current.delistdConfig)
                let snapshot = await delistdSnapshotValue(from: current)
                return DelistdControlReport(
                    ok: false, verb: verb, outcome: "not-installed",
                    detail: state.detail.isEmpty
                        ? "未检测到 delistd，连接器保持关闭 / delistd was not found; the connector stays off"
                        : state.detail,
                    delistd: snapshot
                )
            }
            let stored = await settings.apply(Self.synchronisingMCPTier(current.withDelistd(config.normalised)))
            // The MCP tier may only now become constructible (Delistd being the sole
            // feature that needs it), so the privacy stack is reconfigured before the
            // connector re-applies against the freshly reloaded registry.
            await configurePrivacy(from: stored)
            await configureDelistd(from: stored)
            await hub.publish(
                .settings,
                "Delistd 连接器已开启 / the Delistd connector is on",
                level: .success,
                payload: ["enabled": .bool(true), "path": .string(state.detection.path)]
            )
            return DelistdControlReport(
                ok: true, verb: verb, outcome: "enabled",
                detail: "已注册本机 delistd；外发仍需逐次手机批准 / registered; outbound still needs per-call phone approval",
                delistd: await delistdSnapshotValue(from: await settings.current())
            )
        case "disable":
            var config = current.delistdConfig
            config.enabled = false
            let stored = await settings.apply(current.withDelistd(config.normalised))
            await configureDelistd(from: stored)
            let voided = await privacy?.ledger.cancelPendingProposals(
                domain: .mcp, serverID: DelistdPolicy.connectorID,
                reason: "Delistd 连接器已关闭 / the Delistd connector was switched off"
            ) ?? 0
            await hub.publish(
                .settings,
                "Delistd 连接器已关闭 / the Delistd connector is off",
                level: .notice,
                payload: ["enabled": .bool(false), "voided": .int(voided)]
            )
            return DelistdControlReport(
                ok: true, verb: verb, outcome: "disabled",
                detail: voided > 0
                    ? "已取消 \(voided) 个待审批提案 / \(voided) pending proposal(s) voided"
                    : "已从 mcp_servers.json 移除条目 / the registry entry was removed",
                delistd: await delistdSnapshotValue(from: await settings.current())
            )
        default:
            return .refused(verb, "未知 Delistd 操作 / unknown Delistd verb: \(request.verb)")
        }
    }

    // MARK: NodeConsoleFacade — optional Frigate / cctvQL vision connector

    /// One owner click on the vision card. `enable` requires a usable transport
    /// (an installed cctvql or a loopback endpoint); `disable` unregisters the
    /// entry and voids this connector's pending cards; `revoke_cameras` removes
    /// one camera or the whole allowlist from the console as well as the phone.
    public func cctvqlControl(_ request: CctvQLControlRequest) async -> CctvQLControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let current = await settings.current()
        guard let cctvql else {
            return .refused(verb, "视觉连接器未装配 / the vision connector is not assembled")
        }
        func report(ok: Bool, outcome: String, detail: String) async -> CctvQLControlReport {
            CctvQLControlReport(
                ok: ok, verb: verb, outcome: outcome, detail: detail,
                cctvql: await cctvqlSnapshotValue(from: await settings.current())
            )
        }
        switch verb {
        case "status":
            return await report(ok: true, outcome: "status", detail: "已刷新 / refreshed")
        case "detect":
            // Probe only: detection never persists and never flips a switch.
            let detection = await cctvql.detect()
            return await report(
                ok: true,
                outcome: detection.installed ? "detected" : "not-installed",
                detail: detection.detail
            )
        case "configure":
            var config = current.cctvqlConfig.normalised
            if let binaryPath = request.binaryPath { config.binaryPath = binaryPath }
            if let endpoint = request.endpoint { config.endpoint = endpoint }
            if let frigateURL = request.frigateURL { config.frigateURL = frigateURL }
            if let cameras = request.cameras { config.cameras = cameras }
            if let allowPTZ = request.allowPTZ { config.allowPTZ = allowPTZ }
            let normalised = config.normalised
            let stored = await settings.apply(current.withCctvql(normalised))
            await configureCctvQL(from: stored)
            await refreshDeviceRegistry(from: stored, publish: true)
            return await report(
                ok: true, outcome: "configured",
                detail: "策略已写入配置：\(normalised.cameras.count) 路授权摄像头 / policy saved with \(normalised.cameras.count) authorized camera(s)"
            )
        case "enable":
            var config = current.cctvqlConfig.normalised
            if let binaryPath = request.binaryPath,
               !binaryPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                config.binaryPath = binaryPath
            }
            if let endpoint = request.endpoint { config.endpoint = endpoint }
            if let frigateURL = request.frigateURL { config.frigateURL = frigateURL }
            if let cameras = request.cameras { config.cameras = cameras }
            if let allowPTZ = request.allowPTZ { config.allowPTZ = allowPTZ }
            config.enabled = true
            let state = await cctvql.apply(config: config)
            guard state.detection.installed else {
                // Same rule as the Delistd card: keep the stored document exactly as
                // it was. Flipping it on anyway would leave a switch that reads
                // "on" while nothing is registered.
                await cctvql.apply(config: current.cctvqlConfig)
                return CctvQLControlReport(
                    ok: false, verb: verb, outcome: "not-installed",
                    detail: state.detail.isEmpty
                        ? "未检测到 cctvQL，连接器保持关闭 / cctvQL was not found; the connector stays off"
                        : state.detail,
                    cctvql: await cctvqlSnapshotValue(from: current)
                )
            }
            let stored = await settings.apply(Self.synchronisingMCPTier(current.withCctvql(state.config)))
            // The MCP tier may only now become constructible (the connector being
            // the sole feature that needs it), so the privacy stack is rebuilt
            // before the connector re-applies against the freshly loaded registry.
            await configurePrivacy(from: stored)
            await configureCctvQL(from: stored)
            await refreshDeviceRegistry(from: stored, publish: true)
            await hub.publish(
                .settings,
                "视觉连接器已开启 / the vision connector is on",
                level: .success,
                payload: ["enabled": .bool(true), "transport": .string(state.detection.transport)]
            )
            return await report(
                ok: true, outcome: "enabled",
                detail: "已注册；截图、片段与云台仍需逐次手机批准 / registered; captures, clips and PTZ still need per-call phone approval"
            )
        case "disable":
            var config = current.cctvqlConfig
            config.enabled = false
            let stored = await settings.apply(current.withCctvql(config.normalised))
            await configureCctvQL(from: stored)
            let voided = await privacy?.ledger.cancelPendingProposals(
                domain: .mcp, serverID: CctvQLPolicy.connectorID,
                reason: "视觉连接器已关闭 / the vision connector was switched off"
            ) ?? 0
            await refreshDeviceRegistry(from: stored, publish: true)
            await hub.publish(
                .settings,
                "视觉连接器已关闭 / the vision connector is off",
                level: .notice,
                payload: ["enabled": .bool(false), "voided": .int(voided)]
            )
            return await report(
                ok: true, outcome: "disabled",
                detail: voided > 0
                    ? "已取消 \(voided) 个待审批提案 / \(voided) pending proposal(s) voided"
                    : "已从 mcp_servers.json 移除条目 / the registry entry was removed"
            )
        case "revoke_cameras":
            let requested: [String]
            if let camera = request.camera {
                requested = [camera]
            } else {
                requested = request.cameras ?? []
            }
            guard requested.count <= CctvQLConfig.maximumCameras,
                  requested.allSatisfy({ CctvQLPolicy.normalisedCameraName($0) != nil }) else {
                return .refused(verb, "摄像头名称不合法或过多 / a camera name is malformed or there are too many")
            }
            let removed = await revokeCctvCameras(requested)
            return await report(
                ok: true, outcome: "revoked",
                detail: requested.isEmpty
                    ? "已撤销全部摄像头授权 / every camera authorization was removed"
                    : "已撤销 \(removed) 路摄像头授权 / \(removed) camera authorization(s) removed"
            )
        default:
            return .refused(verb, "未知视觉连接器操作 / unknown vision connector verb: \(request.verb)")
        }
    }

    // MARK: NodeConsoleFacade — external IM bridges

    /// One owner click on the external-IM card. `credential` stores a token in
    /// the Keychain and persists only its reference; `test` dials exactly the
    /// platform's official host; `enable` refuses unless the outbound credential
    /// set is complete; `disable` and `revoke` void that platform's waiting
    /// cards in the same act. There is no "send now" verb.
    public func externalIMControl(_ request: ExternalIMControlRequest) async -> ExternalIMControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let bridge = externalIM else {
            return .refused(verb, "外部 IM 桥接未装配 / the external IM bridge is not assembled")
        }
        func parsedPlatform(_ raw: String?) -> ExternalIMPlatform? {
            guard let raw else { return nil }
            return ExternalIMPlatform(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        func report(ok: Bool, outcome: String, detail: String) async -> ExternalIMControlReport {
            ExternalIMControlReport(
                ok: ok, verb: verb, outcome: outcome, detail: detail,
                externalIM: await bridge.snapshot()
            )
        }
        switch verb {
        case "status":
            return await report(ok: true, outcome: "status", detail: "已刷新 / refreshed")
        case "credential":
            guard let platform = parsedPlatform(request.platform),
                  let kindRaw = request.secretKind,
                  let kind = ExternalIMSecretKind(rawValue: kindRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
                  let secret = request.secret, !secret.isEmpty,
                  secret.utf8.count <= HubSecrets.maximumSecretLength,
                  !secret.contains("\n"), !secret.contains("\r"), !secret.contains("\0") else {
                return .refused(verb, "凭据为空、过长或含控制字符 / the credential is empty, too long or contains control characters")
            }
            let reference = HubSecrets.reference("im", platform.rawValue, kind.rawValue)
            guard imSecrets.store(secret, for: reference) else {
                return .refused(verb, "钥匙串拒绝了写入 / the Keychain refused the write")
            }
            let current = await settings.current()
            var config = current.externalIMConfig.normalised
            var platformConfig = config.config(for: platform)
            platformConfig.setRef(reference, for: kind)
            config.setConfig(platformConfig, for: platform)
            let stored = await settings.apply(current.withExternalIM(config.normalised))
            await configureExternalIM(from: stored)
            await hub.publish(
                .settings,
                "外部 IM 凭据已存入钥匙串 / an IM credential was stored in the Keychain",
                level: .notice,
                payload: ["platform": .string(platform.rawValue), "kind": .string(kind.rawValue)]
            )
            return await report(
                ok: true, outcome: "stored",
                detail: "\(platform.displayName) · \(kind.labelZh)：设置文件中只保存引用 / only the reference is kept in settings"
            )
        case "configure":
            guard let platform = parsedPlatform(request.platform) else {
                return .refused(verb, "缺少平台 / platform is required")
            }
            let current = await settings.current()
            var config = current.externalIMConfig.normalised
            var platformConfig = config.config(for: platform)
            if let raw = request.accountID {
                platformConfig.accountID = raw
                if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   ExternalIMConfig.normalisedAccountID(raw, platform: platform).isEmpty {
                    return .refused(verb, "账号 ID 格式不合法 / the account id is malformed")
                }
            }
            if let raw = request.agentID {
                platformConfig.agentID = raw
                if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   ExternalIMConfig.normalisedAgentID(raw).isEmpty {
                    return .refused(verb, "Agent ID 必须是数字 / the agent id must be numeric")
                }
            }
            if let raw = request.defaultConversation {
                platformConfig.defaultConversation = raw
                if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   ExternalIMPolicy.normalisedConversation(raw, platform: platform) == nil {
                    return .refused(verb, "默认会话格式不合法 / the default conversation is malformed")
                }
            }
            platformConfig = platformConfig.normalised(platform: platform)
            config.setConfig(platformConfig, for: platform)
            let stored = await settings.apply(current.withExternalIM(config.normalised))
            await configureExternalIM(from: stored)
            return await report(ok: true, outcome: "configured", detail: "非机密字段已保存 / the non-secret fields were saved")
        case "test":
            guard let platform = parsedPlatform(request.platform) else {
                return .refused(verb, "缺少平台 / platform is required")
            }
            let outcome = await bridge.testConnection(platform: platform)
            await hub.publish(
                .system,
                outcome.ok
                    ? "外部 IM 连通性正常 / IM connectivity OK"
                    : "外部 IM 连通性失败 / IM connectivity failed",
                level: outcome.ok ? .success : .warning,
                payload: ["platform": .string(platform.rawValue), "ok": .bool(outcome.ok)]
            )
            return await report(ok: outcome.ok, outcome: outcome.ok ? "reachable" : "unreachable", detail: outcome.detail)
        case "enable", "disable", "revoke":
            guard let platform = parsedPlatform(request.platform) else {
                return .refused(verb, "缺少平台 / platform is required")
            }
            let current = await settings.current()
            var config = current.externalIMConfig.normalised
            var platformConfig = config.config(for: platform)
            if verb == "enable" {
                if let raw = request.accountID { platformConfig.accountID = raw }
                if let raw = request.agentID { platformConfig.agentID = raw }
                if let raw = request.defaultConversation { platformConfig.defaultConversation = raw }
                platformConfig = platformConfig.normalised(platform: platform)
                let missing = platformConfig.missingFields(platform: platform)
                guard missing.isEmpty else {
                    return .refused(
                        verb,
                        "缺少 \(missing.joined(separator: ", "))，平台保持关闭 / missing \(missing.joined(separator: ", ")); the platform stays off"
                    )
                }
                platformConfig.enabled = true
            } else {
                platformConfig.enabled = false
            }
            config.setConfig(platformConfig, for: platform)
            let stored = await settings.apply(current.withExternalIM(config.normalised))
            await configureExternalIM(from: stored)
            await refreshDeviceRegistry(from: stored, publish: true)
            await hub.publish(
                .settings,
                platformConfig.enabled
                    ? "外部 IM 平台已开启 / an external IM platform is on"
                    : "外部 IM 平台已关闭 / an external IM platform is off",
                level: platformConfig.enabled ? .success : .notice,
                payload: [
                    "platform": .string(platform.rawValue),
                    "enabled": .bool(platformConfig.enabled),
                    "host": .string(platform.officialHost)
                ]
            )
            let outcome = verb == "revoke" ? "disconnected" : (platformConfig.enabled ? "enabled" : "disabled")
            let detail = platformConfig.enabled
                ? "官方域名 \(platform.officialHost) 已加入网络白名单；每次外发仍需手机一次性批准 / the official host is allow-listed; every send still needs a one-shot phone approval"
                : "该平台的待批外发已作废，轮询已停止 / its pending sends were voided and polling stopped"
            return await report(ok: true, outcome: outcome, detail: detail)
        default:
            return .refused(verb, "未知外部 IM 操作 / unknown external IM verb: \(request.verb)")
        }
    }

    // MARK: NodeConsoleFacade — doctor, recall, watchdog

    public func assistantDoctor() async -> LiveIntegrationReport {
        let config = (await settings.current()).assistantConfig.normalised
        var probes: [DoctorProbe] = [
            LiveIntegrationDoctor.keychainProbe(assistantSecrets),
            LiveIntegrationDoctor.secretCustodyProbe(store: assistantSecrets),
            LiveIntegrationDoctor.signalingProbe(signaling),
            LiveIntegrationDoctor.consoleSecurityAuditProbe { [weak self] in
                await self?.consoleServer?.securityAuditStatus()
            }
        ]
        if let assistantInkling {
            probes.append(LiveIntegrationDoctor.localModelProbe(assistantInkling))
        } else {
            probes.append(DoctorProbe(id: "local_model", title: "本机模型 Ollama / MLX / Local model") {
                .skipped("未装配本地模型适配器 / no local model adapter")
            })
        }
        if assistant != nil {
            probes.append(LiveIntegrationDoctor.mailProbe(config.mail, secrets: assistantSecrets))
        } else {
            probes.append(DoctorProbe(id: "mail", title: "邮箱认证握手 / Mail authentication handshake") {
                .skipped("私人助手未开启 / the assistant is off")
            })
        }
        probes.append(LiveIntegrationDoctor.calendarProbe(privacy?.calDav))
        probes.append(LiveIntegrationDoctor.smartHomeProbe(privacy?.smartHome))
        let report = await LiveIntegrationDoctor(probes: probes).run()
        await hub.publish(
            .system,
            "全链路体检 · \(report.headline)",
            level: report.ok ? .success : .warning,
            payload: ["checks": .int(report.checks.count)]
        )
        return report
    }

    public func assistantHistory(query: String) async -> EpisodicAnswer {
        guard let assistant else {
            return EpisodicAnswer(
                ok: false,
                question: query,
                answer: "私人助手未开启 / the assistant is off"
            )
        }
        return await assistant.askHistory(query)
    }

    public func watchdogStatus() async -> SystemWatchdogCard {
        await watchdog?.card() ?? .disabled
    }

    public func watchdogControl(verb: String) async -> WatchdogControlReport {
        guard let watchdog else {
            return WatchdogControlReport(
                ok: false,
                outcome: "refused",
                detail: "系统看门狗未装配 / the watchdog is not assembled",
                watchdog: .disabled
            )
        }
        switch verb.lowercased() {
        case "install":
            let report = await watchdog.install()
            await hub.publish(
                .system,
                report.ok ? "开机自启已写入 / launch at login installed" : "开机自启未写入 / launch at login refused",
                level: report.ok ? .success : .warning
            )
            return report
        case "uninstall":
            let report = await watchdog.uninstall()
            await hub.publish(
                .system,
                report.ok ? "开机自启已移除 / launch at login removed" : "开机自启未移除 / removal failed",
                level: report.ok ? .notice : .warning
            )
            return report
        case "check":
            let outcome = await watchdog.check(force: true)
            let report = WatchdogControlReport(
                ok: outcome.checked,
                outcome: outcome.checked ? "checked" : "throttled",
                detail: outcome.checked
                    ? "\(outcome.watchdog.checks.count) 项检查 · \(outcome.alerts.count) 条告警"
                    : "未到检查间隔 / the 60 s floor has not elapsed",
                watchdog: outcome.watchdog
            )
            return report
        case "status":
            let card = await watchdog.card()
            return WatchdogControlReport(
                ok: true,
                outcome: card.installed ? "installed" : "absent",
                detail: card.lastDetail,
                watchdog: card
            )
        default:
            return WatchdogControlReport(
                ok: false,
                outcome: "refused",
                detail: "未知看门狗指令 / unknown watchdog verb: \(verb)",
                watchdog: await watchdog.card()
            )
        }
    }

    // MARK: NodeConsoleFacade — model card and pairing test

    public func modelControl(verb: String, model: String) async -> ModelPullReport {
        let clean = verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "pull":
            let card = await modelPull.start(ref: model)
            await hub.publish(
                .install,
                "模型拉取 · \(card.state.rawValue)",
                level: card.state.isRunning ? .notice : .warning,
                payload: [
                    "model": .string(card.modelRef),
                    "percent": .int(card.percent),
                    "state": .string(card.state.rawValue)
                ]
            )
            return ModelPullReport.make(card)
        case "cancel":
            let card = await modelPull.cancel()
            await hub.publish(.install, "模型拉取已取消 / pull cancelled", level: .warning)
            return ModelPullReport.make(card)
        case "status":
            return ModelPullReport.make(await modelPull.current())
        case "lightweighton", "lightweightoff":
            let value = clean == "lightweighton"
            let stored = await settings.mutate { document in
                document = document.withLightweight(value)
            }
            await assistant?.setLightweight(value)
            await hub.publish(
                .system,
                value
                    ? "已切换纯轻量模式 · 零模型运行 / lightweight mode on"
                    : "已切回 AI 增强模式 / AI-enhanced mode on",
                level: .notice,
                payload: ["lightweight": .bool(value), "revision": .int(stored.revision)]
            )
            let card = await modelPull.current()
            return ModelPullReport(
                ok: true,
                outcome: value ? "lightweight" : "enhanced",
                detail: value
                    ? "零模型运行：确定性能力继续工作 / zero models run; deterministic features keep working"
                    : "本机模型重新参与助手推理 / the local model rejoins the assistant",
                pull: card
            )
        case "wizarddone":
            _ = await settings.mutate { document in
                document = document.withWizardCompleted()
            }
            await hub.publish(.system, "首次运行向导已完成 / setup wizard completed", level: .success)
            return ModelPullReport(
                ok: true,
                outcome: "wizard",
                detail: "向导已完成，可从控制台随时重开 / the wizard is done and can be reopened from the console",
                pull: await modelPull.current()
            )
        default:
            return ModelPullReport(
                ok: false,
                outcome: "refused",
                detail: "未知模型指令 / unknown model verb: \(verb)",
                pull: await modelPull.current()
            )
        }
    }

    /// The wizard's 「发送测试简报」. It goes over the same paired E2E session the
    /// real briefing uses and reports the delivery answer, so a node with no paired
    /// phone says so instead of claiming the card was received.
    public func pairingTestPush() async -> PairingTestReport {
        let paired = await signaling.pairedDevices()
        guard !paired.isEmpty else {
            return PairingTestReport(
                ok: false,
                delivered: false,
                pairedCount: 0,
                detail: "还没有已配对设备：先用手机扫描二维码 / no paired device yet — scan the QR with the phone first"
            )
        }
        let current = await settings.current()
        var modelReady = false
        if !current.isLightweight, let assistantInkling {
            modelReady = await assistantInkling.isReady()
        }
        let mode = NodeIntelligenceMode.resolve(
            lightweight: current.isLightweight,
            modelReady: modelReady
        )
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            deterministic: true,
            headline: "测试简报 / test briefing",
            body: [
                "这是来自本机节点 \(current.nodeName) 的测试消息。",
                "模式 / mode: \(mode.headlineZh)",
                "时间 / time: \(Date().ppxClock)",
                "收到即代表配对通道可用；不会触发任何写入。",
                "This is a test card from the node; receiving it proves the pairing channel, and it triggers no write."
            ].joined(separator: "\n"),
            at: Date(),
            metrics: ["kind": .string("pairing-test")],
            cardLabel: "POPOPX 私人助手 / Private Assistant"
        )
        let delivered = await signaling.deliver(result, to: "assistant")
        record(result)
        await hub.publish(
            .pairing,
            delivered ? "测试简报已送达手机 / test briefing delivered" : "测试简报已入发件箱 / test briefing queued in outbox",
            level: delivered ? .success : .warning,
            payload: ["paired": .int(paired.count), "delivered": .bool(delivered)]
        )
        return PairingTestReport(
            ok: delivered,
            delivered: delivered,
            pairedCount: paired.count,
            detail: delivered
                ? "手机已确认收到测试简报 / the phone accepted the test card"
                : "已配对，但当前未建立会话，卡片在发件箱等待 / paired, but no live session; the card waits in the outbox"
        )
    }

    // MARK: NodeConsoleFacade — signed updates and Discover

    public func updateStatus() async -> UpdateSnapshot {
        await updateSnapshotValue()
    }

    public func updateCheck() async -> UpdateCheckReport {
        guard let center = updateCenter else {
            return UpdateCheckReport(
                outcome: "disabled",
                detail: "更新检查未启用 / the update feed is off",
                update: await updateSnapshotValue()
            )
        }
        let outcome = await center.check()
        let report = UpdateCheckReport.make(outcome, snapshot: await center.snapshot())
        await hub.publish(
            .update, "更新检查 · \(report.outcome)",
            level: Self.auditLevel(report.outcome),
            payload: ["outcome": .string(report.outcome)]
        )
        if case let .available(release) = outcome {
            await announceUpdate(release)
        }
        return report
    }

    /// The console's 「立即更新 / 稍后提醒」. The receipt is minted inside the node
    /// from this call, exactly like a privacy approval: the page never receives one.
    public func updateDecision(verb: String) async -> UpdateDecisionReport {
        guard let center = updateCenter, let receipt = await center.consoleReceipt(verb: verb) else {
            return UpdateDecisionReport(
                outcome: "refused", ok: false,
                detail: "没有待批准的版本 / there is no verified pending release",
                update: await updateSnapshotValue()
            )
        }
        let outcome = await center.decision(verb: verb, receipt: receipt, source: "console")
        let report = UpdateDecisionReport.make(outcome, snapshot: await center.snapshot())
        await hub.publish(
            .update, "控制台更新操作 · \(report.outcome)",
            level: report.ok ? .success : .warning,
            payload: ["verb": .string(verb), "outcome": .string(report.outcome)]
        )
        return report
    }

    public func discoverStatus() async -> DiscoverSnapshot {
        await discoverSnapshotValue()
    }

    public func discoverRefresh() async -> DiscoverRefreshReport {
        guard let center = discoverCenter else {
            return DiscoverRefreshReport(
                outcome: "disabled",
                detail: "发现聚合未启用 / the aggregator is off",
                discover: await discoverSnapshotValue()
            )
        }
        let outcome = await center.refresh()
        let report = DiscoverRefreshReport.make(outcome, snapshot: await center.snapshot())
        if case let .refreshed(feed, path, _) = outcome {
            await publishDiscover(feed: feed, path: path)
        }
        await hub.publish(
            .discover, "发现刷新 · \(report.outcome)",
            level: Self.auditLevel(report.outcome),
            payload: ["outcome": .string(report.outcome), "items": .int(report.itemCount)]
        )
        return report
    }

    /// One owner click on the 「全球情报地图」 card. Every verb still passes the
    /// bridge's own switch checks; this method only records that the click happened.
    public func godsEyeControl(verb: String) async -> GodsEyeControlReport {
        guard let godsEye else {
            return GodsEyeControlReport(
                outcome: verb.isEmpty ? "disabled" : verb,
                ok: false,
                detail: "Gods Eye View 桥未装配 / the Gods Eye View bridge is not assembled",
                godsEye: .disabled
            )
        }
        let report = await godsEye.control(verb: verb)
        await hub.publish(
            .system,
            "全球情报地图 · \(report.outcome) → \(report.ok ? "ok" : "refused")",
            level: report.ok ? .notice : .warning,
            payload: ["verb": .string(report.outcome), "running": .bool(report.godsEye.running)]
        )
        return report
    }

    /// Console-only: the value goes to the bridge's Keychain store and only the
    /// reference is written into the settings document. Nothing here echoes it.
    public func storeGodsEyeCredential(sourceID: String, secret: String) async -> PrivacyToolResponse {
        guard let godsEye else {
            return PrivacyToolResponse.failure(503, "Gods Eye View 桥未装配 / the bridge is not assembled")
        }
        let outcome = await godsEye.storeCredential(sourceID: sourceID, secret: secret)
        guard case let .stored(reference) = outcome,
              let source = GodsEyeDataSource(rawValue: sourceID) else {
            if case let .refused(reason) = outcome {
                return PrivacyToolResponse.failure(400, reason)
            }
            return PrivacyToolResponse.failure(400, "凭据未存入 / the credential was not stored")
        }
        let current = await settings.current()
        var config = current.godsEyeConfig
        config.credentials[source.rawValue] = GodsEyeCredentialSlot(enabled: true, reference: reference)
        let stored = await settings.apply(current.withGodsEye(config))
        await godsEye.update(config: stored.godsEyeConfig, mcp: privacy?.mcp)
        await hub.publish(
            .system,
            "全球情报地图凭据 · \(source.rawValue) 已存入钥匙串 / credential stored in the Keychain",
            level: .success,
            payload: ["source": .string(source.rawValue), "reference": .string(reference)]
        )
        return PrivacyToolResponse(ok: true, status: 200, fields: [
            "ok": .bool(true),
            "source": .string(source.rawValue),
            "reference": .string(reference),
            "stored": .bool(true),
            "revision": .int(stored.revision),
            "detail": .string("已加密存入 macOS 钥匙串，设置文件仅记录引用 / stored encrypted in the Keychain; the settings document holds the reference only")
        ])
    }

    /// Delegates to the wire parser in the contract so the console, the bridge and
    /// the test target all share one copy of the grammar.
    public static func parse(wire: String) -> NodeCommand? {
        NodeWire.parseCommand(wire)
    }

    // MARK: NodeConsoleFacade — mesh runtime (P3.1 / R-51)

    /// Every mesh answer below comes from the one `meshRuntime` assembled at
    /// start(). With no runtime the honest answer is `.unavailable` (503), so
    /// the console can render "not assembled" instead of a fabricated mesh.
    public func meshRuntimeStatus() async -> Result<MeshRuntimeStatus, MeshSurfaceFailure> {
        guard let meshRuntime else {
            return .failure(.unavailable("本节点未装配 Mesh Runtime / this node has no mesh runtime assembled"))
        }
        return .success(await meshRuntime.status())
    }

    public func meshControl(_ request: MeshControlRequest) async -> Result<MeshControlReport, MeshSurfaceFailure> {
        guard let meshRuntime else {
            return .failure(.unavailable("本节点未装配 Mesh Runtime / this node has no mesh runtime assembled"))
        }
        do {
            return .success(try await meshRuntime.control(request))
        } catch {
            return .failure(Self.meshSurfaceFailure(error))
        }
    }

    public func meshDispatch(_ request: MeshDispatchWireRequest) async -> Result<MeshDispatchReport, MeshSurfaceFailure> {
        guard let meshRuntime else {
            return .failure(.unavailable("本节点未装配 Mesh Runtime / this node has no mesh runtime assembled"))
        }
        do {
            return .success(try await meshRuntime.dispatch(request))
        } catch {
            return .failure(Self.meshSurfaceFailure(error))
        }
    }

    // MARK: NodeConsoleFacade — PAP v1 worker

    /// Every PAP answer below comes from the one `papWorker` assembled at
    /// start(). With no worker the honest answer is `.unavailable` (503) — the
    /// empty snapshot lists no capabilities rather than invented ones.
    public func papSnapshot() async -> PAPWorkerSnapshot {
        guard let papWorker else { return .empty }
        return await papWorker.snapshot()
    }

    public func papReceiveTask(
        _ envelope: PAPTaskEnvelope,
        channel: PAPTaskChannel
    ) async -> Result<PAPTaskReceipt, PAPSurfaceFailure> {
        guard let papWorker else {
            return .failure(.unavailable("本节点未装配 PAP v1 Worker / this node has no PAP worker assembled"))
        }
        switch await papWorker.receive(envelope, channel: channel) {
        case let .success(receipt):
            return .success(receipt)
        case let .failure(error):
            // A durable-state refusal is this node's problem, not the
            // dispatcher's: answer 503 so a retry may succeed later.
            if error.category == .externalDependency {
                return .failure(.unavailable("\(error)"))
            }
            return .failure(.refused("\(error)", category: error.category))
        }
    }

    public func papRegisterCapabilities(registryURL: String) async -> Result<PAPRegistrationReport, PAPSurfaceFailure> {
        guard let papWorker else {
            return .failure(.unavailable("本节点未装配 PAP v1 Worker / this node has no PAP worker assembled"))
        }
        switch await papWorker.register(registryURL: registryURL) {
        case let .success(report):
            return .success(report)
        case let .failure(error):
            return .failure(.refused("\(error)", category: error.category))
        }
    }

    // MARK: NodeConsoleFacade — unified execution runtime

    /// The status route answers from the coordinator's own snapshot, so the
    /// console renders exactly the tasks the runtime holds — cancelled,
    /// refused and expired rows included — never a mock.
    public func executionRuntimeStatus() async -> ExecutionRuntimeStatusReport {
        guard let executionCoordinator else { return .absent }
        return ExecutionRuntimeStatusReport(await executionCoordinator.snapshot(limit: 20))
    }

    public func executionRuntimeCancel(taskID: String, reason: String) async -> ExecutionRuntimeCancelReport {
        let trimmed = taskID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failed(taskID: taskID, detail: "taskID 不能为空 / taskID must not be empty")
        }
        guard let executionCoordinator, let principalRegistry else {
            return .failed(
                taskID: trimmed,
                detail: "本节点未装配统一执行运行时 / this node has no unified execution runtime assembled"
            )
        }
        let session: VerifiedPrincipalSession
        do {
            session = try await principalRegistry.mintOperatorSession(
                capabilities: NodeExecutionCoordinator.grantedOperations
            )
        } catch {
            return .failed(taskID: trimmed, detail: "执行主体校验失败 / identity refused: \(error)")
        }
        let note = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let report = await executionCoordinator.cancel(
            taskID: trimmed,
            session: session,
            reason: note.isEmpty ? "owner cancelled from the console" : note
        )
        return ExecutionRuntimeCancelReport(report)
    }

    /// Runs one natural-language plan through the real solo stack: the
    /// planner parses it, the pipeline takes it through the identity gate,
    /// the plan-wide and per-step one-time credentials, and the production
    /// step executor performs the actual workspace work. The engine steps
    /// re-enter the same coordinator, so they are funnelled and audited like
    /// every other sensitive call.
    public func executionRuntimeSolo(plan: String) async -> ExecutionRuntimeSoloReport {
        let trimmed = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .refused("计划为空 / the plan is empty")
        }
        guard let executionRuntime,
              let zeroTrust,
              let executionSentinel,
              let executionCoordinator,
              let principalRegistry
        else {
            return .refused(
                "本节点未装配统一执行运行时 / this node has no unified execution runtime assembled"
            )
        }
        let workspaceRoot = AppPaths.output.appendingPathComponent("solo-workspace", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        } catch {
            return .refused("工作目录不可用 / the workspace is unavailable: \(error)")
        }
        let session: VerifiedPrincipalSession
        do {
            session = try await principalRegistry.mintOperatorSession(
                capabilities: NodeExecutionCoordinator.grantedOperations
            )
        } catch {
            return .refused("执行主体校验失败 / identity refused: \(error)")
        }
        let executor = SoloProductionExecutor(
            workspaceRoot: workspaceRoot,
            engineInvoker: { action, payload in
                let report = await executionCoordinator.execute(
                    session: session,
                    engine: EngineKind.soloAutopilot.rawValue,
                    action: action,
                    payload: payload,
                    origin: .soloPipeline
                )
                if let result = report.engineResult { return result }
                return CommandResult.failure(
                    .soloAutopilot,
                    "\(report.outcome.rawValue)：\(report.detail)",
                    category: report.outcome == .refused || report.outcome == .blocked
                        ? .permission
                        : .nonRetryable
                )
            },
            shellRunner: { executable, arguments, directory, timeout in
                await Shell.run(executable, arguments, at: directory, timeout: timeout)
            }
        )
        let pipeline = SoloExecutionPipeline(
            runtime: executionRuntime,
            decisionPoint: zeroTrust,
            sentinel: executionSentinel
        )
        let report = await pipeline.run(
            planText: trimmed,
            session: session,
            workspaceRoot: workspaceRoot,
            stepExecutor: executor.makeStepExecutor()
        )
        return ExecutionRuntimeSoloReport(report)
    }

    // MARK: NodeConsoleFacade — signed auto-update (Sparkle 2)

    /// Every answer below comes from the one Sparkle controller built after the
    /// execution runtime. With no controller the honest answer is `.absent`.
    public func sparkleUpdateStatus() async -> SparkleUpdateStatus {
        guard let sparkleUpdateController else { return .absent }
        return await sparkleUpdateController.status()
    }

    public func sparkleUpdateCheck() async -> SparkleUpdateStatus {
        guard let sparkleUpdateController else { return .absent }
        return await sparkleUpdateController.check()
    }

    /// The policy is card-owned: it is written straight to `settings.json`
    /// (the same document the settings form saves) and reapplied to the live
    /// updater. The console's settings save merges the stored policy back in,
    /// so the two writers cannot disagree.
    public func sparkleUpdateSetPolicy(_ policy: UpdatePolicy) async -> SparkleUpdateStatus {
        guard let sparkleUpdateController else { return .absent }
        let current = await settings.current()
        var config = current.updateConfig
        config.policy = policy
        let stored = await settings.apply(current.withUpdates(config))
        await configureSparkleUpdate(from: stored)
        await hub.publish(
            .update,
            "自动更新策略 · \(policy.rawValue)",
            level: .success,
            payload: ["policy": .string(policy.rawValue)]
        )
        return await sparkleUpdateController.status()
    }

    public func sparkleUpdateForceInstall() async -> SparkleUpdateStatus {
        guard let sparkleUpdateController else { return .absent }
        return await sparkleUpdateController.forceInstall()
    }

    // MARK: NodeConsoleFacade — out-of-the-box onboarding

    /// The one payload the native window and the web card share: the identity
    /// from the signalling layer, the hardware reading taken at boot, the state
    /// file, and the port the listener actually bound.
    public func onboardingStatus() async -> OnboardingStatusPayload {
        guard let onboarding else { return .unavailable }
        let identity = await signaling.identity()
        let fingerprint = OnboardingStatusPayload.fingerprint(publicKeyBase64URL: identity.publicKey)
        let uri = NodePairingURI(nodeID: identity.nodeId, fingerprint: fingerprint)?.string
        let port = await consoleServer?.boundConsolePort
        return onboarding.payload(
            nodeID: identity.nodeId,
            fingerprint: fingerprint,
            pairingURI: uri,
            consolePort: port.map(Int.init),
            warnings: onboardingWarnings
        )
    }

    public func onboardingQR(pixelSize: Int) async -> QRAsset? {
        let status = await onboardingStatus()
        guard status.available, let uri = status.pairingURI else { return nil }
        return OnboardingQRCode.render(uri: uri, pixelSize: pixelSize)
    }

    /// Persists the Step-1 answer and finishes the first run. The name lands in
    /// both the onboarding state and `settings.json`; `localOnly` is recorded,
    /// not toggled — the console binds loopback unconditionally.
    public func onboardingComplete(nodeName: String, localOnly: Bool) async -> OnboardingActionResult {
        guard let onboarding else { return Self.onboardingAbsent() }
        let trimmed = nodeName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty
            ? (onboarding.store.load()?.nodeName ?? FirstRunBootstrap.defaultNodeName())
            : String(trimmed.prefix(80))
        guard onboarding.store.update({ state in
            state.nodeName = resolved
            state.localOnly = localOnly
            state.completed = true
            state.skipped = false
            state.completedAt = Date()
        }) != nil else {
            return OnboardingActionResult(
                ok: false,
                outcome: "failed",
                detail: "引导状态无法写入本机 / the onboarding state could not be persisted",
                onboarding: await onboardingStatus()
            )
        }
        _ = await settings.mutate { document in
            document.nodeName = resolved
            document = document.withWizardCompleted()
        }
        await hub.publish(
            .system,
            "开箱即用引导已完成，节点「\(resolved)」已就绪 / first-run onboarding completed; “\(resolved)” is ready",
            level: .success,
            payload: ["nodeName": .string(resolved)]
        )
        return OnboardingActionResult(
            ok: true,
            outcome: "completed",
            detail: "节点已就绪，可从菜单栏随时重开引导 / the node is ready; reopen the tour from the menu bar at any time",
            onboarding: await onboardingStatus()
        )
    }

    /// 「稍后再说」: records the skip so the window stops popping and marks the
    /// setup question answered, so the legacy wizard does not auto-open either.
    /// The tour stays reachable from the menu bar.
    public func onboardingSkip() async -> OnboardingActionResult {
        guard let onboarding else { return Self.onboardingAbsent() }
        guard onboarding.store.update({ state in
            state.skipped = true
            state.completed = false
            state.completedAt = nil
        }) != nil else {
            return OnboardingActionResult(
                ok: false,
                outcome: "failed",
                detail: "引导状态无法写入本机 / the onboarding state could not be persisted",
                onboarding: await onboardingStatus()
            )
        }
        _ = await settings.mutate { document in
            document = document.withWizardCompleted()
        }
        await hub.publish(
            .system,
            "首次引导已跳过，可随时从菜单栏重开 / first-run tour skipped; reopen it from the menu bar",
            level: .notice
        )
        return OnboardingActionResult(
            ok: true,
            outcome: "skipped",
            detail: "已跳过引导，节点照常运行 / the tour is skipped; the node keeps working",
            onboarding: await onboardingStatus()
        )
    }

    /// 「一键运行演示任务」: one low-risk zero-download action through the
    /// shared runtime. The sentinel status read is deterministic, model-free and
    /// audit-gated, so the owner sees the node actually work before any model
    /// package exists.
    public func onboardingDemo() async -> OnboardingDemoReport {
        let engine = EngineKind.phantomSentinel.rawValue
        let action = "status"
        guard onboarding != nil else {
            return OnboardingDemoReport(
                ok: false,
                outcome: "refused",
                detail: "本节点未装配首次引导 / this facade has no first-run onboarding",
                taskID: nil,
                engine: engine,
                action: action,
                state: "absent",
                onboarding: .unavailable
            )
        }
        guard let executionCoordinator, let principalRegistry else {
            return OnboardingDemoReport(
                ok: false,
                outcome: "refused",
                detail: "本节点未装配统一执行运行时 / this node has no unified execution runtime assembled",
                taskID: nil,
                engine: engine,
                action: action,
                state: "absent",
                onboarding: await onboardingStatus()
            )
        }
        let session: VerifiedPrincipalSession
        do {
            session = try await principalRegistry.mintOperatorSession(
                capabilities: NodeExecutionCoordinator.grantedOperations
            )
        } catch {
            return OnboardingDemoReport(
                ok: false,
                outcome: "refused",
                detail: "执行主体校验失败 / identity refused: \(error)",
                taskID: nil,
                engine: engine,
                action: action,
                state: "refused",
                onboarding: await onboardingStatus()
            )
        }
        let report = await executionCoordinator.execute(
            session: session,
            engine: engine,
            action: action,
            payload: [:],
            origin: .localConsole
        )
        let ok = report.outcome == .completed && (report.engineResult?.ok ?? false)
        return OnboardingDemoReport(
            ok: ok,
            outcome: report.outcome.rawValue,
            detail: report.detail,
            taskID: report.taskID,
            engine: engine,
            action: action,
            state: report.outcome.rawValue,
            onboarding: await onboardingStatus()
        )
    }

    private static func onboardingAbsent() -> OnboardingActionResult {
        OnboardingActionResult(
            ok: false,
            outcome: "refused",
            detail: "本节点未装配首次引导 / this facade has no first-run onboarding",
            onboarding: .unavailable
        )
    }

    private static func meshSurfaceFailure(_ error: Error) -> MeshSurfaceFailure {
        let category = (error as? any NodeStructuredError)?.category ?? .nonRetryable
        return .refused("\(error)", category: category)
    }
}

// MARK: - Live sentinel provider

/// Bridges the sentinel's protocol to whichever `SmartHomeBridge` the privacy stack
/// owns. The stack is built at `start()` and may not exist yet when the assistant is
/// assembled; the lock makes the later hand-off visible without rebuilding the loop.
final class AssistantLiveSentinelProvider: HomeSentinelEntityProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var bridge: SmartHomeBridge?

    func set(_ bridge: SmartHomeBridge?) {
        lock.lock()
        self.bridge = bridge
        lock.unlock()
    }

    private func current() -> SmartHomeBridge? {
        lock.lock()
        defer { lock.unlock() }
        return bridge
    }

    func sentinelEntities() async -> [SmartHomeEntityCard] {
        guard let bridge = current() else { return [] }
        return await bridge.entityCards()
    }

    func sentinelReadOnly() async -> Bool {
        guard let bridge = current() else { return true }
        return await bridge.assistantReadOnlyMode()
    }

    func performSentinelRepair(_ payload: HubCallPayload) async -> HomeRepairOutcome {
        guard let bridge = current() else {
            return .refused("家居桥接未装配 / the smart-home bridge is not assembled")
        }
        let execution = await bridge.performAssistantRepair(payload)
        return HomeRepairOutcome(ok: execution.ok, detail: execution.message)
    }
}

// MARK: - Host model


/// Owns the process lifetime: creates the directories, builds the subsystems,
/// binds the console, and keeps a polled snapshot for SwiftUI to render.
@MainActor
final class NodeModel: ObservableObject {
    @Published var snapshot: ConsoleSnapshot?
    /// The signed-update card for the menu bar. Polled with the snapshot; a
    /// node whose composition root has no Sparkle controller answers `.absent`.
    @Published var sparkleUpdate: SparkleUpdateStatus?
    @Published var consoleURL: String = ""
    @Published var isRunning = false
    @Published var lastError: String?
    @Published var loginItemEnabled = false
    /// The wizard's step and the two answers that are not part of the snapshot:
    /// the freshly rendered QR image and whether a test briefing reached a phone.
    @Published var wizardStep = 1
    @Published var pairingImage: NSImage?
    @Published var wizardTestResult: String?
    @Published var wizardTestSending = false
    @Published var wizardTestDelivered: Bool
    /// The zero-terminal first run, shared with the web card: the same
    /// `OnboardingStatusPayload` the console serves, plus the PNG the 3-step
    /// window renders. nil until bootstrap reads the first payload.
    @Published var onboarding: OnboardingStatusPayload?
    @Published var onboardingImage: NSImage?
    @Published var onboardingStep = 1
    @Published var onboardingDemoRunning = false
    @Published var onboardingDemoResult: String?
    @Published var onboardingSaving = false

    let headless: Bool
    private var console: NodeConsole?
    private var server: LocalWebConsoleServer?
    private var refreshTask: Task<Void, Never>?
    private var signalsInstalled = false
    /// Dispatch signal sources must stay strongly retained for the lifetime of
    /// the process; a local source is released at the end of the install loop
    /// and its signal is then silently ignored.
    private var signalSources: [DispatchSourceSignal] = []
    private var shutdownInProgress = false
    private var wizardWindow: NSWindow?
    private var onboardingWindow: NSWindow?

    static let wizardTestSentKey = "popopx.wizard.testSent"

    init(headless: Bool) {
        self.headless = headless
        self.wizardTestDelivered = UserDefaults.standard.bool(forKey: NodeModel.wizardTestSentKey)
    }

    /// The one model per process. SwiftUI's `App` protocol requires a
    /// zero-argument `init()`, so the composition root cannot inject the model the
    /// way a plain view can; both the CLI entry point and the scene resolve it
    /// through here, which keeps a single stack, socket and bridge per launch.
    static func current(headless: Bool = false) -> NodeModel {
        if let existing = shared { return existing }
        let created = NodeModel(headless: headless)
        shared = created
        return created
    }

    private static var shared: NodeModel?

    /// Idempotent; safe to call from both `--headless` and the GUI path.
    func bootstrap() async {
        if isRunning { return }
        do {
            try AppPaths.ensureLayout()
        } catch {
            lastError = "无法创建数据目录 / could not create the data directory: \(AppPaths.anonymise(error.localizedDescription))"
            return
        }

        let stack = Self.buildStack()
        console = stack.console
        server = stack.server
        await stack.console.attachConsoleServer(stack.server)

        // Bind the socket before waking the bridge: the console URL is only
        // trustworthy once the listener exists, and a failed bind must not leave a
        // chat daemon running that nothing can be paired through.
        do {
            try await stack.server.start()
        } catch {
            lastError = "本地控制台启动失败 / console failed to bind: \(AppPaths.anonymise(error.localizedDescription))"
            return
        }

        let url = await stack.server.url.absoluteString
        consoleURL = url
        await stack.console.start(consoleURL: url)
        if headless {
            // No menu bar means no clipboard handoff, and the token must never
            // reach stdout: a 0600 file is the only channel left. A write that
            // fails is reported without the secret.
            let token = await stack.server.token
            if ConsoleCredentialFile.write(token, to: AppPaths.consoleTokenFile) {
                await ConsoleEventHub.shared.publish(
                    .system,
                    "控制台令牌已写入 \(AppPaths.anonymise(url: AppPaths.consoleTokenFile))（0600）/ console token file written (0600)",
                    level: .notice
                )
            } else {
                await ConsoleEventHub.shared.publish(
                    .system,
                    "无法写入控制台令牌文件 / could not write the console token file",
                    level: .warning
                )
            }
        }
        isRunning = true
        loginItemEnabled = Self.loginItemRegistered

        if await SettingsStore.shared.current().autoStartConsole {
            await stack.server.openInBrowser()
        }

        let boundPort = await stack.server.boundConsolePort
        await ConsoleEventHub.shared.publish(
            .system,
            "控制台监听 \(NodeWire.consoleHost):\(boundPort) / console listening",
            level: .success
        )
        onboarding = await stack.console.onboardingStatus()
        startPolling()
    }

    /// Blocks until SIGINT/SIGTERM, so `--headless` works under launchd or tmux.
    func runHeadless() async {
        installSignalHandlers()
        // The console URL is deliberately credential-free; the bearer lives in
        // the 0600 file below so nothing readable here can be replayed.
        print("""
        \(NodeVersion.current.description)
        console: \(consoleURL)
        token:   \(AppPaths.anonymise(url: AppPaths.consoleTokenFile)) (0600, per-launch, removed on clean exit)
        data:    \(AppPaths.anonymise(url: AppPaths.root))
        (press Ctrl-C to stop)
        """)
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    func shutdown() async {
        guard isRunning else { return }
        refreshTask?.cancel()
        refreshTask = nil
        if headless {
            ConsoleCredentialFile.remove(at: AppPaths.consoleTokenFile)
        }
        // Order matters: stop accepting console requests first, then drain the
        // gateway and its subsystems (compute → engines → signalling daemon).
        await server?.stop()
        await console?.stop()
        isRunning = false
    }

    func refreshNow() {
        Task {
            guard let snapshot = await console?.snapshot() else { return }
            self.snapshot = snapshot
            self.loginItemEnabled = Self.loginItemRegistered
            if let status = await console?.sparkleUpdateStatus() {
                self.sparkleUpdate = status
            }
        }
    }

    /// The menu bar renders from the same snapshot the browser gets, on a slower
    /// cadence than SSE because nothing here needs sub-second accuracy.
    private func startPolling() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let console = self.console else { return }
                let snapshot = await console.snapshot()
                self.snapshot = snapshot
                self.sparkleUpdate = await console.sparkleUpdateStatus()
                self.onboarding = await console.onboardingStatus()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    // MARK: Menu actions

    func openConsole() {
        // The server mints a one-time exchange URL and the browser trades it for
        // an HttpOnly session cookie; no token ever enters the address bar.
        guard let server else { return }
        Task { await server.openInBrowser() }
    }

    func copyConsoleURL() {
        // An explicit copy is an operator handoff (CLI integrations expect
        // `?t=`), so this is the one place the bearer URL may leave the app —
        // and it leaves through the clipboard, chosen by the owner, not a log.
        guard let server else { return }
        Task {
            let url = await server.tokenisedURL.absoluteString
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url, forType: .string)
        }
    }

    func setEngine(_ kind: EngineKind, enabled: Bool) {
        Task { await console?.setEngineEnabled(kind, enabled: enabled) }
    }

    func toggleMeshSharing() {
        Task {
            guard let console else { return }
            var document = await SettingsStore.shared.current()
            document.mesh.sharingEnabled.toggle()
            _ = await console.updateSettings(document)
            await ConsoleEventHub.shared.publish(
                .mesh,
                document.mesh.sharingEnabled ? "空闲算力共享已开启 / mesh sharing on" : "空闲算力共享已暂停 / mesh sharing paused",
                level: .notice
            )
        }
    }

    func rotatePairingNow() {
        Task { _ = await console?.rotatePairing() }
    }

    /// Switches the three-way video channel delivery mode. The save walks the
    /// same `updateSettings` path as the web console, whose channel handler
    /// applies the change to the delivery runtime immediately — no restart.
    func setVideoChannelDeliveryMode(_ mode: VideoChannelDeliveryMode) {
        Task {
            guard let console else { return }
            var document = await SettingsStore.shared.current()
            guard document.resolvedVideoChannelDeliveryMode != mode else { return }
            document = document.withVideoChannelDeliveryMode(mode)
            _ = await console.updateSettings(document)
            await ConsoleEventHub.shared.publish(
                .system,
                "视频号投递模式：\(mode.titleZh) / video channel delivery mode \(mode.rawValue)",
                level: .notice,
                payload: ["mode": .string(mode.rawValue)]
            )
            refreshNow()
        }
    }

    func setDirectChannelEnabled(_ enabled: Bool) {
        Task {
            guard let console else { return }
            var document = await SettingsStore.shared.current()
            guard document.isDirectChannelEnabled != enabled else { return }
            document = document.withDirectChannelEnabled(enabled)
            _ = await console.updateSettings(document)
            await ConsoleEventHub.shared.publish(
                .system,
                enabled
                    ? "本地直连视频号已开启 / direct video channel enabled"
                    : "本地直连视频号已关闭 / direct video channel disabled",
                level: .notice,
                payload: ["directChannelEnabled": .bool(enabled)]
            )
            refreshNow()
        }
    }

    /// Pins the local language model to a catalog id (any reference the catalog
    /// recognises works), or clears the pin with an empty string so the node goes
    /// back to the hardware tier. Same settings document the console edits, so the
    /// two halves of the UI cannot disagree.
    func setLLMModel(_ selection: String) {
        Task {
            guard let console else { return }
            var document = await SettingsStore.shared.current()
            document.llmModelOverride = selection.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = await console.updateSettings(document)
            await ConsoleEventHub.shared.publish(
                .install,
                document.llmModelOverride.isEmpty
                    ? "本地模型回到内存档位 / local model back to the hardware tier"
                    : "本地模型切换为 \(document.llmModelOverride) / local model set to \(document.llmModelOverride)",
                level: .notice
            )
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
            loginItemEnabled = enabled
            Task {
                guard let console else { return }
                var document = await SettingsStore.shared.current()
                document.launchAtLogin = enabled
                _ = await console.updateSettings(document)
            }
        } catch {
            // A binary launched by `swift run` is not a proper bundle, so
            // ServiceManagement legitimately refuses there; the DMG build works.
            lastError = "开机自启注册失败（需以 .app 形式运行）/ \(error.localizedDescription)"
        }
    }

    static var loginItemRegistered: Bool {
        SMAppService.mainApp.status == .enabled
    }

    // MARK: Model, wizard and approval actions

    /// The zero-model switch. Persisted through the model route, which owns the
    /// settings write, the assistant's refusal state and the event line.
    func setLightweight(_ enabled: Bool) {
        Task {
            _ = await console?.modelControl(verb: enabled ? "lightweightOn" : "lightweightOff", model: "")
            refreshNow()
        }
    }

    /// One click on the model card. An empty reference falls back to the node's
    /// configured model and then to the first catalog entry.
    func pullModel(_ reference: String = "") {
        var target = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.isEmpty { target = snapshot?.model.modelRef ?? "" }
        if target.isEmpty { target = ModelCatalog.options.first?.id ?? "" }
        guard !target.isEmpty, let console else { return }
        Task {
            _ = await console.modelControl(verb: "pull", model: target)
            refreshNow()
        }
    }

    func cancelModelPull() {
        Task {
            _ = await console?.modelControl(verb: "cancel", model: "")
            refreshNow()
        }
    }

    func decideAssistant(_ id: String, verb: String) {
        Task {
            _ = await console?.assistantDecision(id: id, verb: verb)
            refreshNow()
        }
    }

    func startInstall() {
        Task {
            await console?.startInstall()
            refreshNow()
        }
    }

    // MARK: Signed auto-update (Sparkle 2)

    func checkSparkleUpdate() {
        Task {
            if let status = await console?.sparkleUpdateCheck() {
                sparkleUpdate = status
            }
            refreshNow()
        }
    }

    func setSparklePolicy(_ policy: UpdatePolicy) {
        Task {
            if let status = await console?.sparkleUpdateSetPolicy(policy) {
                sparkleUpdate = status
            }
        }
    }

    func forceSparkleInstall() {
        Task {
            if let status = await console?.sparkleUpdateForceInstall() {
                sparkleUpdate = status
            }
            refreshNow()
        }
    }

    // MARK: Setup wizard

    func maybeShowWizardOnFirstRun() async {
        guard !headless else { return }
        // The zero-terminal first run owns the auto-open: name, hardware advice
        // and the pairing QR in three steps. The legacy four-step wizard stays
        // reachable from the menu bar for an owner who wants the fuller setup.
        if let status = await console?.onboardingStatus(), status.available,
           !status.completed, !status.skipped {
            showOnboarding()
            return
        }
        let current = await SettingsStore.shared.current()
        guard !current.wizardCompleted else { return }
        showWizard()
    }

    // MARK: Out-of-the-box onboarding (3-step)

    /// Auto-opened once on first run, reopenable from the menu bar at any
    /// time. One window is kept, so a second open shows the same step.
    func showOnboarding() {
        refreshOnboardingImage()
        if let window = onboardingWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let host = NSHostingController(rootView: FirstRunOnboardingView().environmentObject(self))
        let window = NSWindow(contentViewController: host)
        window.title = "POPOPX · 开箱即用 / First Run"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        onboardingWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hideOnboarding() {
        onboardingWindow?.orderOut(nil)
    }

    func refreshOnboardingImage() {
        guard let console else { return }
        Task {
            let asset = await console.onboardingQR(pixelSize: 1024)
            onboardingImage = asset.flatMap { NSImage(data: $0.png) }
        }
    }

    /// 「完成」: persists the Step-1 answer, marks the first run done and
    /// closes the window. The failure path keeps the window open with the
    /// payload's warnings visible instead of pretending success.
    func completeOnboarding(nodeName: String, localOnly: Bool) {
        guard let console else { return }
        onboardingSaving = true
        Task {
            let result = await console.onboardingComplete(nodeName: nodeName, localOnly: localOnly)
            onboardingSaving = false
            onboarding = result.onboarding
            if result.ok {
                hideOnboarding()
            } else {
                lastError = result.detail
            }
            refreshNow()
        }
    }

    func skipOnboarding() {
        guard let console else { return }
        onboardingSaving = true
        Task {
            let result = await console.onboardingSkip()
            onboardingSaving = false
            onboarding = result.onboarding
            if result.ok {
                hideOnboarding()
            } else {
                lastError = result.detail
            }
            refreshNow()
        }
    }

    /// 「一键运行演示任务」: one real action through the shared runtime, so the
    /// owner watches the node work before any model package exists.
    func runOnboardingDemo() {
        guard let console else { return }
        onboardingDemoRunning = true
        onboardingDemoResult = nil
        Task {
            let report = await console.onboardingDemo()
            onboardingDemoRunning = false
            onboarding = report.onboarding
            onboardingDemoResult = report.ok
                ? "演示任务完成 · \(report.engine)·\(report.action) · \(report.state)"
                : "演示任务未完成 / demo did not complete: \(report.detail)"
        }
    }

    /// Reopenable at any time from the menu bar; the window is created once and
    /// kept, so a second open shows the same step instead of a fresh wizard.
    func showWizard() {
        refreshPairingImage()
        if let window = wizardWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let host = NSHostingController(rootView: FirstRunWizardView().environmentObject(self))
        let window = NSWindow(contentViewController: host)
        window.title = "POPOPX · 首次运行向导 / Setup"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        wizardWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hideWizard() {
        wizardWindow?.orderOut(nil)
    }

    /// Marks the wizard done in `settings.json`, which is what stops it from
    /// auto-opening on the next launch.
    func completeWizard() {
        Task {
            _ = await console?.modelControl(verb: "wizarddone", model: "")
            hideWizard()
            refreshNow()
        }
    }

    /// The prominent skip: zero models run from now on, and the wizard advances
    /// instead of vanishing so the remaining three steps still happen.
    func skipModelToLightweight() {
        Task {
            _ = await console?.modelControl(verb: "lightweightOn", model: "")
            wizardStep = 2
            refreshNow()
        }
    }

    func refreshPairingImage() {
        guard let console else { return }
        Task {
            let asset = await console.pairingQR(pixelSize: 1024)
            pairingImage = asset.flatMap { NSImage(data: $0.png) }
        }
    }

    func rotatePairingAndRefresh() {
        guard let console else { return }
        Task {
            _ = await console.rotatePairing()
            let asset = await console.pairingQR(pixelSize: 1024)
            pairingImage = asset.flatMap { NSImage(data: $0.png) }
            refreshNow()
        }
    }

    /// Step 3's 「发送测试简报」. The report says whether a phone actually took
    /// the card, so the step only ticks on a real delivery.
    func sendTestBriefing() {
        guard let console else { return }
        wizardTestSending = true
        Task {
            let report = await console.pairingTestPush()
            wizardTestSending = false
            wizardTestResult = report.detail
            if report.delivered {
                wizardTestDelivered = true
                UserDefaults.standard.set(true, forKey: Self.wizardTestSentKey)
            }
            refreshNow()
        }
    }

    /// The native folder picker behind step 2. It writes the same
    /// `privacyBridges` document the console edits, so the two cannot disagree.
    func chooseWorkspaceFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "授权此文件夹 / Authorize"
        panel.message = "选择助手与索引可读的工作区文件夹 / Choose a workspace folder the assistant may read"
        guard panel.runModal() == .OK, let url = panel.url, let console else { return }
        Task {
            var document = await SettingsStore.shared.current()
            var bridges = document.bridges
            var directories = bridges.workspaceDirectories
            if !directories.contains(url.path), directories.count < PrivacyBridgeConfig.maximumDirectories {
                directories.append(url.path)
            }
            bridges.workspaceDirectories = directories
            bridges.allowWorkspaceRead = true
            document = document.withBridges(bridges)
            _ = await console.updateSettings(document)
            refreshNow()
        }
    }

    /// The only place in the product that names the concrete subsystem types.
    ///
    /// Everything downstream depends on the four frozen protocols, so if a module
    /// changes its initializer this one function is what breaks — and nothing else
    /// has to be re-read. The node identity is deliberately not constructed here:
    /// it is derived from the Ed25519 key the signalling layer owns, because that
    /// key is what the pairing QR signs.
    private static func buildStack() -> (console: NodeConsole, server: LocalWebConsoleServer) {
        let hub = ConsoleEventHub.shared
        let settings = SettingsStore.shared
        // The zero-terminal first run: resolve (or mint) the node identity in
        // the Keychain, pick a bindable loopback console port and persist the
        // onboarding state before anything else asks for them. The bridge below
        // loads the same seed through the same resolver, so the first launch
        // and every later launch agree about where the identity lives.
        let identitySeedStore = SecretBackedNodeIdentitySeedStore(secrets: HubSecrets.makeStore())
        let onboardingStore = OnboardingStore()
        let firstRun = FirstRunBootstrap.prepare(
            store: onboardingStore,
            identityStore: identitySeedStore
        )
        let bridge = MacNodePopopxBridge(
            settings: settings,
            hub: hub,
            identitySeedStore: identitySeedStore
        )
        // One store instance shared by the migration (console boot) and the
        // engine's signing resolver, so a bundled run reads exactly the item
        // migration wrote; a bare run gets one volatile store and the
        // document value stays authoritative.
        let sentinelSecrets = SentinelWebhookSecret.makeStore()
        // The sentinel re-asks the bridge on every trigger whether the sender is
        // still paired, so revoking a device takes effect immediately instead of
        // trusting the `authenticated` flag stamped at admission time.
        let engines = TenBusinessEngines(
            settings: settings,
            hub: hub,
            pairedDeviceAllowlist: { [weak bridge] publicKey in
                guard let bridge else { return false }
                return await bridge.isPairedDevice(publicKey: publicKey)
            },
            sentinelSecrets: sentinelSecrets
        )
        let onboarding = OnboardingContext(
            store: onboardingStore,
            hardware: NodeHardwareProfiler().reading(),
            consoleHost: NodeWire.consoleHost,
            recordedPort: firstRun.consolePort.map(Int.init) ?? firstRun.state.consolePort,
            identityStore: identitySeedStore
        )
        let console = NodeConsole(
            environment: NodeEnvironment(),
            signaling: bridge,
            engines: engines,
            settings: settings,
            hub: hub,
            sentinelSecrets: sentinelSecrets,
            onboarding: onboarding,
            onboardingWarnings: firstRun.warnings
        )
        return (console, LocalWebConsoleServer(
            facade: console,
            port: firstRun.consolePort ?? NodeWire.consolePort,
            securityAudit: RequestAuditLog(url: AppPaths.consoleSecurityAuditFile)))
    }

    private func installSignalHandlers() {
        guard !signalsInstalled else { return }
        signalsInstalled = true
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        for sig in [SIGINT, SIGTERM] {
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                // Remove the headless credential file synchronously, then wait
                // for the console listener and pollers to stop before exiting.
                ConsoleCredentialFile.remove(at: AppPaths.consoleTokenFile)
                Task { @MainActor [weak self] in
                    guard let self else { exit(0) }
                    guard !self.shutdownInProgress else { return }
                    self.shutdownInProgress = true
                    await self.shutdown()
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }
}

// MARK: - POPOPX Channels sink

/// The app's sink for signed channel update frames. It carries a closure
/// rather than the actor so the channel library never learns about the
/// console, the signalling layer or the hub.
struct ChannelPhoneSink: ChannelUpdateSink {
    let forward: @Sendable (ChannelUpdateFrame, ChannelRecord) async -> Void
    let keyGrant: (@Sendable (ChannelKeyGrant) async -> Void)?

    init(
        _ forward: @escaping @Sendable (ChannelUpdateFrame, ChannelRecord) async -> Void,
        keyGrant: (@Sendable (ChannelKeyGrant) async -> Void)? = nil
    ) {
        self.forward = forward
        self.keyGrant = keyGrant
    }

    func deliverChannelUpdate(_ frame: ChannelUpdateFrame, channel: ChannelRecord) async {
        await forward(frame, channel)
    }

    func deliverChannelKeyGrant(_ grant: ChannelKeyGrant) async {
        await keyGrant?(grant)
    }
}

// MARK: - SwiftUI host

struct PopopxMacNodeApp: App {
    @NSApplicationDelegateAdaptor(NodeAppDelegate.self) private var delegate
    @StateObject private var model: NodeModel

    /// `App` gives us no way to inject the composition root, so the scene adopts
    /// the model the CLI dispatcher already created and bootstrapped.
    init() {
        let model = NodeModel.current()
        _model = StateObject(wrappedValue: model)
        delegate.model = model
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent()
                .environmentObject(model)
        } label: {
            Image(nsImage: BrandIcon.menuBarImage)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Keeps the process out of the Dock and the Command-Tab list even if the
/// `LSUIElement` key is missing from a hand-assembled bundle.
final class NodeAppDelegate: NSObject, NSApplicationDelegate {
    var model: NodeModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        guard let model else { return }
        Task {
            await model.bootstrap()
            await model.maybeShowWizardOnFirstRun()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        let model = self.model
        Task { await model?.shutdown() }
    }
}

// MARK: - First-run setup wizard

/// The four-step, reopenable setup wizard. Every gate it paints comes from
/// `SetupWizardState`, which is resolved from snapshot values the node already
/// measures — so "step 1 is done" means a ready model or the explicit zero-model
/// choice, not "the owner clicked a button".
struct FirstRunWizardView: View {
    @EnvironmentObject private var model: NodeModel
    @State private var daemonCommandCopied = false

    private var language: ConsoleLanguage { model.snapshot?.settings.language ?? .system }

    private func label(_ zh: String, _ en: String) -> String {
        language.text(zh: zh, en: en)
    }

    private var snapshot: ConsoleSnapshot? { model.snapshot }

    private var step: Int { min(max(model.wizardStep, 1), 4) }

    private var state: SetupWizardState? {
        guard let snapshot else { return nil }
        return SetupWizardState.resolve(
            installPhase: snapshot.install.phase,
            lightweight: snapshot.settings.isLightweight,
            modelReady: snapshot.model.mode.modelReady,
            workspaceCount: snapshot.settings.bridges.workspaceDirectories.count,
            pairedCount: snapshot.pairedDevices.count,
            testSent: model.wizardTestDelivered
        )
    }

    private func done(_ index: Int) -> Bool {
        guard let state else { return false }
        switch index {
        case 1: return state.hardwareDone
        case 2: return state.workspaceDone
        case 3: return state.pairingDone
        default: return state.testDone
        }
    }

    private var isLightweight: Bool { snapshot?.settings.isLightweight ?? false }

    private var recommendedRef: String {
        if let ref = snapshot?.plan.llmRef, !ref.isEmpty { return ref }
        return ModelCatalog.options.first?.ollamaRef ?? ""
    }

    private var recommendedName: String {
        ModelCatalog.option(matching: recommendedRef)?.displayName ?? recommendedRef
    }

    private var admissionLine: String {
        guard let snapshot, let option = ModelCatalog.option(matching: snapshot.plan.llmRef) else { return "—" }
        let verdict = option.admission(memoryGB: snapshot.hardware.memoryGB)
        return language.text(zh: verdict.titleZh, en: verdict.titleEn)
    }

    private var pull: ModelPullCard { snapshot?.model.pull ?? .idle }

    private var pullStateLine: String {
        switch pull.state {
        case .idle: return label("尚未拉取", "not pulled yet")
        case .pulling: return label("正在拉取", "pulling")
        case .verifying: return label("正在校验本机清单", "verifying the local list")
        case .ready: return label("已就绪", "ready")
        case .failed: return label("拉取失败", "failed")
        case .cancelled: return label("已取消", "cancelled")
        case .refused: return label("已拒绝", "refused")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            stepIndicator
            Divider()
            ScrollView {
                stepContent
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .padding(20)
        .frame(width: 640, height: 660)
        .onAppear { model.refreshPairingImage() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(nsImage: BrandIcon.menuBarImage)
                .resizable()
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(label("POPOPX · 首次运行向导", "POPOPX · First-Run Setup"))
                    .font(.headline)
                Text(label(
                    "四步完成本机节点的体验配置；任何一步都可以稍后从菜单栏再来。",
                    "Four steps configure this node; every step can be revisited later from the menu bar."
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(label("稍后再说", "Later")) { model.hideWizard() }
                .buttonStyle(.link)
        }
    }

    private var stepIndicator: some View {
        HStack(spacing: 14) {
            chip(1, "算力与模型", "Hardware & model")
            chip(2, "工作区授权", "Workspace")
            chip(3, "手机配对", "Phone pairing")
            chip(4, "测试简报", "Test briefing")
            Spacer()
        }
    }

    private func chip(_ index: Int, _ zh: String, _ en: String) -> some View {
        HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(index == step
                          ? Color.accentColor
                          : (done(index) ? Color.green.opacity(0.18) : Color.secondary.opacity(0.14)))
                    .frame(width: 20, height: 20)
                if done(index) && index != step {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.green)
                } else {
                    Text("\(index)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(index == step ? Color.white : Color.secondary)
                }
            }
            Text(label(zh, en))
                .font(.caption)
                .foregroundStyle(index == step ? Color.primary : Color.secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture { model.wizardStep = index }
    }

    @ViewBuilder
    private var stepContent: some View {
        switch step {
        case 1: hardwareStep
        case 2: workspaceStep
        case 3: pairingStep
        default: testStep
        }
    }

    // MARK: Step 1 — hardware, install, one-click pull, explicit skip

    private var hardwareStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox(label: Text(label("算力检测", "Hardware check"))) {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(label("本机芯片与内存", "Chip & memory"), value: snapshot?.hardware.shortLabel ?? "—")
                    LabeledContent(label("推荐本机模型", "Recommended local model"), value: recommendedName)
                    LabeledContent(label("内存准入", "Memory admission"), value: admissionLine)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let steps = snapshot?.install.steps, !steps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(label("部署清单", "Install checklist"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(steps.prefix(8)) { row in
                        HStack(spacing: 6) {
                            Image(systemName: installGlyph(row.state))
                                .font(.system(size: 10))
                                .foregroundStyle(installColor(row.state))
                            Text(language.text(zh: row.titleZh, en: row.titleEn))
                                .font(.caption)
                            Spacer()
                            if row.state == .running {
                                ProgressView(value: row.progress)
                                    .frame(width: 80)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Button(label("开始部署", "Start install")) { model.startInstall() }
                    .disabled(snapshot?.install.running == true)
                if pull.state.isRunning {
                    Button(label("取消拉取", "Cancel pull")) { model.cancelModelPull() }
                } else {
                    Button(label("一键拉取 \(recommendedName)", "Pull \(recommendedName)")) {
                        model.pullModel(recommendedRef)
                    }
                    .disabled(recommendedRef.isEmpty)
                }
                Spacer()
            }

            if pull.state != .idle {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(pull.percent) / 100)
                    HStack(spacing: 8) {
                        Text("\(pullStateLine) · \(pull.percent)%")
                            .font(.caption2.monospacedDigit())
                        Spacer()
                        if !pull.sizeLine.isEmpty {
                            Text(pull.sizeLine)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !pull.detail.isEmpty {
                        Text(pull.detail)
                            .font(.caption2)
                            .foregroundStyle(pull.state == .failed || pull.state == .refused ? Color.orange : Color.secondary)
                    }
                }
            }

            lightweightSkipBlock
        }
    }

    /// The explicit zero-model fork. It is a real button, not a link in small
    /// print, and the deterministic rows are listed under it so "skip" never
    /// reads as "lose everything".
    private var lightweightSkipBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isLightweight {
                Label(label(
                    "已处于纯轻量模式：零模型运行，确定性能力全部继续工作。",
                    "Lightweight mode is on: zero models run and every deterministic feature keeps working."
                ), systemImage: "bolt.slash.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(label("切回 AI 增强模式", "Switch back to AI-enhanced mode")) {
                    model.setLightweight(false)
                }
                .controlSize(.small)
            } else {
                Button {
                    model.skipModelToLightweight()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "hare.fill")
                        VStack(alignment: .leading, spacing: 1) {
                            Text(label("跳过模型，以纯轻量模式继续", "Skip the model and continue in lightweight mode"))
                                .font(.system(size: 13, weight: .semibold))
                            Text(label("零模型运行 · 不下载任何权重 · 随时可切换", "Zero models · no weights to download · reversible anytime"))
                                .font(.caption2)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(label("纯轻量模式下继续工作的能力", "What keeps working with zero models"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(LightweightModePlan.resolve(lightweight: true)) { feature in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: feature.enabled ? "checkmark.circle.fill" : "minus.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(feature.enabled ? Color.green : Color.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(language.text(zh: feature.titleZh, en: feature.titleEn))
                                .font(.caption)
                            if !feature.enabled {
                                Text(language.text(zh: feature.detailZh, en: feature.detailEn))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(0.18)))
    }

    private func installGlyph(_ value: StepState) -> String {
        switch value {
        case .pending: return "circle"
        case .running: return "arrow.triangle.2.circlepath"
        case .done: return "checkmark.circle.fill"
        case .skipped: return "minus.circle"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private func installColor(_ value: StepState) -> Color {
        switch value {
        case .pending: return .secondary
        case .running: return .accentColor
        case .done: return .green
        case .skipped: return .secondary
        case .failed: return .red
        }
    }

    // MARK: Step 2 — native folder picker

    private var workspaceStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(label(
                "授权一个工作区文件夹，助手与本地情景记忆才能读取你明确放进来的文件。授权是只读的，任何写入仍然逐次生成人工审批回执。",
                "Authorize a workspace folder so the assistant and local episodic memory can read files you deliberately place there. The grant is read-only; every write still becomes a human approval receipt."
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                model.chooseWorkspaceFolder()
            } label: {
                Label(label("选择文件夹…", "Choose folder…"), systemImage: "folder.badge.plus")
            }
            .controlSize(.large)

            GroupBox(label: Text(label("已授权目录", "Authorized folders"))) {
                VStack(alignment: .leading, spacing: 4) {
                    let directories = snapshot?.privacy.directories ?? []
                    if directories.isEmpty {
                        Text(label("尚未授权任何目录", "No folder authorized yet"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(directories, id: \.self) { path in
                            Label(path, systemImage: "folder")
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text(label(
                "最多保留 \(snapshot?.privacy.directoryCeiling ?? 8) 个目录；路径以 ~ 显示。",
                "Up to \(snapshot?.privacy.directoryCeiling ?? 8) folders are kept; paths are shown with ~."
            ))
                .font(.caption2)
                .foregroundStyle(.secondary)
            if isLightweight {
                Text(label(
                    "纯轻量模式下可以暂时跳过这一步，之后随时在控制台补上。",
                    "You may skip this step in lightweight mode and add folders from the console later."
                ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Step 3 — large sealed QR and live phone detection

    private var pairingStep: some View {
        HStack(alignment: .top, spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color.white)
                if let image = model.pairingImage {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(10)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .frame(width: 272, height: 272)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.25)))
            .shadow(color: Color.black.opacity(0.08), radius: 6, y: 2)

            VStack(alignment: .leading, spacing: 10) {
                pairingStatusPill
                daemonRemedy
                VStack(alignment: .leading, spacing: 5) {
                    Text(label("1 · 在手机上打开 POPOPX", "1 · Open POPOPX on the phone"))
                    Text(label("2 · 扫描左侧二维码（密封的 /i/v1/ 配对码）", "2 · Scan the QR on the left (the sealed /i/v1/ pairing code)"))
                    Text(label("3 · 保持手机与这台 Mac 都已解锁", "3 · Keep both the phone and this Mac unlocked"))
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Button(label("生成新二维码", "New QR code")) { model.rotatePairingAndRefresh() }
                    Button(label("刷新", "Refresh")) {
                        model.refreshPairingImage()
                        model.refreshNow()
                    }
                }
                .controlSize(.small)

                Text(label(
                    "二维码只含密封配对信封；扫到后再由节点签名确认，未配对设备拿不到任何能力。",
                    "The QR carries only the sealed pairing envelope; the node signs it afterwards, and an unpaired device receives no capability."
                ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var pairingStatusPill: some View {
        let paired = snapshot?.pairedDevices.count ?? 0
        let daemon = snapshot?.bridge.daemon
        let text: String
        let icon: String
        let color: Color
        if paired > 0 {
            text = label("已检测到 \(paired) 台手机连接", "\(paired) phone(s) connected")
            icon = "iphone.badge.checkmark"
            color = .green
        } else if daemon == .running {
            text = label("二维码就绪，等待手机扫描…", "QR ready, waiting for the phone…")
            icon = "iphone"
            color = .secondary
        } else if daemon == .missingBinary {
            text = label("未安装 popopx-chat，无法接受配对", "popopx-chat is not installed, so pairing cannot complete")
            icon = "exclamationmark.triangle"
            color = .orange
        } else {
            text = label("配对服务尚未在线", "the pairing service is not online yet")
            icon = "exclamationmark.triangle"
            color = .orange
        }
        return Label(text, systemImage: icon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(color.opacity(0.12)))
    }

    @ViewBuilder
    private var daemonRemedy: some View {
        let remedy = DaemonInstallGuide.remedy(
            daemon: snapshot?.bridge.daemon,
            binaryPath: snapshot?.bridge.binaryPath
        )
        if let remedy {
            VStack(alignment: .leading, spacing: 6) {
                Text(remedy == .install
                     ? label("缺少 popopx-chat：复制下面这条固定标签、先校验后执行的安装命令到终端。",
                             "popopx-chat is missing: copy the pinned-tag, checksum-first install command below into a terminal.")
                     : label("popopx-chat 已安装但没有运行：先确认下面的路径可执行，然后重新检测。",
                             "popopx-chat is installed but not running: confirm the path below is executable, then check again."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if remedy == .install {
                    HStack(spacing: 8) {
                        Button {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.setString(DaemonInstallGuide.installCommand, forType: .string)
                            daemonCommandCopied = true
                        } label: {
                            Label(daemonCommandCopied
                                  ? label("已复制安装命令", "Install command copied")
                                  : label("复制校验安装命令", "Copy verified install command"),
                                  systemImage: daemonCommandCopied ? "checkmark.circle.fill" : "doc.on.doc")
                        }
                        .help(label("复制到剪贴板：固定标签 v1.2.0 + SHA-256 校验 + 显式标签安装",
                                    "Copies: pinned tag v1.2.0 + SHA-256 check + explicit-tag install"))
                        Button {
                            if let url = DaemonInstallGuide.guideURL { NSWorkspace.shared.open(url) }
                        } label: {
                            Label(label("打开安装指引", "Open install guide"), systemImage: "safari")
                        }
                    }
                    .controlSize(.small)
                    Text(DaemonInstallGuide.installCommand)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text(DaemonInstallGuide.installsTo)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    if let path = snapshot?.bridge.binaryPath, !path.isEmpty {
                        Text(path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Button(label("重新检测", "Check again")) { model.refreshNow() }
                        .controlSize(.small)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.28)))
        }
    }

    // MARK: Step 4 — one-click test briefing

    private var testStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox(label: Text(label("发送目标", "Delivery target"))) {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(label("节点名称", "Node name"), value: snapshot?.node.displayName ?? "—")
                    LabeledContent(label("当前模式", "Current mode"), value: modeLine)
                    LabeledContent(label("已配对设备", "Paired devices"), value: "\(snapshot?.pairedDevices.count ?? 0)")
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                model.sendTestBriefing()
            } label: {
                HStack(spacing: 8) {
                    if model.wizardTestSending {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "paperplane.fill")
                    }
                    Text(label("发送测试简报", "Send test briefing"))
                }
            }
            .controlSize(.large)
            .disabled(model.wizardTestSending || (snapshot?.pairedDevices.count ?? 0) == 0)

            if let result = model.wizardTestResult {
                Label(result, systemImage: model.wizardTestDelivered ? "checkmark.seal.fill" : "clock.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(model.wizardTestDelivered ? Color.green : Color.orange)
            } else if (snapshot?.pairedDevices.count ?? 0) == 0 {
                Text(label("还没有已配对设备，先回到第 3 步扫码。", "No paired device yet; go back to step 3 and scan the QR."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if model.wizardTestDelivered {
                Label(label("手机已确认收到测试简报", "The phone confirmed the test card"), systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            Text(label(
                "测试简报走与正式简报相同的加密配对通道，不触发任何写入，也不会携带任何凭据。",
                "The test card uses the same encrypted pairing channel as a real briefing; it triggers no write and carries no credential."
            ))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var modeLine: String {
        guard let mode = snapshot?.model.mode else { return "—" }
        return language.text(zh: mode.headlineZh, en: mode.headlineEn)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Button(label("稍后再说", "Later")) { model.hideWizard() }
            Spacer()
            if let state {
                Text(label(
                    "已完成 \(state.completedSteps)/4 步",
                    "\(state.completedSteps)/4 steps done"
                ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if step > 1 {
                Button(label("上一步", "Back")) { model.wizardStep = step - 1 }
            }
            if step < 4 {
                Button(label("下一步", "Next")) { model.wizardStep = step + 1 }
                    .buttonStyle(.borderedProminent)
            } else {
                Button(label("完成", "Finish")) { model.completeWizard() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

// MARK: - Out-of-the-box onboarding (3 steps)

/// The zero-terminal first run: three steps — name, hardware advice with the
/// zero-download capability catalog, and the pairing QR with a one-click demo
/// task. Every value painted here comes from the same `OnboardingStatusPayload`
/// the web card serves, so the two surfaces cannot disagree.
struct FirstRunOnboardingView: View {
    @EnvironmentObject private var model: NodeModel
    @State private var nodeName = ""
    @State private var nameSeeded = false

    private var language: ConsoleLanguage { model.snapshot?.settings.language ?? .system }

    private func label(_ zh: String, _ en: String) -> String {
        language.text(zh: zh, en: en)
    }

    private var status: OnboardingStatusPayload? { model.onboarding }
    private var step: Int { min(max(model.onboardingStep, 1), 3) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let status {
                switch step {
                case 1: stepOne(status)
                case 2: stepTwo(status)
                default: stepThree(status)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(label("正在读取身份与硬件…", "Reading identity and hardware…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            footer
        }
        .padding(20)
        .frame(width: 580)
        .onAppear(perform: seedName)
        .onChange(of: model.onboarding?.nodeName ?? "") { _, _ in seedName() }
        .onChange(of: step) { _, value in
            if value == 3 { model.refreshOnboardingImage() }
        }
    }

    /// The default is the Mac's own name; the field is seeded once so a poll
    /// never overwrites what the owner is typing.
    private func seedName() {
        guard !nameSeeded, let name = status?.nodeName, !name.isEmpty else { return }
        nodeName = name
        nameSeeded = true
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "shippingbox.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(label("开箱即用 · 三步完成设置", "Out of the box · three quick steps"))
                    .font(.system(size: 15, weight: .semibold))
                Text(label(
                    "无需终端命令。全程在本机完成，控制台只监听回环地址。",
                    "No terminal commands. Everything happens on this Mac; the console listens on loopback only."
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(label("第 \(step)/3 步", "Step \(step) of 3"))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Step 1 — name and local-only posture

    private func stepOne(_ status: OnboardingStatusPayload) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(label("节点显示名称", "Node display name"))
                .font(.headline)
            TextField(label("例如：书房 Mac", "e.g. Study Mac"), text: $nodeName)
                .textFieldStyle(.roundedBorder)
            Text(label(
                "默认使用这台 Mac 的名称，可随时在网页控制台修改。",
                "Defaults to this Mac's name; change it any time in the web console."
            ))
                .font(.caption2)
                .foregroundStyle(.secondary)

            GroupBox {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(label("本地私有模式（默认开启）", "Local private mode (on by default)"))
                            .font(.subheadline.weight(.semibold))
                        Text(label(
                            "控制台只监听 \(status.consoleHost)，不向公网暴露任何端口；只有你本人在这台 Mac 上，或被你在手机上亲自配对的设备才能访问。高危操作仍然默认需要你在手机上一次性确认。",
                            "The console listens on \(status.consoleHost) only — no public port. Access is limited to you at this Mac and to devices you pair yourself from the phone. High-risk actions still require your one-shot confirmation on the phone."
                        ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(4)
            }
        }
    }

    // MARK: Step 2 — hardware, tier and zero-download capabilities

    private func stepTwo(_ status: OnboardingStatusPayload) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                hardwareStat(status.chipName, label("芯片", "Chip"))
                hardwareStat("\(status.memoryGB) GB", label("内存", "Memory"))
                hardwareStat("\(status.freeDiskGB) GB", label("可用磁盘", "Free disk"))
                hardwareStat(language.text(zh: status.tierTitleZh, en: status.tierTitleEn), label("推荐档位", "Recommended tier"))
            }
            Text(language.text(zh: status.recommendationZh, en: status.recommendationEn))
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            Text(label("已就绪能力 · 现在就能用，无需下载模型", "Ready now · zero model downloads"))
                .font(.headline)
            ForEach(status.readyCapabilities) { capability in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                        .font(.caption)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(language.text(zh: capability.titleZh, en: capability.titleEn))
                            .font(.caption)
                        Text(language.text(zh: capability.detailZh, en: capability.detailEn))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Text(label("可选扩展模型包 · 需要下载，按需安装", "Optional packs · downloads, install when needed"))
                .font(.headline)
            ForEach(status.optionalPacks) { pack in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(language.text(zh: pack.titleZh, en: pack.titleEn))
                            .font(.caption)
                        Text(language.text(zh: pack.detailZh, en: pack.detailEn))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func hardwareStat(_ value: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.18)))
    }

    // MARK: Step 3 — pairing QR and the demo task

    private func stepThree(_ status: OnboardingStatusPayload) -> some View {
        HStack(alignment: .top, spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color.white)
                if let image = model.onboardingImage {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(10)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 240, height: 240)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.25)))

            VStack(alignment: .leading, spacing: 10) {
                Text(label("用手机上的 POPOPX Chat 扫码", "Scan with POPOPX Chat on your phone"))
                    .font(.subheadline.weight(.semibold))
                if let uri = status.pairingURI {
                    Text(uri)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                } else {
                    Text(label("身份尚未就绪，稍后自动出现", "Identity not ready yet; the QR appears once it is"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                HStack(spacing: 6) {
                    Text("ID \(status.nodeID)")
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    Text("FP \(status.fingerprint)")
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                }
                Text(label(
                    "这个二维码代表本节点的长期身份，不含任何一次性凭据；配对确认始终在你的手机上完成。",
                    "This QR is the node's long-term identity and carries no one-time credential; pairing confirmation always happens on your phone."
                ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Divider()

                Button {
                    model.runOnboardingDemo()
                } label: {
                    HStack(spacing: 8) {
                        if model.onboardingDemoRunning {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "play.circle.fill")
                        }
                        Text(label("一键运行演示任务", "Run the demo task"))
                    }
                }
                .controlSize(.large)
                .disabled(model.onboardingDemoRunning)

                if let result = model.onboardingDemoResult {
                    Text(result)
                        .font(.caption)
                        .foregroundStyle(model.onboardingDemoResult?.hasPrefix("演示任务完成") == true
                                         || model.onboardingDemoResult?.hasPrefix("demo") == true
                                         ? Color.green : Color.secondary)
                        .lineLimit(3)
                }
                Text(label(
                    "演示任务走与正式任务相同的统一运行时与安全审计，只做一次只读的哨兵状态检查。",
                    "The demo rides the same unified runtime and audit trail as real work; it only performs a read-only sentinel status check."
                ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Button(label("稍后再说", "Later")) { model.skipOnboarding() }
                .disabled(model.onboardingSaving)
            Spacer()
            if step > 1 {
                Button(label("上一步", "Back")) { model.onboardingStep = step - 1 }
            }
            if step < 3 {
                Button(label("下一步", "Next")) { model.onboardingStep = step + 1 }
                    .buttonStyle(.borderedProminent)
            } else {
                Button {
                    model.completeOnboarding(nodeName: nodeName, localOnly: true)
                } label: {
                    HStack(spacing: 6) {
                        if model.onboardingSaving {
                            ProgressView().controlSize(.small)
                        }
                        Text(label("完成", "Finish"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.onboardingSaving)
            }
        }
    }
}

// MARK: - Menu content

struct MenuBarContent: View {
    @EnvironmentObject private var model: NodeModel

    /// The menu speaks the node's language, not the browser's: the same setting
    /// the phone and the console write, so one choice cannot paint two halves
    /// of the product in two languages.
    private var language: ConsoleLanguage { model.snapshot?.settings.language ?? .system }

    private func label(_ zh: String, _ en: String) -> String {
        language.text(zh: zh, en: en)
    }

    private var hardwareLine: String {
        guard let snapshot = model.snapshot else { return label("扫描中…", "Scanning…") }
        return snapshot.hardware.shortLabel
    }

    private var activeTasks: Int {
        model.snapshot?.engines.filter { $0.busy }.count ?? 0
    }

    private var daemonLabel: String {
        guard let bridge = model.snapshot?.bridge else { return "—" }
        switch bridge.daemon {
        case .running: return label("SMP 在线 · \(bridge.pairedDevices) 台设备",
                                    "SMP online · \(bridge.pairedDevices) device(s)")
        case .degraded: return label("SMP 降级 · \(bridge.lastError ?? "")",
                                     "SMP degraded · \(bridge.lastError ?? "")")
        case .starting: return label("SMP 启动中…", "SMP starting…")
        case .missingBinary: return label("未安装 popopx-chat",
                                          "popopx-chat not installed")
        case .stopped: return label("SMP 已停止", "SMP stopped")
        }
    }

    private var pendingCards: [AssistantProposalCard] {
        model.snapshot?.assistant.pending.filter { $0.state.isPending } ?? []
    }

    /// The health light: green when the enhanced mode's model answers, amber when
    /// it does not, grey when the owner chose zero models. It is derived from
    /// `LocalModelCard.mode`, the same value the console paints, so the two
    /// surfaces cannot disagree about which mode the node is in.
    private var healthColor: Color {
        switch model.snapshot?.model.mode.health ?? "" {
        case "ok": return .green
        case "warn": return .orange
        default: return .gray
        }
    }

    private var modeHeadline: String {
        guard let mode = model.snapshot?.model.mode else {
            return label("正在连接本机节点…", "Connecting to the local node…")
        }
        return language.text(zh: mode.headlineZh, en: mode.headlineEn)
    }

    private var lightweightBinding: Binding<Bool> {
        Binding(
            get: { model.snapshot?.settings.isLightweight ?? false },
            set: { model.setLightweight($0) }
        )
    }

    /// One line of truth for the signed-update section: a refusal outranks
    /// everything, then an in-flight check, then a drain deferral, then the
    /// last cycle's outcome.
    private func sparkleStatusLine(_ status: SparkleUpdateStatus) -> String {
        if let refusal = status.refusal {
            return label("不可用 · \(refusal)", "Unavailable · \(refusal)")
        }
        if status.checking {
            return label("检查中…", "Checking…")
        }
        if status.installDeferred {
            return label(
                "安装已推迟 · \(status.activeTasks) 个活跃任务",
                "Install deferred · \(status.activeTasks) active task(s)"
            )
        }
        if let pending = status.pendingVersion {
            return label("发现 \(pending)，待安装", "Found \(pending), pending install")
        }
        if let error = status.lastError {
            return label("错误 · \(error)", "Error · \(error)")
        }
        if let outcome = status.lastOutcome {
            return label("上次检查 · \(outcome)", "Last check · \(outcome)")
        }
        return label("尚未检查", "Not checked yet")
    }

    /// The quick-approval strip. The receipt is minted inside the node by
    /// `assistantDecision`; this view only sends the id and a verb, exactly like
    /// the console's own click.
    private var pendingApprovals: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(pendingCards.prefix(3)) { card in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(card.title)
                            .font(.caption)
                            .lineLimit(1)
                        Text(language.text(zh: card.kind.labelZh, en: card.kind.labelEn)
                             + " · "
                             + label("剩余 \(card.secondsLeft) 秒", "\(card.secondsLeft) s left"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button {
                        model.decideAssistant(card.id, verb: "approve")
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(card.canApprove ? Color.green : Color.secondary)
                    .disabled(!card.canApprove)
                    .help(label("批准并执行 · 回执在节点内生成", "Approve and run · the receipt is minted inside the node"))
                    Button {
                        model.decideAssistant(card.id, verb: "reject")
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(label("拒绝", "Reject"))
                }
            }
            if pendingCards.count > 3 {
                Text(label("还有 \(pendingCards.count - 3) 项，见网页控制台", "\(pendingCards.count - 3) more in the web console"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.25)))
    }

    /// Mode, model, pull progress and the lightweight switch. The switch writes
    /// through the model route, which also tells the assistant to stop using the
    /// local model, so flipping it here is the same operation as the console's.
    @ViewBuilder
    private func modelCenterRow(_ card: LocalModelCard) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: card.mode.mode == .lightweight ? "bolt.slash" : "bolt.fill")
                    .foregroundStyle(card.mode.mode == .lightweight ? Color.secondary : Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(language.text(zh: card.mode.headlineZh, en: card.mode.headlineEn))
                        .font(.caption)
                    Text(card.modelRef.isEmpty ? label("未指定本机模型", "no local model pinned") : card.modelRef)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Toggle("", isOn: lightweightBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .help(label("纯轻量模式：零模型运行", "Lightweight mode: zero models run"))
            }
            if card.pull.state.isRunning {
                ProgressView(value: Double(card.pull.percent) / 100)
                HStack(spacing: 6) {
                    Text("\(card.pull.percent)% · \(card.pull.status)")
                        .font(.caption2.monospacedDigit())
                    Spacer(minLength: 4)
                    if !card.pull.sizeLine.isEmpty {
                        Text(card.pull.sizeLine)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Button(label("取消", "Cancel")) { model.cancelModelPull() }
                        .buttonStyle(.link)
                        .font(.caption2)
                }
            } else if !card.mode.modelReady {
                Button(label("一键拉取本机模型", "Pull the local model")) { model.pullModel() }
                    .controlSize(.small)
            }
            if card.pull.state == .failed || card.pull.state == .refused {
                Text(card.pull.detail)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 9) {
                Circle()
                    .fill(healthColor)
                    .frame(width: 10, height: 10)
                    .shadow(color: healthColor.opacity(0.55), radius: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(modeHeadline)
                        .font(.system(size: 13, weight: .semibold))
                    Text(label("Connect Everything. 连接一切，让智能自由协作。", "Connect Everything."))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(label(
                        "POPOPX 隐私优先智能连接平台的本机边缘算力与隐私执行节点",
                        "The on-device edge compute and privacy execution node of POPOPX, the Privacy-First Intelligent Connection Platform"
                    ))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Text(NodeVersion.current.semanticString)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            VStack(alignment: .leading, spacing: 3) {
                Label(daemonLabel, systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption)
                Label(label("手机配对 · \(model.snapshot?.pairedDevices.count ?? 0) 台设备",
                            "Phone pairing · \(model.snapshot?.pairedDevices.count ?? 0) device(s)"),
                      systemImage: "iphone")
                    .font(.caption)
                    .foregroundStyle((model.snapshot?.pairedDevices.count ?? 0) > 0 ? Color.green : Color.secondary)
                Label(label("待审批 · \(pendingCards.count) 项", "Pending approvals · \(pendingCards.count)"),
                      systemImage: "checkmark.shield")
                    .font(.caption)
                    .foregroundStyle(pendingCards.isEmpty ? Color.secondary : Color.orange)
                Label(hardwareLine + " · " + label("\(activeTasks) 个任务", "\(activeTasks) task(s)"),
                      systemImage: "cpu")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let onboarding = model.onboarding, onboarding.available {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Label(label("开箱即用", "Out of the box"), systemImage: "shippingbox")
                            .font(.caption)
                        Spacer(minLength: 4)
                        Text(onboarding.completed
                             ? label("已就绪", "ready")
                             : label("待完成引导", "tour pending"))
                            .font(.caption2)
                            .foregroundStyle(onboarding.completed ? Color.green : Color.orange)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(onboarding.readyCapabilities) { capability in
                                Text(language.text(zh: capability.titleZh, en: capability.titleEn))
                                    .font(.system(size: 9))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.green.opacity(0.10)))
                                    .overlay(Capsule().stroke(Color.green.opacity(0.30)))
                                    .lineLimit(1)
                            }
                        }
                    }
                    HStack(spacing: 6) {
                        Button(label("显示配对二维码", "Show Pairing QR")) {
                            model.onboardingStep = 3
                            model.showOnboarding()
                        }
                        Button(label("重新打开新手引导", "Reopen First-Run Tour")) {
                            model.onboardingStep = 1
                            model.showOnboarding()
                        }
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.16)))
            }

            if !pendingCards.isEmpty {
                pendingApprovals
            }

            if let card = model.snapshot?.model {
                modelCenterRow(card)
            }

            if let su = model.sparkleUpdate {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Label(
                        label(
                            "签名自动更新 · v\(su.currentVersion) (\(su.buildSHA))",
                            "Signed auto-update · v\(su.currentVersion) (\(su.buildSHA))"
                        ),
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                    .font(.caption)
                    Text(sparkleStatusLine(su))
                        .font(.caption2)
                        .foregroundStyle(su.installDeferred ? Color.orange : Color.secondary)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        Button(label("检查更新", "Check for Updates")) {
                            model.checkSparkleUpdate()
                        }
                        .disabled(!su.configured)
                        Picker(label("更新策略", "Update Policy"), selection: Binding(
                            get: { UpdatePolicy(rawValue: su.policy) ?? .manual },
                            set: { model.setSparklePolicy($0) }
                        )) {
                            Text(label("手动", "Manual")).tag(UpdatePolicy.manual)
                            Text(label("仅安全补丁", "Security only")).tag(UpdatePolicy.securityOnly)
                            Text(label("自动", "Automatic")).tag(UpdatePolicy.auto)
                        }
                        .labelsHidden()
                        if su.installDeferred {
                            Button(label("强制安装", "Force Install")) {
                                model.forceSparkleInstall()
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }

            Divider()

        Button(action: { model.openConsole() }) {
                Label(label("打开网页控制台", "Open Web Console"), systemImage: "safari")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(",", modifiers: [.command, .shift])

            HStack(spacing: 6) {
                Button(label("复制控制台地址（含令牌）", "Copy Console URL (with token)")) { model.copyConsoleURL() }
                    .disabled(model.consoleURL.isEmpty)
                Button(label("立即重新扫描", "Rescan Now")) { model.refreshNow() }
                Button(label("生成新的配对二维码", "New Pairing QR")) { model.rotatePairingNow() }
                Button(label("打开首次运行向导", "Open Setup Wizard")) { model.showWizard() }
            }
            .controlSize(.small)

            Divider()

        Button(model.snapshot?.mesh.sharingEnabled == true
               ? label("暂停空闲算力接单", "Pause Mesh Sharing")
               : label("开启空闲算力接单", "Resume Mesh Sharing")) {
            model.toggleMeshSharing()
        }

        Menu(label("十大引擎", "Engines")) {
            if let snapshot = model.snapshot {
                ForEach(snapshot.descriptors) { descriptor in
                    Toggle(
                        descriptor.kind.displayName(for: language),
                        isOn: Binding(
                            get: { snapshot.settings.isEnabled(descriptor.kind) },
                            set: { model.setEngine(descriptor.kind, enabled: $0) }
                        )
                    )
                }
            } else {
                Text(label("加载中…", "Loading…")).disabled(true)
            }
        }

        Menu(label("视频号投递", "Video Channel Delivery")) {
            if let snapshot = model.snapshot {
                Picker(label("投递模式", "Delivery mode"), selection: Binding(
                    get: { snapshot.settings.resolvedVideoChannelDeliveryMode },
                    set: { model.setVideoChannelDeliveryMode($0) }
                )) {
                    ForEach(VideoChannelDeliveryMode.allCases, id: \.self) { mode in
                        Text(language.text(zh: mode.titleZh, en: mode.titleEn)).tag(mode)
                    }
                }
                Divider()
                Toggle(label("启用本地直连端点", "Enable local direct endpoints"), isOn: Binding(
                    get: { snapshot.settings.isDirectChannelEnabled },
                    set: { model.setDirectChannelEnabled($0) }
                ))
                Text(label(
                    "双模并行时，本地直连与 Service Suite 桥接各自独立运行，令牌互不共享。",
                    "In dual hybrid mode the local direct lane and the Service Suite bridge run independently with isolated tokens."
                ))
                .font(.caption2)
                .foregroundStyle(.secondary)
            } else {
                Text(label("加载中…", "Loading…")).disabled(true)
            }
        }

        Menu(label("本地模型", "Local Model")) {
            if let snapshot = model.snapshot {
                let memoryGB = snapshot.hardware.memoryGB
                Picker(label("语言模型", "Language model"), selection: Binding(
                    get: { snapshot.settings.llmModelOverride },
                    set: { model.setLLMModel($0) }
                )) {
                    Text(label("默认 · 按内存档位", "Default · by memory tier")).tag("")
                    ForEach(ModelCatalog.options) { option in
                        // The catalog id, not the Ollama reference: it is the token
                        // `settings.json` stores and the key `model_refs.json` maps.
                        Text(option.displayName).tag(option.id)
                    }
                }
                Divider()
                if let option = ModelCatalog.option(matching: snapshot.plan.llmRef) {
                    let verdict = option.admission(memoryGB: memoryGB)
                    LabeledContent(
                        label("常驻估算", "Estimated resident"),
                        value: "\(option.weightGigabytes) GB + \(option.contextOverheadGB) GB ≈ \(option.estimatedResidentGB) GB"
                    )
                    LabeledContent(
                        label("内存准入", "Memory admission"),
                        value: language.text(zh: verdict.titleZh, en: verdict.titleEn)
                    )
                    Text(option.pullCommand(for: snapshot.plan.llmRef))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                    if let hint = option.ggufCreateHint {
                        Text(hint)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if !verdict.permitsLocalLoad {
                        Text(label(
                            "预计触发内存交换，节点已拒绝本机重载任务。",
                            "Swap is expected here, so heavy local jobs are refused."
                        ))
                        .foregroundStyle(.orange)
                    }
                } else {
                    // A pin the catalog has never seen: the node still runs it, so
                    // name it and say where the numbers come from.
                    Text(snapshot.plan.llmRef)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                    Text(label(
                        "该模型不在目录内，内存数字仍是本档位的估算值。",
                        "This model is not in the catalog, so the figures are still the tier's estimate."
                    ))
                    .foregroundStyle(.secondary)
                }
            } else {
                Text(label("加载中…", "Loading…")).disabled(true)
            }
        }

        if let watchdog = model.snapshot?.watchdog {
            Label(watchdog.installed
                  ? label("看门狗已安装 · 已重启 \(watchdog.restartCount) 次",
                          "Watchdog installed · \(watchdog.restartCount) restart(s)")
                  : label("看门狗未安装", "Watchdog not installed"),
                  systemImage: "heart.text.square")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        Toggle(label("登录时自动启动", "Launch at Login"), isOn: Binding(
            get: { model.loginItemEnabled },
            set: { model.setLaunchAtLogin($0) }
        ))
        .help(label(
            "使用 macOS 的登录项（SMAppService）注册；在非 .app 运行时会安全降级并在下方报错。",
            "Registers through the macOS login-items service (SMAppService); a non-.app run degrades safely and reports the error below."
        ))

        if let error = model.lastError {
            Divider()
            Text(error)
                .font(.caption)
                .foregroundStyle(.orange)
        }

        Divider()

        Button(label("退出 POPOPX Mac Node", "Quit POPOPX Mac Node")) {
                Task {
                    await model.shutdown()
                    NSApp.terminate(nil)
                }
            }
            .keyboardShortcut("q")
        }
        .padding(14)
        .frame(width: 360)
    }
}

// MARK: - Brand icon

/// Programmatic brand mark: a violet shield with a node lattice, drawn with
/// CoreGraphics so the repository ships no binary asset and the DMG script can
/// rasterise every required size from the same source of truth.
enum BrandIcon {
    static let accentTop = NSColor(srgbRed: 0.55, green: 0.36, blue: 1.00, alpha: 1.0)
    static let accentBottom = NSColor(srgbRed: 0.26, green: 0.13, blue: 0.66, alpha: 1.0)

    /// Shield outline in AppKit's bottom-left coordinate space: flat, broad
    /// shoulders at the top and a point at the bottom. Rounded with `radius` so it
    /// survives being drawn at 16 px in the menu bar.
    static func shieldPath(in rect: NSRect, radius: CGFloat? = nil) -> NSBezierPath {
        let corner = radius ?? rect.width * 0.16
        let shoulder = rect.minY + rect.height * 0.58
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX + corner, y: rect.maxY))
        path.line(to: NSPoint(x: rect.maxX - corner, y: rect.maxY))
        path.appendArc(
            withCenter: NSPoint(x: rect.maxX - corner, y: rect.maxY - corner),
            radius: corner,
            startAngle: 90,
            endAngle: 0,
            clockwise: true
        )
        path.line(to: NSPoint(x: rect.maxX, y: shoulder))
        path.curve(
            to: NSPoint(x: rect.midX, y: rect.minY),
            controlPoint1: NSPoint(x: rect.maxX, y: rect.minY + rect.height * 0.22),
            controlPoint2: NSPoint(x: rect.midX + rect.width * 0.30, y: rect.minY + rect.height * 0.03)
        )
        path.curve(
            to: NSPoint(x: rect.minX, y: shoulder),
            controlPoint1: NSPoint(x: rect.midX - rect.width * 0.30, y: rect.minY + rect.height * 0.03),
            controlPoint2: NSPoint(x: rect.minX, y: rect.minY + rect.height * 0.22)
        )
        path.line(to: NSPoint(x: rect.minX, y: rect.maxY - corner))
        path.appendArc(
            withCenter: NSPoint(x: rect.minX + corner, y: rect.maxY - corner),
            radius: corner,
            startAngle: 180,
            endAngle: 90,
            clockwise: true
        )
        path.close()
        return path
    }

    /// Rasterises the mark at an arbitrary square size. Used by `--render-icon`
    /// for every iconutil size and by the menu bar label, so there is exactly one
    /// drawing routine and no PNG in the repository.
    static func bitmap(pixelSize: Int) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
            NSGraphicsContext.restoreGraphicsState()
            return nil
        }
        NSGraphicsContext.current = context

        let canvas = NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        NSColor.clear.setFill()
        canvas.fill()

        let inset = canvas.insetBy(dx: CGFloat(pixelSize) * 0.06, dy: CGFloat(pixelSize) * 0.06)
        let shield = shieldPath(in: inset)

        // Vertical violet fill, clipped to the shield so the gradient never
        // bleeds into the transparent margin.
        shield.addClip()
        NSGradient(starting: accentTop, ending: accentBottom)?.draw(in: inset, angle: -90)

        let glyph = NSColor.white.withAlphaComponent(0.94)
        let cg = context.cgContext
        cg.resetClip()

        shield.lineWidth = max(1, CGFloat(pixelSize) * 0.032)
        glyph.setStroke()
        shield.stroke()

        // Node lattice: one hub with three paired endpoints, drawn as thick
        // round-capped links so it still reads at 16 px.
        let hub = NSPoint(x: inset.midX, y: inset.midY + inset.height * 0.05)
        let dot = max(1.5, CGFloat(pixelSize) * 0.05)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        glyph.setFill()
        for offset in latticeOffsets {
            let point = NSPoint(
                x: hub.x + offset.x * inset.width * 0.21,
                y: hub.y + offset.y * inset.height * 0.20
            )
            let link = NSBezierPath()
            link.move(to: hub)
            link.line(to: point)
            link.lineWidth = max(1, CGFloat(pixelSize) * 0.022)
            link.stroke()
            NSBezierPath(ovalIn: NSRect(
                x: point.x - dot * 0.7,
                y: point.y - dot * 0.7,
                width: dot * 1.4,
                height: dot * 1.4
            )).fill()
        }
        NSBezierPath(ovalIn: NSRect(x: hub.x - dot, y: hub.y - dot, width: dot * 2, height: dot * 2)).fill()

        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// Left, right and below the hub — three paired devices, which is also what
    /// the whitelist looks like on a typical owner's machine.
    private static let latticeOffsets: [CGPoint] = [
        CGPoint(x: -1, y: -0.5),
        CGPoint(x: 1, y: -0.5),
        CGPoint(x: 0, y: 1.1)
    ]

    static func pngData(pixelSize: Int) -> Data? {
        guard let rep = bitmap(pixelSize: pixelSize) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    /// Menu-bar glyph. Not a template image: the product asks for a purple shield
    /// that stays recognisable next to monochrome system items.
    static let menuBarImage: NSImage = {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        let rect = NSRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
        accentBottom.setFill()
        shieldPath(in: rect).fill()
        let gradient = NSGradient(starting: accentTop, ending: accentBottom)
        shieldPath(in: rect).setClip()
        gradient?.draw(in: rect, angle: -90)
        NSGraphicsContext.current?.cgContext.resetClip()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let border = shieldPath(in: rect)
        border.lineWidth = 0.9
        border.stroke()
        image.unlockFocus()
        image.isTemplate = false
        return image
    }()
}
