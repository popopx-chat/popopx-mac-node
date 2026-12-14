import Foundation
import XCTest
@testable import PopopxMacNode

/// POPOPX Channels on the real listener: bearer gate, GET/POST discipline,
/// decode-before-facade, query trimming, range facts and the typed failure
/// class surviving the wire unchanged.
final class ChannelConsoleRoutesTests: XCTestCase {
    private let port: UInt16 = 19_292

    private func withServer(
        port override: UInt16? = nil,
        _ body: (ChannelStubFacade, _ token: String, _ port: UInt16) async throws -> Void
    ) async throws {
        let facade = ChannelStubFacade()
        let port = override ?? self.port
        let server = LocalWebConsoleServer(facade: facade, port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(facade, token, port)
    }

    private let readRoutes = [
        ConsoleRoute.channelsSnapshot, ConsoleRoute.channelFeed,
        ConsoleRoute.channelLinkQR, ConsoleRoute.channelManifest,
        ConsoleRoute.channelSegment, ConsoleRoute.channelCover
    ]
    private let writeRoutes = [
        ConsoleRoute.channelControl, ConsoleRoute.channelReceipt,
        ConsoleRoute.channelProof, ConsoleRoute.channelBTCPay
    ]

    func testChannelRoutesRefuseAnonymousCallers() async throws {
        // The console allows five unauthenticated failures before a 429, so
        // both sweeps stay under that cap and pin the 401 class itself.
        try await withServer { _, _, port in
            let probes: [(String, String)] = [
                ("GET", ConsoleRoute.channelsSnapshot),
                ("GET", ConsoleRoute.channelManifest),
                ("GET", ConsoleRoute.channelCover),
                ("POST", ConsoleRoute.channelControl),
                ("POST", ConsoleRoute.channelProof)
            ]
            for (method, path) in probes {
                let reply = try ChannelProbe.http(
                    port: port, method: method, path: path, token: nil)
                XCTAssertEqual(reply.status, 401, "\(method) \(path)")
            }
        }
        try await withServer(port: port + 1) { _, _, port in
            let probes: [(String, String)] = [
                ("GET", ConsoleRoute.channelFeed),
                ("GET", ConsoleRoute.channelLinkQR),
                ("GET", ConsoleRoute.channelSegment),
                ("POST", ConsoleRoute.channelReceipt),
                ("POST", ConsoleRoute.channelBTCPay)
            ]
            for (method, path) in probes {
                let reply = try ChannelProbe.http(
                    port: port, method: method, path: path, token: nil)
                XCTAssertEqual(reply.status, 401, "\(method) \(path)")
            }
        }
    }

    func testMethodDisciplineIsGetForReadsAndPostForWrites() async throws {
        try await withServer { _, token, port in
            for path in readRoutes {
                let write = try ChannelProbe.http(
                    port: port, method: "POST", path: path, token: token)
                XCTAssertEqual(write.status, 405, "POST \(path)")
                XCTAssertEqual(write.headers["allow"], "GET, HEAD", "Allow \(path)")
            }
            for path in writeRoutes {
                let read = try ChannelProbe.http(
                    port: port, method: "GET", path: path, token: token)
                XCTAssertEqual(read.status, 405, "GET \(path)")
                XCTAssertEqual(read.headers["allow"], "POST", "Allow \(path)")
            }
        }
    }

    func testSnapshotAnswersTheOwnerReadModel() async throws {
        try await withServer { _, token, port in
            let reply = try ChannelProbe.http(
                port: port, method: "GET", path: ConsoleRoute.channelsSnapshot, token: token)
            XCTAssertEqual(reply.status, 200)
            XCTAssertTrue(reply.headers["content-type"]?.contains("application/json") == true)
            let body = try ChannelProbe.json(reply)
            XCTAssertEqual(body["available"] as? Bool, true)
            let totals = body["totals"] as? [String: Any]
            XCTAssertEqual(totals?["channels"] as? Int, 1, "the stub snapshot keeps one channel")
            XCTAssertEqual(totals?["sats"] as? Int, 0, "the node never invents earnings")
        }
    }

    func testControlSuccessEchoesTheReportAndFailuresKeepTheirClass() async throws {
        try await withServer { facade, token, port in
            let created = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelControl, token: token,
                json: ["verb": "create_channel", "channel": "demo"])
            XCTAssertEqual(created.status, 200)
            let report = try ChannelProbe.json(created)
            XCTAssertEqual(report["ok"] as? Bool, true)
            XCTAssertEqual(report["verb"] as? String, "create_channel")
            XCTAssertEqual(report["token"] as? String, "tok-stub")
            let seen = await facade.controlCalls
            XCTAssertEqual(seen.last?.verb, "create_channel")
            XCTAssertEqual(seen.last?.channel, "demo")

            let classes: [(verb: String, status: Int, needle: String)] = [
                ("bogus_invalid", 400, "stub invalid"),
                ("bogus_refused", 403, "stub gate"),
                ("bogus_conflict", 409, "stub duplicate"),
                ("bogus_unavailable", 503, "no channel service"),
                ("bogus_tooLarge", 413, "stub cap")
            ]
            for entry in classes {
                let reply = try ChannelProbe.http(
                    port: port, method: "POST", path: ConsoleRoute.channelControl,
                    token: token, json: ["verb": entry.verb])
                XCTAssertEqual(reply.status, entry.status, entry.verb)
                let body = try ChannelProbe.json(reply)
                let error = body["error"] as? String ?? ""
                XCTAssertTrue(
                    error.contains(entry.needle),
                    "\(entry.verb) must carry the typed detail, got \(error)")
            }
        }
    }

    func testSegmentServesFullPartialAndUnsatisfiableRanges() async throws {
        try await withServer { facade, token, port in
            let full = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelSegment)?channel=demo&video=clip&name=seg.m4s&st=tok-sub",
                token: token)
            XCTAssertEqual(full.status, 200)
            XCTAssertEqual(full.body, Data("0123456789abcdef".utf8))
            XCTAssertEqual(full.headers["accept-ranges"], "bytes")
            XCTAssertEqual(full.headers["content-type"], "video/mp4")
            let fullCalls = await facade.segmentCalls
            XCTAssertEqual(fullCalls.last?.token, "tok-sub", "the subscriber token rides ?st=")

            let partial = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelSegment)?channel=demo&video=clip&name=seg.m4s",
                token: token, extraHeaders: ["Range": "bytes=4-7"])
            XCTAssertEqual(partial.status, 206)
            XCTAssertEqual(partial.body, Data("4567".utf8))
            XCTAssertEqual(partial.headers["content-range"], "bytes 4-7/16")
            XCTAssertEqual(partial.headers["accept-ranges"], "bytes")

            let unsatisfiable = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelSegment)?channel=demo&video=clip&name=seg.m4s",
                token: token, extraHeaders: ["Range": "bytes=99-"])
            XCTAssertEqual(unsatisfiable.status, 416)
            XCTAssertEqual(unsatisfiable.headers["content-range"], "bytes */*")
            XCTAssertEqual(unsatisfiable.headers["accept-ranges"], "bytes")
            let body = try ChannelProbe.json(unsatisfiable)
            XCTAssertEqual(body["status"] as? Int, 416)
        }
    }

    func testQueryTrimmingReachesTheFacade() async throws {
        try await withServer { facade, token, port in
            let reply = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelFeed)?channel=%20demo%20",
                token: token)
            XCTAssertEqual(reply.status, 200)
            let channels = await facade.feedChannels
            XCTAssertEqual(channels.last, "demo", "leading and trailing whitespace is trimmed")
            let body = try reply.bodyText()
            XCTAssertEqual(body.trimmingCharacters(in: .whitespacesAndNewlines), "[]")
        }
    }

    func testMediaRoutesAcceptTheQueryConsoleToken() async throws {
        try await withServer { _, token, port in
            let segment = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelSegment)?channel=demo&video=clip&name=seg.m4s&t=\(token)",
                token: nil)
            XCTAssertEqual(segment.status, 200, "an <img>/<video> URL authenticates with ?t=")
            let cover = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelCover)?channel=demo&video=clip&t=\(token)",
                token: nil)
            XCTAssertEqual(cover.status, 200)
            XCTAssertEqual(cover.headers["content-type"], "image/jpeg")
            XCTAssertEqual(cover.body, Data([0xFF, 0xD8, 0xFF]))
        }
    }

    func testLinkQRRefusesEmptyAndUnverifiedLinks() async throws {
        try await withServer { facade, token, port in
            let empty = try ChannelProbe.http(
                port: port, method: "GET", path: ConsoleRoute.channelLinkQR, token: token)
            XCTAssertEqual(empty.status, 400)
            let unverified = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelLinkQR)?link=not-a-link", token: token)
            XCTAssertEqual(unverified.status, 404, "an unverified payload never becomes a QR")

            let link = "popopx://channel?kind=follow&npub=npub1stub"
            let verified = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelLinkQR)?link=\(link.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")&size=512",
                token: token)
            XCTAssertEqual(verified.status, 200)
            XCTAssertEqual(verified.headers["content-type"], "image/png")
            XCTAssertEqual(verified.body.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))
            let sizes = await facade.linkQRPixelSizes
            XCTAssertEqual(sizes.last, 512, "the size parameter reaches the facade")
        }
    }

    func testManifestFailureClassSurvivesTheWire() async throws {
        try await withServer { _, token, port in
            let missing = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelManifest)?channel=demo&video=ghost", token: token)
            XCTAssertEqual(missing.status, 404)
            let unavailable = try ChannelProbe.http(
                port: port, method: "GET",
                path: "\(ConsoleRoute.channelManifest)?channel=dead&video=ghost", token: token)
            XCTAssertEqual(unavailable.status, 503)
        }
    }

    func testReceiptDecodesBeforeTheFacadeAndKeepsTheRefusalClass() async throws {
        try await withServer { facade, token, port in
            let empty = try ChannelProbe.http(
                port: port, method: "POST",
                path: ConsoleRoute.channelReceipt, token: token)
            XCTAssertEqual(empty.status, 400)

            let blank = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelReceipt, token: token,
                json: ["channel": "demo", "subscriber": "", "receipt": "popopx://btcpay"])
            XCTAssertEqual(blank.status, 400)
            let blankBody = try ChannelProbe.json(blank)
            XCTAssertTrue(
                (blankBody["error"] as? String ?? "").contains("required"),
                "the blank fields are named at the wire")
            var calls = await facade.receiptCalls
            XCTAssertEqual(calls.count, 0, "no incomplete receipt may reach the facade")

            let redeemed = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelReceipt, token: token,
                json: [
                    "channel": "demo", "subscriber": "ed25519-pub",
                    "receipt": "popopx://btcpay?kind=receipt&v=2&n=x&sku=com.popopx.channel.sub.monthly&q=1&tx=ab&t=1&ch=demo&vid=&x=2&e=zz&s=yy"
                ])
            XCTAssertEqual(redeemed.status, 200)
            let outcome = try ChannelProbe.json(redeemed)
            XCTAssertEqual(outcome["ok"] as? Bool, true)
            XCTAssertEqual(outcome["kind"] as? String, "membership")
            XCTAssertEqual(outcome["sats"] as? Int, 0, "the wire never carries money to trust")
            XCTAssertEqual(outcome["memberUntil"] as? String, "2027-01-13T00:00:00Z")
            calls = await facade.receiptCalls
            XCTAssertEqual(calls.last?.channel, "demo")
            XCTAssertEqual(calls.last?.subscriber, "ed25519-pub")
            XCTAssertTrue(calls.last?.text.hasPrefix("popopx://btcpay") == true)

            let refused = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelReceipt, token: token,
                json: [
                    "channel": "refuse", "subscriber": "ed25519-pub",
                    "receipt": "popopx://btcpay?kind=receipt&v=2"
                ])
            XCTAssertEqual(refused.status, 403, "a receipt that does not verify is a security refusal")
            let refusedBody = try ChannelProbe.json(refused)
            XCTAssertTrue(
                (refusedBody["error"] as? String ?? "").contains("does not verify"),
                "the typed detail survives")
        }
    }

    func testProofSubmissionsReachTheFacade() async throws {
        try await withServer { facade, token, port in
            let accepted = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelProof, token: token,
                json: [
                    "schema": "popopx.channel.proof.v1",
                    "task": "task-1", "channel": "demo", "worker": "worker-key",
                    "outputSha256": String(repeating: "a", count: 64),
                    "outputBytes": 1, "at": "2026-12-14T00:00:00Z", "signature": "sig"
                ])
            XCTAssertEqual(accepted.status, 200)
            let outcome = try ChannelProbe.json(accepted)
            XCTAssertEqual(outcome["ok"] as? Bool, true)
            XCTAssertEqual(outcome["status"] as? String, "accepted")

            let refused = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelProof, token: token,
                json: [
                    "schema": "popopx.channel.proof.v1",
                    "task": "bad", "channel": "demo", "worker": "worker-key",
                    "outputSha256": "00", "outputBytes": 1,
                    "at": "2026-12-14T00:00:00Z", "signature": "sig"
                ])
            XCTAssertEqual(refused.status, 403)
            let refusedBody = try ChannelProbe.json(refused)
            XCTAssertTrue(
                (refusedBody["error"] as? String ?? "").contains("proof does not verify"))
            let count = await facade.proofCount
            XCTAssertEqual(count, 2, "both submissions reach the facade; it decides")
        }
    }

    func testBTCPayDecodesBeforeTheFacadeAndKeepsTheRefusalClass() async throws {
        try await withServer { facade, token, port in
            let empty = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelBTCPay, token: token)
            XCTAssertEqual(empty.status, 400)

            let blank = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelBTCPay, token: token,
                json: ["channel": "demo", "action": " "])
            XCTAssertEqual(blank.status, 400)
            let blankBody = try ChannelProbe.json(blank)
            XCTAssertTrue(
                (blankBody["error"] as? String ?? "").contains("required"),
                "the blank fields are named at the wire")
            var calls = await facade.btcpayCalls
            XCTAssertEqual(calls.count, 0, "no incomplete request may reach the facade")

            let bound = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelBTCPay, token: token,
                json: ["channel": " demo ", "action": " bind "])
            XCTAssertEqual(bound.status, 200)
            let outcome = try ChannelProbe.json(bound)
            XCTAssertEqual(outcome["ok"] as? Bool, true)
            XCTAssertEqual(outcome["action"] as? String, "bind")
            calls = await facade.btcpayCalls
            XCTAssertEqual(calls.last?.channel, "demo", "the wire trims before the facade")
            XCTAssertEqual(calls.last?.action, "bind")

            let refused = try ChannelProbe.http(
                port: port, method: "POST", path: ConsoleRoute.channelBTCPay, token: token,
                json: ["channel": "refuse", "action": "bind", "derivationScheme": "zprv-test"])
            XCTAssertEqual(refused.status, 403, "a private-key-shaped wallet is a security refusal")
            let refusedBody = try ChannelProbe.json(refused)
            XCTAssertTrue(
                (refusedBody["error"] as? String ?? "").contains("PRIVATE key"),
                "the typed detail survives the wire")
        }
    }
}

// MARK: - Stub facade

private actor ChannelStubFacade: NodeConsoleFacade {
    private(set) var controlCalls: [ChannelControlRequest] = []
    private(set) var feedChannels: [String] = []
    private(set) var linkQRPixelSizes: [Int] = []
    private(set) var segmentCalls: [ChannelSegmentCall] = []
    private(set) var receiptCalls: [ChannelReceiptCall] = []
    private(set) var btcpayCalls: [ChannelBTCPayCall] = []
    private(set) var proofCount = 0

    struct ChannelSegmentCall: Sendable {
        let channel: String
        let video: String
        let name: String
        let range: String?
        let token: String?
    }

    struct ChannelReceiptCall: Sendable {
        let text: String
        let channel: String
        let subscriber: String
    }

    struct ChannelBTCPayCall: Sendable {
        let channel: String
        let action: String
        let derivationScheme: String?
    }

    func channelsSnapshot() async -> ChannelOwnerSnapshot {
        ChannelOwnerSnapshot(
            available: true,
            totals: ChannelSnapshotTotals(
                channels: 1, videos: 0, bytes: 0, subscribers: 0, openTasks: 0, sats: 0, tips: 0)
        )
    }

    func channelControl(_ request: ChannelControlRequest) async -> Result<ChannelControlReport, ChannelFailure> {
        controlCalls.append(request)
        switch request.verb {
        case "bogus_invalid": return .failure(.invalid("stub invalid"))
        case "bogus_refused": return .failure(.refused("stub gate"))
        case "bogus_conflict": return .failure(.conflict("stub duplicate"))
        case "bogus_unavailable": return .failure(.unavailable("no channel service"))
        case "bogus_tooLarge": return .failure(.tooLarge("stub cap"))
        default:
            return .success(ChannelControlReport(
                ok: true, verb: request.verb, detail: "stub",
                channel: request.channel, token: "tok-stub"))
        }
    }

    func channelFeed(channel: String) async -> Result<[ChannelUpdateFrame], ChannelFailure> {
        feedChannels.append(channel)
        return .success([])
    }

    func channelLinkQR(link: String, pixelSize: Int) async -> QRAsset? {
        linkQRPixelSizes.append(pixelSize)
        guard link.hasPrefix("popopx://channel") else { return nil }
        return QRAsset(
            png: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
            pixelSize: pixelSize
        )
    }

    func channelCoordination(channel: String, video: String) async -> Result<ChannelCoordination, ChannelFailure> {
        if channel == "dead" {
            return .failure(.unavailable("no channel service"))
        }
        return .failure(.notFound("no such video"))
    }

    func channelSegment(
        channel: String, video: String, name: String,
        rangeHeader: String?, token: String?
    ) async -> Result<ChannelSegmentAsset, ChannelFailure> {
        segmentCalls.append(ChannelSegmentCall(
            channel: channel, video: video, name: name, range: rangeHeader, token: token))
        let bytes = Data("0123456789abcdef".utf8)
        if let rangeHeader, rangeHeader == "bytes=99-" {
            return .failure(.range("the requested range starts past the file"))
        }
        if let rangeHeader, rangeHeader == "bytes=4-7" {
            return .success(ChannelSegmentAsset(
                data: bytes.subdata(in: 4..<8), contentType: "video/mp4",
                totalBytes: bytes.count, rangeLower: 4, rangeUpper: 7))
        }
        return .success(ChannelSegmentAsset(data: bytes, contentType: "video/mp4"))
    }

    func channelCover(channel: String, video: String) async -> Result<ChannelSegmentAsset, ChannelFailure> {
        .success(ChannelSegmentAsset(
            data: Data([0xFF, 0xD8, 0xFF]), contentType: "image/jpeg"))
    }

    func channelReceipt(
        _ text: String, channel: String, subscriberKey: String
    ) async -> Result<ChannelReceiptOutcome, ChannelFailure> {
        receiptCalls.append(ChannelReceiptCall(
            text: text, channel: channel, subscriber: subscriberKey))
        if channel == "refuse" {
            return .failure(.refused("the receipt does not verify against a pinned issuer"))
        }
        return .success(ChannelReceiptOutcome(
            ok: true, channel: channel, kind: "membership", sats: 0,
            memberUntil: "2027-01-13T00:00:00Z", envelopes: [],
            detail: "stub outcome"))
    }

    func channelBTCPay(
        _ request: ChannelBTCPayRequest
    ) async -> Result<ChannelBTCPayOutcome, ChannelFailure> {
        btcpayCalls.append(ChannelBTCPayCall(
            channel: request.channel, action: request.action,
            derivationScheme: request.derivationScheme))
        if request.channel == "refuse" {
            return .failure(.refused("the wallet scheme is an extended PRIVATE key"))
        }
        return .success(ChannelBTCPayOutcome(
            ok: true, action: request.action, detail: "stub outcome", autoUnlocked: 0))
    }

    func channelProof(_ proof: ChannelProofRequest) async -> Result<ChannelProofOutcome, ChannelFailure> {
        proofCount += 1
        if proof.task == "bad" {
            return .failure(.refused("the proof does not verify against the open task"))
        }
        return .success(ChannelProofOutcome(
            ok: true, task: proof.task, status: "accepted", detail: "stub proof"))
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("channel routes do not read the console snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("channel routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("channel routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

// MARK: - Raw-socket probe

private struct ChannelReply {
    let status: Int
    let headers: [String: String]
    let body: Data

    func bodyText() throws -> String {
        guard let text = String(data: body, encoding: .utf8) else {
            throw ChannelProbeError.setup("response body is not UTF-8")
        }
        return text
    }
}

private enum ChannelProbeError: Error {
    case setup(String)
}

private enum ChannelProbe {
    static func json(_ reply: ChannelReply) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: reply.body) as? [String: Any] else {
            throw ChannelProbeError.setup("response is not a JSON object")
        }
        return object
    }

    static func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        json: [String: Any]? = nil,
        extraHeaders: [String: String] = [:]
    ) throws -> ChannelReply {
        var payload = Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ChannelProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw ChannelProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw ChannelProbeError.setup("connect errno=\(errno)") }

        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
        if let token { request += "X-PPX-Token: \(token)\r\n" }
        for (name, value) in extraHeaders {
            request += "\(name): \(value)\r\n"
        }
        if !payload.isEmpty {
            request += "Content-Type: application/json\r\nContent-Length: \(payload.count)\r\n"
        } else if method == "POST" {
            request += "Content-Length: 0\r\n"
        }
        request += "\r\n"
        var outbound = Data(request.utf8)
        outbound.append(payload)
        let sent = outbound.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, outbound.count, 0) }
        guard sent == outbound.count else { throw ChannelProbeError.setup("send errno=\(errno)") }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        guard let headerEnd = response.range(of: Data("\r\n\r\n".utf8)) else {
            throw ChannelProbeError.setup("malformed response")
        }
        guard let head = String(data: response[..<headerEnd.lowerBound], encoding: .utf8) else {
            throw ChannelProbeError.setup("response head is not UTF-8")
        }
        let lines = head.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw ChannelProbeError.setup("no status line") }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw ChannelProbeError.setup("no status code")
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return ChannelReply(
            status: status, headers: headers,
            body: Data(response[headerEnd.upperBound...]))
    }
}
