import XCTest
@testable import PopopxMacNode

/// P1-01: ZeroTraceStudio 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class ZeroTraceStudioEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .zerotraceStudio, aliases: ["studio", "zero_trace"])
        XCTAssertEqual(ZeroTraceStudioError.nothingToProcess.category, .userInput)
        XCTAssertEqual(ZeroTraceStudioError.sanitiseAllFailed.category, .externalDependency)
    }
}
