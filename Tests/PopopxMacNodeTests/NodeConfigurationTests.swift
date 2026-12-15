import XCTest
@testable import PopopxMacNode

/// P1-06 configuration management: the scope taxonomy must cover every key the
/// encoder writes, validation must refuse tampered documents, and an export must
/// never carry the webhook signing secret.
final class NodeConfigurationTests: XCTestCase {
    private func fullyPopulatedSettings() -> NodeSettings {
        var settings = NodeSettings()
        settings.lightweight = false
        settings.wizardCompletedAt = Date(timeIntervalSince1970: 1_800_000_000)
        settings.privacyBridges = PrivacyBridgeConfig.disabled
        settings.hubBridges = HubConfig.disabled
        settings.updates = UpdateConfig.disabled
        settings.discover = DiscoverConfig.disabled
        settings.godsEye = GodsEyeViewConfig()
        settings.assistant = AssistantConfig.disabled
        settings.compute = ComputeConfig.disabled
        settings.delistd = DelistdConfig.disabled
        settings.cctvql = CctvQLConfig.disabled
        settings.externalIM = ExternalIMConfig.disabled
        settings.videoChannelDeliveryMode = .dualHybrid
        settings.directChannelEnabled = true
        return settings
    }

    private func exportEnvelope(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Taxonomy

    func testScopeMapCoversEveryEncodedKeyAndNamesNoStaleKey() throws {
        let settings = fullyPopulatedSettings()
        let encoded = try XCTUnwrap(NodeJSON.encodePretty(settings))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(
            Set(object.keys), Set(NodeConfiguration.scopes.keys),
            "every key the encoder writes needs a scope, and every scope needs a key"
        )
        XCTAssertEqual(Set(NodeConfiguration.scopes.values), Set(ConfigScope.allCases),
                     "all five scopes must actually be used")
    }

    // MARK: Validation

    func testDefaultsProduceNoIssues() {
        let report = NodeConfiguration.validate(fullyPopulatedSettings())
        XCTAssertEqual(report.issues, [], "a default document must validate cleanly")
        XCTAssertTrue(report.isValid)
    }

    func testTamperedDocumentIsRefusedWithPerKeyErrors() {
        var settings = NodeSettings()
        settings.nodeName = "   "
        settings.mesh.maxMemoryGB = 2
        settings.mesh.maxConcurrentJobs = 0
        settings.mesh.minFreeDiskGB = 1
        var window = TimeWindow(startHour: 1, endHour: 7, weekdays: [2])
        window.startHour = 30
        window.weekdays = [0, 9]
        settings.mesh.idleWindows = [window]
        settings.sentinel.webhookURL = "file:///etc/passwd"
        settings.sentinel.unmountPaths = ["relative/path"]
        settings.godsEye = GodsEyeViewConfig()
        settings.godsEye?.port = 0
        settings.cctvql = CctvQLConfig()
        settings.cctvql?.approvalRequired = false
        settings.cctvql?.cameras = (0...40).map { "cam-\($0)" }
        settings.externalIM = ExternalIMConfig(approvalRequired: false)

        let report = NodeConfiguration.validate(settings)
        let keys = Set(report.errors.map(\.key))
        XCTAssertFalse(report.isValid)
        for expected in [
            "nodeName",
            "mesh.maxMemoryGB",
            "mesh.maxConcurrentJobs",
            "mesh.minFreeDiskGB",
            "mesh.idleWindows[0]",
            "mesh.idleWindows[0].weekdays",
            "sentinel.webhookURL",
            "sentinel.unmountPaths",
            "godsEye.port",
            "cctvql.cameras",
            "cctvql.approvalRequired",
            "externalIM.approvalRequired"
        ] {
            XCTAssertTrue(keys.contains(expected), "missing error for \(expected); got \(report.errors)")
        }
    }

    func testWarningsAreSurfaceButDoNotRefuse() {
        var settings = NodeSettings()
        settings.sentinel.webhookURL = "https://homeassistant.local/api/webhook/abc"
        settings.enginesEnabled["ghost_engine"] = true

        let report = NodeConfiguration.validate(settings)
        XCTAssertTrue(report.isValid, "warnings alone must not refuse a document")
        let keys = Set(report.warnings.map(\.key))
        XCTAssertTrue(keys.contains("sentinel.webhookSecret"))
        XCTAssertTrue(keys.contains("enginesEnabled.ghost_engine"))
    }

    // MARK: Export

    func testExportNeverCarriesTheWebhookSecret() throws {
        var settings = fullyPopulatedSettings()
        settings.nodeName = "Owner Node"
        settings.sentinel.webhookURL = "https://homeassistant.local/api/webhook/abc"
        settings.sentinel.webhookSecret = "sk-live-very-secret"

        let data = try NodeConfiguration.exportDocument(settings, at: Date(timeIntervalSince1970: 1_800_000_000))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(text.contains("sk-live-very-secret"), "a secret value must never enter the export bytes")

        let envelope = try exportEnvelope(data)
        XCTAssertEqual(envelope["format"] as? String, NodeConfiguration.exportFormat)
        XCTAssertEqual(envelope["schema_version"] as? Int, NodeConfiguration.exportSchemaVersion)
        XCTAssertEqual(envelope["secrets_stripped"] as? [String], ["sentinel.webhookSecret"])

        let exported = try XCTUnwrap(envelope["settings"] as? [String: Any])
        let sentinel = try XCTUnwrap(exported["sentinel"] as? [String: Any])
        XCTAssertEqual(sentinel["webhookSecret"] as? String, "", "the key stays, the value does not")
        XCTAssertEqual(exported["nodeName"] as? String, "Owner Node")
    }

    func testExportWithNoSecretListsNothingStripped() throws {
        let data = try NodeConfiguration.exportDocument(fullyPopulatedSettings())
        let envelope = try exportEnvelope(data)
        XCTAssertEqual(envelope["secrets_stripped"] as? [String], [])
    }

    // MARK: Import

    func testImportPreservesLocalSecretAndRestampesRevision() throws {
        var local = NodeSettings()
        local.nodeName = "Local Node"
        local.sentinel.webhookSecret = "local-secret"
        local.revision = 7

        var other = fullyPopulatedSettings()
        other.nodeName = "Other Node"

        let document = try NodeConfiguration.exportDocument(other)
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let outcome = try NodeConfiguration.importDocument(document, into: local, at: date)

        XCTAssertEqual(outcome.settings.nodeName, "Other Node")
        XCTAssertEqual(outcome.settings.sentinel.webhookSecret, "local-secret",
                       "the export never carried the secret, so the local one must survive")
        XCTAssertEqual(outcome.settings.revision, 8, "an import is a local revision, not the exporter's")
        XCTAssertEqual(outcome.settings.updatedAt, date)
        XCTAssertEqual(outcome.preservedLocalSecrets, ["sentinel.webhookSecret"])
        XCTAssertTrue(outcome.report.isValid)
    }

    func testImportRefusesANewerExportSchema() throws {
        var settings = fullyPopulatedSettings()
        settings.nodeName = "Future"
        let data = try NodeConfiguration.exportDocument(settings)
        var envelope = try exportEnvelope(data)
        envelope["schema_version"] = 2
        let future = try JSONSerialization.data(withJSONObject: envelope)

        XCTAssertThrowsError(try NodeConfiguration.importDocument(future, into: NodeSettings())) { error in
            guard case NodeConfigurationError.incompatibleSchema(found: 2, supported: 1) = error else {
                return XCTFail("expected incompatibleSchema, got \(error)")
            }
        }
    }

    func testImportRefusesForeignDocumentsAndInvalidSettings() throws {
        let foreign = Data(#"{"format":"something-else","schema_version":1,"settings":{}}"#.utf8)
        XCTAssertThrowsError(try NodeConfiguration.importDocument(foreign, into: NodeSettings())) { error in
            guard case NodeConfigurationError.notAConfigurationDocument = error else {
                return XCTFail("expected notAConfigurationDocument, got \(error)")
            }
        }

        var invalid = fullyPopulatedSettings()
        invalid.nodeName = ""
        let invalidData = try NodeConfiguration.exportDocument(invalid)
        XCTAssertThrowsError(try NodeConfiguration.importDocument(invalidData, into: NodeSettings())) { error in
            guard case let NodeConfigurationError.invalid(report) = error else {
                return XCTFail("expected invalid, got \(error)")
            }
            XCTAssertTrue(report.errors.contains { $0.key == "nodeName" })
        }
    }

    func testImportRefusesAnUnpinnedApprovalGate() throws {
        var settings = fullyPopulatedSettings()
        settings.externalIM = ExternalIMConfig(approvalRequired: false)
        let data = try NodeConfiguration.exportDocument(settings)

        XCTAssertThrowsError(try NodeConfiguration.importDocument(data, into: NodeSettings())) { error in
            guard case let NodeConfigurationError.invalid(report) = error else {
                return XCTFail("expected invalid, got \(error)")
            }
            XCTAssertTrue(report.errors.contains { $0.key == "externalIM.approvalRequired" })
        }
    }

    func testExportImportRoundtripKeepsEveryNonSecretValue() throws {
        var settings = fullyPopulatedSettings()
        settings.nodeName = "Roundtrip"
        settings.language = .chineseSimplified
        settings.mesh.maxMemoryGB = 24
        settings.sentinel.triggerPhrases = ["lock it down"]
        settings.hubBridges = HubConfig.disabled

        let data = try NodeConfiguration.exportDocument(settings)
        let outcome = try NodeConfiguration.importDocument(data, into: NodeSettings())
        XCTAssertEqual(outcome.settings.language, .chineseSimplified)
        XCTAssertEqual(outcome.settings.nodeName, "Roundtrip")
        XCTAssertEqual(outcome.settings.mesh.maxMemoryGB, 24)
        XCTAssertEqual(outcome.settings.sentinel.triggerPhrases, ["lock it down"])
        XCTAssertEqual(outcome.settings.enginesEnabled, settings.enginesEnabled)
        XCTAssertEqual(outcome.settings.cctvql, settings.cctvql)
    }
}
