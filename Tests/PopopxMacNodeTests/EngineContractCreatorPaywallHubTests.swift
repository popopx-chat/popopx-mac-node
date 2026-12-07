import XCTest
@testable import PopopxMacNode

/// P1-01: CreatorPaywallHub 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class CreatorPaywallHubEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .creatorPaywallHub, aliases: ["paywall", "creator"])
        XCTAssertEqual(CreatorPaywallHubError.noTicketPublicKey.category, .userInput)
        XCTAssertEqual(CreatorPaywallHubError.replayRefused.category, .securityViolation)
    }
}
