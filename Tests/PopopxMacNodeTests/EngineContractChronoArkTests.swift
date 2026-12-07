import XCTest
@testable import PopopxMacNode

/// P1-01: ChronoArk 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class ChronoArkEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .chronoArk, aliases: ["ark", "time_lock"])
        XCTAssertEqual(ChronoArkError.gcmAuthFailed.category, .securityViolation)
        XCTAssertEqual(ChronoArkError.stillLocked.category, .userInput)
    }
}
