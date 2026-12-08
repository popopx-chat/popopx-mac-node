import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-04: the two knowledge routes on the real listener — auth, method
/// discipline, parameter validation before the facade, and byte-exact
/// forwarding. The stub facade records what it was handed; business-level
/// refusals ride back as `ok:false` reports at HTTP 200, like every other
/// console surface.
final class KnowledgeRoutesTests: XCTestCase {
    private let port: UInt16 = 19_250

    private func withServer(
        _ body: (KnowledgeStubFacade, _ token: String) async throws -> Void
    ) async throws {
        let facade = KnowledgeStubFacade()
        let server = LocalWebConsoleServer(facade: facade, port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(facade, token)
    }

    func testBothRoutesRefuseAnonymousCallers() async throws {
        try await withServer { _, _ in
            let control = try KnowledgeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.knowledgeControl, token: nil)
            XCTAssertEqual(control.status, 401)
            let upload = try KnowledgeProbe.http(
                port: port, method: "POST",
                path: ConsoleRoute.knowledgeUpload + "?collection=kb&filename=a.txt", token: nil)
            XCTAssertEqual(upload.status, 401)
        }
    }

    func testBothRoutesArePostOnly() async throws {
        try await withServer { _, token in
            let control = try KnowledgeProbe.http(
                port: port, method: "GET", path: ConsoleRoute.knowledgeControl, token: token)
            XCTAssertEqual(control.status, 405, "a stray navigation must not read the corpus")
            let upload = try KnowledgeProbe.http(
                port: port, method: "GET",
                path: ConsoleRoute.knowledgeUpload + "?collection=kb&filename=a.txt", token: token)
            XCTAssertEqual(upload.status, 405)
        }
    }

    func testUnknownVerbDiesBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let reply = try KnowledgeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.knowledgeControl,
                token: token, json: ["verb": "reindex"])
            XCTAssertEqual(reply.status, 400)
            let calls = await facade.controlCalls
            XCTAssertEqual(calls, 0, "an unknown verb must not reach the facade")
        }
    }

    func testImportWithoutACollectionDiesBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let reply = try KnowledgeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.knowledgeControl,
                token: token, json: ["verb": "import", "text": "hello"])
            XCTAssertEqual(reply.status, 400)
            let calls = await facade.controlCalls
            XCTAssertEqual(calls, 0)
        }
    }

    func testRemoveWithoutADocumentDiesBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let reply = try KnowledgeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.knowledgeControl,
                token: token, json: ["verb": "remove"])
            XCTAssertEqual(reply.status, 400)
            let calls = await facade.controlCalls
            XCTAssertEqual(calls, 0)
        }
    }

    func testControlForwardsNormalisedFieldsAndReturnsTheReport() async throws {
        try await withServer { facade, token in
            let reply = try KnowledgeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.knowledgeControl, token: token,
                json: ["verb": "  Search ", "collectionID": " kb1 ", "query": "knowledge",
                       "limit": 999])
            XCTAssertEqual(reply.status, 200)
            let recorded = await facade.lastControl
            let forwarded = try XCTUnwrap(recorded)
            XCTAssertEqual(forwarded.verb, "search", "the verb must be trimmed and lowercased")
            XCTAssertEqual(forwarded.collectionID, "kb1")
            XCTAssertEqual(forwarded.limit, KnowledgeLimits.maximumSearchLimit,
                           "a request may not widen the search limit past the cap")
            let body = try KnowledgeProbe.json(reply)
            XCTAssertEqual(body["ok"] as? Bool, true)
            XCTAssertEqual(body["detail"] as? String, "stub report")
            XCTAssertEqual(body["hits"] as? [[String: Any]] != nil, true)
        }
    }

    func testUploadRequiresQueryNamesAndABody() async throws {
        try await withServer { facade, token in
            let noQuery = try KnowledgeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.knowledgeUpload,
                token: token, body: Data("bytes".utf8))
            XCTAssertEqual(noQuery.status, 400)
            let noBody = try KnowledgeProbe.http(
                port: port, method: "POST",
                path: ConsoleRoute.knowledgeUpload + "?collection=kb&filename=a.txt",
                token: token, body: Data())
            XCTAssertEqual(noBody.status, 400)
            let uploads = await facade.uploadCalls
            XCTAssertEqual(uploads, 0, "a malformed upload must not reach the facade")
        }
    }

    func testUploadForwardsTheExactBytesAndNames() async throws {
        try await withServer { facade, token in
            let payload = Data("exact fixture bytes".utf8)
            let reply = try KnowledgeProbe.http(
                port: port, method: "POST",
                path: ConsoleRoute.knowledgeUpload + "?collection=kb1&filename=note.txt",
                token: token, body: payload)
            XCTAssertEqual(reply.status, 200)
            let recorded = await facade.lastUpload
            let forwarded = try XCTUnwrap(recorded)
            XCTAssertEqual(forwarded.collectionID, "kb1")
            XCTAssertEqual(forwarded.filename, "note.txt")
            XCTAssertEqual(forwarded.data, payload, "the route must forward the bytes verbatim")
            let body = try KnowledgeProbe.json(reply)
            XCTAssertEqual(body["ok"] as? Bool, true)
        }
    }

    func testOversizedUploadIsRefusedAtTheWire() async throws {
        try await withServer { facade, token in
            // The declared length alone trips the head-time cap; the bytes are
            // never buffered, so the probe deliberately withholds the body.
            let reply = try KnowledgeProbe.http(
                port: port, method: "POST",
                path: ConsoleRoute.knowledgeUpload + "?collection=kb&filename=big.bin",
                token: token, declaredLength: LocalWebConsoleServer.maxBodyBytes + 1)
            XCTAssertEqual(reply.status, 413, "the wire cap must refuse before the route ever runs")
            let uploads = await facade.uploadCalls
            XCTAssertEqual(uploads, 0)
        }
    }
}

/// Records what reached the facade; everything else is unused.
private actor KnowledgeStubFacade: NodeConsoleFacade {
    private(set) var controlCalls = 0
    private(set) var uploadCalls = 0
    private(set) var lastControl: KnowledgeControlRequest?
    private(set) var lastUpload: (collectionID: String, filename: String, data: Data)?

    func knowledgeControl(_ request: KnowledgeControlRequest) async -> KnowledgeControlReport {
        controlCalls += 1
        lastControl = request
        return KnowledgeControlReport(
            ok: true, verb: request.verb, detail: "stub report",
            hits: [KnowledgeSearchHit(
                documentID: "doc", collectionID: "kb1", title: "t",
                chunkIndex: 0, snippet: "s", score: 1.0)])
    }

    func knowledgeUpload(collectionID: String, filename: String, data: Data) async -> KnowledgeControlReport {
        uploadCalls += 1
        lastUpload = (collectionID, filename, data)
        return KnowledgeControlReport(ok: true, verb: "import", detail: "stub upload")
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("knowledge routes do not read the snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("knowledge routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("knowledge routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

private struct KnowledgeReply {
    let status: Int
    let body: String
}

private enum KnowledgeProbeError: Error { case setup(String) }

private enum KnowledgeProbe {
    static func json(_ reply: KnowledgeReply) throws -> [String: Any] {
        guard let data = reply.body.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw KnowledgeProbeError.setup("response is not a JSON object") }
        return object
    }

    static func http(
        port: UInt16, method: String, path: String, token: String?,
        json: [String: Any]? = nil, body rawBody: Data? = nil,
        declaredLength: Int? = nil
    ) throws -> KnowledgeReply {
        var payload = rawBody ?? Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw KnowledgeProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw KnowledgeProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw KnowledgeProbeError.setup("connect errno=\(errno)") }

        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
        if let token { request += "X-PPX-Token: \(token)\r\n" }
        if let declaredLength {
            request += "Content-Type: application/octet-stream\r\nContent-Length: \(declaredLength)\r\n"
        } else if !payload.isEmpty {
            request += "Content-Type: application/octet-stream\r\nContent-Length: \(payload.count)\r\n"
        } else if method == "POST" {
            request += "Content-Length: 0\r\n"
        }
        request += "\r\n"
        var outbound = Data(request.utf8)
        outbound.append(payload)
        let sent = outbound.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, outbound.count, 0) }
        guard sent == outbound.count else { throw KnowledgeProbeError.setup("send errno=\(errno)") }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        guard let text = String(data: response, encoding: .utf8),
              let headerEnd = text.range(of: "\r\n\r\n"),
              let statusLine = text.split(separator: "\r\n").first else {
            throw KnowledgeProbeError.setup("malformed response")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw KnowledgeProbeError.setup("no status line")
        }
        return KnowledgeReply(status: status, body: String(text[headerEnd.upperBound...]))
    }
}
