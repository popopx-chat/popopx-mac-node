import Foundation
import XCTest
@testable import PopopxMacNode

/// ROUND_P4_1/R4: the local channel threat boundary. The node owns exactly one
/// long-lived inbound channel — the SSE stream at `ConsoleRoute.events` — and
/// no protocol-switch endpoint. These tests prove, on the real loopback
/// listener, that a WebSocket upgrade is refused before any route runs (401
/// without a valid credential, 400 with one), that the attempt lands in the
/// console security audit log, and that the same credential still opens the
/// node's own stream — the allow control for the same admission gate.
final class ConsoleWebSocketBoundaryTests: XCTestCase {
    private let port: UInt16 = 19_261
    private var auditRoot: URL!

    private var auditURL: URL { auditRoot.appendingPathComponent("console-security.jsonl") }

    override func setUpWithError() throws {
        auditRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-console-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: auditRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let auditRoot { try? FileManager.default.removeItem(at: auditRoot) }
    }

    private func withServer(
        _ body: (WSBoundaryStubFacade, _ token: String, _ audit: RequestAuditLog) async throws -> Void
    ) async throws {
        let facade = WSBoundaryStubFacade()
        let audit = RequestAuditLog(url: auditURL)
        let server = LocalWebConsoleServer(facade: facade, port: port, securityAudit: audit)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(facade, token, audit)
    }

    // MARK: Refusals

    func testAnonymousUpgradeIsRefusedAndAudited() async throws {
        try await withServer { facade, _, audit in
            let reply = try WSProbe.upgrade(port: port, token: nil)
            XCTAssertEqual(reply.status, 401, "an unauthenticated upgrade must meet the same 401 wall")
            let rows = await audit.recent(limit: 10)
            XCTAssertTrue(
                rows.contains { $0.service == "console" && $0.action == "wsUpgradeRefused-unauthorized" && !$0.authenticated },
                "the refusal must be persisted, saw \(rows.map(\.action))"
            )
            let calls = await facade.controlCalls
            XCTAssertEqual(calls, 0, "no control facade call may run for a refused upgrade")
        }
    }

    func testWrongTokenUpgradeIsRefusedAndAudited() async throws {
        try await withServer { facade, _, audit in
            let reply = try WSProbe.upgrade(port: port, token: "bogus-token")
            XCTAssertEqual(reply.status, 401)
            let rows = await audit.recent(limit: 10)
            XCTAssertTrue(rows.contains {
                $0.action == "wsUpgradeRefused-unauthorized" && !$0.authenticated
            })
            let calls = await facade.controlCalls
            XCTAssertEqual(calls, 0)
        }
    }

    func testAuthenticatedUpgradeIsRefusedWithoutAProtocolSwitch() async throws {
        try await withServer { facade, token, audit in
            let reply = try WSProbe.upgrade(port: port, token: token)
            XCTAssertEqual(reply.status, 400, "no upgrade endpoint exists, even for the owner")
            XCTAssertTrue(reply.head.contains("400"), "the head must not be a 101 Switching Protocols")
            XCTAssertFalse(reply.head.lowercased().contains("101 switching"),
                           "no code path may answer with a protocol switch")
            XCTAssertTrue(reply.body.contains("No WebSocket endpoint"), "the refusal names itself: \(reply.body)")

            let rows = await audit.recent(limit: 10)
            XCTAssertTrue(rows.contains {
                $0.action == "wsUpgradeRefused-noEndpoint" && $0.authenticated
            }, "the post-auth probe must be audited as authenticated, saw \(rows.map(\.action))")

            let calls = await facade.controlCalls
            XCTAssertEqual(calls, 0, "the upgrade must die before any facade call")
        }
    }

    func testUpgradeOnAMutationPathNeverReachesTheFacade() async throws {
        try await withServer { facade, token, _ in
            // An upgrade-flavoured POST to a real mutating route: the hook runs
            // before method/path routing, so the name of the route cannot help.
            let reply = try WSProbe.request(
                port: port, method: "POST", path: ConsoleRoute.pairingRevoke,
                token: token, extraHeaders: [("Upgrade", "websocket"), ("Connection", "Upgrade, close")])
            XCTAssertEqual(reply.status, 400)
            let calls = await facade.controlCalls
            XCTAssertEqual(calls, 0, "a refused upgrade must not reach the revoke facade")
        }
    }

    // MARK: Allow control

    func testValidTokenStillOpensTheSseChannel() async throws {
        try await withServer { _, token, _ in
            let reply = try WSProbe.stream(port: port, path: ConsoleRoute.events, token: token, window: 3.0)
            XCTAssertEqual(reply.status, 200)
            let head = reply.head.lowercased()
            XCTAssertTrue(head.contains("content-type: text/event-stream"), "head was \(reply.head)")
            XCTAssertFalse(head.contains("101"), "SSE is the allow path, not a protocol switch")
            XCTAssertTrue(reply.body.contains("retry: 3000"),
                          "the stream opened and emitted its retry preamble, got \(reply.body)")
        }
    }

    func testAnonymousSseIsRefused() async throws {
        try await withServer { _, _, audit in
            let reply = try WSProbe.stream(port: port, path: ConsoleRoute.events, token: nil, window: 1.0)
            XCTAssertEqual(reply.status, 401, "the node's own stream is not exempt from admission")
            let rows = await audit.recent(limit: 10)
            XCTAssertTrue(rows.isEmpty, "an ordinary 401 is not an upgrade attempt and must not flood the new log")
        }
    }
}

// MARK: - Stub facade

private actor WSBoundaryStubFacade: NodeConsoleFacade {
    private(set) var controlCalls = 0

    func snapshot() async -> ConsoleSnapshot { fatalError("the R4 boundary tests never read the snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async { controlCalls += 1 }
    func cancelInstall() async { controlCalls += 1 }
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async { controlCalls += 1 }
    func rotatePairing() async -> PairingOffer? { controlCalls += 1; return nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { controlCalls += 1; return false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { controlCalls += 1; return settings }
    func submitWireCommand(_ text: String) async -> CommandResult {
        controlCalls += 1
        fatalError("a refused upgrade must never reach a wire command")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        controlCalls += 1
        fatalError("a refused upgrade must never reach an engine")
    }
    func openInFinder(path: String) async { controlCalls += 1 }
}

// MARK: - Raw socket probe

private struct WSProbeReply {
    let status: Int
    let head: String
    let body: String
}

private enum WSProbeError: Error { case setup(String) }

private enum WSProbe {
    static func upgrade(port: UInt16, token: String?) throws -> WSProbeReply {
        try request(
            port: port, method: "GET", path: ConsoleRoute.events, token: token,
            extraHeaders: [("Upgrade", "websocket"), ("Connection", "Upgrade, close"),
                           ("Sec-WebSocket-Version", "13"),
                           ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==")])
    }

    static func request(
        port: UInt16, method: String, path: String, token: String?,
        extraHeaders: [(String, String)] = []
    ) throws -> WSProbeReply {
        let connection = try open(port: port, timeout: 10)
        defer { Darwin.close(connection.descriptor) }
        var head = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
        if let token { head += "X-PPX-Token: \(token)\r\n" }
        for (name, value) in extraHeaders { head += "\(name): \(value)\r\n" }
        if method == "POST" { head += "Content-Length: 0\r\n" }
        if extraHeaders.contains(where: { $0.0.lowercased() == "connection" }) == false {
            head += "Connection: close\r\n"
        }
        head += "\r\n"
        try send(connection.descriptor, Data(head.utf8))
        let data = readUntilEOF(connection.descriptor)
        return parse(data)
    }

    /// Reads an SSE response for `window` seconds with a short per-recv timeout,
    /// then returns whatever arrived — the stream never sends EOF on its own.
    static func stream(port: UInt16, path: String, token: String?, window: TimeInterval) throws -> WSProbeReply {
        let connection = try open(port: port, timeout: window)
        defer { Darwin.close(connection.descriptor) }
        var head = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
        if let token { head += "X-PPX-Token: \(token)\r\n" }
        head += "\r\n"
        try send(connection.descriptor, Data(head.utf8))

        var data = Data()
        let deadline = Date().addingTimeInterval(window)
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while Date() < deadline {
            let count = Darwin.recv(connection.descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return parse(data)
    }

    private struct Connection {
        let descriptor: Int32
    }

    private static func open(port: UInt16, timeout: TimeInterval) throws -> Connection {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw WSProbeError.setup("socket errno=\(errno)") }
        var budget = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            Darwin.close(descriptor)
            throw WSProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(descriptor)
            throw WSProbeError.setup("connect errno=\(errno)")
        }
        return Connection(descriptor: descriptor)
    }

    private static func send(_ descriptor: Int32, _ data: Data) throws {
        let sent = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, data.count, 0) }
        guard sent == data.count else { throw WSProbeError.setup("send errno=\(errno)") }
    }

    private static func readUntilEOF(_ descriptor: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    private static func parse(_ data: Data) -> WSProbeReply {
        guard let text = String(data: data, encoding: .utf8),
              let headerEnd = text.range(of: "\r\n\r\n"),
              let statusLine = text.split(separator: "\r\n").first else {
            return WSProbeReply(status: -1, head: "", body: String(data: data, encoding: .utf8) ?? "")
        }
        let parts = statusLine.split(separator: " ")
        let status = parts.count >= 2 ? Int(parts[1]) ?? -1 : -1
        return WSProbeReply(
            status: status,
            head: String(text[..<headerEnd.upperBound]),
            body: String(text[headerEnd.upperBound...]))
    }
}
