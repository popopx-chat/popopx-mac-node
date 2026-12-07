import XCTest
@testable import PopopxMacNode

/// P1-01: EdgeComputeMesh 独立测试——入口/别名、能力描述、独立开关、独立错误类型。
final class EdgeComputeMeshEngineContractTests: EngineContractTestCase {
    func testEntryCapabilityConfigurationAndErrors() async throws {
        try await assertEngineContract(kind: .edgeComputeMesh, aliases: ["mesh", "edge_mesh", "compute_mesh"])
        XCTAssertEqual(EdgeComputeMeshError.ownerAbsent.category, .permission)
        XCTAssertEqual(EdgeComputeMeshError.diskBelowFloor.category, .resourceExhausted)
    }
}
