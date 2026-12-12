import XCTest
@testable import PopopxMacNode

/// The lockdown authorization boundary. Every trigger — SMP panic phrase,
/// console drill button, or the owner redeeming an approval — goes through one
/// funnel: ① engine explicitly enabled → ② caller on the paired-device
/// whitelist → ③ cooldown debounce / one-shot approval. These tests pin that
/// order, the debounce, and the rule that irreversible steps run zero times
/// without the owner's receipt.
///
/// No test performs a real clipboard clear, screen lock, display sleep or
/// unmount: the accepted-path configurations execute nothing observable, and
/// the destructive step is always exercised at the refusal/deferral boundary.
final class SentinelLockdownTests: XCTestCase {
    private let signer = OneShotApprovalSigner(key: Data("sentinel-lockdown-test-key-0123456789".utf8))
    /// A path that is configured (so the "configured volumes" branch is taken)
    /// but never mounted (so the resolved target count is zero).
    private let absentVolume = "/Volumes/PopopxSentinelTestAbsent"

    private struct Harness {
        let engines: TenBusinessEngines
        let settings: SettingsStore
        let directory: URL
        var ledgerURL: URL { directory.appendingPathComponent("ledger/lockdown.json") }
        var ledgerRows: [LockdownReceipt] {
            guard let data = try? Data(contentsOf: ledgerURL) else { return [] }
            return NodeJSON.decode([LockdownReceipt].self, from: data) ?? []
        }
    }

    /// All switches off: an accepted trigger touches no pasteboard, no screen,
    /// no display and no volume, but still writes the receipt and arms the
    /// debounce exactly like a real lockdown would.
    private func zeroActionConfig() -> SentinelConfig {
        SentinelConfig(clipboardClear: false, unmountPaths: [absentVolume], lockScreen: false, sleepDisplays: false)
    }

    private func makeHarness(
        enabled: Bool = true,
        allowlisted: Bool = true,
        allowlistProvider: Bool = true,
        sentinel: SentinelConfig? = nil,
        gate: OneShotApprovalGate? = nil
    ) async -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-sentinel-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        var document = NodeSettings()
        document.enginesEnabled[EngineKind.phantomSentinel.rawValue] = enabled
        document.sentinel = sentinel ?? zeroActionConfig()
        _ = await settings.apply(document)
        let allowlist: (@Sendable (String) async -> Bool)?
        if allowlistProvider {
            allowlist = { _ in allowlisted }
        } else {
            allowlist = nil
        }
        let engines = TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            gate: gate,
            pairedDeviceAllowlist: allowlist,
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true)
        )
        return Harness(engines: engines, settings: settings, directory: directory)
    }

    private func lockCommand(
        payload: String = "{}",
        authenticated: Bool = true,
        sender: String = "paired-key"
    ) -> NodeCommand {
        NodeCommand(
            serviceId: "phantom_sentinel",
            action: "🔒",
            payload: payload,
            senderPublicKey: sender,
            authenticated: authenticated
        )
    }

    private func claimPayload(id: String, receipt: String) -> String {
        #"{"approvalId":"\#(id)","approvalReceipt":"\#(receipt)"}"#
    }

    // MARK: - ① Engine switch

    func testDisabledEngineRefusesLockdownFromEveryEntryPoint() async {
        let harness = await makeHarness(enabled: false)

        let viaDevice = await harness.engines.execute(lockCommand())
        XCTAssertFalse(viaDevice.ok)
        XCTAssertEqual(viaDevice.metrics["refusal"]?.stringValue, "engine_disabled")
        XCTAssertEqual(viaDevice.metrics["accepted"]?.boolValue, false)

        // The console drill button and the action-only invoke are the two paths
        // that used to run before the switch was ever read.
        let viaDrill = await harness.engines.invoke(.phantomSentinel, action: "drill", payload: [:])
        XCTAssertEqual(viaDrill.metrics["refusal"]?.stringValue, "engine_disabled")
        let viaConsole = await harness.engines.invoke(.phantomSentinel, action: "lockdown", payload: [:])
        XCTAssertEqual(viaConsole.metrics["refusal"]?.stringValue, "engine_disabled")

        XCTAssertTrue(harness.ledgerRows.isEmpty, "a refusal must not write an audit row")
        let document = await harness.settings.current()
        XCTAssertNil(document.sentinel.lastLockAt, "a refusal must not arm the debounce")
    }

    // MARK: - ② Paired-device whitelist

    func testUnpairedSenderIsRefusedEvenWhenTheCommandClaimsAuthentication() async {
        let harness = await makeHarness(allowlisted: false)
        let result = await harness.engines.execute(lockCommand(sender: "revoked-key"))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.metrics["refusal"]?.stringValue, "unpaired_sender")
        XCTAssertEqual(result.metrics["caller"]?.stringValue, "paired_device")
        XCTAssertTrue(harness.ledgerRows.isEmpty)
        let document = await harness.settings.current()
        XCTAssertNil(document.sentinel.lastLockAt)
    }

    func testUnauthenticatedSenderIsRefusedEvenWhenAllowlisted() async {
        let harness = await makeHarness(allowlisted: true)
        let result = await harness.engines.execute(lockCommand(authenticated: false))
        XCTAssertEqual(result.metrics["refusal"]?.stringValue, "unpaired_sender")
        XCTAssertTrue(harness.ledgerRows.isEmpty)
    }

    func testMissingAllowlistProviderFailsClosed() async {
        let harness = await makeHarness(allowlistProvider: false)
        let result = await harness.engines.execute(lockCommand())
        XCTAssertEqual(result.metrics["refusal"]?.stringValue, "unpaired_sender")
        XCTAssertTrue(harness.ledgerRows.isEmpty)
    }

    // MARK: - ③ Cooldown debounce

    func testRepeatedTriggerInsideCooldownIsDebounced() async throws {
        let harness = await makeHarness()

        let first = await harness.engines.execute(lockCommand())
        XCTAssertEqual(first.metrics["accepted"]?.boolValue, true)
        let armed = await harness.settings.current().sentinel.lastLockAt
        XCTAssertNotNil(armed, "an accepted trigger arms the debounce")
        XCTAssertEqual(harness.ledgerRows.count, 1)
        let row = try XCTUnwrap(harness.ledgerRows.first)
        XCTAssertEqual(row.caller, "paired_device")
        XCTAssertEqual(row.deferredActions, [])

        let second = await harness.engines.execute(lockCommand())
        XCTAssertEqual(second.metrics["refusal"]?.stringValue, "cooldown")
        XCTAssertEqual(second.metrics["cooldownSeconds"]?.intValue, 30)
        XCTAssertGreaterThan(second.metrics["cooldownRemainingMs"]?.intValue ?? 0, 0)
        XCTAssertEqual(harness.ledgerRows.count, 1, "a debounced trigger leaves no receipt")

        // The owner can shorten the window; once it is zero the next press runs.
        _ = await harness.settings.mutate { $0.sentinel.cooldownSeconds = 0 }
        let third = await harness.engines.execute(lockCommand())
        XCTAssertEqual(third.metrics["accepted"]?.boolValue, true)
        XCTAssertEqual(harness.ledgerRows.count, 2)
    }

    func testConsoleButtonIsDebouncedByADeviceTrigger() async {
        let harness = await makeHarness()
        _ = await harness.engines.execute(lockCommand())
        let viaConsole = await harness.engines.invoke(.phantomSentinel, action: "drill", payload: [:])
        XCTAssertEqual(viaConsole.metrics["refusal"]?.stringValue, "cooldown")
        XCTAssertEqual(viaConsole.metrics["caller"]?.stringValue, "local_console")
    }

    // MARK: - ③d Audit sink is a precondition

    func testUnwritableAuditLedgerRefusesTheTriggerBeforeAnyStep() async throws {
        let harness = await makeHarness()
        // A regular file where the ledger directory belongs makes every
        // write under it fail deterministically (createDirectory cannot
        // replace a file with a directory).
        try Data("not a directory".utf8)
            .write(to: harness.directory.appendingPathComponent("ledger"))

        let refused = await harness.engines.execute(lockCommand())
        XCTAssertFalse(refused.ok, "a lockdown that cannot be recorded must not run")
        XCTAssertEqual(refused.metrics["refusal"]?.stringValue, "audit_unavailable")
        XCTAssertEqual(refused.metrics["accepted"]?.boolValue, false)

        let document = await harness.settings.current()
        XCTAssertNil(document.sentinel.lastLockAt, "an audit refusal must not arm the debounce")
        XCTAssertTrue(harness.ledgerRows.isEmpty)
    }

    // MARK: - Irreversible steps need the owner's receipt

    func testIrreversibleStepsExecuteZeroTimesWithoutApproval() async throws {
        let gate = OneShotApprovalGate(signer: signer)
        let sentinel = SentinelConfig(
            clipboardClear: true,
            unmountPaths: [absentVolume],
            lockScreen: false,
            sleepDisplays: false
        )
        let harness = await makeHarness(sentinel: sentinel, gate: gate)

        let result = await harness.engines.execute(lockCommand())
        XCTAssertEqual(result.metrics["accepted"]?.boolValue, true)
        XCTAssertEqual(result.metrics["approvalRequired"]?.boolValue, true)
        XCTAssertEqual(result.metrics["deferredActions"]?.intValue, 1)
        XCTAssertEqual(result.metrics["clipboardCleared"]?.boolValue, false,
                       "the clipboard must not be touched without the owner's receipt")
        XCTAssertEqual(result.metrics["unmounted"]?.intValue, 0)

        let row = try XCTUnwrap(harness.ledgerRows.last)
        XCTAssertEqual(row.deferredActions, ["clear_clipboard"])
        XCTAssertFalse(row.clipboardCleared)
        XCTAssertNil(row.approvalID)
        XCTAssertEqual(row.emergencyShortcut, false)

        let pending = await gate.pending()
        XCTAssertEqual(pending.map(\.kind), ["sentinel.lockdown"])
        XCTAssertEqual(pending.first?.target, "clear_clipboard")
    }

    func testMissingGateStillDefersAndReportsWhy() async throws {
        let sentinel = SentinelConfig(
            clipboardClear: true,
            unmountPaths: [absentVolume],
            lockScreen: false,
            sleepDisplays: false
        )
        let harness = await makeHarness(sentinel: sentinel, gate: nil)

        let result = await harness.engines.execute(lockCommand())
        XCTAssertEqual(result.metrics["accepted"]?.boolValue, true)
        XCTAssertEqual(result.metrics["approvalRequired"]?.boolValue, true)
        XCTAssertEqual(result.metrics["clipboardCleared"]?.boolValue, false)
        XCTAssertNotNil(result.metrics["approvalError"]?.stringValue)
        let row = try XCTUnwrap(harness.ledgerRows.last)
        XCTAssertEqual(row.deferredActions, ["clear_clipboard"])
        XCTAssertFalse(row.clipboardCleared)
    }

    func testUnapprovedClaimIsRefusedAndNothingRuns() async throws {
        let gate = OneShotApprovalGate(signer: signer)
        let sentinel = SentinelConfig(
            clipboardClear: true,
            unmountPaths: [absentVolume],
            lockScreen: false,
            sleepDisplays: false
        )
        let harness = await makeHarness(sentinel: sentinel, gate: gate)
        _ = await harness.engines.execute(lockCommand())
        let pending = await gate.pending()
        let card = try XCTUnwrap(pending.first)

        // Never approved on the phone: presenting the id alone is not consent.
        let result = await harness.engines.execute(lockCommand(payload: claimPayload(id: card.id, receipt: "forged")))
        XCTAssertEqual(result.metrics["refusal"]?.stringValue, "approval_invalid")
        XCTAssertEqual(result.metrics["accepted"]?.boolValue, false)
        XCTAssertEqual(harness.ledgerRows.count, 1, "a refused redemption leaves no receipt")
    }

    func testForgedReceiptOnAnApprovedCardIsRefusedBeforeAnyStep() async throws {
        let gate = OneShotApprovalGate(signer: signer)
        let sentinel = SentinelConfig(
            clipboardClear: true,
            unmountPaths: [absentVolume],
            lockScreen: false,
            sleepDisplays: false
        )
        let harness = await makeHarness(sentinel: sentinel, gate: gate)
        _ = await harness.engines.execute(lockCommand())
        let pending = await gate.pending()
        let card = try XCTUnwrap(pending.first)
        let genuineReceipt = await gate.receipt(id: card.id)
        let genuine = try XCTUnwrap(genuineReceipt)
        _ = try await gate.decide(id: card.id, verb: "approve", receipt: genuine)

        let result = await harness.engines.execute(
            lockCommand(payload: claimPayload(id: card.id, receipt: "AAAABBBBCCCCDDDDEEEEFFFFGGGGHHHH"))
        )
        XCTAssertEqual(result.metrics["refusal"]?.stringValue, "approval_invalid")
        XCTAssertEqual(result.metrics["accepted"]?.boolValue, false)
        XCTAssertEqual(harness.ledgerRows.count, 1)
    }

    func testEditingConfigAfterApprovalInvalidatesTheReceipt() async throws {
        let gate = OneShotApprovalGate(signer: signer)
        let sentinel = SentinelConfig(
            clipboardClear: true,
            unmountPaths: ["/Volumes/PopopxSentinelTestAbsentA"],
            lockScreen: false,
            sleepDisplays: false
        )
        let harness = await makeHarness(sentinel: sentinel, gate: gate)
        _ = await harness.engines.execute(lockCommand())
        let pending = await gate.pending()
        let card = try XCTUnwrap(pending.first)
        let genuineReceipt = await gate.receipt(id: card.id)
        let genuine = try XCTUnwrap(genuineReceipt)
        _ = try await gate.decide(id: card.id, verb: "approve", receipt: genuine)

        // The digest binds the configured unmount paths, so an edit after the
        // card was shown must invalidate the approval rather than execute it.
        _ = await harness.settings.mutate {
            $0.sentinel.unmountPaths = ["/Volumes/PopopxSentinelTestAbsentB"]
        }
        let result = await harness.engines.execute(
            lockCommand(payload: claimPayload(id: card.id, receipt: genuine))
        )
        XCTAssertEqual(result.metrics["refusal"]?.stringValue, "approval_invalid")
        XCTAssertEqual(harness.ledgerRows.count, 1)
    }

    func testClaimWithoutAnAssembledGateIsRefused() async {
        let sentinel = SentinelConfig(
            clipboardClear: true,
            unmountPaths: [absentVolume],
            lockScreen: false,
            sleepDisplays: false
        )
        let harness = await makeHarness(sentinel: sentinel, gate: nil)
        _ = await harness.engines.execute(lockCommand())
        let result = await harness.engines.execute(
            lockCommand(payload: claimPayload(id: "approval-id", receipt: "approval-receipt"))
        )
        XCTAssertEqual(result.metrics["refusal"]?.stringValue, "approval_unavailable")
        XCTAssertEqual(result.metrics["accepted"]?.boolValue, false)
        XCTAssertEqual(harness.ledgerRows.count, 1)
    }

    // MARK: - Status posture

    func testStatusReportsGatingPostureWithoutSideEffects() async {
        let gate = OneShotApprovalGate(signer: signer)
        let sentinel = SentinelConfig(
            clipboardClear: true,
            unmountPaths: [],
            lockScreen: true,
            sleepDisplays: true
        )
        let harness = await makeHarness(sentinel: sentinel, gate: gate)
        let status = await harness.engines.invoke(.phantomSentinel, action: "status", payload: [:])
        XCTAssertTrue(status.ok)
        XCTAssertEqual(status.metrics["cooldownSeconds"]?.intValue, 30)
        XCTAssertEqual(status.metrics["cooldownRemainingSeconds"]?.intValue, 0)
        XCTAssertEqual(status.metrics["emergencyLocalShortcut"]?.boolValue, false)
        XCTAssertEqual(status.metrics["approvalGateAttached"]?.boolValue, true)
        XCTAssertEqual(status.metrics["irreversibleRequiresApproval"]?.boolValue, true)
        XCTAssertTrue(harness.ledgerRows.isEmpty, "status never writes a receipt")
    }

    // MARK: - Pure policy

    func testPreflightOrderIsEngineThenAllowlistThenCooldown() {
        XCTAssertEqual(
            SentinelLockdownPolicy.preflight(
                engineEnabled: false, caller: .pairedDevice, authenticated: false,
                allowlisted: false, cooldownRemainingSeconds: 20, approvalPresented: false
            ),
            .engineDisabled,
            "the switch is checked before anything else"
        )
        XCTAssertEqual(
            SentinelLockdownPolicy.preflight(
                engineEnabled: true, caller: .pairedDevice, authenticated: false,
                allowlisted: false, cooldownRemainingSeconds: 20, approvalPresented: false
            ),
            .unpairedSender,
            "the whitelist is checked before the debounce"
        )
        XCTAssertEqual(
            SentinelLockdownPolicy.preflight(
                engineEnabled: true, caller: .pairedDevice, authenticated: true,
                allowlisted: true, cooldownRemainingSeconds: 20, approvalPresented: false
            ),
            .cooldown(remainingSeconds: 20)
        )
        XCTAssertNil(
            SentinelLockdownPolicy.preflight(
                engineEnabled: true, caller: .pairedDevice, authenticated: true,
                allowlisted: true, cooldownRemainingSeconds: 20, approvalPresented: true
            ),
            "redeeming the owner's approval is consent, not a stray trigger"
        )
        XCTAssertNil(
            SentinelLockdownPolicy.preflight(
                engineEnabled: true, caller: .localConsole, authenticated: false,
                allowlisted: false, cooldownRemainingSeconds: 0, approvalPresented: false
            ),
            "the console principal has no device key; its switch and debounce still apply"
        )
    }

    func testRiskTieredPlanSplitsReversibleFromIrreversible() {
        let unapproved = SentinelLockdownPolicy.plan(
            clipboardClear: true, unmountTargetCount: 2, lockScreen: true,
            sleepDisplays: true, emergencyShortcut: false, approvalAuthorized: false
        )
        XCTAssertEqual(unapproved.execute, [.lockScreen, .sleepDisplay])
        XCTAssertEqual(unapproved.deferred, [.clearClipboard, .unmountVolume])
        XCTAssertTrue(unapproved.needsApproval)
        XCTAssertFalse(unapproved.executesIrreversible)

        let approved = SentinelLockdownPolicy.plan(
            clipboardClear: true, unmountTargetCount: 2, lockScreen: true,
            sleepDisplays: true, emergencyShortcut: false, approvalAuthorized: true
        )
        XCTAssertEqual(approved.execute, [.clearClipboard, .unmountVolume, .lockScreen, .sleepDisplay])
        XCTAssertFalse(approved.needsApproval)
        XCTAssertTrue(approved.executesIrreversible)

        let emergency = SentinelLockdownPolicy.plan(
            clipboardClear: true, unmountTargetCount: 0, lockScreen: false,
            sleepDisplays: false, emergencyShortcut: true, approvalAuthorized: false
        )
        XCTAssertEqual(emergency.execute, [.clearClipboard])
        XCTAssertTrue(emergency.deferred.isEmpty)
        XCTAssertFalse(emergency.needsApproval)
    }

    func testApprovalTargetAndDigestBindTheConfiguredSteps() {
        XCTAssertEqual(
            SentinelLockdownApproval.target([.unmountVolume, .lockScreen, .clearClipboard]),
            "clear_clipboard,unmount_volume"
        )
        XCTAssertEqual(SentinelLockdownApproval.target([.lockScreen]), "none")

        let baseline = SentinelLockdownApproval.digest(
            actions: [.unmountVolume, .clearClipboard],
            configuredUnmountPaths: ["/Volumes/B", "/Volumes/A"]
        )
        let reordered = SentinelLockdownApproval.digest(
            actions: [.clearClipboard, .unmountVolume],
            configuredUnmountPaths: ["/Volumes/A", "/Volumes/B"]
        )
        XCTAssertEqual(baseline, reordered, "action and path order must not change the digest")
        let edited = SentinelLockdownApproval.digest(
            actions: [.unmountVolume, .clearClipboard],
            configuredUnmountPaths: ["/Volumes/A", "/Volumes/C"]
        )
        XCTAssertNotEqual(baseline, edited, "a config edit must invalidate the receipt")
    }

    func testLegacySentinelConfigDecodesWithSafeGateDefaults() throws {
        let legacy = Data(#"""
        {"clipboardClear":true,"unmountPaths":["/Volumes/X"],"lockScreen":true,
         "sleepDisplays":false,"webhookURL":"","webhookSecret":"","triggerPhrases":["🔒"]}
        """#.utf8)
        let config = try XCTUnwrap(NodeJSON.decode(SentinelConfig.self, from: legacy))
        XCTAssertEqual(config.cooldownSeconds, SentinelConfig.defaultCooldownSeconds)
        XCTAssertEqual(config.cooldownSeconds, 30)
        XCTAssertFalse(config.emergencyLocalShortcut)
        XCTAssertNil(config.lastLockAt)

        XCTAssertEqual(SentinelConfig(cooldownSeconds: 10_000).cooldownSeconds, SentinelConfig.maximumCooldownSeconds)
        XCTAssertEqual(SentinelConfig(cooldownSeconds: -5).cooldownSeconds, 0)
    }

    func testOlderLockdownReceiptsStillDecode() throws {
        let legacy = Data(#"""
        {"trigger":"🔒","clipboardCleared":true,"unmounted":[],"mountFailures":[],
         "screenLocked":true,"displaysSlept":false,"elapsedMs":12,"modelInvolved":false,
         "triggeredAt":"2026-11-30T00:00:00Z"}
        """#.utf8)
        let row = try XCTUnwrap(NodeJSON.decode(LockdownReceipt.self, from: legacy))
        XCTAssertNil(row.caller)
        XCTAssertNil(row.deferredActions)
        XCTAssertNil(row.approvalID)
        XCTAssertNil(row.emergencyShortcut)
    }

    func testApprovalClaimNeedsBothFieldsAndIsLengthBounded() {
        XCTAssertNotNil(SentinelApprovalClaim(payload: .object([
            "approvalId": .string("id-1"),
            "approvalReceipt": .string("receipt-1")
        ])))
        XCTAssertNil(SentinelApprovalClaim(payload: .object(["approvalId": .string("id-1")])))
        XCTAssertNil(SentinelApprovalClaim(payload: .object([
            "approvalId": .string("   "),
            "approvalReceipt": .string("receipt-1")
        ])))
        XCTAssertNil(SentinelApprovalClaim(payload: .string("not-an-object")))

        let long = String(repeating: "x", count: 400)
        let bounded = SentinelApprovalClaim(payload: .object([
            "approvalId": .string(long),
            "approvalReceipt": .string(long)
        ]))
        XCTAssertEqual(bounded?.id.count, 128)
        XCTAssertEqual(bounded?.receipt.count, 256)
    }
}
