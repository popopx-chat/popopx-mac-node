import XCTest
@testable import PopopxMacNode

/// P1-01: MorningTV 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class MorningTVEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .morningTv, aliases: ["tv", "morning"])
        XCTAssertEqual(MorningTVError.alreadyBroadcastToday.category, .userInput)
        XCTAssertEqual(MorningTVError.feedsReturnedNothing.category, .externalDependency)
    }
}
