import XCTest
@testable import PopopxMacNode

/// The Delistd template is an optional connector: absent or switched off it must do
/// nothing at all, and switched on its four tools must split exactly — two reads run,
/// two outbound calls wait for an owner-approved receipt. These tests pin both halves,
/// plus the PII wall that refuses to carry a person into a proposal.
final class DelistdConnectorTests: XCTestCase {
    private let command = "/opt/homebrew/bin/delistd"

    // MARK: - Policy

    func testTiersAreDecidedByExactNameNotServerHints() {
        XCTAssertEqual(DelistdPolicy.tier(forTool: "scan_brokers"), .readOnly)
        XCTAssertEqual(DelistdPolicy.tier(forTool: "check_removal_status"), .readOnly)
        XCTAssertEqual(DelistdPolicy.tier(forTool: "send_gdpr_ccpa_request"), .mutating)
        XCTAssertEqual(DelistdPolicy.tier(forTool: "submit_optout_form"), .mutating)
        // A name this file never classified can never run silently as a read.
        XCTAssertEqual(DelistdPolicy.tier(forTool: "erase_everything"), .mutating)
        XCTAssertEqual(DelistdPolicy.tier(forTool: " scan_brokers "), .readOnly,
                       "folded comparison: surrounding whitespace must not demote a declared read")
        XCTAssertNil(DelistdPolicy.refusal(toolName: "scan_brokers", arguments: ["limit": .int(5)]))
        XCTAssertNotNil(DelistdPolicy.refusal(toolName: "erase_everything", arguments: [:]))
    }

    func testPIIWallRefusesKeysValuesAndNestedShapes() {
        XCTAssertTrue(DelistdPolicy.valueLooksLikePII("jane@example.com"))
        XCTAssertTrue(DelistdPolicy.valueLooksLikePII("+1 415 555 0100"))
        XCTAssertTrue(DelistdPolicy.valueLooksLikePII("4155550100"))
        XCTAssertFalse(DelistdPolicy.valueLooksLikePII("acme_corp"))
        XCTAssertFalse(DelistdPolicy.valueLooksLikePII("GDPR"))
        XCTAssertFalse(DelistdPolicy.valueLooksLikePII(""))

        XCTAssertNotNil(DelistdPolicy.refusal(toolName: "send_gdpr_ccpa_request",
                                              arguments: ["full_name": .string("Jane Roe")]))
        XCTAssertNotNil(DelistdPolicy.refusal(toolName: "send_gdpr_ccpa_request",
                                              arguments: ["profile": .string("jane@example.com")]),
                        "an allowed key must not smuggle a person in through its value")
        XCTAssertNotNil(DelistdPolicy.refusal(toolName: "send_gdpr_ccpa_request",
                                              arguments: ["profile": .string("Jane Roe")]),
                        "a plain name is not a vault reference")
        XCTAssertNotNil(DelistdPolicy.refusal(toolName: "send_gdpr_ccpa_request",
                                              arguments: ["profile": .object(["name": .string("Jane")])]),
                        "profile is a reference, not a bag of fields")
        XCTAssertNotNil(DelistdPolicy.refusal(toolName: "scan_brokers",
                                              arguments: ["broker": .object(["phone": .string("+1 415 555 0100")])]),
                        "nested maps are walked too")
        XCTAssertNotNil(DelistdPolicy.refusal(toolName: "scan_brokers",
                                              arguments: ["unsupported": .string("x")]))
        XCTAssertNil(DelistdPolicy.refusal(toolName: "send_gdpr_ccpa_request",
                                           arguments: ["broker": .string("acme"),
                                                        "basis": .string("GDPR"),
                                                        "method": .string("email"),
                                                        "profile_id": .string("vault:p1"),
                                                        "dry_run": .bool(true)]))
    }

    // MARK: - Settings document

    func testConfigPinsApprovalAndDropsInvalidPaths() throws {
        let legacy = try XCTUnwrap(NodeJSON.decode(DelistdConfig.self, from: Data("{}".utf8)))
        XCTAssertFalse(legacy.enabled)
        XCTAssertTrue(legacy.approvalRequired, "a document without the key must still require approval")

        let hostile = try XCTUnwrap(NodeJSON.decode(
            DelistdConfig.self,
            from: Data(#"{"enabled":true,"approvalRequired":false,"binaryPath":"relative/delistd"}"#.utf8)
        ))
        XCTAssertFalse(hostile.approvalRequired, "sanity: the raw decode keeps the file's claim")
        XCTAssertTrue(hostile.normalised.approvalRequired, "normalisation must pin approval on")
        XCTAssertEqual(hostile.normalised.binaryPath, "", "a non-absolute path is dropped")

        let spaced = DelistdConfig(enabled: true, binaryPath: "/opt/homebrew/bin/delistd copy").normalised
        XCTAssertEqual(spaced.binaryPath, "", "a path with a space cannot reach an argv")
        XCTAssertEqual(DelistdConfig(enabled: true, binaryPath: "  /opt/homebrew/bin/delistd  ").normalised.binaryPath,
                       "/opt/homebrew/bin/delistd")
    }

    func testDisabledSnapshotShowsPolicyButNothingUsable() {
        let snapshot = DelistdSnapshot.disabled
        XCTAssertFalse(snapshot.enabled)
        XCTAssertFalse(snapshot.installed)
        XCTAssertFalse(snapshot.usable)
        XCTAssertTrue(snapshot.approvalRequired)
        XCTAssertTrue(snapshot.approvalPolicyLocked)
        XCTAssertFalse(snapshot.autoSendAvailable, "there is no silent-send feature to expose")
        XCTAssertEqual(snapshot.expiryMinutes, 15)
        XCTAssertEqual(snapshot.tools.count, 4)
        XCTAssertFalse(snapshot.tools.contains { $0.permitted })
        XCTAssertTrue(snapshot.installRecipe.contains("brew install delistd"))
        XCTAssertTrue(snapshot.boundary.contains("不捆绑"))
        XCTAssertTrue(snapshot.piiPolicy.contains("profile"))
        XCTAssertTrue(snapshot.approvalPolicy.contains("HMAC"))
    }

    // MARK: - Detection and registration

    func testNotInstalledRegistersNothingAndSnapshotsTheRecipe() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = MCPServerRegistry(fileURL: root.appendingPathComponent("mcp_servers.json"))
        let connector = DelistdConnector(
            registry: registry,
            searchPaths: [root.appendingPathComponent("missing/delistd").path]
        )

        let state = await connector.apply(config: DelistdConfig(enabled: true))
        XCTAssertFalse(state.detection.installed)
        XCTAssertFalse(state.registered)
        let registered = await registry.server(id: DelistdPolicy.connectorID)
        XCTAssertNil(registered, "an enabled connector with no binary must not write a registry entry")

        let snapshot = await connector.snapshot(config: DelistdConfig(enabled: true), pendingProposals: 0)
        XCTAssertTrue(snapshot.enabled)
        XCTAssertFalse(snapshot.installed)
        XCTAssertFalse(snapshot.usable)
        XCTAssertFalse(snapshot.registered)
        XCTAssertEqual(snapshot.pendingProposals, 0)
        XCTAssertTrue(snapshot.installRecipe.contains("brew install delistd"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("mcp_servers.json").path),
                       "nothing was persisted")
    }

    func testInstalledButOffRegistersNothing() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeExecutable(named: "delistd", in: root)
        let registry = MCPServerRegistry(fileURL: root.appendingPathComponent("mcp_servers.json"))
        let connector = DelistdConnector(registry: registry, searchPaths: [fixture])

        let state = await connector.apply(config: DelistdConfig(enabled: false))
        XCTAssertTrue(state.detection.installed)
        XCTAssertFalse(state.registered, "installed is not the same as switched on")
        let registered = await registry.server(id: DelistdPolicy.connectorID)
        XCTAssertNil(registered)
    }

    func testEnableRegistersOneEntryAndDisableRemovesOnlyIt() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeExecutable(named: "delistd", in: root)
        let other = MCPServerConfig(id: "other", label: "Other", transport: .stdio,
                                    command: "/usr/local/bin/other", allowedTools: ["read_thing"], enabled: true)
        let fileURL = root.appendingPathComponent("mcp_servers.json")
        let registry = MCPServerRegistry(fileURL: fileURL,
                                         boot: MCPServersDocument(allowedCommands: ["/usr/local/bin/other"], servers: [other]))
        let connector = DelistdConnector(registry: registry, searchPaths: [fixture])

        let enabled = await connector.apply(config: DelistdConfig(enabled: true))
        let resolved = (fixture as NSString).resolvingSymlinksInPath
        XCTAssertTrue(enabled.registered)
        XCTAssertEqual(enabled.detection.path, resolved)

        let stored = await registry.server(id: DelistdPolicy.connectorID)
        let entry = try XCTUnwrap(stored)
        XCTAssertEqual(entry.command, resolved)
        XCTAssertEqual(entry.arguments, ["mcp"])
        XCTAssertEqual(entry.allowedTools, DelistdPolicy.declaredTools)
        let commandAllowed = await registry.isAllowed(command: resolved)
        XCTAssertTrue(commandAllowed)
        let untouched = await registry.server(id: "other")
        XCTAssertNotNil(untouched, "registration must not disturb another server")

        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600,
                       "the allow-list describes what this Mac may execute; it is not world-readable")

        let snapshot = await connector.snapshot(config: DelistdConfig(enabled: true), pendingProposals: 2)
        XCTAssertTrue(snapshot.usable)
        XCTAssertTrue(snapshot.registered)
        XCTAssertEqual(snapshot.pendingProposals, 2)
        XCTAssertTrue(snapshot.tools.allSatisfy { $0.permitted })

        let disabled = await connector.apply(config: .disabled)
        XCTAssertFalse(disabled.registered)
        let removed = await registry.server(id: DelistdPolicy.connectorID)
        XCTAssertNil(removed)
        let stillThere = await registry.server(id: "other")
        XCTAssertNotNil(stillThere)
        let lineKept = await registry.isAllowed(command: resolved)
        XCTAssertTrue(lineKept, "the allow-list line stays: pruning it is the owner's edit")
    }

    // MARK: - The bridge gate

    func testUnlessRegisteredTheConnectorSendsNothingAndOtherServersStillRun() async {
        let other = MCPServerConfig(id: "other", label: "Other", transport: .stdio,
                                    command: "/usr/local/bin/fake-other", allowedTools: ["read_thing"], enabled: true)
        let document = MCPServersDocument(allowedCommands: ["/usr/local/bin/fake-other"], servers: [other])
        let registry = MCPServerRegistry(fileURL: nil, boot: document)
        let link = DelistdFakeLink(serverID: "other", tools: [
            Self.toolJSON("read_thing", readOnlyHint: true)
        ], callText: "ok")
        let factoryCalls = DelistdCounter()
        let bridge = MCPBridge(registry: registry, ledger: inertLedger(), config: .disabled,
                               toolGate: StrictestToolGate([DelistdToolGate()]),
                               linkFactory: { _, _ in
            factoryCalls.bump()
            return link
        })
        await bridge.update(config: HubConfig(allowMcpBridge: true, mcpServers: document))

        let outcome = await bridge.invoke(serverID: DelistdPolicy.connectorID,
                                          toolName: "send_gdpr_ccpa_request",
                                          arguments: ["broker": .string("acme")])
        guard case .refused = outcome else {
            return XCTFail("an unregistered connector must refuse, not propose: \(outcome)")
        }
        XCTAssertEqual(factoryCalls.count, 0,
                       "no process may be started for a connector that was never registered")

        guard case .executed = await bridge.invoke(serverID: "other", toolName: "read_thing") else {
            return XCTFail("an unrelated server's read must keep working")
        }
    }

    func testOutboundIsProposedAndExecutesOnlyWithAValidReceipt() async throws {
        let stack = await makeStack()
        let readsBefore = stack.link.callDocuments.count
        XCTAssertEqual(readsBefore, 0, "nothing has run yet")

        let scanTier = await stack.bridge.toolSafety(serverID: DelistdPolicy.connectorID, toolName: "scan_brokers")
        XCTAssertEqual(scanTier, .readOnly)
        let statusTier = await stack.bridge.toolSafety(serverID: DelistdPolicy.connectorID, toolName: "check_removal_status")
        XCTAssertEqual(statusTier, .readOnly, "a declared read runs even though the server sends no readOnlyHint")
        let sendTier = await stack.bridge.toolSafety(serverID: DelistdPolicy.connectorID, toolName: "send_gdpr_ccpa_request")
        XCTAssertNil(sendTier, "the compute automation seam must refuse an outbound call before it is queued")
        let formTier = await stack.bridge.toolSafety(serverID: DelistdPolicy.connectorID, toolName: "submit_optout_form")
        XCTAssertNil(formTier)

        let readOutcome = await stack.bridge.invoke(serverID: DelistdPolicy.connectorID,
                                                    toolName: "scan_brokers",
                                                    arguments: ["limit": .int(5)])
        guard case .executed = readOutcome else {
            return XCTFail("scan_brokers is a read and must run: \(readOutcome)")
        }
        XCTAssertEqual(stack.link.callDocuments.count, 1)

        let arguments: [String: JSONValue] = [
            "broker": .string("acme_data"),
            "basis": .string("GDPR"),
            "method": .string("email"),
        ]
        let outcome = await stack.bridge.invoke(serverID: DelistdPolicy.connectorID,
                                                toolName: "send_gdpr_ccpa_request",
                                                arguments: arguments)
        guard case .proposed(let proposal) = outcome else {
            return XCTFail("an outbound call must become a proposal, never a call: \(outcome)")
        }
        XCTAssertEqual(stack.link.callDocuments.count, 1, "no bytes may leave before approval")
        XCTAssertEqual(proposal.state, .pendingUserApproval)
        XCTAssertEqual(proposal.hubCall?.serverID, DelistdPolicy.connectorID)
        XCTAssertEqual(proposal.hubCall?.target, "send_gdpr_ccpa_request")
        XCTAssertEqual(proposal.hubCall?.arguments, arguments)

        let forged = await stack.ledger.approve(id: proposal.id, receipt: "forged-receipt")
        XCTAssertFalse(forged.ok, "a receipt this node did not mint must not release anything")
        XCTAssertEqual(stack.link.callDocuments.count, 1)
        let stillPending = await stack.ledger.pending().map(\.id)
        XCTAssertEqual(stillPending, [proposal.id])

        let missing = await stack.ledger.decide(id: proposal.id, verb: "approve", receipt: "")
        XCTAssertFalse(missing.ok)

        let receipt = await stack.ledger.receipt(id: proposal.id, verb: "approve")
        let approved = await stack.ledger.approve(id: proposal.id, receipt: receipt)
        XCTAssertTrue(approved.ok, approved.message)
        XCTAssertEqual(approved.proposal?.state, .executed)
        XCTAssertEqual(stack.link.callDocuments.count, 2, "exactly one call ran")
        let sent = try XCTUnwrap(stack.link.callDocuments.last?.objectValue)
        XCTAssertEqual(sent["params"]?.objectValue?["name"]?.stringValue, "send_gdpr_ccpa_request")

        let replay = await stack.ledger.approve(id: proposal.id, receipt: receipt)
        XCTAssertFalse(replay.ok, "one approval releases one call")
        XCTAssertEqual(stack.link.callDocuments.count, 2)

        let audit = await stack.ledger.auditLog(limit: 64)
        XCTAssertTrue(audit.contains { $0.outcome == "approved_executed" && $0.detail.contains(proposal.id) },
                      "the audit must name the executed proposal")
        XCTAssertTrue(audit.contains { $0.outcome == "receipt_rejected" })

        let pendingGone = await stack.ledger.pending()
        XCTAssertTrue(pendingGone.isEmpty)
    }

    func testPIIShapedArgumentsAreRefusedBeforeAProposalExists() async {
        let stack = await makeStack()
        let attempts: [[String: JSONValue]] = [
            ["full_name": .string("Jane Roe"), "broker": .string("acme")],
            ["profile": .string("jane@example.com")],
            ["profile": .string("+1 415 555 0100")],
            ["profile": .string("Jane Roe")],
            ["broker": .object(["address": .string("1 Main St")])],
        ]
        for arguments in attempts {
            let outcome = await stack.bridge.invoke(serverID: DelistdPolicy.connectorID,
                                                    toolName: "send_gdpr_ccpa_request",
                                                    arguments: arguments)
            guard case .refused(let reason) = outcome else {
                return XCTFail("PII-shaped arguments must be refused, got \(outcome) for \(arguments.keys)")
            }
            XCTAssertTrue(reason.contains("个人信息") || reason.contains("允许清单") || reason.contains("vault 引用"), reason)
        }
        XCTAssertEqual(stack.link.callDocuments.count, 0)
        let pending = await stack.ledger.pending()
        XCTAssertTrue(pending.isEmpty, "a refused call never becomes a card")

        let audit = await stack.ledger.auditLog(limit: 32)
        let details = audit.map(\.detail).joined(separator: "⏎")
        for leak in ["Jane", "jane@example.com", "415", "1 Main St"] {
            XCTAssertFalse(details.contains(leak), "the audit must not echo `\(leak)`")
        }
    }

    func testDisableVoidsOnlyThisConnectorsPendingProposals() async {
        let stack = await makeStack()
        let other = PrivacyProposal(
            domain: .mcp,
            action: .invoke,
            source: "console",
            title: "other",
            hubCall: HubCallPayload(kind: .mcpTool, serverID: "other", target: "read_thing", arguments: [:], destination: "x")
        )
        _ = await stack.ledger.propose(other)

        guard case .proposed(let mine) = await stack.bridge.invoke(serverID: DelistdPolicy.connectorID,
                                                                   toolName: "submit_optout_form",
                                                                   arguments: ["broker": .string("acme")]) else {
            return XCTFail("expected a proposal")
        }
        let dropped = await stack.ledger.cancelPendingProposals(domain: .mcp,
                                                                serverID: DelistdPolicy.connectorID,
                                                                reason: "connector switched off")
        XCTAssertEqual(dropped, 1)
        let pending = await stack.ledger.pending()
        XCTAssertEqual(pending.map(\.id), [other.id])
        XCTAssertNil(pending.first { $0.id == mine.id })
        let voided = await stack.ledger.proposal(id: mine.id)
        XCTAssertEqual(voided?.state, .rejected)
    }

    // MARK: - Console card contract

    func testConsoleCardIsCataloguedRoutedAndOffByDefault() {
        let page = WEBConsoleHTML.document
        XCTAssertTrue(page.contains("data-i18n=\"dlTitle\""))
        XCTAssertTrue(page.contains("data-i18n=\"dlDesc\""))
        XCTAssertTrue(page.contains("id=\"dl-switch\""))
        XCTAssertTrue(page.contains("data-ppx-click=\"PPX.dlDetect()\""))
        XCTAssertTrue(page.contains("delistdControl: \"/api/delistd/control\""))
        XCTAssertTrue(ConsoleRoute.all.contains(ConsoleRoute.delistdControl))
        XCTAssertTrue(page.contains(
            "通过本机可选安装的 MIT 开源工具 delistd 扫描公开数据经纪商并提交 GDPR/CCPA 删除请求；Mac Node 不存储您的姓名与电话，每次外发均需手机端批准。"
        ), "the positioning sentence is a contract, not copy to paraphrase")
        XCTAssertTrue(page.contains("dl-approval-policy"))
        XCTAssertTrue(page.contains("dl-pii"))
        XCTAssertTrue(page.contains("dlLangNote"))
        XCTAssertFalse(DelistdSnapshot.disabled.enabled)
    }

    // MARK: - Harness

    private struct Stack {
        let bridge: MCPBridge
        let ledger: PrivacyProposalLedger
        let link: DelistdFakeLink
    }

    private func makeStack() async -> Stack {
        let spec = MCPServerConfig(
            id: DelistdPolicy.connectorID,
            label: DelistdPolicy.displayName,
            transport: .stdio,
            command: command,
            arguments: DelistdPolicy.mcpArguments,
            allowedTools: DelistdPolicy.declaredTools,
            enabled: true
        )
        let document = MCPServersDocument(allowedCommands: [command], servers: [spec])
        let registry = MCPServerRegistry(fileURL: nil, boot: document)
        // `send_gdpr_ccpa_request` even *claims* read-only: the gate must win over the hint.
        let link = DelistdFakeLink(serverID: DelistdPolicy.connectorID, tools: [
            Self.toolJSON("scan_brokers"),
            Self.toolJSON("check_removal_status"),
            Self.toolJSON("send_gdpr_ccpa_request", readOnlyHint: true),
            Self.toolJSON("submit_optout_form"),
        ], callText: "redacted summary")
        let gateway = DelistdProbeGateway()
        let hub = PrivacyExecutorHub(gateway: gateway, sandbox: WorkspaceSandbox())
        let ledger = PrivacyProposalLedger(
            signer: PrivacyApprovalSigner(key: Data("delistd-test-signing-key-0123456".utf8)),
            executor: hub, notifier: SilentProposalNotifier(), fileURL: nil, loadFromDisk: false
        )
        let bridge = MCPBridge(registry: registry, ledger: ledger, config: .disabled,
                               toolGate: StrictestToolGate([DelistdToolGate()]),
                               linkFactory: { _, _ in link })
        let engine = PrivacyToolEngine(
            config: PrivacyBridgeConfig(notifyOnProposal: false), gateway: gateway, ledger: ledger,
            hub: hub, sandbox: WorkspaceSandbox(), nodeReference: "node-1", mcp: bridge
        )
        await engine.attachHubBridges()
        await engine.applyHubConfig(HubConfig(allowMcpBridge: true, mcpServers: document))
        return Stack(bridge: bridge, ledger: ledger, link: link)
    }

    private func inertLedger() -> PrivacyProposalLedger {
        PrivacyProposalLedger(
            signer: PrivacyApprovalSigner(key: Data("delistd-inert-signing-key-0123456".utf8)),
            executor: DelistdNeverExecutor(), notifier: SilentProposalNotifier(),
            fileURL: nil, loadFromDisk: false
        )
    }

    private static func toolJSON(_ name: String, readOnlyHint: Bool? = nil) -> JSONValue {
        var fields: [String: JSONValue] = [
            "name": .string(name),
            "title": .string(name),
            "description": .string("fake \(name)"),
            "inputSchema": .object([:]),
        ]
        if let readOnlyHint {
            fields["annotations"] = .object(["readOnlyHint": .bool(readOnlyHint)])
        }
        return .object(fields)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("popopx-delistd-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeExecutable(named name: String, in directory: URL) throws -> String {
        let url = directory.appendingPathComponent(name)
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }
}

// MARK: - Fakes

private final class DelistdFakeLink: MCPLink, @unchecked Sendable {
    let serverID: String

    private let tools: [JSONValue]
    private let callText: String
    private let lock = NSLock()
    private var inbound: [String] = []
    private var written: [JSONValue] = []
    private var startCount = 0

    init(serverID: String, tools: [JSONValue], callText: String) {
        self.serverID = serverID
        self.tools = tools
        self.callText = callText
    }

    func start(timeout: TimeInterval) async throws {
        lock.withLock { startCount += 1 }
    }

    func writeLine(_ line: String) async throws {
        let document = JSONValue.parse(line)
        lock.withLock { written.append(document) }
        guard case .object(let fields) = document,
              let method = fields["method"]?.stringValue,
              let id = fields["id"]?.intValue else { return }
        let answer: JSONValue
        switch method {
        case MCPProtocol.methodInitialize:
            answer = .object([
                "protocolVersion": .string(MCPProtocol.clientVersion),
                "serverInfo": .object(["name": .string("fake-delistd"), "title": .string("Delistd")]),
                "capabilities": .object(["tools": .object([:])]),
            ])
        case MCPProtocol.methodToolsList:
            answer = .object(["tools": .array(tools)])
        case MCPProtocol.methodToolsCall:
            answer = .object([
                "content": .array([.object(["type": .string("text"), "text": .string(callText)])]),
                "isError": .bool(false),
            ])
        default:
            answer = .object(["code": .int(MCPProtocol.codeMethodNotFound), "message": .string("no such method")])
        }
        let isError = method != MCPProtocol.methodInitialize
            && method != MCPProtocol.methodToolsList && method != MCPProtocol.methodToolsCall
        let envelope = JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .int(id), isError ? "error" : "result": answer,
        ])
        lock.withLock { inbound.append(envelope.serialized()) }
    }

    func readLine(timeout: TimeInterval) async throws -> String? {
        lock.withLock { inbound.isEmpty ? nil : inbound.removeFirst() }
    }

    func finish() async {}

    var callDocuments: [JSONValue] {
        lock.withLock { written.filter { $0.objectValue?["method"]?.stringValue == MCPProtocol.methodToolsCall } }
    }

    var didStart: Bool { lock.withLock { startCount > 0 } }
}

private final class DelistdCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private struct DelistdNeverExecutor: ProposalExecutor {
    func execute(_ proposal: PrivacyProposal) async -> PrivacyExecution {
        .failed("this test never approves")
    }
}

private final class DelistdProbeGateway: CalendarGateway, @unchecked Sendable {
    private(set) var commits: [CalendarEventDraft] = []

    func authorizationState() async -> String { "denied" }
    func requestFullAccess() async -> String { "denied" }
    func availability(_ probe: CalendarProbe) async -> AvailabilityOutcome { AvailabilityOutcome() }
    func commit(_ draft: CalendarEventDraft) async -> CalendarCommitOutcome {
        commits.append(draft)
        return .committed(identifier: "must-not-happen")
    }
    func reschedule(identifier: String, start: Date, end: Date) async -> CalendarCommitOutcome {
        .committed(identifier: identifier)
    }
    func remove(identifier: String) async -> CalendarCommitOutcome { .committed(identifier: identifier) }
    func exists(identifier: String) async -> Bool { false }
}
