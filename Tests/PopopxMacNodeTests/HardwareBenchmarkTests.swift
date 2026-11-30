import XCTest
@testable import PopopxMacNode

/// The benchmark card's honesty is the feature: a report stamped
/// `measured_on_device: true` must carry real chip facts and real timing, and a
/// dead daemon must produce an honest empty report instead of a fabricated one.
final class HardwareBenchmarkTests: XCTestCase {
    private actor FakeBenchTransport: HardwareBenchmarkTransport {
        var reachableFlag: Bool
        var installed: [String]
        var loaded: [OllamaLoadedModel]
        private(set) var generateCount = 0

        init(reachableFlag: Bool, installed: [String], loaded: [OllamaLoadedModel] = []) {
            self.reachableFlag = reachableFlag
            self.installed = installed
            self.loaded = loaded
        }

        func reachable() async -> Bool { reachableFlag }
        func installedModels() async -> [String] { installed }
        func generate(model: String, prompt: String) async throws -> OllamaRunReply {
            generateCount += 1
            return OllamaRunReply(
                text: String(repeating: "字", count: 40),
                promptTokens: 7,
                generatedTokens: 24
            )
        }
        func loadedModels() async -> [OllamaLoadedModel] { loaded }
        func generatedRounds() -> Int { generateCount }
    }

    private func profile(memoryGB: Int = 32) -> MacHardwareProfile {
        let bytes = Int64(memoryGB) * 1_073_741_824
        return MacHardwareProfile(
            chipName: "Apple M5 Max",
            modelIdentifier: "Mac16,6",
            cpuArchitecture: "arm64",
            logicalCPUCount: 16,
            physicalCPUCount: 16,
            performanceCoreCount: 12,
            efficiencyCoreCount: 4,
            memoryTotal: ByteCount(bytes: bytes),
            freeDisk: ByteCount(bytes: 1_000_000_000_000),
            totalDisk: ByteCount(bytes: 2_000_000_000_000),
            systemVolumeName: "Macintosh HD",
            operatingSystem: "macOS 26.2",
            kernelVersion: "Darwin 26.2.0",
            serialMasked: "PPX••••TEST"
        )
    }

    private func runner(
        transport: FakeBenchTransport,
        memoryGB: Int = 32
    ) -> HardwareBenchmarkRunner {
        let hardware = profile(memoryGB: memoryGB)
        return HardwareBenchmarkRunner(
            transport: transport,
            profileProvider: { hardware }
        )
    }

    func testSelfCheckReportsTheMachineAndTheInstalledModel() async throws {
        let transport = FakeBenchTransport(
            reachableFlag: true,
            installed: ["qwen3:latest", "llama3.3:70b"]
        )
        let report = await runner(transport: transport).run(configuredModel: "qwen3", includeBenchmark: false)

        XCTAssertTrue(report.measuredOnDevice)
        XCTAssertEqual(report.schema, HardwareBenchReport.schema)
        XCTAssertEqual(report.chipName, "Apple M5 Max")
        XCTAssertEqual(report.memoryGiB, 32)
        XCTAssertEqual(report.operatingSystem, "macOS 26.2")
        XCTAssertEqual(report.ollamaEndpoint, "127.0.0.1:\(NodeWire.ollamaPort)")
        XCTAssertTrue(report.ollamaReachable)
        XCTAssertTrue(report.modelAvailable, "`qwen3` and `qwen3:latest` are the same tag")
        XCTAssertEqual(report.installedModels, ["qwen3:latest", "llama3.3:70b"])
        XCTAssertTrue(report.measurements.isEmpty, "a self-check must not spend generation rounds")
        let selfCheckRounds = await transport.generatedRounds()
        XCTAssertEqual(selfCheckRounds, 0)
        XCTAssertEqual(report.recommendedModel, ModelPlan.recommend(for: profile()).llmRef)

        let markdown = try XCTUnwrap(report.markdown)
        XCTAssertTrue(markdown.contains("measured_on_device: true"))
        XCTAssertTrue(markdown.contains("Apple M5 Max"))
        XCTAssertTrue(markdown.contains("no generation benchmark was run"))

        let json = try XCTUnwrap(NodeJSON.decode(HardwareBenchReport.self, from: Data(report.jsonText.utf8)))
        XCTAssertTrue(json.measuredOnDevice)
        XCTAssertEqual(json.chipName, "Apple M5 Max")
        XCTAssertEqual(json.markdown, markdown, "the console and the exported JSON carry one text")

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.jsonText.utf8)) as? [String: Any])
        XCTAssertEqual(object["measured_on_device"] as? Bool, true)
        XCTAssertEqual(object["chip_name"] as? String, "Apple M5 Max")
        XCTAssertNotNil(object["estimate_note"])
    }

    func testBenchmarkRecordsMeasuredLatencyThroughputAndResidentMemory() async throws {
        let transport = FakeBenchTransport(
            reachableFlag: true,
            installed: ["qwen3:latest"],
            loaded: [OllamaLoadedModel(name: "qwen3:latest", sizeBytes: 5_200_000_000)]
        )
        let report = await runner(transport: transport).run(configuredModel: "qwen3:latest", includeBenchmark: true)

        XCTAssertEqual(report.measurements.count, 2, "short and steady rounds")
        let benchmarkRounds = await transport.generatedRounds()
        XCTAssertEqual(benchmarkRounds, 2)
        for measurement in report.measurements {
            XCTAssertGreaterThanOrEqual(measurement.latencyMs, 0)
            XCTAssertEqual(measurement.promptTokens, 7)
            XCTAssertEqual(measurement.generatedTokens, 24)
            XCTAssertEqual(measurement.generatedCharacters, 40)
            let throughput = try XCTUnwrap(measurement.tokensPerSecond)
            XCTAssertGreaterThan(throughput, 0)
        }
        XCTAssertEqual(report.memoryFootprintBytes, 5_200_000_000)
        XCTAssertEqual(report.memoryFootprintSource, "ollama /api/ps")
        let markdown = try XCTUnwrap(report.markdown)
        XCTAssertTrue(markdown.contains("qwen3:latest"))
        XCTAssertTrue(markdown.contains("resident model memory"))
    }

    func testAnUnreachableDaemonProducesAnHonestEmptyReport() async throws {
        let transport = FakeBenchTransport(reachableFlag: false, installed: [])
        let report = await runner(transport: transport).run(configuredModel: "qwen3", includeBenchmark: true)

        XCTAssertTrue(report.measuredOnDevice, "the machine facts are still measured on this device")
        XCTAssertFalse(report.ollamaReachable)
        XCTAssertFalse(report.modelAvailable)
        XCTAssertTrue(report.measurements.isEmpty)
        XCTAssertNil(report.memoryFootprintBytes)
        XCTAssertTrue(report.memoryFootprintSource.contains("unreachable"))
        XCTAssertTrue(report.suggestion.contains(HardwareBenchmarkRunner.endpoint))
        let markdown = try XCTUnwrap(report.markdown)
        XCTAssertTrue(markdown.contains("unreachable"))
        XCTAssertTrue(markdown.contains("not measured"))
    }

    func testModelMatchingHandlesTheDaemonLatestSuffix() {
        XCTAssertTrue(HardwareBenchmarkRunner.matches(model: "qwen3", candidate: "qwen3:latest"))
        XCTAssertTrue(HardwareBenchmarkRunner.matches(model: "qwen3:8b", candidate: "qwen3:8b"))
        XCTAssertFalse(HardwareBenchmarkRunner.matches(model: "qwen3:8b", candidate: "qwen3:latest"))
        XCTAssertFalse(HardwareBenchmarkRunner.matches(model: "qwen3", candidate: "llama3.3:70b"))
        XCTAssertFalse(HardwareBenchmarkRunner.matches(model: "", candidate: "qwen3:latest"))
        XCTAssertFalse(HardwareBenchmarkRunner.matches(model: "qwen3", candidate: ""))
    }

    func testTheCenterSerialisesRunsAndRefusesUnknownVerbs() async throws {
        let transport = FakeBenchTransport(reachableFlag: true, installed: ["qwen3:latest"])
        let center = HardwareBenchmarkCenter(runner: runner(transport: transport))

        let initial = await center.snapshot()
        XCTAssertTrue(initial.enabled)
        XCTAssertFalse(initial.running)
        XCTAssertNil(initial.report)

        let checked = await center.control(
            HardwareBenchControlRequest(verb: "selfcheck"),
            fallbackModel: "qwen3"
        )
        XCTAssertTrue(checked.ok)
        XCTAssertEqual(checked.outcome, "checked")
        XCTAssertEqual(checked.bench.report?.measurements.count, 0)

        let measured = await center.control(
            HardwareBenchControlRequest(verb: "benchmark"),
            fallbackModel: "qwen3"
        )
        XCTAssertTrue(measured.ok)
        XCTAssertEqual(measured.outcome, "measured")
        XCTAssertEqual(measured.bench.report?.measurements.count, 2)

        let refused = await center.control(
            HardwareBenchControlRequest(verb: "frobnicate"),
            fallbackModel: "qwen3"
        )
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.outcome, "refused")

        let after = await center.snapshot()
        XCTAssertEqual(after.report?.measurements.count, 2, "the last report is kept for the card")
    }
}
