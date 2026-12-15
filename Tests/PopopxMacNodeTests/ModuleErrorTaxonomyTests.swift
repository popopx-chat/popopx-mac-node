import XCTest
@testable import PopopxMacNode

/// P1-04 completion: every Error-conforming enum in the library states one of
/// the seven categories. The sample table documents the intended mapping for
/// each vocabulary; the source census keeps that table from going stale — a
/// new error enum (or a renamed one) turns this test red until it is classified
/// and the pinned list is updated.
///
/// The two private Discover enums cannot be referenced from here; their
/// conformances are declared inline in `DiscoverCenter.swift` and are checked
/// by the census, while their switches are exhaustive at compile time.
final class ModuleErrorTaxonomyTests: XCTestCase {

    // MARK: - Source census

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/PopopxMacNodeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repository root
    }

    private struct Row {
        let path: String
        let name: String
        let declaration: String
    }

    private static let declarationPattern = try! NSRegularExpression(
        pattern: #"^\s*(?:@\w+\s+)?(?:public |private |internal |fileprivate )?enum\s+([A-Za-z0-9_]+)\s*:\s*([^\n{]*)\{"#
    )

    /// `extension <Qualified.Name>: …, NodeStructuredError …` — the qualified
    /// prefix lets the two nested `Failure` enums share a short name.
    private static let extensionPattern = try! NSRegularExpression(
        pattern: #"extension\s+([A-Za-z0-9_.]+)\s*:\s*[^\n{]*NodeStructuredError"#
    )

    private func swiftSources() throws -> [(path: String, text: String)] {
        let root = repoRoot.appendingPathComponent("Sources/PopopxMacNode", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        var files: [(String, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let relative = url.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
            files.append((relative, text))
        }
        return files.sorted { $0.0 < $1.0 }
    }

    private func errorEnumCensus() throws -> (rows: [Row], adopted: Set<String>) {
        let files = try swiftSources()
        var rows: [Row] = []
        var adopted: Set<String> = []
        for file in files {
            let text = file.text as NSString
            for match in Self.extensionPattern.matches(
                in: file.text, range: NSRange(location: 0, length: text.length)
            ) {
                let qualified = text.substring(with: match.range(at: 1))
                adopted.insert(qualified.split(separator: ".").last.map(String.init) ?? qualified)
            }
            for line in file.text.components(separatedBy: "\n") {
                let ns = line as NSString
                guard let match = Self.declarationPattern.firstMatch(
                    in: line, range: NSRange(location: 0, length: ns.length)
                ) else { continue }
                let name = ns.substring(with: match.range(at: 1))
                let tokens = ns.substring(with: match.range(at: 2))
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                guard tokens.contains("Error") || tokens.contains("LocalizedError") else { continue }
                rows.append(Row(path: file.path, name: name, declaration: line))
            }
        }
        return (rows, adopted)
    }

    // MARK: - Drift gate

    func testErrorEnumCensusIsPinned() throws {
        let observed = try errorEnumCensus().rows.map { "\($0.path)::\($0.name)" }
        XCTAssertEqual(
            observed.count, Self.pinnedCensus.count,
            "an Error-conforming enum was added or removed without classifying it here"
        )
        XCTAssertEqual(observed, Self.pinnedCensus)
    }

    func testEveryErrorEnumCarriesACategory() throws {
        let (rows, adopted) = try errorEnumCensus()
        for row in rows {
            let classified = row.declaration.contains("NodeStructuredError") || adopted.contains(row.name)
            XCTAssertTrue(
                classified,
                "\(row.path)::\(row.name) conforms to Error without a NodeStructuredError category"
            )
        }
    }

    // MARK: - Sample table

    func testModuleErrorVocabularySamples() {
        let samples: [(String, NodeStructuredError, NodeErrorCategory)] = [
            // P2 agent surface
            ("AgentApprovalError.queueFull", AgentApprovalError.queueFull, .resourceExhausted),
            ("AgentApprovalError.denied", AgentApprovalError.denied("req-1"), .permission),
            ("AgentApprovalError.parameterSubstitution", AgentApprovalError.parameterSubstitution, .securityViolation),
            ("AgentCapabilityError.unknownAgent", AgentCapabilityError.unknownAgent("agent"), .userInput),
            ("AgentCapabilityError.ledgerReadOnly", AgentCapabilityError.ledgerReadOnly("ro"), .permission),
            ("AgentPipelineError.unknownTool", AgentPipelineError.unknownTool("tool"), .userInput),
            ("AgentPipelineError.approvalReplay", AgentPipelineError.approvalReplay("rid"), .securityViolation),
            ("AgentPipelineError.engineUnavailable", AgentPipelineError.engineUnavailable("shadow_cos"), .externalDependency),
            ("AgentTaskTransitionError.illegalTransition", AgentTaskTransitionError.illegalTransition(taskID: "-", from: .created, to: .running), .nonRetryable),
            ("IdempotencyError.conflictingPayload", IdempotencyError.conflictingPayload(key: "k"), .securityViolation),
            ("IntegrationContractError.incompatibleVersion", IntegrationContractError.incompatibleVersion(id: "i", detail: "major"), .nonRetryable),
            ("PluginRegistryError.revokedPlugin", PluginRegistryError.revokedPlugin("p"), .permission),
            ("ToolRegistryError.revokedTool", ToolRegistryError.revokedTool("t"), .permission),

            ("AssistantGateError.invalidRequest", AssistantGateError.invalidRequest("title"), .userInput),
            ("AssistantGateError.queueFull", AssistantGateError.queueFull, .resourceExhausted),
            ("AssistantGateError.notApproved", AssistantGateError.notApproved, .permission),
            ("AssistantGateError.receiptInvalid", AssistantGateError.receiptInvalid, .securityViolation),
            ("AssistantGateError.expired", AssistantGateError.expired, .nonRetryable),

            ("InklingTransportError.badURL", InklingTransportError.badURL, .nonRetryable),
            ("InklingTransportError.notHTTP", InklingTransportError.notHTTP, .externalDependency),
            ("InklingMediaRefusal.pathTraversal", InklingMediaRefusal.pathTraversal, .securityViolation),
            ("InklingMediaRefusal.disabled", InklingMediaRefusal.disabled, .permission),
            ("InklingMediaRefusal.tooLarge", InklingMediaRefusal.tooLarge, .resourceExhausted),
            ("InklingMediaRefusal.unreadable", InklingMediaRefusal.unreadable, .retryable),
            ("InklingAdapterError.noRuntime", InklingAdapterError.noRuntime, .externalDependency),
            ("InklingAdapterError.noModel", InklingAdapterError.noModel, .externalDependency),
            ("VoiceTranscriptionError.refused", VoiceTranscriptionError.refused("denied"), .permission),
            ("VoiceTranscriptionError.timedOut", VoiceTranscriptionError.timedOut, .retryable),
            ("VoiceTranscriptionError.empty", VoiceTranscriptionError.empty, .userInput),
            ("MailTransportError.authFailed", MailTransportError.authFailed("bad login"), .permission),
            ("MailTransportError.timedOut", MailTransportError.timedOut, .externalDependency),

            ("ScheduleNegotiationError.disabled", ScheduleNegotiationError.disabled, .permission),
            ("ScheduleNegotiationError.invalidFrame", ScheduleNegotiationError.invalidFrame("round"), .userInput),
            ("ScheduleNegotiationError.queueFull", ScheduleNegotiationError.queueFull, .resourceExhausted),
            ("ScheduleNegotiationError.sessionClosed", ScheduleNegotiationError.sessionClosed, .nonRetryable),
            ("ChannelFailure.range", ChannelFailure.range("bytes=999999-"), .userInput),
            ("ChannelFailure.refused", ChannelFailure.refused("subscription token"), .permission),
            ("ChannelMediaError.writer", ChannelMediaError.writer("segment"), .nonRetryable),

            ("ComputeError.invalidTaskID", ComputeError.invalidTaskID, .userInput),
            ("ComputeError.symlinkRefused", ComputeError.symlinkRefused, .securityViolation),
            ("ComputeError.tokenRevoked", ComputeError.tokenRevoked, .permission),
            ("ComputeError.fileTooLarge", ComputeError.fileTooLarge, .resourceExhausted),
            ("ComputeError.writeFailed", ComputeError.writeFailed("disk"), .retryable),
            ("ComputeError.workerUnavailable", ComputeError.workerUnavailable("ffmpeg"), .externalDependency),
            ("ComputeError.cancelled", ComputeError.cancelled, .nonRetryable),

            ("OneShotApprovalError.denied", OneShotApprovalError.denied, .permission),
            ("OneShotApprovalError.queueFull", OneShotApprovalError.queueFull, .resourceExhausted),
            ("OneShotApprovalError.alreadyUsed", OneShotApprovalError.alreadyUsed, .securityViolation),
            ("OneShotApprovalError.expired", OneShotApprovalError.expired, .nonRetryable),
            ("SBSigning.OfferMintFailure.selfCheck", SBSigning.OfferMintFailure.selfCheck, .securityViolation),
            ("SBSigning.OfferMintFailure.body", SBSigning.OfferMintFailure.body, .nonRetryable),

            ("ENGNet.NetError.unsupportedScheme", ENGNet.NetError.unsupportedScheme("ftp"), .userInput),
            ("ENGNet.NetError.transport", ENGNet.NetError.transport("reset"), .externalDependency),
            ("ENGNet.NetError.tooLarge", ENGNet.NetError.tooLarge(3_000_000), .resourceExhausted),
            ("GodsEyeRuntimeError.launchFailed", GodsEyeRuntimeError.launchFailed("spawn"), .externalDependency),

            ("CalDavError.insecureTransport", CalDavError.insecureTransport("public host"), .securityViolation),
            ("CalDavError.unusableCredential", CalDavError.unusableCredential("username"), .userInput),
            ("CalDavError.malformedDocument", CalDavError.malformedDocument("xml"), .externalDependency),
            ("CalDavError.tooManyResults", CalDavError.tooManyResults(5000), .resourceExhausted),
            ("CalDavError.emptyCalendar", CalDavError.emptyCalendar, .userInput),

            ("EdgeBoundaryError.publicAddress", EdgeBoundaryError.publicAddress(host: "example.com"), .permission),
            ("EdgeBoundaryError.credentialsInURL", EdgeBoundaryError.credentialsInURL, .securityViolation),
            ("EdgeBoundaryError.portOutOfRange", EdgeBoundaryError.portOutOfRange(70_000), .userInput),

            ("ExternalIMAdapterError.missingSecret", ExternalIMAdapterError.missingSecret("appSecret"), .permission),
            ("ExternalIMAdapterError.http", ExternalIMAdapterError.http(500), .externalDependency),
            ("ExternalIMAES.Failure.invalidKey", ExternalIMAES.Failure.invalidKey, .userInput),
            ("ExternalIMAES.Failure.invalidCiphertext", ExternalIMAES.Failure.invalidCiphertext, .securityViolation),
            ("ExternalIMAES.Failure.cryptFailed", ExternalIMAES.Failure.cryptFailed(-4300), .nonRetryable),
            ("ExternalIMAES.Failure.malformedPayload", ExternalIMAES.Failure.malformedPayload, .externalDependency),
            ("ExternalIMPolicyError.notOfficialHost", ExternalIMPolicyError.notOfficialHost("evil.example"), .permission),
            ("ExternalIMPolicyError.invalidText", ExternalIMPolicyError.invalidText("empty"), .userInput),
            ("ExternalIMHTTPError.timedOut", ExternalIMHTTPError.timedOut, .externalDependency),
            ("ExternalIMHTTPError.responseTooLarge", ExternalIMHTTPError.responseTooLarge(1024), .resourceExhausted),

            ("HubLinkError.notConnected", HubLinkError.notConnected, .nonRetryable),
            ("HubLinkError.peerClosed", HubLinkError.peerClosed, .externalDependency),
            ("HubLinkError.invalidTarget", HubLinkError.invalidTarget("mqtt://"), .userInput),

            ("MCPRpcError.mismatchedIdentifier", MCPRpcError.mismatchedIdentifier(expected: 1, found: "2"), .securityViolation),
            ("MCPRpcError.server", MCPRpcError.server(code: -32603, message: "boom", data: nil), .externalDependency),
            ("MQTTCodecError.invalidQoS", MQTTCodecError.invalidQoS(3), .userInput),
            ("MQTTCodecError.truncated", MQTTCodecError.truncated(need: 4, have: 2), .externalDependency),
            ("MQTTCodecError.reservedPacketType", MQTTCodecError.reservedPacketType(15), .externalDependency),

            ("HomeAssistantError.rejectedCredential", HomeAssistantError.rejectedCredential, .permission),
            ("HomeAssistantError.status", HomeAssistantError.status(500), .externalDependency),
            ("HomeAssistantError.responseTooLarge", HomeAssistantError.responseTooLarge, .resourceExhausted),
            ("HomeAssistantError.invalidEntity", HomeAssistantError.invalidEntity("light."), .userInput),

            // P3 edge compute mesh
            ("MeshSchedulerError.modeDenied", MeshSchedulerError.modeDenied(current: .discoveryOnly), .permission),
            ("MeshSchedulerError.blindRetryRefused", MeshSchedulerError.blindRetryRefused("rtask-1"), .nonRetryable),
            ("MeshLedgerError.ledgerReadOnly", MeshLedgerError.ledgerReadOnly("ro"), .permission),
            ("MeshCheckpointError.checkpointInvalid", MeshCheckpointError.checkpointInvalid("bad seal"), .securityViolation),
            ("MeshSchedulerError.dataPolicyRefused", MeshSchedulerError.dataPolicyRefused("secret@payload.token"), .securityViolation),

            // Sprint 2 execution runtime
            ("ExecutionTaskError.notReady", ExecutionTaskError.notReady(taskID: "exec-1", state: .awaitingIdentity), .nonRetryable),
            ("ExecutionTaskError.gateRefused", ExecutionTaskError.gateRefused("memory"), .resourceExhausted),
            ("ZeroTrustRefusal.policyDenied", ZeroTrustRefusal.policyDenied("no rule"), .permission),
            ("ZeroTrustRefusal.replayed", ZeroTrustRefusal.replayed("nonce-1"), .securityViolation),
            ("SoloPlanError.capabilityNotAllowed", SoloPlanError.capabilityNotAllowed("shell_exec"), .securityViolation),
            ("SoloExecutionRefusal.resourceMissing", SoloExecutionRefusal.resourceMissing("a.mp4"), .userInput),
            ("SoloExecutionRefusal.resourceTooLarge", SoloExecutionRefusal.resourceTooLarge("a.mp4"), .resourceExhausted),
            ("SoloExecutionRefusal.toolMissing", SoloExecutionRefusal.toolMissing("ffmpeg"), .externalDependency),
            ("SoloExecutionRefusal.engineRefused", SoloExecutionRefusal.engineRefused("no model"), .externalDependency),
            ("CoordinatorRefusal.unknownEngine", CoordinatorRefusal.unknownEngine("nope"), .userInput),
            ("CoordinatorRefusal.principalRefused", CoordinatorRefusal.principalRefused("revoked"), .permission),
            ("CoordinatorRefusal.cancelFailed", CoordinatorRefusal.cancelFailed("ledger"), .nonRetryable),
            ("SentinelError.ledgerUnavailable", SentinelError.ledgerUnavailable("ro"), .permission),
            ("PrincipalRefusal.invalidProof", PrincipalRefusal.invalidProof, .securityViolation),
            ("PrincipalRefusal.deviceRevoked", PrincipalRefusal.deviceRevoked("device-1"), .permission),
            ("PrincipalRefusal.sessionExpired", PrincipalRefusal.sessionExpired, .permission),
            ("PrincipalRefusal.capabilityNotGranted", PrincipalRefusal.capabilityNotGranted("engine.x"), .permission),
            ("MeshAuditError.chainBroken", MeshAuditError.chainBroken("entry 2"), .securityViolation),
            ("MeshTargetError.identityUnavailable", MeshTargetError.identityUnavailable, .permission),
            ("PairingError.proofInvalid", PairingError.proofInvalid, .securityViolation),
            ("RemoteTaskValidationError.badSignature", RemoteTaskValidationError.badSignature, .securityViolation),

            // P3.1 runtime surface
            ("MeshTransportError.notConnected", MeshTransportError.notConnected("peer"), .externalDependency),
            ("MeshTransportError.unsupported", MeshTransportError.unsupported("cancel"), .nonRetryable),
            ("MeshRuntimeError.notStarted", MeshRuntimeError.notStarted, .permission),
            ("MeshSurfaceFailure.unavailable", MeshSurfaceFailure.unavailable("no runtime"), .externalDependency),
            ("MeshCancelValidationError.badSignature", MeshCancelValidationError.badSignature, .securityViolation),
            ("MeshRevocationValidationError.keyVersionMismatch", MeshRevocationValidationError.keyVersionMismatch(expected: 1, offered: 2), .securityViolation),


            ("NodeFailure.unpairedSender", NodeFailure.unpairedSender("key"), .permission),            ("NodeFailure.storageFull", NodeFailure.storageFull(requiredBytes: 2, availableBytes: 1), .resourceExhausted),
            ("NodeFailure.timedOut", NodeFailure.timedOut("launch"), .retryable),
            ("NodeFailure.subprocessFailed", NodeFailure.subprocessFailed(executable: "ffmpeg", exitCode: 1, stderr: ""), .nonRetryable),
            ("NodeFailure.networkUnavailable", NodeFailure.networkUnavailable("127.0.0.1"), .externalDependency),
            ("NodeFailure.cryptoFailure", NodeFailure.cryptoFailure("seal"), .securityViolation),

            ("ModelPullError.badEndpoint", ModelPullError.badEndpoint, .securityViolation),
            ("ModelPullError.http", ModelPullError.http(503), .externalDependency),
            ("NotificationError.invalidRequest", NotificationError.invalidRequest("x"), .userInput),
            ("NotificationError.ledgerReadOnly", NotificationError.ledgerReadOnly("ro"), .permission),
            ("NotificationError.persistence", NotificationError.persistence("disk"), .nonRetryable),
            ("BackupError.unknownSnapshot", BackupError.unknownSnapshot("b.json"), .userInput),
            ("BackupError.corrupted", BackupError.corrupted("bad"), .securityViolation),
            ("BackupError.futureSchema", BackupError.futureSchema("v2"), .securityViolation),
            ("BackupError.limitExceeded", BackupError.limitExceeded("big"), .resourceExhausted),
            ("BackupError.persistence", BackupError.persistence("disk"), .nonRetryable),

            ("OpaquePairingError.tampered", OpaquePairingError.tampered, .securityViolation),
            ("OpaquePairingError.entropyUnavailable", OpaquePairingError.entropyUnavailable, .resourceExhausted),
            ("OpaquePairingError.codeShape", OpaquePairingError.codeShape, .userInput),

            ("WorkspaceError.outsideSandbox", WorkspaceError.refusal(.outsideSandbox, detail: "x"), .securityViolation),
            ("WorkspaceError.bridgeDisabled", WorkspaceError.refusal(.bridgeDisabled, detail: "x"), .permission),
            ("WorkspaceError.tooLarge", WorkspaceError.refusal(.tooLarge, detail: "x"), .resourceExhausted),
            ("WorkspaceError.notFound", WorkspaceError.refusal(.notFound, detail: "x"), .userInput),

            ("UpdateURLPolicy.Failure.hostNotPinned", UpdateURLPolicy.Failure.hostNotPinned("downloads.example"), .permission),
            ("UpdateURLPolicy.Failure.credentialsInURL", UpdateURLPolicy.Failure.credentialsInURL, .securityViolation),
            ("UpdateURLPolicy.Failure.nonDefaultPort", UpdateURLPolicy.Failure.nonDefaultPort(8443), .userInput),
            ("UpdateTransportError.notHTTPS", UpdateTransportError.notHTTPS("http://x"), .securityViolation),
            ("UpdateTransportError.malformedResponse", UpdateTransportError.malformedResponse, .externalDependency),
            ("UpdateTransportError.tooManyBytes", UpdateTransportError.tooManyBytes(limit: 1), .resourceExhausted),
            ("SparkleUpdateRefusal.missingFeedURL", SparkleUpdateRefusal.missingFeedURL, .userInput),
            ("SparkleUpdateRefusal.insecureFeedURL", SparkleUpdateRefusal.insecureFeedURL("http://x"), .securityViolation),
            ("SparkleUpdateRefusal.missingPublicKey", SparkleUpdateRefusal.missingPublicKey, .userInput),
            ("SparkleUpdateRefusal.invalidPublicKey", SparkleUpdateRefusal.invalidPublicKey("not 32 bytes"), .userInput),

            ("WEBConsoleError.unauthorized", WEBConsoleError.unauthorized, .permission),
            ("WEBConsoleError.rateLimited", WEBConsoleError.rateLimited(retryAfter: 5), .retryable),
            ("WEBConsoleError.foreignAuthority", WEBConsoleError.foreignAuthority("evil.example"), .securityViolation),
            ("WEBConsoleError.emptyBody", WEBConsoleError.emptyBody, .userInput),
            ("WEBConsoleError.payloadTooLarge", WEBConsoleError.payloadTooLarge(limitBytes: 1, neededBytes: 2), .resourceExhausted),
            ("WEBConsoleError.writerClosed", WEBConsoleError.writerClosed, .nonRetryable),
            ("WEBConsoleError.sendFailed", WEBConsoleError.sendFailed("EPIPE"), .externalDependency),
            ("WEBConsoleError.leaseRefused", WEBConsoleError.leaseRefused("expired"), .permission),
        ]

        for (label, error, expected) in samples {
            XCTAssertEqual(error.category, expected, label)
        }
        XCTAssertGreaterThan(samples.count, 90, "the sample table must keep covering the module vocabulary")
    }

    // MARK: - Pinned census

    /// One line per Error-conforming enum declaration, in file order. Engine
    /// enums classify at their declaration site; the rest adopt the taxonomy in
    /// `NodeErrorTaxonomy.swift`.
    private static let pinnedCensus: [String] = [
        "Sources/PopopxMacNode/Agent/AgentApproval.swift::AgentApprovalError",
        "Sources/PopopxMacNode/Agent/AgentApprovalStore.swift::AgentApprovalStoreError",
        "Sources/PopopxMacNode/Agent/AgentCapability.swift::AgentCapabilityError",
        "Sources/PopopxMacNode/Agent/AgentExecutionPipeline.swift::AgentPipelineError",
        "Sources/PopopxMacNode/Agent/AgentTask.swift::AgentTaskTransitionError",
        "Sources/PopopxMacNode/Agent/Idempotency.swift::IdempotencyError",
        "Sources/PopopxMacNode/Agent/IntegrationContract.swift::IntegrationContractError",
        "Sources/PopopxMacNode/Agent/PluginRegistry.swift::PluginRegistryError",
        "Sources/PopopxMacNode/Agent/ToolRegistry.swift::ToolRegistryError",
        "Sources/PopopxMacNode/Assistant/AssistantApprovalGate.swift::AssistantGateError",
        "Sources/PopopxMacNode/Assistant/Inkling2MiniAdapter.swift::InklingTransportError",
        "Sources/PopopxMacNode/Assistant/Inkling2MiniAdapter.swift::InklingMediaRefusal",
        "Sources/PopopxMacNode/Assistant/Inkling2MiniAdapter.swift::InklingAdapterError",
        "Sources/PopopxMacNode/Assistant/LocalVoiceMemoPipeline.swift::VoiceTranscriptionError",
        "Sources/PopopxMacNode/Assistant/MailTransport.swift::MailTransportError",
        "Sources/PopopxMacNode/Backup/NodeBackupModels.swift::BackupError",
        "Sources/PopopxMacNode/CalendarNegotiation/ScheduleNegotiationFrames.swift::ScheduleNegotiationError",
        "Sources/PopopxMacNode/Channels/ChannelModels.swift::ChannelFailure",
        "Sources/PopopxMacNode/Channels/ChannelTranscoder.swift::ChannelMediaError",
        "Sources/PopopxMacNode/Compute/ComputeJobJournal.swift::ComputeJobJournalError",
        "Sources/PopopxMacNode/Compute/ComputeProfile.swift::ComputeError",
        "Sources/PopopxMacNode/Compute/ComputeReceiptLedger.swift::ComputeReceiptLedgerError",
        "Sources/PopopxMacNode/Compute/HardenedSandbox.swift::HardenedSandboxError",
        "Sources/PopopxMacNode/Config/NodeConfiguration.swift::NodeConfigurationError",
        "Sources/PopopxMacNode/Core/MacNodePopopxBridge.swift::OfferMintFailure",
        "Sources/PopopxMacNode/Core/OneShotApprovalGate.swift::OneShotApprovalError",
        "Sources/PopopxMacNode/Core/RequestAuditLog.swift::RequestAuditError",
        "Sources/PopopxMacNode/Discover/DiscoverCenter.swift::FolderError",
        "Sources/PopopxMacNode/Discover/DiscoverCenter.swift::FeedError",
        "Sources/PopopxMacNode/Engines/ChronoArk/TenBusinessEngines+ChronoArk.swift::ChronoArkError",
        "Sources/PopopxMacNode/Engines/CreatorPaywallHub/TenBusinessEngines+CreatorPaywallHub.swift::CreatorPaywallHubError",
        "Sources/PopopxMacNode/Engines/EdgeComputeMesh/TenBusinessEngines+EdgeComputeMesh.swift::EdgeComputeMeshError",
        "Sources/PopopxMacNode/Engines/HealthSentinel/TenBusinessEngines+HealthSentinel.swift::HealthSentinelError",
        "Sources/PopopxMacNode/Engines/MorningTV/TenBusinessEngines+MorningTV.swift::MorningTVError",
        "Sources/PopopxMacNode/Engines/PhantomSentinel/TenBusinessEngines+PhantomSentinel.swift::PhantomSentinelError",
        "Sources/PopopxMacNode/Engines/ShadowCOS/TenBusinessEngines+ShadowCOS.swift::ShadowCOSError",
        "Sources/PopopxMacNode/Engines/SoloAutopilot/TenBusinessEngines+SoloAutopilot.swift::SoloAutopilotError",
        "Sources/PopopxMacNode/Engines/Support/ENGNet.swift::NetError",
        "Sources/PopopxMacNode/Engines/ZeroTraceStudio/TenBusinessEngines+ZeroTraceStudio.swift::ZeroTraceStudioError",
        "Sources/PopopxMacNode/Engines/ZeroTrustWarroom/TenBusinessEngines+ZeroTrustWarroom.swift::ZeroTrustWarroomError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::AuthenticationError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::AuthorizationError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::PersistenceError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::LeaseError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::SandboxError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::EngineError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::NetworkError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::SchedulerError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::ApprovalError",
        "Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift::ConfigurationError",
        "Sources/PopopxMacNode/Execution/ExecutionTaskRuntime.swift::ExecutionTaskError",
        "Sources/PopopxMacNode/Execution/NodeExecutionCoordinator.swift::CoordinatorRefusal",
        "Sources/PopopxMacNode/Execution/SentinelEventCollector.swift::SentinelError",
        "Sources/PopopxMacNode/Execution/SoloAutopilotPlanner.swift::SoloPlanError",
        "Sources/PopopxMacNode/Execution/SoloProductionStepExecutor.swift::SoloExecutionRefusal",
        "Sources/PopopxMacNode/GodsEyeView/GodsEyeViewManager.swift::GodsEyeRuntimeError",
        "Sources/PopopxMacNode/HubBridges/AgentLeaseLedger.swift::AgentLeasePersistenceError",
        "Sources/PopopxMacNode/HubBridges/AgentLeaseManager.swift::AgentLeaseError",
        "Sources/PopopxMacNode/HubBridges/CalDav/CalDavClient.swift::CalDavError",
        "Sources/PopopxMacNode/HubBridges/EdgeBoundary.swift::EdgeBoundaryError",
        "Sources/PopopxMacNode/HubBridges/ExternalIM/ExternalIMAES.swift::Failure",
        "Sources/PopopxMacNode/HubBridges/ExternalIM/ExternalIMAdapters.swift::ExternalIMAdapterError",
        "Sources/PopopxMacNode/HubBridges/ExternalIM/ExternalIMPolicy.swift::ExternalIMPolicyError",
        "Sources/PopopxMacNode/HubBridges/ExternalIM/ExternalIMTransport.swift::ExternalIMHTTPError",
        "Sources/PopopxMacNode/HubBridges/HubLinks.swift::HubLinkError",
        "Sources/PopopxMacNode/HubBridges/MCP/MCPProtocol.swift::MCPRpcError",
        "Sources/PopopxMacNode/HubBridges/MQTT/MQTTPacket.swift::MQTTCodecError",
        "Sources/PopopxMacNode/HubBridges/SmartHome/HomeAssistantClient.swift::HomeAssistantError",
        "Sources/PopopxMacNode/Knowledge/KnowledgeModels.swift::KnowledgeError",
        "Sources/PopopxMacNode/Mesh/CheckpointStore.swift::MeshCheckpointError",
        "Sources/PopopxMacNode/Mesh/MeshAuditLog.swift::MeshAuditError",
        "Sources/PopopxMacNode/Mesh/MeshCancelProtocol.swift::MeshCancelValidationError",
        "Sources/PopopxMacNode/Mesh/MeshCrypto.swift::MeshCryptoError",
        "Sources/PopopxMacNode/Mesh/MeshMode.swift::MeshModeError",
        "Sources/PopopxMacNode/Mesh/MeshRevocationOutbox.swift::MeshRevocationOutboxError",
        "Sources/PopopxMacNode/Mesh/MeshRevocationProtocol.swift::MeshRevocationValidationError",
        "Sources/PopopxMacNode/Mesh/MeshRuntime.swift::MeshRuntimeError",
        "Sources/PopopxMacNode/Mesh/MeshScheduler.swift::MeshTransportError",
        "Sources/PopopxMacNode/Mesh/MeshScheduler.swift::MeshSchedulerError",
        "Sources/PopopxMacNode/Mesh/MeshTargetExecutor.swift::MeshTargetError",
        "Sources/PopopxMacNode/Mesh/MeshTaskLedger.swift::MeshLedgerError",
        "Sources/PopopxMacNode/Mesh/NodeIdentity.swift::NodeIdentityError",
        "Sources/PopopxMacNode/Mesh/NodePairing.swift::PairingError",
        "Sources/PopopxMacNode/Mesh/NodeRegistry.swift::NodeRegistryError",
        "Sources/PopopxMacNode/Mesh/RemoteTaskProtocol.swift::RemoteTaskValidationError",
        "Sources/PopopxMacNode/Models/MacNodeModels.swift::NodeFailure",
        "Sources/PopopxMacNode/Models/MacNodeModels.swift::MeshSurfaceFailure",
        "Sources/PopopxMacNode/Notifications/NodeNotificationModels.swift::NotificationError",
        "Sources/PopopxMacNode/Onboarding/OutOfTheBoxOnboarding.swift::OnboardingError",
        "Sources/PopopxMacNode/Operations/ModelExperience.swift::ModelPullError",
        "Sources/PopopxMacNode/PAP/PAPProtocol.swift::PAPValidationError",
        "Sources/PopopxMacNode/PAP/PAPProtocol.swift::PAPSurfaceFailure",
        "Sources/PopopxMacNode/PAP/PAPProtocol.swift::PAPExecutionError",
        "Sources/PopopxMacNode/PAP/PAPWorker.swift::PAPTransportError",
        "Sources/PopopxMacNode/Pairing/OpaquePairingCodec.swift::OpaquePairingError",
        "Sources/PopopxMacNode/Pairing/PairingDeviceLedger.swift::PairingDeviceLedgerError",
        "Sources/PopopxMacNode/Policy/VerifiedExecutionPrincipal.swift::PrincipalRefusal",
        "Sources/PopopxMacNode/Policy/ZeroTrustDecisionPoint.swift::ZeroTrustRefusal",
        "Sources/PopopxMacNode/PrivacyBridges/WorkspaceSandbox.swift::WorkspaceError",
        "Sources/PopopxMacNode/Scheduler/SchedulerRecordLedger.swift::SchedulerRecordLedgerError",
        "Sources/PopopxMacNode/Tipping/TipGatewayModels.swift::TipGatewayFailure",
        "Sources/PopopxMacNode/Updates/SparkleUpdateModels.swift::SparkleUpdateRefusal",
        "Sources/PopopxMacNode/Updates/UpdateModels.swift::Failure",
        "Sources/PopopxMacNode/Updates/UpdateModels.swift::UpdateTransportError",
        "Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift::WEBConsoleError",
        "Sources/PopopxMacNode/Workflow/WorkflowStore.swift::WorkflowStoreError",
    ]
}
