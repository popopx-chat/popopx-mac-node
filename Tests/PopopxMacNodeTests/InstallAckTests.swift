import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-05: install start/cancel answer with the installer's own post-request
/// state. Before this slice both routes answered a fixed `ok:true` after a
/// fire-and-forget facade call, so a cancel against an idle installer and a
/// start that left nothing running were indistinguishable from success — the
/// audit called this out as failures going unreported.
final class InstallAckTests: XCTestCase {
    private func json(_ reply: (status: Int, body: String)?) -> [String: Any] {
        guard let reply, let data = reply.body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    func testStartReportsTheRealRunningPhase() async throws {
        let facade = InstallAckFacade(state: InstallState())
        let server = LocalWebConsoleServer(facade: facade, port: 19_220)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let reply = try ConsoleProbe.http(port: 19_220, method: "POST", path: ConsoleRoute.installStart, token: token)
        XCTAssertEqual(reply?.status, 200, reply?.body ?? "nil")
        let body = json(reply)
        XCTAssertEqual(body["ok"] as? Bool, true)
        XCTAssertEqual(body["phase"] as? String, "detecting", "the ack must carry the installer phase, not a fixed string")
        XCTAssertEqual(body["running"] as? Bool, true)
    }

    func testCancelWhileRunningIsAcknowledged() async throws {
        let facade = InstallAckFacade(state: InstallState(phase: .detecting, running: true))
        let server = LocalWebConsoleServer(facade: facade, port: 19_221)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let reply = try ConsoleProbe.http(port: 19_221, method: "POST", path: ConsoleRoute.installCancel, token: token)
        XCTAssertEqual(reply?.status, 200, reply?.body ?? "nil")
        let body = json(reply)
        XCTAssertEqual(body["ok"] as? Bool, true, "a running job received the cancel")
        XCTAssertEqual(body["phase"] as? String, "cancelled", "the settled state is reported honestly")
    }

    func testCancelWhileIdleIsNotAPretendSuccess() async throws {
        let facade = InstallAckFacade(state: InstallState())
        let server = LocalWebConsoleServer(facade: facade, port: 19_222)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let reply = try ConsoleProbe.http(port: 19_222, method: "POST", path: ConsoleRoute.installCancel, token: token)
        XCTAssertEqual(reply?.status, 200, reply?.body ?? "nil")
        let body = json(reply)
        XCTAssertEqual(body["ok"] as? Bool, false, "nothing was running; the page must be able to say so")
        XCTAssertEqual(body["phase"] as? String, "idle")
    }

    func testConsoleToastsRepeatTheNodePhase() {
        let page = WEBConsoleHTML.document
        XCTAssertTrue(page.contains("function installAckText(ack)"))
        XCTAssertTrue(page.contains("t(ack && ack.ok ? \"deployStarted\" : \"deployFailed\")"),
                      "a start that leaves nothing running must not toast as requested")
        XCTAssertTrue(page.contains("t(ack && ack.ok ? \"deployCancel\" : \"deployIdle\")"),
                      "a cancel with nothing to cancel must say so")
    }
}

/// Drives the two routes through the real installer state machine shape: start
/// moves idle → detecting/running, cancel settles a running job to cancelled.
/// The facade is an actor so the state transitions need no lock in async code.
private actor InstallAckFacade: NodeConsoleFacade {
    private var state: InstallState

    init(state: InstallState) { self.state = state }

    func startInstall() async {
        guard !state.running else { return }
        state = InstallState(phase: .detecting, running: true, progress: 0, startedAt: Date())
    }

    func cancelInstall() async {
        guard state.running else { return }
        state.phase = .cancelled
        state.running = false
    }

    func installStatus() async -> InstallState { state }

    func snapshot() async -> ConsoleSnapshot { fatalError("the install routes do not read the snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("the install routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult { fatalError("the install routes do not run engines") }
    func openInFinder(path: String) async {}
}

private enum ProbeError: Error { case setup(String) }

private enum ConsoleProbe {
    static func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?
    ) throws -> (status: Int, body: String)? {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw ProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw ProbeError.setup("connect errno=\(errno)") }

        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
        if let token { request += "X-PPX-Token: \(token)\r\n" }
        if method == "POST" {
            // The server refuses a body-carrying method without the header
            // (411); a bodyless POST declares zero, exactly as fetch() does.
            request += "Content-Length: 0\r\n"
        }
        request += "\r\n"
        let sent = request.withCString { Darwin.send(descriptor, $0, strlen($0), 0) }
        guard sent == request.utf8.count else { throw ProbeError.setup("send errno=\(errno)") }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        guard let text = String(data: response, encoding: .utf8),
              let headerEnd = text.range(of: "\r\n\r\n") else {
            throw ProbeError.setup("malformed response")
        }
        let header = String(text[..<headerEnd.lowerBound])
        let statusLine = header.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw ProbeError.setup("no status line")
        }
        return (status, String(text[headerEnd.upperBound...]))
    }
}
