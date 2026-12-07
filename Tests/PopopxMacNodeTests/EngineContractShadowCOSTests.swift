import XCTest
@testable import PopopxMacNode

/// P1-01: ShadowCOS 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class ShadowCOSEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .shadowCos, aliases: ["cos", "chief_of_staff"])
        XCTAssertEqual(ShadowCOSError.artifactWriteFailed.category, .retryable)
        XCTAssertEqual(ShadowCOSError.noAuthorisedWorkspaces.category, .userInput)
    }
}
