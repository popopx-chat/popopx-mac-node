//
//  ChannelPaymentsTests.swift
//  PopopxMacNodeTests — zero-server payouts, service level.
//
//  The real ChannelService runs against a temporary store, a volatile secret
//  store and a stub Greenfield transport. Assertions cover the bind lifecycle,
//  invoice settlement idempotency, key-grant delivery, the compute-tipping
//  gate and the tips.v1 frame — and that the store API key and the watch-only
//  scheme never reach the ledger or an error message.
//

import XCTest
import AVFoundation
import CryptoKit
@testable import PopopxMacNode

private let storeAPIKeyFixture = "store-api-key-fixture-do-not-leak"
private let zpubFixture = "zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs"
private let xpubFixture = "xpub661MyMwAqRbcFtXgS5sYJABqqG9YLmC4Q1Rdap9gSE8NqtwybGhePY2gZ29ESFjqJoCu1Rupje8YtGqsefD265TMg7usUDFdp6W1EGMcet8"

private struct PayLedgerEnvelope: Decodable {
    var payload: ChannelLedgerState
    enum CodingKeys: String, CodingKey { case payload }
}

private func sha256Hex(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

private func stubJSON(_ status: Int, _ object: Any) -> ExternalIMHTTPResponse {
    ExternalIMHTTPResponse(
        status: status,
        body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
}

private final class StubPayGreenfieldTransport: ExternalIMTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var invoices: [[String: Any]] = []
    private var previewCount = 0
    private var requests: [ExternalIMHTTPRequest] = []

    func setInvoices(_ rows: [[String: Any]]) {
        lock.lock()
        invoices = rows
        lock.unlock()
    }

    func recorded() -> [ExternalIMHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    private func respond(_ request: ExternalIMHTTPRequest) -> ExternalIMHTTPResponse {
        lock.lock()
        requests.append(request)
        let path = request.url.path
        if request.method == "GET", path.hasSuffix("/wallet/preview") {
            previewCount += 1
            let address = "bcrt1qpreview\(previewCount)"
            lock.unlock()
            return stubJSON(200, ["address": address])
        }
        if request.method == "GET", path.hasSuffix("/invoices") {
            let rows = invoices
            lock.unlock()
            return stubJSON(200, ["invoices": rows])
        }
        if request.method == "POST", path == "/api/v1/stores/provision" {
            lock.unlock()
            return stubJSON(200, [
                "storeId": "st_isolated", "apiKey": storeAPIKeyFixture, "name": "POPOPX demo"
            ])
        }
        if request.method == "POST", path.hasSuffix("/invoices") {
            lock.unlock()
            return stubJSON(200, [
                "id": "inv-test-1", "status": "New", "amount": "1000", "currency": "SATS",
                "createdTime": 1_800_000_000,
                "checkoutLink": "https://bpay.popopx.im/i/inv-test-1"
            ])
        }
        lock.unlock()
        return stubJSON(200, [:])
    }

    func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse {
        respond(request)
    }
}

private final class PayGrantRecorder: ChannelUpdateSink, @unchecked Sendable {
    private let lock = NSLock()
    private var grants: [ChannelKeyGrant] = []

    func deliverChannelUpdate(_ frame: ChannelUpdateFrame, channel: ChannelRecord) async {}

    private func append(_ grant: ChannelKeyGrant) {
        lock.lock()
        grants.append(grant)
        lock.unlock()
    }

    func deliverChannelKeyGrant(_ grant: ChannelKeyGrant) async {
        append(grant)
    }

    func recorded() -> [ChannelKeyGrant] {
        lock.lock()
        defer { lock.unlock() }
        return grants
    }
}

private struct PayFan {
    let signing = Curve25519.Signing.PrivateKey()
    let sealing = Curve25519.KeyAgreement.PrivateKey()

    var signingText: String { MeshCrypto.base64URL(signing.publicKey.rawRepresentation) }
    var sealingText: String { MeshCrypto.base64URL(sealing.publicKey.rawRepresentation) }
}

final class ChannelPaymentsTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private var directory: URL!
    private var clock: ChannelTestClock!
    private var secrets: VolatileSecretStore!
    private var transport: StubPayGreenfieldTransport!
    private var recorder: PayGrantRecorder!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-pay-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = ChannelTestClock(fixedNow)
        secrets = VolatileSecretStore()
        transport = StubPayGreenfieldTransport()
        recorder = PayGrantRecorder()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var root: URL { directory.appendingPathComponent("channels", isDirectory: true) }

    private func makeService() -> ChannelService {
        let clock = self.clock!
        return ChannelService(
            root: root,
            ledgerURL: root.appendingPathComponent("index.json"),
            keyDirectory: directory.appendingPathComponent("vault/channels", isDirectory: true),
            contentKeyDirectory: directory.appendingPathComponent("vault/channels/content", isDirectory: true),
            segmentSeconds: 1,
            sink: recorder,
            nodeID: "test-node",
            verifyWorkspace: directory.appendingPathComponent("sandboxes", isDirectory: true),
            secrets: secrets,
            transport: transport,
            now: { clock.date }
        )
    }

    private func request(_ verb: String,
                         _ build: (inout ChannelControlRequest) -> Void = { _ in }) -> ChannelControlRequest {
        var request = ChannelControlRequest(verb: verb)
        build(&request)
        return request
    }

    private func makeChannel(_ service: ChannelService) async throws {
        _ = try await service.control(request("create_channel") {
            $0.channel = "demo"
            $0.title = "Demo"
        })
    }

    private func follow(_ service: ChannelService, channel: String = "demo",
                        fan: PayFan) async throws {
        let linkReport = try await service.control(request("link") { $0.channel = channel })
        let link = try XCTUnwrap(linkReport.link)
        var follow = ChannelFollowRequest(
            link: link, displayName: "Fan",
            signingKey: fan.signingText, sealingKey: fan.sealingText,
            nonce: MeshCrypto.randomToken(12),
            issuedAt: clock.date.ppxISO8601, signature: ""
        )
        follow.signature = try MeshCrypto.sign(
            body: ChannelCrypto.followSigningBody(follow), key: fan.signing)
        _ = try await service.control(request("subscribe") {
            $0.channel = channel
            $0.link = link
            $0.displayName = "Fan"
            $0.signingKey = fan.signingText
            $0.sealingKey = fan.sealingText
            $0.nonce = follow.nonce
            $0.issuedAt = follow.issuedAt
            $0.signature = follow.signature
        })
    }

    private func bind(_ service: ChannelService, wallet: String = zpubFixture) async throws -> ChannelBTCPayOutcome {
        try await service.btcpay(ChannelBTCPayRequest(
            channel: "demo", action: "bind", derivationScheme: wallet))
    }

    /// Fulfilment seals the content key into every accessible video's
    /// envelope, so a grant only leaves the node when there is something to
    /// unlock. One tiny published video makes that seam observable.
    private func publishVideo(_ service: ChannelService, access: String = "members") async throws {
        let inbox = root.appendingPathComponent("demo", isDirectory: true)
            .appendingPathComponent("inbox", isDirectory: true)
        try writeSourceMovie(to: inbox.appendingPathComponent("clip.mp4"), seconds: 1)
        _ = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "clip.mp4"
            $0.title = "Clip"
            $0.access = access
        })
    }

    /// One second of a moving gradient encoded by the platform H.264 encoder.
    private func writeSourceMovie(to url: URL, seconds: Int = 1, fps: Int32 = 15) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 180
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 180
            ]
        )
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let pool = adaptor.pixelBufferPool
        XCTAssertNotNil(pool)
        let frames = seconds * Int(fps)
        for frame in 0..<frames {
            let deadline = Date().addingTimeInterval(10)
            while !input.isReadyForMoreMediaData && Date() < deadline {
                usleep(2_000)
            }
            var buffer: CVPixelBuffer?
            guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer else {
                XCTFail("could not allocate a fixture pixel buffer")
                return
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                let height = CVPixelBufferGetHeight(buffer)
                let width = CVPixelBufferGetWidth(buffer)
                let pointer = base.assumingMemoryBound(to: UInt8.self)
                for row in 0..<height {
                    for column in 0..<width {
                        let offset = row * bytesPerRow + column * 4
                        pointer[offset] = UInt8((column + frame * 5) % 256)
                        pointer[offset + 1] = UInt8((row + frame * 3) % 256)
                        pointer[offset + 2] = UInt8((frame * 11) % 256)
                        pointer[offset + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let time = CMTime(value: CMTimeValue(frame), timescale: fps)
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: time))
        }
        input.markAsFinished()
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        XCTAssertEqual(finished.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
    }

    private func receiptToken(
        issuer: P256.Signing.PrivateKey, nonce: String, sku: String,
        quantity: Int = 1, txId: String, channel: String, expiresAtMs: Int64
    ) throws -> String {
        let issuedAtMs = Int64(clock.date.timeIntervalSince1970 * 1000)
        let canonical = Data(
            "popopx|btcpay_channel_receipt|\(nonce)|\(sku)|\(quantity)|\(txId)|\(issuedAtMs)|\(channel)||\(expiresAtMs)".utf8
        )
        let signature = try issuer.signature(for: canonical).derRepresentation
        var components = URLComponents()
        components.scheme = "popopx"
        components.host = "btcpay"
        components.queryItems = [
            URLQueryItem(name: "kind", value: "receipt"),
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "n", value: nonce),
            URLQueryItem(name: "sku", value: sku),
            URLQueryItem(name: "q", value: String(quantity)),
            URLQueryItem(name: "tx", value: txId),
            URLQueryItem(name: "t", value: String(issuedAtMs)),
            URLQueryItem(name: "ch", value: channel),
            URLQueryItem(name: "x", value: String(expiresAtMs)),
            URLQueryItem(name: "e", value: MeshCrypto.base64URL(issuer.publicKey.x963Representation)),
            URLQueryItem(name: "s", value: MeshCrypto.base64URL(signature))
        ]
        return try XCTUnwrap(components.string)
    }

    // MARK: Bind lifecycle

    func testBindCreatesAnIsolatedStoreAndKeepsSecretsOffTheDisk() async throws {
        let service = makeService()
        try await makeChannel(service)
        let outcome = try await bind(service)
        XCTAssertTrue(outcome.ok)
        let binding = try XCTUnwrap(outcome.binding)
        XCTAssertEqual(binding.storeID, "st_isolated")
        XCTAssertEqual(binding.storeName, "POPOPX demo")
        XCTAssertEqual(binding.server, "https://bpay.popopx.im")
        XCTAssertEqual(binding.walletKind, "zpub")
        XCTAssertEqual(binding.walletFingerprint, sha256Hex(zpubFixture))
        XCTAssertFalse(binding.secretsPersistent, "a volatile store must say so")
        XCTAssertEqual(secrets.secret(for: "channels/demo/btcpay-key"), storeAPIKeyFixture)
        XCTAssertEqual(outcome.detail.contains("memory only"), true)

        let ledgerData = try Data(contentsOf: root.appendingPathComponent("index.json"))
        let persisted = try XCTUnwrap(
            NodeJSON.decode(PayLedgerEnvelope.self, from: ledgerData))
        XCTAssertEqual(persisted.payload.btcpayBindings.first?.apiKeyReference,
                       "channels/demo/btcpay-key",
                       "the reference name is the only key material on disk")
        let ledgerText = try XCTUnwrap(String(data: ledgerData, encoding: .utf8))
        XCTAssertFalse(ledgerText.contains(storeAPIKeyFixture), "the API key never reaches the ledger")
        XCTAssertFalse(ledgerText.contains(zpubFixture), "only the wallet fingerprint is stored")
        let snapshot = await service.snapshot()
        XCTAssertEqual(snapshot.btcpay.map(\.channel), ["demo"])
        let sent = transport.recorded()
        XCTAssertEqual(sent.first?.url.path, "/api/v1/stores/provision")
    }

    func testBindRefusesPrivateSapesAndBadServersBeforeAnyRequest() async throws {
        let service = makeService()
        try await makeChannel(service)
        do {
            _ = try await service.btcpay(ChannelBTCPayRequest(
                channel: "demo", action: "bind",
                derivationScheme: "zprvAWgYBBk7JR8Gjrh4UJQ2uJdG1r3WNRRfURiABBE3RvMXYSrRJL62XuezvGdPvG6GFBZduosCc1YP5wixPox7zhZLfiUm8aunE96BBa4Kei5"))
            XCTFail("a private prefix must be refused")
        } catch let failure as ChannelFailure {
            XCTAssertTrue(String(describing: failure).contains("extended PRIVATE key"), "got \(failure)")
        }
        do {
            _ = try await service.btcpay(ChannelBTCPayRequest(
                channel: "demo", action: "bind",
                derivationScheme: zpubFixture, server: "http://bpay.popopx.im"))
            XCTFail("a plain-http server must be refused")
        } catch let failure as ChannelFailure {
            XCTAssertTrue(String(describing: failure).contains("https"), "got \(failure)")
        }
        do {
            _ = try await service.btcpay(ChannelBTCPayRequest(
                channel: "demo", action: "bind", derivationScheme: "not-a-wallet"))
            XCTFail("an unknown shape must be refused")
        } catch let failure as ChannelFailure {
            XCTAssertTrue(String(describing: failure).contains("zpub/xpub"), "got \(failure)")
        }
        let requests = transport.recorded()
        XCTAssertTrue(requests.isEmpty, "every refusal lands before the network")

        _ = try await bind(service)
        do {
            _ = try await bind(service)
            XCTFail("a second bind must conflict")
        } catch let failure as ChannelFailure {
            if case .conflict = failure {} else { XCTFail("got \(failure)") }
        }
    }

    func testReplacePreviewAndUnbindRoundTrip() async throws {
        let service = makeService()
        try await makeChannel(service)
        _ = try await bind(service)

        let replaced = try await service.btcpay(ChannelBTCPayRequest(
            channel: "demo", action: "replace_wallet", derivationScheme: xpubFixture))
        let replacedBinding = try XCTUnwrap(replaced.binding)
        XCTAssertEqual(replacedBinding.walletKind, "xpub")
        XCTAssertEqual(replacedBinding.walletFingerprint, sha256Hex(xpubFixture))
        let put = transport.recorded().first { $0.method == "PUT" }
        XCTAssertEqual(
            put?.url.path, "/api/v1/stores/st_isolated/payment-methods/onchain/BTC/wallet")

        let preview = try await service.btcpay(ChannelBTCPayRequest(
            channel: "demo", action: "preview"))
        let addresses = try XCTUnwrap(preview.addresses)
        XCTAssertEqual(addresses.count, ChannelLimits.btcpayAddressPreviewCount)
        XCTAssertEqual(addresses.map(\.address),
                       ["bcrt1qpreview1", "bcrt1qpreview2", "bcrt1qpreview3"])

        let unbound = try await service.btcpay(ChannelBTCPayRequest(
            channel: "demo", action: "unbind"))
        XCTAssertTrue(unbound.ok)
        XCTAssertNil(secrets.secret(for: "channels/demo/btcpay-key"),
                     "unbind removes the Keychain item")
        let snapshot = await service.snapshot()
        XCTAssertTrue(snapshot.btcpay.isEmpty)
        let ledger = try String(
            contentsOf: root.appendingPathComponent("index.json"), encoding: .utf8)
        XCTAssertFalse(ledger.contains(storeAPIKeyFixture))
    }

    // MARK: Invoice settlement

    private func settledMembershipInvoice(fan: PayFan, quantity: Int = 2) -> [String: Any] {
        [
            "id": "inv-member-1", "status": "Settled", "amount": "100000",
            "currency": "SATS", "createdTime": 1_797_000_000,
            "settledTime": "2026-12-13T00:00:00Z",
            "metadata": [
                "ppxChannel": "demo", "ppxSku": "com.popopx.channel.sub.monthly",
                "ppxSubscriber": fan.signingText, "ppxQuantity": String(quantity)
            ]
        ]
    }

    func testSettledMembershipInvoiceFulfilsOnceAndDeliversAKeyGrant() async throws {
        let service = makeService()
        try await makeChannel(service)
        try await publishVideo(service)
        let fan = PayFan()
        try await follow(service, fan: fan)
        _ = try await bind(service)
        transport.setInvoices([
            settledMembershipInvoice(fan: fan),
            [
                "id": "inv-tip-open", "status": "New", "amount": "5000",
                "currency": "SATS", "createdTime": 1_797_000_100, "metadata": [:]
            ]
        ])

        let first = try await service.syncInvoices(channel: "demo")
        XCTAssertEqual(first.autoUnlocked, 1)
        let grants = recorder.recorded()
        XCTAssertEqual(grants.count, 1)
        XCTAssertEqual(grants.first?.source, "invoice")
        XCTAssertEqual(grants.first?.reference, "inv-member-1")
        XCTAssertEqual(grants.first?.memberUntil, "2027-02-11T00:00:00.000Z",
                       "30-day plan × quantity 2 from the signed settlement time")
        XCTAssertEqual(grants.first?.subscriber, fan.signingText)
        XCTAssertEqual(grants.first?.envelopes.count, 1,
                       "the members video's content key rides in the grant")
        XCTAssertEqual(
            first.invoices?.first { $0.invoiceID == "inv-member-1" }?.processedAt != nil, true)
        let snapshot = await service.snapshot()
        let earning = snapshot.earnings.first { $0.kind == "membership" }
        XCTAssertEqual(earning?.sats, 100_000)
        XCTAssertEqual(earning?.quantity, 2)

        let replay = try await service.syncInvoices(channel: "demo")
        XCTAssertEqual(replay.autoUnlocked, 0, "settlement is idempotent")
        XCTAssertEqual(recorder.recorded().count, 1)
        let after = await service.snapshot()
        XCTAssertEqual(after.earnings.filter { $0.kind == "membership" }.count, 1)
    }

    func testSettledInvoiceForAnUnknownSubscriberIsRecordedButNeverGranted() async throws {
        let service = makeService()
        try await makeChannel(service)
        _ = try await bind(service)
        transport.setInvoices([
            [
                "id": "inv-ghost", "status": "Settled", "amount": "7000",
                "currency": "SATS", "createdTime": 1_797_000_000,
                "settledTime": "2026-12-13T00:00:00Z",
                "metadata": [
                    "ppxChannel": "demo", "ppxSku": "com.popopx.channel.tip",
                    "ppxSubscriber": "ghost-key"
                ]
            ]
        ])
        let outcome = try await service.syncInvoices(channel: "demo")
        XCTAssertEqual(outcome.autoUnlocked, 0)
        XCTAssertTrue(recorder.recorded().isEmpty)
        let row = try XCTUnwrap(outcome.invoices?.first)
        XCTAssertNotNil(row.processedAt)
        XCTAssertTrue(row.note.contains("no subscriber"), "got \(row.note)")
        XCTAssertEqual(outcome.binding?.lastSyncDetail?.contains("not granted"), true)
        let snapshot = await service.snapshot()
        XCTAssertTrue(snapshot.earnings.isEmpty, "an unclaimable settlement earns nothing")
    }

    func testTestInvoiceIsCreatedButNeverFulfilled() async throws {
        let service = makeService()
        try await makeChannel(service)
        _ = try await bind(service)
        let created = try await service.btcpay(ChannelBTCPayRequest(
            channel: "demo", action: "test_invoice", amountSats: 1_000))
        let invoice = try XCTUnwrap(created.invoice)
        XCTAssertEqual(invoice.invoiceID, "inv-test-1")
        XCTAssertEqual(invoice.checkoutLink, "https://bpay.popopx.im/i/inv-test-1")
        let posted = try XCTUnwrap(transport.recorded().last {
            $0.method == "POST" && $0.url.path.hasSuffix("/invoices")
        })
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: XCTUnwrap(posted.body)) as? [String: Any])
        XCTAssertEqual((body["metadata"] as? [String: Any])?["ppxTest"] as? String, "1")

        transport.setInvoices([
            [
                "id": "inv-test-1", "status": "Settled", "amount": "1000",
                "currency": "SATS", "createdTime": 1_800_000_000,
                "settledTime": "2026-12-13T00:00:00Z",
                "metadata": ["ppxChannel": "demo", "ppxTest": "1"]
            ]
        ])
        let synced = try await service.syncInvoices(channel: "demo")
        XCTAssertEqual(synced.autoUnlocked, 0)
        XCTAssertTrue(recorder.recorded().isEmpty)
        let row = try XCTUnwrap(synced.invoices?.first { $0.invoiceID == "inv-test-1" })
        XCTAssertNotNil(row.processedAt)
        XCTAssertTrue(row.note.contains("never fulfilled") || row.note.contains("skipped"),
                      "got \(row.note)")
        let snapshot = await service.snapshot()
        XCTAssertTrue(snapshot.earnings.isEmpty)
    }

    // MARK: Compute tipping

    func testComputeTippingToggleGatesTaskPublication() async throws {
        let service = makeService()
        try await makeChannel(service)
        do {
            _ = try await service.control(request("publish_task") {
                $0.channel = "demo"
                $0.video = "clip"
                $0.kind = "relay_segment"
                $0.segment = "seg-0.m4s"
                $0.reward = "badge"
            })
            XCTFail("compute off must refuse task publication")
        } catch let failure as ChannelFailure {
            if case .refused = failure {
                XCTAssertTrue(String(describing: failure).contains("switched off"))
            } else {
                XCTFail("got \(failure)")
            }
        }
        let on = try await service.control(request("set_compute_tipping") {
            $0.channel = "demo"
            $0.enabled = true
        })
        XCTAssertEqual(on.status, "on")
        let snapshot = await service.snapshot()
        XCTAssertEqual(snapshot.channels.first?.computeTipping, true)
        do {
            _ = try await service.control(request("publish_task") {
                $0.channel = "demo"
                $0.video = "clip"
                $0.kind = "relay_segment"
                $0.segment = "seg-0.m4s"
                $0.reward = "badge"
            })
            XCTFail("with tipping on, the missing video is the next refusal")
        } catch let failure as ChannelFailure {
            if case .notFound = failure {
                XCTAssertTrue(String(describing: failure).contains("no such video"),
                              "the toggle gate let the request through")
            } else {
                XCTFail("got \(failure)")
            }
        }
        let off = try await service.control(request("set_compute_tipping") {
            $0.channel = "demo"
            $0.enabled = false
        })
        XCTAssertEqual(off.status, "off")
    }

    // MARK: tips.v1 frames

    func testTipsFrameVerifiesDeliversAKeyGrantAndRefusesReplays() async throws {
        let service = makeService()
        try await makeChannel(service)
        try await publishVideo(service)
        let issuer = P256.Signing.PrivateKey()
        _ = try await service.control(request("set_receipt_issuer") {
            $0.channel = "demo"
            $0.issuer = MeshCrypto.base64URL(issuer.publicKey.x963Representation)
        })
        let fan = PayFan()
        try await follow(service, fan: fan)
        let receipt = try receiptToken(
            issuer: issuer, nonce: "nonce-1", sku: "com.popopx.channel.sub.monthly",
            txId: "tx-1", channel: "demo",
            expiresAtMs: Int64(clock.date.addingTimeInterval(30 * 86_400).timeIntervalSince1970 * 1000))
        var frame = ChannelTipsReceiptFrame(
            channel: "demo", subscriber: fan.signingText,
            receipt: receipt, at: clock.date.ppxISO8601, signature: "")
        frame.signature = try MeshCrypto.sign(
            body: ChannelCrypto.tipsReceiptSigningBody(frame), key: fan.signing)

        let outcome = try await service.redeemTipsFrame(frame)
        XCTAssertTrue(outcome.ok)
        XCTAssertEqual(outcome.kind, "membership")
        let grants = recorder.recorded()
        XCTAssertEqual(grants.count, 1)
        XCTAssertEqual(grants.first?.source, "receipt")
        XCTAssertEqual(grants.first?.reference, "nonce-1")
        XCTAssertEqual(grants.first?.envelopes.count, 1)

        do {
            _ = try await service.redeemTipsFrame(frame)
            XCTFail("a replayed frame must be refused")
        } catch let failure as ChannelFailure {
            XCTAssertTrue(String(describing: failure).contains("already redeemed"), "got \(failure)")
        }

        var tampered = frame
        tampered.receipt = receipt.replacingOccurrences(of: "tx-1", with: "tx-2")
        do {
            _ = try await service.redeemTipsFrame(tampered)
            XCTFail("a tampered frame must be refused")
        } catch let failure as ChannelFailure {
            XCTAssertTrue(String(describing: failure).contains("does not verify"), "got \(failure)")
        }
    }

    // MARK: Direct payouts

    func testPayoutKindsValidateAndLandInTheSnapshot() async throws {
        let service = makeService()
        try await makeChannel(service)
        let saved = try await service.control(request("set_payout") {
            $0.channel = "demo"
            $0.kind = "bitcoin"
            $0.address = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
        })
        XCTAssertEqual(saved.status, "bitcoin")
        let snapshot = await service.snapshot()
        XCTAssertEqual(snapshot.channels.first?.payoutKind, "bitcoin")
        do {
            _ = try await service.control(request("set_payout") {
                $0.channel = "demo"
                $0.kind = "bitcoin"
                $0.address = "bc1qnotavalidaddress"
            })
            XCTFail("a bad bech32 checksum must be refused")
        } catch let failure as ChannelFailure {
            if case .invalid = failure {} else { XCTFail("got \(failure)") }
        }
        do {
            _ = try await service.control(request("set_payout") {
                $0.channel = "demo"
                $0.kind = "bitcoin"
                $0.address = "5HueCGU8rMjxEXxiPuD5BDku4MkFqeZyd4dZ1jvhTVqvbTLvyTJ"
            })
            XCTFail("a WIF-shaped value must be refused even as a bitcoin payout")
        } catch let failure as ChannelFailure {
            XCTAssertTrue(String(describing: failure).contains("WIF"), "got \(failure)")
        }
        let apple = try await service.control(request("set_payout") {
            $0.channel = "demo"
            $0.kind = "lightning_address"
            $0.address = "fan@example.com"
        })
        XCTAssertEqual(apple.status, "lightning_address")
    }
}
