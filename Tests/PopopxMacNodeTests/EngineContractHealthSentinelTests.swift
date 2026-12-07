import XCTest
@testable import PopopxMacNode

/// P1-01: HealthSentinel 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class HealthSentinelEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .healthSentinel, aliases: ["health"])
        XCTAssertEqual(HealthSentinelError.unsupportedFileType("application/pdf").category, .userInput)
        XCTAssertEqual(HealthSentinelError.toneWriteFailed.category, .retryable)
    }
}
