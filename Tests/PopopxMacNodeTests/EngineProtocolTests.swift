import XCTest
@testable import PopopxMacNode

/// P1-02: the unified engine interface. The protocol is only worth having if
/// these hold: every engine is reachable through it, the advertised
/// capabilities are the ones `dispatch` really routes, validation projects
/// without side effects, retirement is handle-local, and a configuration that
/// cannot be persisted is refused loudly instead of being swallowed.
///
/// The capability catalog is hand-written; `testCatalogMatchesTheDispatchSwitch`
/// parses `TenBusinessEngines.swift` itself and fails on any drift, so the
/// table cannot describe routing the node does not perform.
final class EngineProtocolTests: XCTestCase {
    // MARK: - Harness

    private struct Harness {
        let engines: TenBusinessEngines
        let settings: SettingsStore
        let directory: URL
    }

    private func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-engine-protocol-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func makeHarness(disable: Set<EngineKind> = []) async -> Harness {
        let directory = temporaryDirectory()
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
        return Harness(engines: engines, settings: settings, directory: directory)
    }

    // MARK: - Discovery

    func testHandlesResolveByIdAndAlias() async {
        let harness = await makeHarness()
        let handles = await harness.engines.engineHandles()
        XCTAssertEqual(handles.count, EngineKind.displayOrder.count)

        var seen: Set<String> = []
        for handle in handles {
            let engine: any NodeEngine = handle
            let identity = await engine.identity()
            XCTAssertTrue(seen.insert(identity.id).inserted, "duplicate handle id \(identity.id)")
            XCTAssertEqual(identity.version, NodeVersion.current.semanticString)
            XCTAssertFalse(identity.name.isEmpty)
            let capabilities = await engine.capabilities()
            XCTAssertFalse(capabilities.isEmpty)
        }
        XCTAssertEqual(seen, Set(EngineKind.allCases.map(\.rawValue)))

        let warroom = await harness.engines.engineHandle("warroom")?.identity()
        XCTAssertEqual(warroom?.id, EngineKind.zeroTrustWarroom.rawValue)
        let timeLock = await harness.engines.engineHandle("time-lock")?.identity()
        XCTAssertEqual(timeLock?.id, EngineKind.chronoArk.rawValue)
        let unknown = await harness.engines.engineHandle("no_such_engine")
        XCTAssertNil(unknown)
    }

    func testEveryCatalogEntryIsWellFormed() {
        for kind in EngineKind.allCases {
            let capabilities = EngineCapabilityCatalog.capabilities(for: kind)
            XCTAssertFalse(capabilities.isEmpty, "\(kind.rawValue) advertises no capability")
            let canonicals = capabilities.map(\.action)
            XCTAssertEqual(Set(canonicals).count, canonicals.count, "\(kind.rawValue): duplicate canonical action")
            XCTAssertFalse(canonicals.contains(""), "an empty action is a wire error, never a capability")
            let spellings = capabilities.flatMap(\.spellings)
            XCTAssertEqual(
                Set(spellings).count,
                spellings.count,
                "\(kind.rawValue): one spelling is bound to two actions"
            )
        }
        XCTAssertEqual(EngineCapabilityCatalog.spec.count, EngineKind.allCases.count)
        XCTAssertTrue(EngineCapabilityCatalog.identity(for: .phantomSentinel).deterministic)
        XCTAssertFalse(EngineCapabilityCatalog.identity(for: .shadowCos).deterministic)
    }

    func testCatalogMatchesTheDispatchSwitch() throws {
        let routed = try parseDispatch()
        XCTAssertEqual(routed.count, EngineKind.allCases.count, "dispatch must describe every engine")
        for kind in EngineKind.allCases {
            guard let arms = routed[kind.rawValue] else {
                XCTFail("\(kind.rawValue) has no dispatch arm")
                continue
            }
            let catalog = EngineCapabilityCatalog.capabilities(for: kind)
            XCTAssertEqual(
                Set(arms.keys),
                Set(catalog.map(\.action)),
                "\(kind.rawValue): canonical action set drifted from dispatch"
            )
            for capability in catalog {
                var expected = arms[capability.action] ?? []
                if kind == .phantomSentinel, capability.action == "lockdown" {
                    // `drill` is intercepted by `isSentinelLockdown` before the
                    // switch and therefore never appears in a case arm.
                    expected.insert("drill")
                }
                XCTAssertEqual(
                    Set(capability.spellings),
                    expected,
                    "\(kind.rawValue)::\(capability.action): spellings drifted from dispatch"
                )
            }
        }
    }

    // MARK: - Validate

    func testValidateProjectsWithoutRunningAnything() async {
        let harness = await makeHarness()
        guard let ark = await harness.engines.engineHandle("ark") else {
            return XCTFail("chrono_ark handle is missing")
        }
        let engine: any NodeEngine = ark

        let alias = await engine.validate(action: " Vaults ", payload: [:])
        XCTAssertEqual(alias.verdict, .ready)
        XCTAssertEqual(alias.canonicalAction, "list")

        let unknown = await engine.validate(action: "definitely_not_an_action", payload: [:])
        XCTAssertEqual(unknown.verdict, .refused)
        XCTAssertNil(unknown.canonicalAction)
        XCTAssertTrue(unknown.reasons.contains { $0.contains("known actions") })

        let bulky = await engine.validate(
            action: "list",
            payload: ["note": .string(String(repeating: "x", count: 2_000))]
        )
        XCTAssertEqual(bulky.verdict, .refused)
        XCTAssertTrue(bulky.reasons.contains { $0.contains("wire budget") })

        let nonFinite = await engine.validate(action: "list", payload: ["ratio": .double(.infinity)])
        XCTAssertEqual(nonFinite.verdict, .refused)
        XCTAssertTrue(nonFinite.reasons.contains { $0.contains("JSON-encodable") })

        guard let sentinel = await harness.engines.engineHandle("sentinel") else {
            return XCTFail("phantom_sentinel handle is missing")
        }
        let lockdown = await sentinel.validate(action: "🔒", payload: [:])
        XCTAssertEqual(lockdown.verdict, .requiresOwnerApproval)
        XCTAssertEqual(lockdown.canonicalAction, "lockdown")

        // Validation is a projection: it must not have produced a single run.
        let health = await ark.healthCheck()
        XCTAssertEqual(health.runs, 0, "validate must not execute the engine")
    }

    func testValidateReportsADisabledEngine() async {
        let harness = await makeHarness(disable: [.chronoArk])
        guard let ark = await harness.engines.engineHandle("chrono_ark") else {
            return XCTFail("chrono_ark handle is missing")
        }
        let report = await ark.validate(action: "list", payload: [:])
        XCTAssertEqual(report.verdict, .engineDisabled)
        XCTAssertEqual(report.canonicalAction, "list")
        XCTAssertTrue(report.reasons.contains { $0.contains("switch is off") })
    }

    // MARK: - Execute

    func testExecuteDelegatesToTheNodeEntryPoint() async {
        let harness = await makeHarness()
        guard let ark = await harness.engines.engineHandle("chrono_ark") else {
            return XCTFail("chrono_ark handle is missing")
        }
        let engine: any NodeEngine = ark
        let listed = await engine.execute(action: "vaults", payload: [:])
        XCTAssertTrue(listed.ok, "alias spelling must route like the canonical one")
        XCTAssertEqual(listed.engine, .chronoArk)
        XCTAssertNil(listed.commandID)

        let refused = await engine.execute(action: "explode", payload: [:])
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.metrics["unknownAction"], .bool(true))

        let disabledHarness = await makeHarness(disable: [.creatorPaywallHub])
        guard let paywall = await disabledHarness.engines.engineHandle("paywall") else {
            return XCTFail("creator_paywall_hub handle is missing")
        }
        let off = await paywall.execute(action: "status", payload: [:])
        XCTAssertFalse(off.ok)
        XCTAssertEqual(off.metrics["engineDisabled"], .bool(true))
    }

    // MARK: - Retirement

    func testShutdownRetiresOnlyTheHandle() async throws {
        let harness = await makeHarness()
        guard let first = await harness.engines.engineHandle("ark"),
              let second = await harness.engines.engineHandle("ark") else {
            return XCTFail("chrono_ark handles are missing")
        }
        await first.shutdown()

        let retired = await first.execute(action: "list", payload: [:])
        XCTAssertFalse(retired.ok)
        XCTAssertEqual(retired.metrics["retired"], .bool(true))

        let validation = await first.validate(action: "list", payload: [:])
        XCTAssertEqual(validation.verdict, .refused)
        XCTAssertEqual(validation.reasons, ["handle is retired"])

        let health = await first.healthCheck()
        XCTAssertEqual(health.state, "retired")
        let cancelled = await first.cancel(executionID: UUID())
        XCTAssertEqual(cancelled, .retired)

        do {
            _ = try await first.configure(EngineConfiguration(enabled: true))
            XCTFail("a retired handle must refuse configure")
        } catch {
            XCTAssertEqual((error as? NodeStructuredError)?.category, .nonRetryable)
        }

        await first.shutdown() // idempotent
        let stillWorks = await second.execute(action: "list", payload: [:])
        XCTAssertTrue(stillWorks.ok, "retiring one handle must not disable the engine for other callers")
        let liveCancel = await second.cancel(executionID: UUID())
        XCTAssertEqual(liveCancel, .notInFlight, "an execution id the handle never accepted is not in flight")
    }

    // MARK: - Configure

    func testConfigurePersistsTheEngineSwitch() async throws {
        let harness = await makeHarness(disable: [.chronoArk])
        guard let ark = await harness.engines.engineHandle("chrono_ark") else {
            return XCTFail("chrono_ark handle is missing")
        }
        let before = await harness.settings.current()
        XCTAssertFalse(before.isEnabled(.chronoArk))

        let on = try await ark.configure(EngineConfiguration(enabled: true))
        XCTAssertTrue(on.enabled)
        XCTAssertGreaterThan(on.settingsRevision, before.revision)
        let document = await harness.settings.current()
        XCTAssertTrue(document.isEnabled(.chronoArk))
        let runtime = await harness.engines.runtime(for: .chronoArk)
        XCTAssertEqual(runtime?.enabled, true)

        let off = try await ark.configure(EngineConfiguration(enabled: false))
        XCTAssertFalse(off.enabled)
        let closed = await harness.settings.current()
        XCTAssertFalse(closed.isEnabled(.chronoArk))
    }

    func testConfigureRefusesAReadOnlyDocument() async {
        let directory = temporaryDirectory()
        let settingsURL = directory.appendingPathComponent("settings.json")
        let original = Data(#"{"schema_version":99,"enginesEnabled":{"chrono_ark":false}}"#.utf8)
        try? original.write(to: settingsURL)

        let settings = SettingsStore(fileURL: settingsURL)
        _ = await settings.current() // triggers the load that marks the document read-only
        let readOnly = await settings.readOnly
        XCTAssertTrue(readOnly, "a future schema must load read-only")

        let engines = TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            gate: nil,
            pairedDeviceAllowlist: nil,
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true)
        )
        guard let ark = await engines.engineHandle("chrono_ark") else {
            return XCTFail("chrono_ark handle is missing")
        }
        do {
            _ = try await ark.configure(EngineConfiguration(enabled: true))
            XCTFail("a read-only settings document must refuse the switch")
        } catch {
            guard case PersistenceError.readOnly = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual((error as? NodeStructuredError)?.category, .nonRetryable)
        }
        let bytes = try? Data(contentsOf: settingsURL)
        XCTAssertEqual(bytes, original, "a refused configure must not rewrite the document")
    }

    // MARK: - Health

    func testHealthCheckReusesTheEngineHealthProjection() async {
        let harness = await makeHarness(disable: [.edgeComputeMesh])
        guard let mesh = await harness.engines.engineHandle("edge_compute_mesh"),
              let ark = await harness.engines.engineHandle("chrono_ark") else {
            return XCTFail("handles are missing")
        }

        let off = await mesh.healthCheck()
        XCTAssertEqual(off.state, "off")
        XCTAssertFalse(off.enabled)
        XCTAssertEqual(off.runs, 0)

        let before = await ark.healthCheck()
        XCTAssertEqual(before.state, "idle")
        XCTAssertEqual(before.runs, 0)

        let run = await ark.execute(action: "list", payload: [:])
        XCTAssertTrue(run.ok)
        let after = await ark.healthCheck()
        XCTAssertEqual(after.runs, 1)
        XCTAssertFalse(after.busy)
        XCTAssertEqual(after.successRate, 1.0)
        XCTAssertNotNil(after.lastRunAt)
    }

    // MARK: - Dispatch parser

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/PopopxMacNodeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repository root
    }

    private enum ParseFailure: Error {
        case message(String)
    }

    private static let caseNames: [String: String] = [
        "shadowCos": EngineKind.shadowCos.rawValue,
        "zeroTrustWarroom": EngineKind.zeroTrustWarroom.rawValue,
        "zerotraceStudio": EngineKind.zerotraceStudio.rawValue,
        "soloAutopilot": EngineKind.soloAutopilot.rawValue,
        "edgeComputeMesh": EngineKind.edgeComputeMesh.rawValue,
        "morningTv": EngineKind.morningTv.rawValue,
        "phantomSentinel": EngineKind.phantomSentinel.rawValue,
        "chronoArk": EngineKind.chronoArk.rawValue,
        "healthSentinel": EngineKind.healthSentinel.rawValue,
        "creatorPaywallHub": EngineKind.creatorPaywallHub.rawValue
    ]

    /// engine id → canonical action → the exact spellings its `case` arm binds,
    /// the empty spelling excluded. Mirrors the shape the bridge contract test
    /// already grades, so the two gates agree on what "routable" means.
    private func parseDispatch() throws -> [String: [String: Set<String>]] {
        let source = repoRoot.appendingPathComponent("Sources/PopopxMacNode/Engines/TenBusinessEngines.swift")
        let lines = (try String(contentsOf: source, encoding: .utf8)).components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix("    private func dispatch(") }) else {
            throw ParseFailure.message("dispatch(_ kind: EngineKind …) is gone from TenBusinessEngines.swift")
        }
        var end = start + 1
        while end < lines.count, lines[end] != "    }" { end += 1 }
        guard end < lines.count else {
            throw ParseFailure.message("dispatch(…) never closes")
        }

        var declared: [String: [String]] = [:]
        var arms: [String: [Set<String>]] = [:]
        var engine: String?
        var index = start + 1
        while index < end {
            let line = lines[index]
            if line.hasPrefix("        case ") {
                if let name = Self.firstCapture(in: line, pattern: #"case \.([A-Za-z][A-Za-z0-9_]*)"#) {
                    guard let id = Self.caseNames[name] else {
                        throw ParseFailure.message("dispatch: \(name) is not an EngineKind case")
                    }
                    engine = id
                } else if let raw = Self.firstCapture(in: line, pattern: #"case "([a-z_]+)""#),
                          EngineKind(rawValue: raw) != nil {
                    engine = raw
                } else {
                    throw ParseFailure.message("dispatch: cannot read a service out of \(line)")
                }
                index += 1
                continue
            }
            if line.hasPrefix("            case \"") {
                guard let engine else {
                    throw ParseFailure.message("an action arm appears before any service case")
                }
                var chunk = line.trimmingCharacters(in: .whitespaces)
                var cursor = index + 1
                while !chunk.hasSuffix(":") {
                    guard cursor < end else {
                        throw ParseFailure.message("\(engine): an arm runs past the end of dispatch")
                    }
                    chunk += " " + lines[cursor].trimmingCharacters(in: .whitespaces)
                    cursor += 1
                }
                var spellings = Set(Self.quoted(in: chunk))
                spellings.remove("")
                arms[engine, default: []].append(spellings)
                index = cursor
                continue
            }
            if line.hasPrefix("                return unsupported(") {
                guard let engine else {
                    throw ParseFailure.message("an unsupported() list appears before any service case")
                }
                let names = Self.quoted(in: line)
                guard !names.isEmpty else {
                    throw ParseFailure.message("\(engine): its unsupported() list names no action")
                }
                declared[engine] = names
                index += 1
                continue
            }
            index += 1
        }

        var routed: [String: [String: Set<String>]] = [:]
        for (id, spellingsOfEngine) in arms {
            guard let vocabulary = declared[id] else {
                throw ParseFailure.message("\(id): no unsupported() list to name its actions")
            }
            let known = Set(vocabulary)
            var table: [String: Set<String>] = [:]
            for spellings in spellingsOfEngine {
                let matches = known.intersection(spellings)
                guard matches.count == 1, let canonical = matches.first else {
                    throw ParseFailure.message(
                        "\(id): the arm \(spellings.sorted()) binds to \(matches.sorted()) — one arm, one action"
                    )
                }
                table[canonical] = spellings
            }
            let seen = Set(table.keys)
            guard seen == known else {
                throw ParseFailure.message("\(id): arms cover \(seen.sorted()), vocabularies promise \(known.sorted())")
            }
            routed[id] = table
        }
        return routed
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let capture = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[capture])
    }

    private static func quoted(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #""([^"]*)""#) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let capture = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[capture])
        }
    }
}
