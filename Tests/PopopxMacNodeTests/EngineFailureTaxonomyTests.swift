import XCTest
@testable import PopopxMacNode

/// P1-01: every engine has its own error vocabulary, and every failure site
/// reports a machine-readable `errorCategory` next to its display text. These
/// tests hold that line from both ends: the classification of each case, and
/// the `errorCategory` metric the command path actually returns.
///
/// The case table below is hand-written; `testEngineEnumCaseListsMatchSamples`
/// parses the ten engine source files and fails when a case is added without a
/// classified sample, so the table cannot go stale silently.
final class EngineFailureTaxonomyTests: XCTestCase {
    // MARK: - Harness

    private struct Harness {
        let engines: TenBusinessEngines
        let settings: SettingsStore
        let directory: URL
    }

    private func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-engine-taxonomy-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func makeHarness(disable: Set<EngineKind> = []) async -> Harness {
        let directory = temporaryDirectory()
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        var document = NodeSettings()
        for kind in EngineKind.allCases {
            document.enginesEnabled[kind.rawValue] = !disable.contains(kind)
        }
        _ = await settings.apply(document)
        let engines = TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            gate: nil,
            pairedDeviceAllowlist: nil,
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true)
        )
        return Harness(engines: engines, settings: settings, directory: directory)
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/PopopxMacNodeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repository root
    }

    // MARK: - Sample table

    private struct Sample {
        let engine: String
        let source: String
        let caseName: String
        let error: NodeStructuredError
        let category: NodeErrorCategory
    }

    private func samples(engine: String, source: String, _ rows: [(String, NodeStructuredError, NodeErrorCategory)]) -> [Sample] {
        rows.map { Sample(engine: engine, source: source, caseName: $0.0, error: $0.1, category: $0.2) }
    }

    private var allSamples: [Sample] {
        samples(
            engine: "ShadowCOSError",
            source: "Sources/PopopxMacNode/Engines/ShadowCOS/TenBusinessEngines+ShadowCOS.swift",
            [
                ("noAuthorisedWorkspaces", ShadowCOSError.noAuthorisedWorkspaces, .userInput),
                ("briefingGenerationFailed", ShadowCOSError.briefingGenerationFailed, .externalDependency),
                ("tacticsGenerationFailed", ShadowCOSError.tacticsGenerationFailed, .externalDependency),
                ("artifactWriteFailed", ShadowCOSError.artifactWriteFailed, .retryable),
            ]
        ) + samples(
            engine: "ZeroTrustWarroomError",
            source: "Sources/PopopxMacNode/Engines/ZeroTrustWarroom/TenBusinessEngines+ZeroTrustWarroom.swift",
            [
                ("queueIdTooWide", ZeroTrustWarroomError.queueIdTooWide, .userInput),
                ("ffmpegMissing", ZeroTrustWarroomError.ffmpegMissing, .externalDependency),
                ("queueNotRegistered", ZeroTrustWarroomError.queueNotRegistered, .userInput),
                ("inputNotFoundOrRefused", ZeroTrustWarroomError.inputNotFoundOrRefused, .userInput),
                ("durationUnreadable", ZeroTrustWarroomError.durationUnreadable, .externalDependency),
                ("noKeyframeSchedule", ZeroTrustWarroomError.noKeyframeSchedule, .userInput),
                ("gopTooSparse", ZeroTrustWarroomError.gopTooSparse, .userInput),
                ("slicingFailed", ZeroTrustWarroomError.slicingFailed, .externalDependency),
                ("concatListWriteFailed", ZeroTrustWarroomError.concatListWriteFailed, .retryable),
                ("concatFailed", ZeroTrustWarroomError.concatFailed, .externalDependency),
                ("leakedFileNotFound", ZeroTrustWarroomError.leakedFileNotFound, .userInput),
                ("samplesInsufficient", ZeroTrustWarroomError.samplesInsufficient, .userInput),
            ]
        ) + samples(
            engine: "ZeroTraceStudioError",
            source: "Sources/PopopxMacNode/Engines/ZeroTraceStudio/TenBusinessEngines+ZeroTraceStudio.swift",
            [
                ("ffmpegMissing", ZeroTraceStudioError.ffmpegMissing, .externalDependency),
                ("nothingToProcess", ZeroTraceStudioError.nothingToProcess, .userInput),
                ("sanitiseAllFailed", ZeroTraceStudioError.sanitiseAllFailed, .externalDependency),
                ("anchorRenderFailed", ZeroTraceStudioError.anchorRenderFailed, .externalDependency),
            ]
        ) + samples(
            engine: "SoloAutopilotError",
            source: "Sources/PopopxMacNode/Engines/SoloAutopilot/TenBusinessEngines+SoloAutopilot.swift",
            [
                ("scriptGenerationFailed", SoloAutopilotError.scriptGenerationFailed, .externalDependency),
                ("emptyScript", SoloAutopilotError.emptyScript, .externalDependency),
                ("renderFailed", SoloAutopilotError.renderFailed, .externalDependency),
                ("ffmpegMissing", SoloAutopilotError.ffmpegMissing, .externalDependency),
                ("normalisationFailed", SoloAutopilotError.normalisationFailed, .externalDependency),
            ]
        ) + samples(
            engine: "EdgeComputeMeshError",
            source: "Sources/PopopxMacNode/Engines/EdgeComputeMesh/TenBusinessEngines+EdgeComputeMesh.swift",
            [
                ("workloadNotAllowed", EdgeComputeMeshError.workloadNotAllowed, .userInput),
                ("sharingOff", EdgeComputeMeshError.sharingOff, .userInput),
                ("outsideIdleWindow", EdgeComputeMeshError.outsideIdleWindow, .userInput),
                ("ownerAbsent", EdgeComputeMeshError.ownerAbsent, .permission),
                ("diskBelowFloor", EdgeComputeMeshError.diskBelowFloor, .resourceExhausted),
                ("sharingClosedHoldingJobs", EdgeComputeMeshError.sharingClosedHoldingJobs, .userInput),
            ]
        ) + samples(
            engine: "MorningTVError",
            source: "Sources/PopopxMacNode/Engines/MorningTV/TenBusinessEngines+MorningTV.swift",
            [
                ("outsideBroadcastWindow", MorningTVError.outsideBroadcastWindow, .userInput),
                ("alreadyBroadcastToday", MorningTVError.alreadyBroadcastToday, .userInput),
                ("noFeedsConfigured", MorningTVError.noFeedsConfigured, .userInput),
                ("feedsReturnedNothing", MorningTVError.feedsReturnedNothing, .externalDependency),
                ("scriptGenerationFailed", MorningTVError.scriptGenerationFailed, .externalDependency),
            ]
        ) + samples(
            engine: "PhantomSentinelError",
            source: "Sources/PopopxMacNode/Engines/PhantomSentinel/TenBusinessEngines+PhantomSentinel.swift",
            [
                ("lockdownRefused", PhantomSentinelError.lockdownRefused(code: "unauthorised-caller"), .permission),
            ]
        ) + samples(
            engine: "ChronoArkError",
            source: "Sources/PopopxMacNode/Engines/ChronoArk/TenBusinessEngines+ChronoArk.swift",
            [
                ("inputRefusedOrUnreadable", ChronoArkError.inputRefusedOrUnreadable, .userInput),
                ("archiveFailed", ChronoArkError.archiveFailed, .externalDependency),
                ("inputEmpty", ChronoArkError.inputEmpty, .userInput),
                ("inputTooLarge", ChronoArkError.inputTooLarge, .userInput),
                ("inputUnreadable", ChronoArkError.inputUnreadable, .retryable),
                ("gcmSealRefused", ChronoArkError.gcmSealRefused, .nonRetryable),
                ("capsuleWriteFailed", ChronoArkError.capsuleWriteFailed, .retryable),
                ("metadataWriteFailed", ChronoArkError.metadataWriteFailed, .retryable),
                ("envelopeNotFound", ChronoArkError.envelopeNotFound, .userInput),
                ("stillLocked", ChronoArkError.stillLocked, .userInput),
                ("metadataMissing", ChronoArkError.metadataMissing, .nonRetryable),
                ("capsuleUnreadable", ChronoArkError.capsuleUnreadable, .nonRetryable),
                ("gcmAuthFailed", ChronoArkError.gcmAuthFailed, .securityViolation),
                ("recoveredWriteFailed", ChronoArkError.recoveredWriteFailed, .retryable),
            ]
        ) + samples(
            engine: "HealthSentinelError",
            source: "Sources/PopopxMacNode/Engines/HealthSentinel/TenBusinessEngines+HealthSentinel.swift",
            [
                ("reportNotFoundOrRefused", HealthSentinelError.reportNotFoundOrRefused, .userInput),
                ("unsupportedFileType", HealthSentinelError.unsupportedFileType("application/pdf"), .userInput),
                ("noRecognisedText", HealthSentinelError.noRecognisedText, .userInput),
                ("toneWriteFailed", HealthSentinelError.toneWriteFailed, .retryable),
            ]
        ) + samples(
            engine: "CreatorPaywallHubError",
            source: "Sources/PopopxMacNode/Engines/CreatorPaywallHub/TenBusinessEngines+CreatorPaywallHub.swift",
            [
                ("noTicketPublicKey", CreatorPaywallHubError.noTicketPublicKey, .userInput),
                ("malformedSignature", CreatorPaywallHubError.malformedSignature, .userInput),
                ("signatureRejected", CreatorPaywallHubError.signatureRejected, .securityViolation),
                ("ticketExpired", CreatorPaywallHubError.ticketExpired, .userInput),
                ("replayRefused", CreatorPaywallHubError.replayRefused, .securityViolation),
                ("noMembers", CreatorPaywallHubError.noMembers, .userInput),
                ("memberNotAdmitted", CreatorPaywallHubError.memberNotAdmitted, .permission),
                ("budgetExhausted", CreatorPaywallHubError.budgetExhausted, .resourceExhausted),
            ]
        )
    }

    // MARK: - Classification

    func testEverySampleCaseReportsItsCategoryThroughTheProtocol() {
        for sample in allSamples {
            let structured = sample.error as NodeStructuredError
            XCTAssertEqual(
                structured.category,
                sample.category,
                "\(sample.engine).\(sample.caseName) must classify as \(sample.category.rawValue)"
            )
            XCTAssertEqual(
                structured.isRetryable,
                sample.category == .retryable,
                "\(sample.engine).\(sample.caseName): only .retryable may read as retry-safe"
            )
            XCTAssertFalse(
                String(describing: sample.error).isEmpty,
                "\(sample.engine).\(sample.caseName) must keep a non-empty description"
            )
        }
    }

    func testTheEngineVocabularyUsesEveryDistinction() {
        let covered = Set(allSamples.map(\.category))
        XCTAssertEqual(
            covered,
            Set(NodeErrorCategory.allCases),
            "the ten engines together must exercise all seven categories"
        )
    }

    func testEngineEnumCaseListsMatchSamples() throws {
        let grouped = Dictionary(grouping: allSamples, by: \.engine)
        XCTAssertEqual(grouped.count, 10, "one vocabulary per engine")

        for (engine, samples) in grouped {
            let source = try XCTUnwrap(samples.first?.source)
            let path = repoRoot.appendingPathComponent(source)
            let text = try String(contentsOf: path, encoding: .utf8)
            let lines = text.components(separatedBy: "\n")

            guard let start = lines.firstIndex(where: { $0.hasPrefix("enum \(engine): Error") }) else {
                XCTFail("\(engine) is no longer declared in \(source)")
                continue
            }
            XCTAssertTrue(
                lines[start].contains("NodeStructuredError"),
                "\(engine) must keep adopting NodeStructuredError"
            )

            var declared: Set<String> = []
            var index = start + 1
            while index < lines.count, lines[index] != "}" {
                let line = lines[index].trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("case "), !line.hasPrefix("case let ") {
                    let name = line.dropFirst(5).prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
                    if !name.isEmpty { declared.insert(String(name)) }
                }
                index += 1
            }
            guard index < lines.count else {
                XCTFail("\(engine) never closes in \(source)")
                continue
            }

            XCTAssertEqual(
                declared,
                Set(samples.map(\.caseName)),
                "\(engine): a case was added or removed without a classified sample in this table"
            )
        }
    }

    // MARK: - End-to-end category metrics

    func testDisabledEngineRefusalCarriesPermissionCategory() async {
        let harness = await makeHarness(disable: [.creatorPaywallHub])
        guard let paywall = await harness.engines.engineHandle(EngineKind.creatorPaywallHub.rawValue) else {
            XCTFail("paywall handle must resolve")
            return
        }
        let refused = await paywall.execute(action: "status", payload: [:])
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.metrics["engineDisabled"], JSONValue.bool(true))
        XCTAssertEqual(
            refused.metrics["errorCategory"],
            JSONValue.string(NodeErrorCategory.permission.rawValue),
            "a disabled engine is a permission refusal, not a generic failure"
        )
    }

    func testUnknownActionRefusalCarriesUserInputCategory() async {
        let harness = await makeHarness()
        guard let studio = await harness.engines.engineHandle(EngineKind.zerotraceStudio.rawValue) else {
            XCTFail("zerotrace_studio handle must resolve")
            return
        }
        let refused = await studio.execute(action: "explode", payload: [:])
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.metrics["unknownAction"], JSONValue.bool(true))
        XCTAssertEqual(refused.metrics["errorCategory"], JSONValue.string(NodeErrorCategory.userInput.rawValue))
    }

    func testUnauthenticatedCommandIsRefusedAsPermission() async {
        let harness = await makeHarness()
        let command = NodeCommand(
            serviceId: EngineKind.creatorPaywallHub.rawValue,
            action: "status",
            payload: "{}",
            senderPublicKey: "ed25519:test-unauthorised",
            authenticated: false
        )
        let refused = await harness.engines.execute(command)
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(
            refused.metrics["errorCategory"],
            JSONValue.string(NodeErrorCategory.permission.rawValue),
            "a command with no paired-sender proof must refuse as permission"
        )
        XCTAssertTrue(refused.headline.contains("whitelist"))
    }

    func testPaywallVerifyWithoutConfiguredKeyReportsUserInput() async {
        let harness = await makeHarness()
        let command = NodeCommand(
            serviceId: EngineKind.creatorPaywallHub.rawValue,
            action: "verify",
            payload: #"{"member":"m-1","ticket":"AAAA"}"#,
            senderPublicKey: "ed25519:test"
        )
        let refused = await harness.engines.execute(command)
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.metrics["keyConfigured"], JSONValue.bool(false), "the control: the key really is unconfigured")
        XCTAssertEqual(
            refused.metrics["errorCategory"],
            JSONValue.string(CreatorPaywallHubError.noTicketPublicKey.category.rawValue),
            "an engine-internal refusal must carry its own vocabulary's category"
        )
    }

    func testMeshUnknownWorkloadReportsUserInput() async {
        let harness = await makeHarness()
        let command = NodeCommand(
            serviceId: EngineKind.edgeComputeMesh.rawValue,
            action: "accept",
            payload: #"{"workload":"not-a-real-workload"}"#,
            senderPublicKey: "ed25519:test"
        )
        let refused = await harness.engines.execute(command)
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.metrics["workload"], JSONValue.string("not-a-real-workload"))
        XCTAssertEqual(
            refused.metrics["errorCategory"],
            JSONValue.string(EdgeComputeMeshError.workloadNotAllowed.category.rawValue)
        )
    }

    // MARK: - Source census

    func testEveryFailureConstructionInEnginesCarriesACategory() throws {
        let engineRoot = repoRoot.appendingPathComponent("Sources/PopopxMacNode/Engines")
        var files: [URL] = []
        let enumerator = FileManager.default.enumerator(at: engineRoot, includingPropertiesForKeys: nil)
        while let entry = enumerator?.nextObject() as? URL {
            let name = entry.lastPathComponent
            guard name.hasPrefix("TenBusinessEngines+"), name.hasSuffix(".swift") else { continue }
            files.append(entry)
        }
        files.append(engineRoot.appendingPathComponent("TenBusinessEngines.swift"))
        XCTAssertEqual(files.count, 11, "ten engine extensions plus the shared dispatcher")

        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("ok: false") || line.contains("CommandResult.failure(") {
                let windowStart = max(0, index - 8)
                let windowEnd = min(lines.count, index + 17)
                let window = lines[windowStart..<windowEnd].joined(separator: "\n")
                XCTAssertTrue(
                    window.contains("errorCategory") || window.contains("category:"),
                    "\(file.lastPathComponent):\(index + 1) builds a failure without an error category"
                )
            }
        }
    }
}
