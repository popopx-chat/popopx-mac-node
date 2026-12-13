import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-05d: a session cookie alone is ambient — a cross-site form can ride it —
/// so a cookie-authenticated mutation must echo the synchronizer token the
/// listener embedded in the page served to that session. An explicit bearer
/// header is not ambient and stays exempt (every route test keeps working).
final class ConsoleCSRFTests: XCTestCase {
    private let port: UInt16 = 19_230

    private func withServer(
        _ body: (LocalWebConsoleServer, _ token: String) async throws -> Void
    ) async throws {
        let facade = CSRFStubFacade()
        let server = LocalWebConsoleServer(facade: facade, port: port)
        try await server.start()
        let token = await server.token
        do {
            try await body(server, token)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    private func pageBody(token: String) throws -> Reply {
        try Probe.http(port: port, method: "GET", path: "/", headers: ["X-PPX-Token": token])
    }

    /// `ppx_console_session=SECRET` — the pair a browser would send back.
    private func sessionPair(from setCookie: String) throws -> String {
        guard let semi = setCookie.firstIndex(of: ";") else { return setCookie }
        return String(setCookie[..<semi])
    }

    private func csrf(in page: String) -> String? {
        guard let head = page.range(of: "var CSRF = \"") else { return nil }
        let rest = page[head.upperBound...]
        guard let tail = rest.range(of: "\";") else { return nil }
        return String(rest[..<tail.lowerBound])
    }

    func testBearerPageCarriesASynchronizerToken() async throws {
        try await withServer { _, token in
            let reply = try pageBody(token: token)
            XCTAssertEqual(reply.status, 200)
            let setCookie = try XCTUnwrap(reply.header("set-cookie"), "a bearer-opened page still receives a session cookie")
            XCTAssertTrue(setCookie.hasPrefix("\(LocalWebConsoleServer.sessionCookieName)="))
            XCTAssertFalse(reply.body.contains("/*PPX_CSRF*/\"\""),
                           "the serve-time slot must be replaced before the page leaves the listener")
            let served = try XCTUnwrap(csrf(in: reply.body))
            XCTAssertFalse(served.isEmpty, "the page must carry a non-empty synchronizer token")
        }
    }

    func testCookieMutationWithoutTheTokenIsRefused() async throws {
        try await withServer { _, token in
            let page = try pageBody(token: token)
            let cookie = try sessionPair(from: try XCTUnwrap(page.header("set-cookie")))
            let reply = try Probe.http(port: port, method: "POST",
                                       path: ConsoleRoute.installCancel,
                                       headers: ["Cookie": cookie])
            XCTAssertEqual(reply.status, 403, "the ambient cookie alone must not authorize a mutation — body: \(reply.body)")
        }
    }

    func testCookieMutationWithAWrongTokenIsRefused() async throws {
        try await withServer { _, token in
            let page = try pageBody(token: token)
            let cookie = try sessionPair(from: try XCTUnwrap(page.header("set-cookie")))
            let reply = try Probe.http(port: port, method: "POST",
                                       path: ConsoleRoute.installCancel,
                                       headers: ["Cookie": cookie, "X-PPX-CSRF": "not-the-served-token"])
            XCTAssertEqual(reply.status, 403, "a guessed or stale token must be refused")
        }
    }

    func testCookieMutationWithTheServedTokenSucceeds() async throws {
        try await withServer { _, token in
            let page = try pageBody(token: token)
            let cookie = try sessionPair(from: try XCTUnwrap(page.header("set-cookie")))
            let served = try XCTUnwrap(csrf(in: page.body))
            let reply = try Probe.http(port: port, method: "POST",
                                       path: ConsoleRoute.installCancel,
                                       headers: ["Cookie": cookie, "X-PPX-CSRF": served])
            XCTAssertEqual(reply.status, 200, "the served token must pass the gate — body: \(reply.body)")
            let body = json(reply)
            XCTAssertEqual(body["ok"] as? Bool, false, "the request reached the real handler (idle cancel)")
            XCTAssertEqual(body["phase"] as? String, "idle")
        }
    }

    func testBearerMutationNeedsNoToken() async throws {
        try await withServer { _, token in
            let reply = try Probe.http(port: port, method: "POST",
                                       path: ConsoleRoute.installCancel,
                                       headers: ["X-PPX-Token": token])
            XCTAssertEqual(reply.status, 200, "an explicit bearer is not ambient and must stay exempt")
        }
    }

    func testSecondTabKeepsTheFirstTabsSession() async throws {
        try await withServer { _, token in
            let first = try pageBody(token: token)
            let cookie = try sessionPair(from: try XCTUnwrap(first.header("set-cookie")))
            let served = try XCTUnwrap(csrf(in: first.body))

            let second = try Probe.http(port: port, method: "GET", path: "/", headers: ["Cookie": cookie])
            XCTAssertEqual(second.status, 200)
            XCTAssertNil(second.header("set-cookie"),
                         "a live session must not be rotated by a second page load")
            XCTAssertEqual(csrf(in: second.body), served,
                           "the second tab must embed the token of the session it actually holds")

            let reply = try Probe.http(port: port, method: "POST",
                                       path: ConsoleRoute.installCancel,
                                       headers: ["Cookie": cookie, "X-PPX-CSRF": served])
            XCTAssertEqual(reply.status, 200, "the first tab's token must still work after the second tab loads")
        }
    }

    private func json(_ reply: Reply) -> [String: Any] {
        guard let data = reply.body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }
}

/// Minimal facade: the install routes answer from state, nothing else is used.
private actor CSRFStubFacade: NodeConsoleFacade {
    private var state = InstallState()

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

private struct Reply {
    let status: Int
    let headers: [String: String]
    let body: String

    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

private enum ProbeError: Error { case setup(String) }

private enum Probe {
    static func http(
        port: UInt16,
        method: String,
        path: String,
        headers: [String: String]
    ) throws -> Reply {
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
        for (name, value) in headers { request += "\(name): \(value)\r\n" }
        if method == "POST" {
            // The server refuses a body-carrying method without the header
            // (411); a bodyless POST declares zero, exactly as fetch() does.
            request += "Content-Length: 0\r\n"
        }
        request += "\r\n"
        let sent = request.withCString { Darwin.send(descriptor, $0, strlen($0), 0) }
        guard sent == request.utf8.count else { throw ProbeError.setup("send errno=\(errno)") }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        guard let text = String(data: response, encoding: .utf8),
              let headerEnd = text.range(of: "\r\n\r\n") else {
            throw ProbeError.setup("malformed response")
        }
        let head = String(text[..<headerEnd.lowerBound])
        let lines = head.split(separator: "\r\n").map(String.init)
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw ProbeError.setup("no status line")
        }
        var parsed: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            parsed[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Reply(status: status, headers: parsed, body: String(text[headerEnd.upperBound...]))
    }
}
