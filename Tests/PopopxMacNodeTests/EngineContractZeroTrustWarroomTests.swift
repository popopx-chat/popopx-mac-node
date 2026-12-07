import XCTest
@testable import PopopxMacNode

/// P1-01: ZeroTrustWarroom 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class ZeroTrustWarroomEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .zeroTrustWarroom, aliases: ["warroom", "zero_trust", "gop_watermark"])
        XCTAssertEqual(ZeroTrustWarroomError.queueIdTooWide.category, .userInput)
        XCTAssertEqual(ZeroTrustWarroomError.slicingFailed.category, .externalDependency)
    }
}
