import XCTest
@testable import PopopxMacNode

/// The three persisted update policies and the feed/key gate that runs before
/// `SPUUpdater` is ever constructed. No network, no bundle: every assertion
/// here is about a document, a string or a refusal.
final class SparkleUpdatePolicyTests: XCTestCase {
    private let keyBytes = Data((0..<32).map { UInt8($0) })

    private var keyBase64: String { keyBytes.base64EncodedString() }
    private var keyBase64URL: String {
        keyBase64.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private let feed = "https://github.com/popopx-chat/popopx-mac-node/releases/latest/download/appcast.xml"

    private func decodePolicy(_ json: String) throws -> UpdatePolicy {
        try XCTUnwrap(NodeJSON.decode(UpdatePolicy.self, from: Data(json.utf8)))
    }

    // MARK: Policy

    func testTheThreePoliciesDecodeFromTheirPersistedStrings() throws {
        XCTAssertEqual(UpdatePolicy.allCases.count, 3)
        XCTAssertEqual(try decodePolicy("\"manual\""), .manual)
        XCTAssertEqual(try decodePolicy("\"security_only\""), .securityOnly)
        XCTAssertEqual(try decodePolicy("\"auto\""), .auto)
    }

    func testAnUnknownOrMalformedPolicyFallsBackToManual() throws {
        // A newer build's policy name must never widen automation silently.
        XCTAssertEqual(try decodePolicy("\"automatic_everything\""), .manual)
        XCTAssertEqual(try decodePolicy("\"\""), .manual)
        XCTAssertEqual(try decodePolicy("null"), .manual)
        XCTAssertEqual(try decodePolicy("42"), .manual)
    }

    func testEncodingRoundTripsTheRawStrings() throws {
        for policy in UpdatePolicy.allCases {
            let data = try JSONEncoder().encode(policy)
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "\"\(policy.rawValue)\"")
            XCTAssertEqual(NodeJSON.decode(UpdatePolicy.self, from: data), policy)
        }
    }

    func testOnlySecurityRelevantItemsDownloadWithoutAClick() {
        for policy in UpdatePolicy.allCases {
            XCTAssertTrue(policy.automaticallyChecks)
        }
        XCTAssertFalse(UpdatePolicy.manual.automaticallyDownloads(criticalUpdate: false))
        XCTAssertFalse(UpdatePolicy.manual.automaticallyDownloads(criticalUpdate: true))
        XCTAssertFalse(UpdatePolicy.securityOnly.automaticallyDownloads(criticalUpdate: false))
        XCTAssertTrue(UpdatePolicy.securityOnly.automaticallyDownloads(criticalUpdate: true))
        XCTAssertTrue(UpdatePolicy.auto.automaticallyDownloads(criticalUpdate: false))
        XCTAssertTrue(UpdatePolicy.auto.automaticallyDownloads(criticalUpdate: true))
    }

    func testThePolicyPersistsInTheUpdatesDocument() throws {
        var config = UpdateConfig(intervalMinutes: 120)
        config.policy = .securityOnly
        let data = try JSONEncoder().encode(config)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"policy\":\"security_only\""),
                      "the policy must be persisted under its stable raw value")
        let decoded = try XCTUnwrap(NodeJSON.decode(UpdateConfig.self, from: data))
        XCTAssertEqual(decoded, config)
        XCTAssertEqual(decoded.normalised.policy, .securityOnly,
                       "normalising the document must not rewrite the owner's policy")
    }

    func testALegacyDocumentWithoutPolicyReadsAsManual() throws {
        let legacy = Data("""
        {"enabled":true,"manifestURL":"https://example.com/m.json","intervalMinutes":60}
        """.utf8)
        let config = try XCTUnwrap(NodeJSON.decode(UpdateConfig.self, from: legacy))
        XCTAssertEqual(config.policy, .manual)
    }

    func testAnUnknownPersistedPolicyReadsAsManual() throws {
        let document = Data("""
        {"policy":"sneaky_silent_installs","intervalMinutes":60}
        """.utf8)
        let config = try XCTUnwrap(NodeJSON.decode(UpdateConfig.self, from: document))
        XCTAssertEqual(config.policy, .manual)
    }

    // MARK: Feed configuration

    func testResolutionPrefersTheBuildEnvironmentOverThePlist() {
        let plist: [String: Any] = [
            "SUFeedURL": "https://plist.example.com/appcast.xml",
            "SUPublicEDKey": "cGxpc3Qta2V5",
            "PopopxBuildSHA": "plistsha",
        ]
        let fromPlist = SparkleUpdateFeedConfig.resolve(environment: [:], bundle: plist)
        XCTAssertEqual(fromPlist.feedURL, "https://plist.example.com/appcast.xml")
        XCTAssertEqual(fromPlist.publicKey, "cGxpc3Qta2V5")
        XCTAssertEqual(fromPlist.buildSHA, "plistsha")

        let fromEnv = SparkleUpdateFeedConfig.resolve(
            environment: [
                "POPOPX_SU_FEED_URL": "  \(feed)  ",
                "POPOPX_SU_PUBLIC_ED_KEY": "  \(keyBase64URL)  ",
                "POPOPX_BUILD_SHA": "  abc123def456  ",
            ],
            bundle: plist
        )
        XCTAssertEqual(fromEnv.feedURL, feed, "the environment value is trimmed and wins")
        XCTAssertEqual(fromEnv.publicKey, keyBase64URL)
        XCTAssertEqual(fromEnv.buildSHA, "abc123def456")
    }

    func testAnEmptyEnvironmentFallsBackAndAnEmptyDocumentReadsUnknown() {
        let empty = SparkleUpdateFeedConfig.resolve(environment: [:], bundle: nil)
        XCTAssertEqual(empty.feedURL, "")
        XCTAssertEqual(empty.publicKey, "")
        XCTAssertEqual(empty.buildSHA, SparkleUpdateFeedConfig.unknownBuildSHA)
        XCTAssertNil(empty.rawPublicKey)
        XCTAssertEqual(empty.keyFingerprint, "")
        XCTAssertEqual(empty.feedHost, "")
    }

    func testTheBuildSHAIsReCappedAtSixtyFourCharacters() {
        let long = String(repeating: "a", count: 100)
        let config = SparkleUpdateFeedConfig.resolve(
            environment: ["POPOPX_BUILD_SHA": long], bundle: nil
        )
        XCTAssertEqual(config.buildSHA.count, 64)
    }

    func testTheDecodedKeyAcceptsBothBase64Alphabets() {
        XCTAssertEqual(SparkleUpdateFeedConfig.decodeEDPublicKey(keyBase64), keyBytes)
        XCTAssertEqual(SparkleUpdateFeedConfig.decodeEDPublicKey("  \(keyBase64URL)\n"), keyBytes)
        XCTAssertEqual(SparkleUpdateFeedConfig.decodeEDPublicKey(""), nil)
        XCTAssertEqual(SparkleUpdateFeedConfig.decodeEDPublicKey("   "), nil)
        XCTAssertEqual(SparkleUpdateFeedConfig.decodeEDPublicKey("not base64 at all !!"), nil)
        XCTAssertEqual(SparkleUpdateFeedConfig.decodeEDPublicKey(Data((0..<31).map { UInt8($0) }).base64EncodedString()), nil,
                       "a 31-byte key is not Ed25519 key material")
        XCTAssertEqual(SparkleUpdateFeedConfig.decodeEDPublicKey(Data((0..<33).map { UInt8($0) }).base64EncodedString()), nil)
    }

    func testBothAlphabetsOfTheSameKeyProduceOneFingerprint() {
        let standard = SparkleUpdateFeedConfig(publicKey: keyBase64)
        let urlSafe = SparkleUpdateFeedConfig(publicKey: keyBase64URL)
        XCTAssertEqual(standard.keyFingerprint, urlSafe.keyFingerprint)
        XCTAssertEqual(standard.keyFingerprint.count, 10)
        XCTAssertFalse(standard.keyFingerprint.isEmpty)
    }

    func testTheOfficialFeedIsThePinnedHttpsAppcast() {
        let official = SparkleUpdateFeedConfig.officialFeedURL
        XCTAssertTrue(official.hasPrefix("https://github.com/popopx-chat/popopx-mac-node/releases/"))
        XCTAssertTrue(official.hasSuffix("/appcast.xml"))
        XCTAssertEqual(SparkleUpdateFeedConfig(feedURL: official).feedHost, "github.com")
    }

    // MARK: Validation gate

    func testAnEmptyFeedIsRefusedBeforeAnythingElse() {
        let result = SparkleUpdateFeedConfig(publicKey: keyBase64).validate(bundle: nil)
        XCTAssertEqual(result, .failure(.missingFeedURL))
        let blank = SparkleUpdateFeedConfig(feedURL: "   ", publicKey: keyBase64).validate(bundle: nil)
        XCTAssertEqual(blank, .failure(.missingFeedURL))
    }

    func testAFeedWithoutAHostIsInvalid() {
        let result = SparkleUpdateFeedConfig(feedURL: "not a url", publicKey: keyBase64).validate(bundle: nil)
        XCTAssertEqual(result, .failure(.invalidFeedURL("no host")))
    }

    func testPlainHTTPIsRefusedAsAnInsecureFeed() {
        let result = SparkleUpdateFeedConfig(
            feedURL: "http://github.com/popopx-chat/popopx-mac-node/releases/latest/download/appcast.xml",
            publicKey: keyBase64
        ).validate(bundle: nil)
        guard case let .failure(.insecureFeedURL(detail)) = result else {
            return XCTFail("an http feed must be refused as insecure, got \(result)")
        }
        XCTAssertTrue(detail.contains("https"))
    }

    func testCredentialsAndNonDefaultPortsAreRefused() {
        let credentials = SparkleUpdateFeedConfig(
            feedURL: "https://user:secret@example.com/appcast.xml", publicKey: keyBase64
        ).validate(bundle: nil)
        guard case .failure(.invalidFeedURL(_)) = credentials else {
            return XCTFail("credentials in the feed URL must be refused, got \(credentials)")
        }
        let port = SparkleUpdateFeedConfig(
            feedURL: "https://example.com:8443/appcast.xml", publicKey: keyBase64
        ).validate(bundle: nil)
        guard case .failure(.invalidFeedURL(_)) = port else {
            return XCTFail("a non-default port must be refused, got \(port)")
        }
    }

    func testAMissingKeyIsRefusedEvenWithAValidFeed() {
        let result = SparkleUpdateFeedConfig(feedURL: feed).validate(bundle: nil)
        XCTAssertEqual(result, .failure(.missingPublicKey))
    }

    func testAKeyThatIsNot32BytesIsRefused() {
        let short = SparkleUpdateFeedConfig(
            feedURL: feed, publicKey: Data((0..<16).map { UInt8($0) }).base64EncodedString()
        ).validate(bundle: nil)
        guard case .failure(.invalidPublicKey(_)) = short else {
            return XCTFail("a 16-byte key must be refused, got \(short)")
        }
        let garbage = SparkleUpdateFeedConfig(feedURL: feed, publicKey: "%%%").validate(bundle: nil)
        guard case .failure(.invalidPublicKey(_)) = garbage else {
            return XCTFail("non-base64 key material must be refused, got \(garbage)")
        }
    }

    func testAKeyMissingFromTheBundleIsRefused() {
        // Sparkle verifies with the plist copy; a runtime-only key would make
        // the card claim "configured" while every feed is rejected.
        let result = SparkleUpdateFeedConfig(feedURL: feed, publicKey: keyBase64)
            .validate(bundle: [:])
        XCTAssertEqual(result, .failure(.missingPublicKey))
        let blank = SparkleUpdateFeedConfig(feedURL: feed, publicKey: keyBase64)
            .validate(bundle: ["SUPublicEDKey": "   "])
        XCTAssertEqual(blank, .failure(.missingPublicKey))
    }

    func testAKeyThatDiffersFromTheBundledKeyIsRefused() {
        let other = Data((32..<64).map { UInt8($0) }).base64EncodedString()
        let result = SparkleUpdateFeedConfig(feedURL: feed, publicKey: keyBase64)
            .validate(bundle: ["SUPublicEDKey": other])
        guard case let .failure(.invalidPublicKey(detail)) = result else {
            return XCTFail("an effective key different from the bundle key must be refused, got \(result)")
        }
        XCTAssertTrue(detail.contains("differs"))
    }

    func testAValidPairProducesTheCanonicalValidatedConfig() throws {
        let result = SparkleUpdateFeedConfig(
            feedURL: "  \(feed)  ",
            publicKey: keyBase64URL,
            buildSHA: "abc123def456"
        ).validate(bundle: ["SUPublicEDKey": keyBase64])
        let validated = try XCTUnwrap(try? result.get(),
                                      "a valid https feed plus the matching 32-byte key must pass, got \(result)")
        XCTAssertEqual(validated.feedURL.absoluteString, feed)
        XCTAssertEqual(validated.feedHost, "github.com")
        XCTAssertEqual(validated.publicKey, keyBase64,
                       "the validated key is re-encoded as standard base64")
        XCTAssertEqual(validated.keyFingerprint.count, 10)
        XCTAssertEqual(validated.buildSHA, "abc123def456")
    }

    func testAnEmptyBuildSHABecomesUnknownRatherThanEmpty() throws {
        let result = SparkleUpdateFeedConfig(feedURL: feed, publicKey: keyBase64)
            .validate(bundle: ["SUPublicEDKey": keyBase64])
        let validated = try XCTUnwrap(try? result.get())
        XCTAssertEqual(validated.buildSHA, SparkleUpdateFeedConfig.unknownBuildSHA)
    }

    // MARK: Audit vocabulary

    func testTheAuditVocabularyHasOneSeverityPerEventAndLoudRejection() {
        XCTAssertEqual(SparkleUpdateEventKind.allCases.count, 14)
        XCTAssertEqual(SparkleUpdateEventKind.signatureRejected.severity, .critical)
        XCTAssertEqual(SparkleUpdateEventKind.downloadFailed.severity, .warning)
        XCTAssertEqual(SparkleUpdateEventKind.checkFailed.severity, .warning)
        XCTAssertEqual(SparkleUpdateEventKind.installVetoed.severity, .warning)
        XCTAssertEqual(SparkleUpdateEventKind.refused.severity, .warning)
        XCTAssertEqual(SparkleUpdateEventKind.installDeferred.severity, .notice)
        XCTAssertEqual(SparkleUpdateEventKind.installForced.severity, .notice)
        XCTAssertEqual(SparkleUpdateEventKind.installScheduled.severity, .notice)
        XCTAssertEqual(SparkleUpdateEventKind.found.severity, .notice)
        XCTAssertEqual(SparkleUpdateEventKind.installReleased.severity, .info)
        XCTAssertEqual(SparkleUpdateEventKind.checkStarted.severity, .info)
        for kind in SparkleUpdateEventKind.allCases {
            XCTAssertTrue(kind.rawValue.hasPrefix("sparkle_update_"),
                          "\(kind) must stay namespaced in the sentinel stream")
        }
    }

    func testAnAuditEventCarriesTheKindsSeverityByDefault() throws {
        let event = SparkleUpdateAuditEvent(kind: .signatureRejected, detail: "sig")
        XCTAssertEqual(event.severity, .critical)
        let encoded = try JSONEncoder().encode(event)
        let decoded = try XCTUnwrap(NodeJSON.decode(SparkleUpdateAuditEvent.self, from: encoded))
        XCTAssertEqual(decoded, event)
    }
}
