import XCTest
@testable import PopopxMacNode

/// P1-04: every structured error names one of the seven categories, the ten
/// canonical types exist, and the security-critical stores classify their own
/// errors instead of leaving callers to parse strings. Retryability is only
/// pre-authorised for `.retryable` — an unavailable dependency does not prove
/// the operation is safe to run twice.
final class ErrorTaxonomyTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("error-taxonomy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: Category set

    func testCategorySetIsTheSevenRequiredDistinctions() {
        XCTAssertEqual(
            Set(NodeErrorCategory.allCases.map(\.rawValue)),
            Set([
                "retryable",
                "nonRetryable",
                "userInput",
                "permission",
                "securityViolation",
                "resourceExhausted",
                "externalDependency"
            ])
        )
    }

    // MARK: Canonical types

    func testCanonicalTypesCarryExpectedCategories() {
        let samples: [(NodeStructuredError, NodeErrorCategory)] = [
            (AuthenticationError.missingCredential, .permission),
            (AuthenticationError.throttled(retryAfterSeconds: 5), .retryable),
            (AuthorizationError.notAuthorized(scope: "console"), .permission),
            (AuthorizationError.replayDetected(commandId: "c1"), .securityViolation),
            (PersistenceError.permissionFailed("x"), .securityViolation),
            (PersistenceError.writeFailed("x"), .retryable),
            (PersistenceError.corrupted("x"), .nonRetryable),
            (PersistenceError.readOnly("x"), .nonRetryable),
            (LeaseError.unknownToken, .permission),
            (LeaseError.invalidRequest("x"), .userInput),
            (LeaseError.persistenceFailed("x"), .securityViolation),
            (SandboxError.invalidTaskID, .userInput),
            (SandboxError.memoryCeilingExceeded(requiredBytes: 2, availableBytes: 1), .resourceExhausted),
            (SandboxError.keyZeroized, .securityViolation),
            (EngineError.timedOut(seconds: 1), .retryable),
            (EngineError.disabled("x"), .permission),
            (NetworkError.offline, .externalDependency),
            (NetworkError.tlsFailed("x"), .securityViolation),
            (SchedulerError.shuttingDown, .nonRetryable),
            (SchedulerError.emptyJobID, .userInput),
            (SchedulerError.approvalRequired(id: "j"), .permission),
            (SchedulerError.costBudgetExceeded(required: 3, maximum: 2), .resourceExhausted),
            (ApprovalError.alreadyConsumed(id: "p"), .securityViolation),
            (ApprovalError.expired(id: "p"), .nonRetryable),
            (ConfigurationError.missingKey("k"), .userInput),
            (ConfigurationError.unsupportedVersion(found: 3, supported: 2), .nonRetryable)
        ]
        for (error, expected) in samples {
            XCTAssertEqual(error.category, expected, "\(type(of: error)) misclassified")
            XCTAssertFalse(String(describing: error).isEmpty)
        }
    }

    func testRetryabilityIsOnlyPreAuthorisedForRetryableCategory() {
        XCTAssertTrue(AuthenticationError.throttled(retryAfterSeconds: 1).isRetryable)
        XCTAssertTrue(PersistenceError.readFailed("x").isRetryable)

        // An unavailable dependency may come back, but the taxonomy does not
        // know whether the operation is idempotent, so it never nudges a retry.
        XCTAssertFalse(NetworkError.timedOut(seconds: 1).isRetryable)
        XCTAssertFalse(NetworkError.offline.isRetryable)
        XCTAssertFalse(AuthorizationError.notAuthorized(scope: "x").isRetryable)
        XCTAssertFalse(SandboxError.memoryCeilingExceeded(requiredBytes: 1, availableBytes: 0).isRetryable)
    }

    // MARK: Adoption by existing stores

    func testAgentLeaseErrorsClassify() {
        XCTAssertEqual(AgentLeaseError.unknownToken.category, .permission)
        XCTAssertEqual(AgentLeaseError.expired(Date()).category, .permission)
        XCTAssertEqual(AgentLeaseError.revoked(Date()).category, .permission)
        XCTAssertEqual(AgentLeaseError.frozen(Date()).category, .permission)
        XCTAssertEqual(AgentLeaseError.engineNotAllowed(engine: "e", leaseID: "l").category, .permission)
        XCTAssertEqual(AgentLeaseError.invalidRequest("x").category, .userInput)
        XCTAssertEqual(AgentLeaseError.persistenceFailed("x").category, .securityViolation)
        XCTAssertFalse(AgentLeaseError.persistenceFailed("x").isRetryable)
    }

    func testAgentLeasePersistenceErrorsClassify() {
        XCTAssertEqual(AgentLeasePersistenceError.directoryCreationFailed("x").category, .retryable)
        XCTAssertEqual(AgentLeasePersistenceError.writeFailed("x").category, .retryable)
        XCTAssertEqual(AgentLeasePersistenceError.readFailed("x").category, .retryable)
        XCTAssertEqual(AgentLeasePersistenceError.permissionFailed("x").category, .securityViolation)
        XCTAssertEqual(AgentLeasePersistenceError.unsafePath("x").category, .securityViolation)
        XCTAssertEqual(AgentLeasePersistenceError.corrupted("x").category, .nonRetryable)
        XCTAssertEqual(AgentLeasePersistenceError.incompatibleSchema(found: 3, supported: 2).category, .nonRetryable)
        XCTAssertEqual(AgentLeasePersistenceError.encodingFailed("x").category, .nonRetryable)
    }

    func testPairingLedgerErrorsClassify() {
        XCTAssertEqual(PairingDeviceLedgerError.directoryCreationFailed("x").category, .retryable)
        XCTAssertEqual(PairingDeviceLedgerError.writeFailed("x").category, .retryable)
        XCTAssertEqual(PairingDeviceLedgerError.readFailed("x").category, .retryable)
        XCTAssertEqual(PairingDeviceLedgerError.permissionFailed("x").category, .securityViolation)
        XCTAssertEqual(PairingDeviceLedgerError.unsafePath("x").category, .securityViolation)
        XCTAssertEqual(PairingDeviceLedgerError.corrupted("x").category, .nonRetryable)
        XCTAssertEqual(PairingDeviceLedgerError.incompatibleSchema(found: 3, supported: 2).category, .nonRetryable)
        XCTAssertEqual(PairingDeviceLedgerError.encodingFailed("x").category, .nonRetryable)
        XCTAssertTrue(PairingDeviceLedgerError.writeFailed("x").isRetryable)
        XCTAssertFalse(PairingDeviceLedgerError.unsafePath("x").isRetryable)
    }

    func testRequestAuditAndSandboxErrorsClassify() {
        XCTAssertEqual(RequestAuditError.io("x").category, .retryable)
        XCTAssertEqual(RequestAuditError.unsafePath("x").category, .securityViolation)

        XCTAssertEqual(HardenedSandboxError.invalidTaskID.category, .userInput)
        XCTAssertEqual(HardenedSandboxError.invalidKeyMaterial("x").category, .securityViolation)
        XCTAssertEqual(HardenedSandboxError.memoryCeilingExceeded(requiredBytes: 2, availableBytes: 1).category, .resourceExhausted)
        XCTAssertEqual(HardenedSandboxError.directoryCreationFailed("x").category, .retryable)
        XCTAssertEqual(HardenedSandboxError.unknownTask.category, .nonRetryable)
        XCTAssertEqual(HardenedSandboxError.sealFailed("x").category, .nonRetryable)
        XCTAssertEqual(HardenedSandboxError.keyZeroized.category, .securityViolation)
    }

    func testGenericErrorExtensionExposesCategoryOnlyForAdoptedErrors() {
        XCTAssertEqual(AgentLeaseError.unknownToken.nodeErrorCategory, .permission)
        XCTAssertEqual(HardenedSandboxError.keyZeroized.nodeErrorCategory, .securityViolation)
        XCTAssertNil(ProbeError().nodeErrorCategory)
        XCTAssertNil(NSError(domain: "test", code: 1).nodeErrorCategory)
    }

    // MARK: Audit read failure is visible

    func testAuditRecentCountsReadFailureInsteadOfLookingEmpty() async throws {
        let url = base.appendingPathComponent("logs/gateway-requests.jsonl")
        let control = RequestAuditLog(url: url)
        let healthy = await control.recent(limit: 10)
        XCTAssertEqual(healthy, [])
        let controlFailures = await control.failureCount
        XCTAssertEqual(controlFailures, 0, "an absent log is empty, not failed")

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let target = base.appendingPathComponent("elsewhere.jsonl")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

        let audit = RequestAuditLog(url: url)
        let rows = await audit.recent(limit: 10)
        XCTAssertEqual(rows, [])
        let failures = await audit.failureCount
        let lastError = await audit.lastError
        XCTAssertEqual(failures, 1, "a read failure must not look like a healthy empty log")
        XCTAssertTrue(lastError.contains("symbolic link"), "unexpected reason: \(lastError)")
    }
}

private struct ProbeError: Error {}
