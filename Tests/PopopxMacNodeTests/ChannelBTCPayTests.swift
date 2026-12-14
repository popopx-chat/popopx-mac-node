//
//  ChannelBTCPayTests.swift
//  PopopxMacNodeTests — the zero-server BTCPay seam, client level.
//
//  A stub transport answers in the documented Greenfield shapes; every
//  assertion is about what the client sends, what it extracts, and what it
//  refuses — the store API key must never appear in an error or a request log.
//

import XCTest
import CryptoKit
@testable import PopopxMacNode

private final class StubGreenfieldTransport: ExternalIMTransport, @unchecked Sendable {
    typealias Handler = (ExternalIMHTTPRequest) throws -> ExternalIMHTTPResponse

    private let lock = NSLock()
    private var handler: Handler
    private var requests: [ExternalIMHTTPRequest] = []

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    private func begin(_ request: ExternalIMHTTPRequest) -> Handler {
        lock.lock()
        requests.append(request)
        let current = handler
        lock.unlock()
        return current
    }

    func setHandler(_ next: @escaping Handler) {
        lock.lock()
        handler = next
        lock.unlock()
    }

    func recorded() -> [ExternalIMHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse {
        try begin(request)(request)
    }
}

private func jsonResponse(_ status: Int, _ object: Any) -> ExternalIMHTTPResponse {
    let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return ExternalIMHTTPResponse(status: status, body: body)
}

final class ChannelBTCPayTests: XCTestCase {
    private let secretKey = "test-api-key-do-not-leak"

    private func failIf(_ error: Error, contains needle: String) -> Bool {
        String(describing: error).contains(needle)
    }

    func testProvisionSendsNoKeyAndParsesTheStore() async throws {
        let transport = StubGreenfieldTransport { request in
            jsonResponse(200, ["storeId": "st_1", "apiKey": "test-api-key-do-not-leak", "name": "POPOPX demo"])
        }
        let client = ChannelGreenfieldClient(transport: transport)
        let store = try await client.provision(
            server: "https://bpay.popopx.im", storeName: "POPOPX demo",
            walletScheme: "zpub-fixture")
        XCTAssertEqual(store.storeID, "st_1")
        XCTAssertEqual(store.storeName, "POPOPX demo")
        XCTAssertEqual(store.apiKey, "test-api-key-do-not-leak")
        let sent = try XCTUnwrap(transport.recorded().first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.url.path, "/api/v1/stores/provision")
        XCTAssertNil(sent.headers["Authorization"], "provisioning must not carry a key")
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: XCTUnwrap(sent.body)) as? [String: Any])
        XCTAssertEqual(body["name"] as? String, "POPOPX demo")
        XCTAssertEqual(body["derivationScheme"] as? String, "zpub-fixture")
    }

    func testProvisionRefusesAAnswerWithoutAKey() async throws {
        let transport = StubGreenfieldTransport { _ in jsonResponse(200, ["storeId": "st_1"]) }
        let client = ChannelGreenfieldClient(transport: transport)
        do {
            _ = try await client.provision(
                server: "https://bpay.popopx.im", storeName: "x", walletScheme: "zpub-fixture")
            XCTFail("a keyless provisioning answer must be refused")
        } catch let failure as ChannelFailure {
            XCTAssertFalse(failIf(failure, contains: secretKey), "the key cannot leak here")
            if case .unavailable = failure {} else { XCTFail("got \(failure)") }
        }
    }

    func testAddressPreviewAndWalletReplacementUseDocumentedRoutes() async throws {
        let transport = StubGreenfieldTransport { request in
            if request.method == "GET" {
                return jsonResponse(200, ["address": "bcrt1qpreview"])
            }
            return jsonResponse(200, [:])
        }
        let client = ChannelGreenfieldClient(transport: transport)
        let address = try await client.previewAddress(
            server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey)
        XCTAssertEqual(address, "bcrt1qpreview")
        try await client.replaceWallet(
            server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey,
            walletScheme: "zpub-next")
        let sent = transport.recorded()
        XCTAssertEqual(sent[0].method, "GET")
        XCTAssertEqual(sent[0].url.path,
                       "/api/v1/stores/st_1/payment-methods/onchain/BTC/wallet/preview")
        XCTAssertEqual(sent[0].headers["Authorization"], "token \(secretKey)")
        XCTAssertEqual(sent[1].method, "PUT")
        XCTAssertEqual(sent[1].url.path,
                       "/api/v1/stores/st_1/payment-methods/onchain/BTC/wallet")
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: XCTUnwrap(sent[1].body)) as? [String: Any])
        XCTAssertEqual(body["derivationScheme"] as? String, "zpub-next")
    }

    func testInvoiceNormalisationParsesSATSAndBTCDecimals() throws {
        let sats = try ChannelGreenfieldInvoice.parse([
            "id": "inv-1", "status": "New", "amount": "12345", "currency": "SATS",
            "createdTime": 1_800_000_000,
            "metadata": ["ppxChannel": "demo", "ppxQuantity": 2]
        ])
        XCTAssertEqual(sats.amountSats, 12_345)
        XCTAssertEqual(sats.metadata["ppxQuantity"], "2", "numbers come back as strings")
        XCTAssertTrue(sats.createdTime.hasPrefix("2027-"))
        XCTAssertNil(sats.settledTime)

        let btc = try ChannelGreenfieldInvoice.parse([
            "id": "inv-2", "status": "Settled", "amount": "0.00012345", "currency": "BTC",
            "createdTime": "2026-12-13T00:00:00Z", "settledTime": "2026-12-13T00:05:00Z"
        ])
        XCTAssertEqual(btc.amountSats, 12_345)
        XCTAssertEqual(btc.settledTime, "2026-12-13T00:05:00Z")

        XCTAssertThrowsError(try ChannelGreenfieldInvoice.parse([
            "id": "inv-3", "amount": "1", "currency": "USD"
        ]), "a fiat amount is not a sats invoice")
        XCTAssertThrowsError(try ChannelGreenfieldInvoice.parse(["amount": "1", "currency": "SATS"]),
                             "an invoice without an id is not trusted")
    }

    func testListInvoicesAcceptsTheObjectAndArrayShapes() async throws {
        let transport = StubGreenfieldTransport { _ in
            jsonResponse(200, ["invoices": [
                ["id": "a", "amount": "1", "currency": "SATS", "createdTime": 1_800_000_000]
            ]])
        }
        let client = ChannelGreenfieldClient(transport: transport)
        let wrapped = try await client.listInvoices(
            server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey)
        XCTAssertEqual(wrapped.map(\.id), ["a"])

        transport.setHandler { _ in
            jsonResponse(200, [
                ["id": "b", "amount": "2", "currency": "SATS", "createdTime": 1_800_000_000]
            ])
        }
        let bare = try await client.listInvoices(
            server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey)
        XCTAssertEqual(bare.map(\.id), ["b"])
    }

    func testHTTPStatusClassesMapAndNeverEchoTheKey() async throws {
        let transport = StubGreenfieldTransport { _ in jsonResponse(401, [:]) }
        let client = ChannelGreenfieldClient(transport: transport)
        do {
            _ = try await client.listInvoices(
                server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey)
            XCTFail("401 must throw")
        } catch {
            XCTAssertFalse(failIf(error, contains: secretKey), "the key cannot leak: \(error)")
            XCTAssertTrue(failIf(error, contains: "re-bind"), "got \(error)")
        }

        transport.setHandler { _ in jsonResponse(404, [:]) }
        do {
            _ = try await client.listInvoices(
                server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey)
            XCTFail("404 must throw")
        } catch let failure as ChannelFailure {
            if case .notFound = failure {} else { XCTFail("got \(failure)") }
        }

        transport.setHandler { _ in jsonResponse(429, [:]) }
        do {
            _ = try await client.listInvoices(
                server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey)
            XCTFail("429 must throw")
        } catch let failure as ChannelFailure {
            XCTAssertTrue(failIf(failure, contains: "rate-limiting"), "got \(failure)")
        }
    }

    func testTransportFailuresMapWithoutCarryingBodies() async throws {
        let transport = StubGreenfieldTransport { _ in throw ExternalIMHTTPError.timedOut }
        let client = ChannelGreenfieldClient(transport: transport)
        do {
            _ = try await client.previewAddress(
                server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey)
            XCTFail("a timeout must throw")
        } catch let failure as ChannelFailure {
            XCTAssertTrue(failIf(failure, contains: "did not answer"), "got \(failure)")
        }
        transport.setHandler { _ in jsonResponse(200, ["no": "address"]) }
        do {
            _ = try await client.previewAddress(
                server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey)
            XCTFail("a preview without an address must throw")
        } catch let failure as ChannelFailure {
            XCTAssertTrue(failIf(failure, contains: "without an address"), "got \(failure)")
        }
    }

    func testInvoiceCreationPostsTheDocumentedBody() async throws {
        let transport = StubGreenfieldTransport { _ in
            jsonResponse(200, [
                "id": "inv-new", "status": "New", "amount": "1000", "currency": "SATS",
                "createdTime": 1_800_000_000, "checkoutLink": "https://bpay.popopx.im/i/inv-new"
            ])
        }
        let client = ChannelGreenfieldClient(transport: transport)
        let invoice = try await client.createInvoice(
            server: "https://bpay.popopx.im", storeID: "st_1", apiKey: secretKey,
            amountSats: 1_000, metadata: ["ppxChannel": "demo", "ppxTest": "1"])
        XCTAssertEqual(invoice.id, "inv-new")
        XCTAssertEqual(invoice.amountSats, 1_000)
        let sent = try XCTUnwrap(transport.recorded().first)
        XCTAssertEqual(sent.url.path, "/api/v1/stores/st_1/invoices")
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: XCTUnwrap(sent.body)) as? [String: Any])
        XCTAssertEqual(body["amount"] as? String, "1000")
        XCTAssertEqual(body["currency"] as? String, "SATS")
        let metadata = body["metadata"] as? [String: Any]
        XCTAssertEqual(metadata?["ppxTest"] as? String, "1")
    }
}
