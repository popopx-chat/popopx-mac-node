import XCTest
@testable import PopopxMacNode

/// P1-01: SoloAutopilot 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class SoloAutopilotEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .soloAutopilot, aliases: ["solo", "autopilot"])
        XCTAssertEqual(SoloAutopilotError.emptyScript.category, .externalDependency)
        XCTAssertEqual(SoloAutopilotError.renderFailed.category, .externalDependency)
    }
}
