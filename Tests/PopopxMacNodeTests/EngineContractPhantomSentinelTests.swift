import XCTest
@testable import PopopxMacNode

/// P1-01: PhantomSentinel 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class PhantomSentinelEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .phantomSentinel, aliases: ["sentinel", "lockdown"])
        XCTAssertEqual(PhantomSentinelError.lockdownRefused(code: "unauthorised-caller").category, .permission)
    }
}
