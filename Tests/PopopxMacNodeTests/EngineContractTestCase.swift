import XCTest
@testable import PopopxMacNode

/// P1-01: one test suite per engine, living next to the engine's own source
/// split. The brief requires each engine to carry its own entry, configuration,
/// error vocabulary, capability description and test; this base holds the
/// harness and the assertions every engine must satisfy, and each
/// `<Engine>EngineContractTests` file adds that engine's own error samples so a
/// change inside one vocabulary cannot hide behind a shared table.
class EngineContractTestCase: XCTestCase {
    struct Harness {
        let engines: TenBusinessEngines
        let settings: SettingsStore
    }

    func makeEngines(disable: Set<EngineKind> = []) async -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-engine-contract-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        var document = NodeSettings()
        for kind in EngineKind.allCases {
            document.enginesEnabled[kind.rawValue] = !disable.contains(kind)
        }
        _ = await settings.apply(document)
        let engines = TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            gate: nil,
            pairedDeviceAllowlist: nil,
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true)
        )
        return Harness(engines: engines, settings: settings)
    }

    /// The per-engine contract: independent entry (canonical id and every wire
    /// alias), an advertised capability description, an independent durable
    /// switch, and the shared funnel's typed refusals. Nothing here executes a
    /// live action — the one call runs while the engine is switched off, where
    /// the funnel refuses before routing.
    func assertEngineContract(
        kind: EngineKind,
        aliases: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let harness = await makeEngines()

        // 独立入口: every accepted spelling resolves to this engine.
        for spelling in [kind.rawValue] + aliases {
            let identity = await harness.engines.engineHandle(spelling)?.identity()
            XCTAssertEqual(identity?.id, kind.rawValue, "\(spelling) must resolve to \(kind.rawValue)", file: file, line: line)
        }

        // 独立能力描述: the catalog advertises this engine's actions.
        let capabilities = EngineCapabilityCatalog.capabilities(for: kind)
        XCTAssertFalse(capabilities.isEmpty, "\(kind.rawValue) advertises no capability", file: file, line: line)
        let representative = capabilities.first { !$0.destructive && !$0.requiresOwnerApproval } ?? capabilities[0]

        let maybeHandle = await harness.engines.engineHandle(kind.rawValue)
        let handle = try XCTUnwrap(maybeHandle, "\(kind.rawValue) has no handle", file: file, line: line)

        // Alias folding is projected by validate before anything runs.
        let aliasSpelling = representative.aliases.first ?? representative.action
        let projected = await handle.validate(action: aliasSpelling, payload: [:])
        XCTAssertEqual(projected.canonicalAction, representative.action,
                       "\(aliasSpelling) must fold onto \(representative.action)", file: file, line: line)

        // 独立配置: the switch flips only this engine and persists.
        _ = try await handle.configure(EngineConfiguration(enabled: false))
        var saved = await harness.settings.current()
        XCTAssertEqual(saved.enginesEnabled[kind.rawValue], false, file: file, line: line)
        for other in EngineKind.allCases where other != kind {
            XCTAssertEqual(saved.enginesEnabled[other.rawValue], true,
                           "switching \(kind.rawValue) off must not touch \(other.rawValue)", file: file, line: line)
        }

        // Typed refusal while off: the funnel refuses before routing.
        let refused = await handle.execute(action: representative.action, payload: [:])
        XCTAssertFalse(refused.ok, "a disabled engine must refuse, not run", file: file, line: line)
        XCTAssertEqual(refused.metrics["errorCategory"], JSONValue.string(NodeErrorCategory.permission.rawValue),
                       "a disabled engine is a permission refusal", file: file, line: line)

        _ = try await handle.configure(EngineConfiguration(enabled: true))
        saved = await harness.settings.current()
        XCTAssertEqual(saved.enginesEnabled[kind.rawValue], true, file: file, line: line)
        let reenabled = await handle.validate(action: representative.action, payload: [:])
        XCTAssertNotEqual(reenabled.verdict, .engineDisabled, "the switch must be projectable in both directions", file: file, line: line)
    }
}
