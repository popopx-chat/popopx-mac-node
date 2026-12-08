//
//  WebConsoleBindTests.swift
//  The console's own socket. Every other test in this target is deliberately
//  socket-free, which is exactly how 1.0.0 shipped a console that refused to bind:
//  `NWListener(using:on:)` answers POSIX `EINVAL` when the `on:` port duplicates a
//  port already pinned in `parameters.requiredLocalEndpoint`, and the node treats a
//  failed bind as fatal.
//
//  These tests bind a port of their own instead of `NodeWire.consolePort`, so a node
//  already running on the build machine cannot decide the result. Binding is only half
//  of it: a console that binds is not yet a console that answers, so the later cases
//  put real requests on the wire and read the replies back.
//

import Foundation
import XCTest
@testable import PopopxMacNode

/// Satisfies `NodeConsoleFacade` without a node behind it. Nothing on the bind path
/// reads the facade, so a stub that answers nothing is the honest shape here.
private struct NoTrafficFacade: NodeConsoleFacade {
    func snapshot() async -> ConsoleSnapshot { fatalError("binding does not consult the node") }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("binding does not consult the node") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult { fatalError("binding does not consult the node") }
    func openInFinder(path: String) async {}
}

/// A facade whose event stream the test drives by hand, so a frame can be pushed
/// at a chosen moment instead of waiting on the node's own 20-second heartbeat.
private struct PushableFacade: NodeConsoleFacade {
    let stream: AsyncStream<ConsoleEvent>
    let continuation: AsyncStream<ConsoleEvent>.Continuation

    init() {
        let pipe = AsyncStream<ConsoleEvent>.makeStream()
        stream = pipe.stream
        continuation = pipe.continuation
    }

    func events() -> AsyncStream<ConsoleEvent> { stream }
    func snapshot() async -> ConsoleSnapshot { fatalError("the event route does not read the snapshot") }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("the event route does not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult { fatalError("the event route does not run engines") }
    func openInFinder(path: String) async {}
}

/// A raw loopback HTTP/1.1 client.
///
/// `URLSession` is the wrong instrument for these cases: it pools sockets,
/// follows the redirect and hides how a reply is framed. What is under test is
/// exactly which bytes reach the wire and when the console hangs up.
private enum WireError: Error { case setup(String) }

private struct WireResponse {
    let status: Int
    let headers: [String: String]
    var body: String = ""
}

private final class WireClient {
    private let descriptor: Int32
    private var buffer = Data()
    private var hungUp = false

    init(port: UInt16) throws {
        descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw WireError.setup("socket errno=\(errno)") }
        var budget = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw WireError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw WireError.setup("connect to port \(port) errno=\(errno)") }
    }

    func send(_ text: String) throws {
        var pending = Data(text.utf8)
        while !pending.isEmpty {
            let written = pending.withUnsafeBytes { raw in Darwin.write(descriptor, raw.baseAddress, raw.count) }
            guard written > 0 else { throw WireError.setup("write errno=\(errno)") }
            pending.removeFirst(written)
        }
    }

    /// The next response, body bytes consumed so the read after this one starts on
    /// a status line. `nil` means the console ended the stream without a reply.
    func respond() -> WireResponse? {
        guard let head = read(until: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: head.dropLast(2), as: UTF8.self).components(separatedBy: "\r\n")
        guard lines.first?.hasPrefix("HTTP/1.1 ") == true,
              let status = Int(lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? "")
        else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        guard let taken = consume(Int(headers["content-length"] ?? "0") ?? 0) else { return nil }
        return WireResponse(status: status, headers: headers, body: String(decoding: taken, as: UTF8.self))
    }

    /// The next SSE frame on this socket, or `nil` when the console ended the
    /// stream first. Frames are delimited by the blank line, and a stream has no
    /// `Content-Length`, so this is what proves the pipe is still open.
    func eventFrame() -> String? {
        guard let frame = read(until: Data("\n\n".utf8)) else { return nil }
        return String(decoding: frame.dropLast(2), as: UTF8.self)
    }

    func hangUp() {
        guard !hungUp else { return }
        hungUp = true
        Darwin.close(descriptor)
    }

    private func read(until marker: Data) -> Data? {
        while true {
            if let range = buffer.range(of: marker) {
                let head = Data(buffer[buffer.startIndex..<range.upperBound])
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                return head
            }
            guard fill() else { return nil }
        }
    }

    private func consume(_ bytes: Int) -> Data? {
        var taken = Data()
        var remaining = bytes
        while remaining > 0 {
            let chunk = min(remaining, buffer.count)
            taken.append(contentsOf: buffer.prefix(chunk))
            buffer.removeFirst(chunk)
            remaining -= chunk
            if remaining > 0, !fill() { return nil }
        }
        return taken
    }

    private func fill() -> Bool {
        var chunk = [UInt8](repeating: 0, count: 8 * 1_024)
        let count = Darwin.read(descriptor, &chunk, chunk.count)
        guard count > 0 else { return false }
        buffer.append(contentsOf: chunk[0..<count])
        return true
    }
}

final class WebConsoleBindTests: XCTestCase {
    func test_consoleReachesReadyOnThePinnedLoopbackPort() async throws {
        let server = LocalWebConsoleServer(facade: NoTrafficFacade(), port: 18997)
        do {
            try await server.start()
        } catch {
            let failure = error as NSError
            XCTFail("the console refused to bind: \(failure.domain)/\(failure.code) \(error.localizedDescription)")
            return
        }
        let listening = await server.isListening
        let bound = await server.boundConsolePort
        await server.stop()

        XCTAssertTrue(listening, "start() returned without a ready listener")
        XCTAssertEqual(bound, 18997, "the listener answered on a port other than the pinned one")
    }

    func test_stopReturnsPromptlyOnAConsoleThatNeverStarted() async {
        // The menu bar's Quit awaits this on the way out. A stop that blocks on
        // teardown that never happened is a process that cannot be quit.
        let server = LocalWebConsoleServer(facade: NoTrafficFacade(), port: 18998)
        let began = Date()
        await server.stop()
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "stop() stalled on a console that never bound")
    }

    func test_everyRequestOnItsOwnSocketIsAnswered() async throws {
        // Binding is not the same as replying, and replying once is not the same as
        // still being reachable. Two ways this went wrong: the reply was written and
        // the socket cancelled in the same breath, and `NWConnection.cancel`
        // discards bytes the kernel has not taken yet; and
        // `NWListener.newConnectionLimit` counts every socket it has ever handed
        // out, so a listener set to 64 stopped accepting at its 64th connection for
        // the rest of the process's life. So this asks many times, on many sockets.
        let server = LocalWebConsoleServer(facade: NoTrafficFacade(), port: 18999)
        try await server.start()
        var silent: [Int] = []
        for attempt in 1...70 {
            let client = try WireClient(port: 18999)
            try client.send("GET / HTTP/1.1\r\nHost: 127.0.0.1:18999\r\nConnection: close\r\n\r\n")
            if client.respond() == nil { silent.append(attempt) }
            client.hangUp()
        }
        await server.stop()

        XCTAssertEqual(silent, [], "these requests reached the node but never left it")
    }

    func test_oneKeepAliveSocketCarriesEveryRequest() async throws {
        // A browser keeps one socket for the page, its assets and its API calls, and
        // the writer used to allow exactly one response per socket and refuse the
        // rest, so request two onward was answered with nothing.
        let server = LocalWebConsoleServer(facade: NoTrafficFacade(), port: 19001)
        try await server.start()
        let client = try WireClient(port: 19001)
        var statuses: [Int] = []
        var framed: [Bool] = []
        for _ in 1...3 {
            try client.send("GET / HTTP/1.1\r\nHost: 127.0.0.1:19001\r\nConnection: keep-alive\r\n\r\n")
            guard let response = client.respond() else { break }
            statuses.append(response.status)
            framed.append(response.headers["content-length"] != nil)
        }
        client.hangUp()
        await server.stop()

        // A bare navigation is answered with the 401 wall, not a redirect to a
        // tokenised URL — and the wall is still answered on every request of the
        // keep-alive socket.
        XCTAssertEqual(statuses, [401, 401, 401], "a keep-alive socket stopped being answered")
        XCTAssertEqual(framed, [true, true, true], "a body without Content-Length cannot be framed")
    }

    func test_repeatedAuthFailuresTripA429WithRetryAfter() async throws {
        // A loopback process that keeps guessing must pay a growing penalty, or
        // the console token is a 32-byte secret with an unbounded oracle in
        // front of it. The first few misses stay ordinary 401s so a stale tab
        // never locks the owner out.
        let server = LocalWebConsoleServer(facade: PrivacyConsoleFacade(box: DecisionBox()), port: 19031)
        try await server.start()
        let token = await server.token
        var statuses: [Int] = []
        for _ in 1...5 {
            statuses.append(request(port: 19031, method: "GET", path: ConsoleRoute.health, token: nil)?.status ?? -1)
        }
        XCTAssertEqual(statuses, [401, 401, 401, 401, 401], "the first misses are ordinary walls")

        let blocked = request(port: 19031, method: "GET", path: ConsoleRoute.health, token: nil)
        XCTAssertEqual(blocked?.status, 429, "the sixth consecutive failure must be throttled")
        let retryAfter = Int(blocked?.headers["retry-after"] ?? "") ?? 0
        XCTAssertGreaterThanOrEqual(retryAfter, 1, "a 429 without Retry-After leaves the client no path")

        let valid = request(port: 19031, method: "GET", path: ConsoleRoute.health, token: token)
        XCTAssertEqual(valid?.status, 429, "the window is enforced before the credential is even read")
        await server.stop()
    }

    func test_aSuccessfulCallClearsTheAuthenticationThrottle() async throws {
        let server = LocalWebConsoleServer(facade: PrivacyConsoleFacade(box: DecisionBox()), port: 19032)
        try await server.start()
        let token = await server.token

        for _ in 1...4 {
            XCTAssertEqual(request(port: 19032, method: "GET", path: ConsoleRoute.health, token: nil)?.status, 401)
        }
        XCTAssertEqual(request(port: 19032, method: "GET", path: ConsoleRoute.health, token: token)?.status, 200)
        for _ in 1...4 {
            XCTAssertEqual(
                request(port: 19032, method: "GET", path: ConsoleRoute.health, token: nil)?.status, 401,
                "a success must restart the failure count, not merely pause it"
            )
        }
        await server.stop()
    }

    func test_healthCarriesARedactedDiagnosticsReport() async throws {
        // P1-07: `/api/health` answers with the node's redacted projection, and
        // the answer is still behind the bearer — diagnostics are not a side door.
        let server = LocalWebConsoleServer(facade: PrivacyConsoleFacade(box: DecisionBox()), port: 19041)
        try await server.start()
        let token = await server.token
        let anonymous = request(port: 19041, method: "GET", path: ConsoleRoute.health, token: nil)
        let authed = request(port: 19041, method: "GET", path: ConsoleRoute.health, token: token)
        await server.stop()

        XCTAssertEqual(anonymous?.status, 401)
        let body = try XCTUnwrap(authed?.body)
        XCTAssertEqual(authed?.status, 200)
        XCTAssertTrue(body.contains("\"diagnostics\""), "the health body lost its diagnostics section")
        XCTAssertTrue(body.contains("\"schema_version\":1"), "the report must carry its schema: \(body)")
        XCTAssertTrue(body.contains("\"scheduler\""))
        XCTAssertTrue(body.contains("\"dependencies\""))
        XCTAssertFalse(body.contains(token), "the bearer token reached the health body")
    }

    func test_foreignHostAndOriginAreRefusedBeforeTheCredential() async throws {
        // Loopback binding alone does not stop a hostile page: rebinding makes
        // its own name resolve to 127.0.0.1, and the browser then sends that
        // name in Host/Origin. Both must be refused ahead of the credential
        // gate, so a foreign authority never even learns whether a token works.
        let box = DecisionBox()
        let server = LocalWebConsoleServer(facade: PrivacyConsoleFacade(box: box), port: 19033)
        try await server.start()
        let token = await server.token

        func send(_ head: String, body: String = "") -> WireResponse? {
            guard let client = try? WireClient(port: 19033) else { return nil }
            defer { client.hangUp() }
            var text = head
            if body.isEmpty {
                text += "\r\n"
            } else {
                text += "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
            }
            guard (try? client.send(text)) != nil else { return nil }
            return client.respond()
        }

        let decisionBody = #"{"domain":"calendar","id":"ppx-pr-1","verb":"approve"}"#
        let foreignOrigin = send(
            "POST \(ConsoleRoute.privacyDecision) HTTP/1.1\r\n"
                + "Host: 127.0.0.1:19033\r\nOrigin: https://evil.example\r\n"
                + "\(NodeWire.consoleTokenHeader): \(token)\r\nConnection: close\r\n",
            body: decisionBody
        )
        XCTAssertEqual(foreignOrigin?.status, 403, "a cross-origin write must not reach the node")
        XCTAssertEqual(box.all, [])

        let foreignHost = send(
            "GET \(ConsoleRoute.snapshot) HTTP/1.1\r\n"
                + "Host: evil.example:19033\r\n\(NodeWire.consoleTokenHeader): \(token)\r\nConnection: close\r\n"
        )
        XCTAssertEqual(foreignHost?.status, 403, "a rebinding host name must be refused")

        let missingHost = send(
            "GET \(ConsoleRoute.snapshot) HTTP/1.1\r\n"
                + "\(NodeWire.consoleTokenHeader): \(token)\r\nConnection: close\r\n"
        )
        XCTAssertEqual(missingHost?.status, 400, "HTTP/1.1 without Host is malformed")

        let control = send(
            "GET \(ConsoleRoute.snapshot) HTTP/1.1\r\n"
                + "Host: 127.0.0.1:19033\r\nOrigin: http://127.0.0.1:19033\r\n"
                + "\(NodeWire.consoleTokenHeader): \(token)\r\nConnection: close\r\n"
        )
        XCTAssertEqual(control?.status, 200, "the loopback-origin control must pass")
        await server.stop()
    }

    func test_eventStreamStaysOpenAndCarriesFrames() async throws {
        // A console that answers requests can still have a dead live channel. The
        // read pump used to fall into `teardown()` the moment a socket became an
        // event pipe, which cancelled the channel `openEvents` had just built: the
        // browser received the `retry:` preamble, then an end of stream, and the
        // page reported 「实时通道已中断」 while `/api/health` still answered 200.
        // So the stream is held open here and pushed two frames through it, because
        // a preamble that arrives on a socket that is then closed proves nothing.
        let facade = PushableFacade()
        let server = LocalWebConsoleServer(facade: facade, port: 19003)
        try await server.start()
        let client = try WireClient(port: 19003)
        let token = await server.token
        try client.send("GET /api/events?t=\(token) HTTP/1.1\r\nHost: 127.0.0.1:19003\r\nAccept: text/event-stream\r\n\r\n")

        guard let head = client.respond() else {
            XCTFail("the event route never answered")
            client.hangUp()
            await server.stop()
            return
        }
        XCTAssertEqual(head.status, 200, "the event route is not a redirect and not a refusal")
        XCTAssertTrue(head.headers["content-type"]?.contains("text/event-stream") == true,
                      "a stream the browser is not told about is a stream it will not follow")
        let preamble = client.eventFrame()
        facade.continuation.yield(ConsoleEvent(channel: .system, message: "the pipe is still open"))
        let first = client.eventFrame()
        facade.continuation.yield(ConsoleEvent(channel: .engine, message: "and it carries more than one frame"))
        let second = client.eventFrame()
        // `streamCount` is the number `/api/health` prints as `viewers`, and it is
        // also what the per-socket cap releases from, so a stream that opens without
        // being registered is a stream that costs a socket forever.
        let watching = await server.streamCount
        // Reclaiming the slot: the next frame written to a socket whose reader has
        // gone is what fails, and that failure is what frees the channel. A node
        // with nothing to say notices only on its 20-second heartbeat, so the loop
        // keeps pushing until it does.
        client.hangUp()
        var released = -1
        for attempt in 0..<40 {
            released = await server.streamCount
            if released == 0 { break }
            facade.continuation.yield(ConsoleEvent(channel: .system, message: "reclaim probe \(attempt)"))
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        await server.stop()

        XCTAssertEqual(preamble, "retry: 3000", "a preamble is the whole stream once the pump tears it down")
        XCTAssertTrue(first?.hasPrefix("event: system") == true, "the pushed event never left the node")
        XCTAssertTrue(first?.contains("the pipe is still open") == true, "the frame reached the socket without its message")
        XCTAssertTrue(second?.hasPrefix("event: engine") == true,
                      "a stream that delivered one frame is not yet a stream that stays open")
        XCTAssertEqual(watching, 1, "the stream that delivered frames was not counted as a viewer")
        XCTAssertEqual(released, 0, "a viewer that hung up left its channel behind, and the socket cap counts from there")
    }

    func test_barePageNavigationLeaksNoTokenInAnyRedirect() async throws {
        // The defect this pins: an unauthenticated `GET /` used to answer
        // `302 Location: /?t=<token>`, putting the durable bearer into the
        // browser's history and every proxy or log that echoed the header.
        let server = LocalWebConsoleServer(facade: NoTrafficFacade(), port: 19005)
        try await server.start()
        let token = await server.token
        let displayURL = await server.url.absoluteString
        let client = try WireClient(port: 19005)
        try client.send("GET / HTTP/1.1\r\nHost: 127.0.0.1:19005\r\nConnection: close\r\n\r\n")
        let reply = client.respond()
        client.hangUp()
        await server.stop()

        XCTAssertEqual(reply?.status, 401, "a bare navigation must hit the wall, not a redirect")
        XCTAssertNil(reply?.headers["location"], "a Location header is exactly how the token used to leak")
        let headersAndBody = (reply.map { Array($0.headers.values).joined(separator: "\n") + "\n" + $0.body }) ?? ""
        XCTAssertFalse(headersAndBody.contains(token), "the bearer token reached a response header or body")
        XCTAssertFalse(displayURL.contains(token), "the displayed console URL still embeds the token")
        XCTAssertFalse(displayURL.contains("?t="), "the displayed console URL still advertises a token parameter")
    }

    func test_exchangeCodeTradesOnceForASessionCookie() async throws {
        // The replacement flow: `browserURL()` mints a one-time `?c=` code, the
        // browser redeems it for an HttpOnly cookie, and everything subsequent —
        // page, API, stream — authenticates with that cookie.
        // `/api/health` reads the snapshot, so this one uses the facade that has one.
        let server = LocalWebConsoleServer(facade: PrivacyConsoleFacade(box: DecisionBox()), port: 19011)
        try await server.start()
        let token = await server.token
        let exchange = await server.browserURL()
        let code = try XCTUnwrap(
            URLComponents(url: exchange, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == LocalWebConsoleServer.exchangeQueryName }?.value
        )
        XCTAssertFalse(exchange.absoluteString.contains(token), "the exchange URL must not carry the bearer")

        let client = try WireClient(port: 19011)
        try client.send("GET /?c=\(code) HTTP/1.1\r\nHost: 127.0.0.1:19011\r\nConnection: keep-alive\r\n\r\n")
        let redirect = try XCTUnwrap(client.respond(), "the exchange route never answered")
        XCTAssertEqual(redirect.status, 302, "a valid exchange code is a redirect to the clean page")
        XCTAssertEqual(redirect.headers["location"], "/", "the redirect target must not carry a credential")
        let setCookie = try XCTUnwrap(redirect.headers["set-cookie"], "the exchange must mint a session")
        XCTAssertTrue(setCookie.contains("\(LocalWebConsoleServer.sessionCookieName)="),
                      "the wrong cookie name would never be sent back: \(setCookie)")
        XCTAssertTrue(setCookie.contains("HttpOnly"), "a session cookie JavaScript can read is a token again")
        XCTAssertTrue(setCookie.contains("SameSite=Strict"), "another site must not ride the session")

        let cookie = String(setCookie.split(separator: ";").first ?? "")
        try client.send("GET / HTTP/1.1\r\nHost: 127.0.0.1:19011\r\nCookie: \(cookie)\r\nConnection: keep-alive\r\n\r\n")
        let page = try XCTUnwrap(client.respond())
        XCTAssertEqual(page.status, 200, "the session cookie must open the page")
        XCTAssertTrue(page.headers["content-type"]?.contains("text/html") == true,
                      "the page that opened is not the console document")
        try client.send("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:19011\r\nCookie: \(cookie)\r\nConnection: close\r\n\r\n")
        let health = try XCTUnwrap(client.respond())
        client.hangUp()
        await server.stop()

        XCTAssertEqual(health.status, 200, "the same session must carry the API, or the page cannot render")
    }

    func test_exchangeCodeIsSingleUse() async throws {
        let server = LocalWebConsoleServer(facade: NoTrafficFacade(), port: 19012)
        try await server.start()
        let exchange = await server.browserURL()
        let code = try XCTUnwrap(
            URLComponents(url: exchange, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == LocalWebConsoleServer.exchangeQueryName }?.value
        )
        let first = try WireClient(port: 19012)
        try first.send("GET /?c=\(code) HTTP/1.1\r\nHost: 127.0.0.1:19012\r\nConnection: close\r\n\r\n")
        let redeemed = first.respond()
        first.hangUp()
        let replay = try WireClient(port: 19012)
        try replay.send("GET /?c=\(code) HTTP/1.1\r\nHost: 127.0.0.1:19012\r\nConnection: close\r\n\r\n")
        let second = replay.respond()
        replay.hangUp()
        await server.stop()

        XCTAssertEqual(redeemed?.status, 302, "the first redemption is the flow")
        XCTAssertEqual(second?.status, 401, "a redeemed exchange code must be dead on the wire")
        XCTAssertNil(second?.headers["set-cookie"], "a replay must not mint a second session")
    }

    func testHeadlessTokenFileIsOwnerOnlyAndRemovable() throws {
        // Headless nodes have no menu bar to copy the token from, and the token
        // must never reach stdout — so the handoff file is the whole channel,
        // and its permissions are part of the contract.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-console-token-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("console-token")

        XCTAssertTrue(ConsoleCredentialFile.write("tok-abc_123", to: file),
                      "the headless handoff must write into a fresh directory")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600,
                       "a group- or world-readable console token is the leak this file exists to avoid")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "tok-abc_123\n")

        ConsoleCredentialFile.remove(at: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                       "a clean exit must remove the handoff file")
        ConsoleCredentialFile.remove(at: file) // removing an absent file is not an error
    }

    func test_bearerPageLoadStillWorksAndMintsASession() async throws {
        // The explicit handoff path — a pasted `?t=` URL or an integration's
        // header — keeps working, and leaves the browser holding a cookie so the
        // page's own fetches need no token.
        let server = LocalWebConsoleServer(facade: NoTrafficFacade(), port: 19013)
        try await server.start()
        let token = await server.token
        let tokenised = await server.tokenisedURL.absoluteString
        XCTAssertTrue(tokenised.contains("?t=\(token)"),
                      "the explicit handoff URL must still carry the token, got \(tokenised)")
        let client = try WireClient(port: 19013)
        try client.send("GET /?t=\(token) HTTP/1.1\r\nHost: 127.0.0.1:19013\r\nConnection: close\r\n\r\n")
        let page = client.respond()
        client.hangUp()
        await server.stop()

        XCTAssertEqual(page?.status, 200, "the tokenised handoff must keep working")
        XCTAssertTrue(page?.headers["set-cookie"]?.contains("HttpOnly") == true,
                      "a tokenised load must leave a session cookie behind, got \(page?.headers ?? [:])")
    }
}

// MARK: - The console decision route

/// Records the `domain / id / verb` triples the console forwards, which is the whole
/// contract of `/api/privacy/decision`: the page names a proposal and the node decides
/// what that names.
private final class DecisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    var status = 200
    var message = "已执行 / applied"

    func note(domain: String, id: String, verb: String) {
        lock.lock(); seen.append("\(domain)|\(id)|\(verb)"); lock.unlock()
    }

    var all: [String] { lock.lock(); defer { lock.unlock() }; return seen }
}

private struct PrivacyConsoleFacade: NodeConsoleFacade {
    let box: DecisionBox

    func snapshot() async -> ConsoleSnapshot { PrivacyConsoleFacade.stubSnapshot() }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }

    func privacyDecision(domain: String, id: String, verb: String) async -> PrivacyToolResponse {
        box.note(domain: domain, id: id, verb: verb)
        return PrivacyToolResponse(ok: box.status == 200, status: box.status,
                                   fields: ["message": .string(box.message)])
    }

    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult {
        fatalError("the decision route does not run commands")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the decision route does not run engines")
    }
    func openInFinder(path: String) async {}

    static func stubSnapshot() -> ConsoleSnapshot {
        let profile = MacHardwareProfile(
            chipName: "M4 Pro", modelIdentifier: "Mac16,7", cpuArchitecture: "arm64",
            logicalCPUCount: 14, physicalCPUCount: 14, performanceCoreCount: 10,
            efficiencyCoreCount: 4, memoryTotal: ByteCount(48 * 1024 * 1024 * 1024),
            freeDisk: ByteCount(512 * 1024 * 1024 * 1024),
            totalDisk: ByteCount(1024 * 1024 * 1024 * 1024),
            systemVolumeName: "Macintosh HD",
            operatingSystem: "macOS 26.1", kernelVersion: "27.0.0", serialMasked: "•••••••4"
        )
        return ConsoleSnapshot(
            node: NodeIdentity(nodeId: "test-node", publicKey: "test-key", displayName: "Test Node"),
            hardware: profile,
            plan: ModelPlan.recommend(for: profile),
            load: SystemLoad(cpuLoadPercent: 12, memoryUsed: ByteCount(8 * 1024 * 1024 * 1024),
                             memoryPressure: .nominal, activeProcessCount: 240),
            toolchain: [],
            install: InstallState(),
            bridge: BridgeStatus(daemon: .running),
            pairing: nil,
            pairedDevices: [],
            descriptors: [],
            engines: [],
            settings: NodeSettings(),
            mesh: MeshSummary(),
            recentResults: [],
            lockdowns: [],
            vaults: [],
            consoleURL: "http://127.0.0.1:18920/"
        )
    }
}

extension WebConsoleBindTests {
    /// One console, one request, one reply. `token: nil` sends the request without a
    /// bearer, which is the case that must never reach the ledger.
    private func post(port: UInt16, path: String, body: String, token: String?) -> WireResponse? {
        guard let client = try? WireClient(port: port) else { return nil }
        defer { client.hangUp() }
        var request = "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
        if let token { request += "\(NodeWire.consoleTokenHeader): \(token)\r\n" }
        request += "Connection: close\r\n\r\n\(body)"
        guard (try? client.send(request)) != nil else { return nil }
        return client.respond()
    }

    private func request(port: UInt16, method: String, path: String, token: String?) -> WireResponse? {
        guard let client = try? WireClient(port: port) else { return nil }
        defer { client.hangUp() }
        var line = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
        if let token { line += "\(NodeWire.consoleTokenHeader): \(token)\r\n" }
        line += "Connection: close\r\n\r\n"
        guard (try? client.send(line)) != nil else { return nil }
        return client.respond()
    }

    func test_privacyDecisionNeedsTheBearerToken() async throws {
        let box = DecisionBox()
        let server = LocalWebConsoleServer(facade: PrivacyConsoleFacade(box: box), port: 19007)
        try await server.start()
        let token = await server.token
        let anonymous = post(port: 19007, path: ConsoleRoute.privacyDecision,
                             body: "{\"domain\":\"calendar\",\"id\":\"ppx-pr-1\",\"verb\":\"approve\"}",
                             token: nil)
        let wrong = post(port: 19007, path: ConsoleRoute.privacyDecision,
                         body: "{\"domain\":\"calendar\",\"id\":\"ppx-pr-1\",\"verb\":\"approve\"}",
                         token: token + "deadbeef")
        await server.stop()

        XCTAssertEqual(anonymous?.status, 401, "an unauthenticated loopback call is not the operator")
        XCTAssertEqual(wrong?.status, 401, "a near-miss token must fail the same way")
        XCTAssertEqual(box.all, [], "a refused call must not have reached the node at all")
    }

    func test_privacyDecisionAnswersNothingToGET() async throws {
        let box = DecisionBox()
        let server = LocalWebConsoleServer(facade: PrivacyConsoleFacade(box: box), port: 19008)
        try await server.start()
        let token = await server.token
        let got = request(port: 19008, method: "GET", path: ConsoleRoute.privacyDecision, token: token)
        let preflight = request(port: 19008, method: "OPTIONS", path: ConsoleRoute.privacyDecision, token: token)
        await server.stop()

        XCTAssertEqual(got?.status, 405, "a decision is a write; a navigation must not perform one")
        XCTAssertEqual(preflight?.status, 405, "another document's preflight is not an approval")
        XCTAssertEqual(box.all, [])
    }

    func test_privacyDecisionRefusesEveryMalformedTriple() async throws {
        let box = DecisionBox()
        let server = LocalWebConsoleServer(facade: PrivacyConsoleFacade(box: box), port: 19009)
        try await server.start()
        let token = await server.token
        // Each of these is a value the page cannot produce, so a caller that sends one
        // is not the page: an id that could traverse, a verb that is not approve or
        // reject, a namespace the ledger has no table for, and a body missing a field.
        let bodies = [
            "{\"domain\":\"calendar\",\"id\":\"../../etc/passwd\",\"verb\":\"approve\"}",
            "{\"domain\":\"calendar\",\"id\":\"ppx-pr-1\",\"verb\":\"delete\"}",
            "{\"domain\":\"secrets\",\"id\":\"ppx-pr-1\",\"verb\":\"approve\"}",
            "{\"domain\":\"calendar\",\"verb\":\"approve\"}",
            "{\"domain\":\"calendar\",\"id\":\"\",\"verb\":\"approve\"}",
            "not json"
        ]
        var statuses: [Int] = []
        for body in bodies {
            statuses.append(post(port: 19009, path: ConsoleRoute.privacyDecision,
                                 body: body, token: token)?.status ?? 0)
        }
        await server.stop()

        XCTAssertEqual(statuses, [Int](repeating: 400, count: bodies.count),
                       "a malformed triple must be refused before the node is asked, got \(statuses)")
        XCTAssertEqual(box.all, [], "nothing malformed reached the ledger")
    }

    func test_privacyDecisionForwardsThePagesTripleAndRefreshesThePanel() async throws {
        let box = DecisionBox()
        let server = LocalWebConsoleServer(facade: PrivacyConsoleFacade(box: box), port: 19010)
        try await server.start()
        let token = await server.token
        let accepted = post(port: 19010, path: ConsoleRoute.privacyDecision,
                            body: "{\"domain\":\"calendar\",\"id\":\"ppx-pr-7\",\"verb\":\"approve\"}",
                            token: token)
        box.status = 409
        box.message = "提案已过期（15 分钟）/ proposal expired"
        let stale = post(port: 19010, path: ConsoleRoute.privacyDecision,
                         body: "{\"domain\":\"workspace\",\"id\":\"ppx-pr-8\",\"verb\":\"reject\"}",
                         token: token)
        await server.stop()

        // The route's job is the triple and nothing else: the receipt the ledger
        // demands is minted inside the node, so it is absent from this request body.
        XCTAssertEqual(box.all, ["calendar|ppx-pr-7|approve", "workspace|ppx-pr-8|reject"])
        XCTAssertEqual(accepted?.status, 200)
        XCTAssertTrue(accepted?.body.contains("已执行") == true,
                      "the panel paints this string, got \(accepted?.body ?? "nil")")
        XCTAssertTrue(accepted?.body.contains("\"privacy\"") == true,
                      "the reply must carry a fresh snapshot or the panel keeps a spent card on screen")
        XCTAssertEqual(stale?.status, 200, "a refused decision is still an answered request")
        XCTAssertTrue(stale?.body.contains("\"status\":409") == true,
                      "the engine's verdict travels in `status` so the panel can tell 409 from 403: \(stale?.body ?? "nil")")
    }
}

/// A facade that hands the console one live pairing offer, so the served document can
/// be read the way the browser reads it.
private struct PairingConsoleFacade: NodeConsoleFacade {
    let offer: PairingOffer

    func snapshot() async -> ConsoleSnapshot {
        var snap = PrivacyConsoleFacade.stubSnapshot()
        snap.pairing = offer
        return snap
    }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func rotatePairing() async -> PairingOffer? { offer }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult {
        fatalError("the pairing route does not run commands")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the pairing route does not run engines")
    }
    func openInFinder(path: String) async {}
}

extension WebConsoleBindTests {
    /// The wire fact behind the card: the console's own encoder is the flagged one, so
    /// a browser — and nothing on disk — receives the envelope the card prints and the
    /// mask the toast prints. `OpaquePairingTests` covers the store side.
    func test_servedPairingCardCarriesTheOpaqueLink() async throws {
        let issued = Date(timeIntervalSince1970: 1_766_400_000)
        let body = Data(#"{"link":"popopx:/i#a/b","node":"ppxnode-1","v":6}"#.utf8)
        let offer = PairingOffer(
            code: "\(NodeWire.pairingCodePrefix)-\(TextKit.base64URL(body)).\(String(repeating: "A", count: 86))",
            invitationURI: "popopx:/invitation#/?v=6-8&smp=smp://smp8.popopx.chat:443/abcdef",
            nodePublicKey: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8",
            issuedAt: issued,
            expiresAt: issued.addingTimeInterval(900)
        )
        let port: UInt16 = 19013
        let server = LocalWebConsoleServer(facade: PairingConsoleFacade(offer: offer), port: port)
        try await server.start()
        let snapshot = request(port: port, method: "GET", path: ConsoleRoute.snapshot, token: await server.token)
        let rotated = post(port: port, path: ConsoleRoute.pairingRotate, body: "{}", token: await server.token)
        let anonymous = request(port: port, method: "GET", path: ConsoleRoute.snapshot, token: nil)
        await server.stop()

        XCTAssertEqual(anonymous?.status, 401, "control: the console must not answer without the bearer")
        XCTAssertEqual(snapshot?.status, 200, "the snapshot route did not answer")
        let pairing = try XCTUnwrap(paired(in: snapshot?.body), "the served snapshot lost its pairing card")
        let link = try XCTUnwrap(pairing["pairingLink"] as? String, "the served pairing card carries no envelope")
        XCTAssertTrue(link.hasPrefix(OpaquePairingCodec.linkPrefix), "the served link is not the published form")
        XCTAssertFalse(link.contains(NodeWire.pairingCodePrefix), "the envelope holds the credential itself")
        XCTAssertEqual(try OpaquePairingCodec.openPairing(link), offer.code, "the served link must open back to the credential")
        XCTAssertEqual(pairing["pairingMask"] as? String, OpaquePairingCodec.mask(link))
        // The drawer needs the raw values, so they stay served — they are simply no
        // longer what the card shows or what the QR encodes.
        XCTAssertEqual(pairing["code"] as? String, offer.code)

        let rotatedPairing = try XCTUnwrap(paired(in: rotated?.body), "rotate must answer with the offer itself")
        XCTAssertNotNil(rotatedPairing["pairingLink"] as? String, "the rotate reply has no link for the toast to mask")
    }

    private func paired(in body: String?) throws -> [String: Any]? {
        guard let body, let root = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else {
            return nil
        }
        // `/api/pairing/rotate` answers with the offer, `/api/snapshot` with the snapshot.
        return (root["pairing"] as? [String: Any]) ?? (root["code"] != nil ? root : nil)
    }
}

// MARK: - The signed-update and Discover routes

/// Records which call the console forwarded after authentication. The update routes'
/// whole contract is: the page names a verb, and the node mints everything else —
/// the verdict, the receipt and the download.
private final class UpdateRouteBox: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []

    func note(_ value: String) {
        lock.lock(); seen.append(value); lock.unlock()
    }

    var all: [String] { lock.lock(); defer { lock.unlock() }; return seen }
}

private struct UpdateConsoleFacade: NodeConsoleFacade {
    let box: UpdateRouteBox

    func snapshot() async -> ConsoleSnapshot { PrivacyConsoleFacade.stubSnapshot() }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }

    func updateStatus() async -> UpdateSnapshot {
        UpdateSnapshot(enabled: true, usable: true, manifestHost: "updates.popopx.test")
    }

    func updateCheck() async -> UpdateCheckReport {
        UpdateCheckReport(
            outcome: "available", detail: "v9.9.9",
            update: UpdateSnapshot(enabled: true, usable: true, manifestHost: "updates.popopx.test")
        )
    }

    func updateDecision(verb: String) async -> UpdateDecisionReport {
        box.note("update:\(verb)")
        return UpdateDecisionReport(
            outcome: "snoozed", ok: true, detail: "已推迟 / snoozed",
            update: UpdateSnapshot(enabled: true, usable: true)
        )
    }

    func discoverStatus() async -> DiscoverSnapshot {
        DiscoverSnapshot(enabled: true, itemCount: 2)
    }

    func discoverRefresh() async -> DiscoverRefreshReport {
        box.note("discover")
        return DiscoverRefreshReport(
            outcome: "refreshed", itemCount: 2, detail: "items=2 new=2",
            discover: DiscoverSnapshot(enabled: true, itemCount: 2)
        )
    }

    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult {
        fatalError("the update routes do not run commands")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the update routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

extension WebConsoleBindTests {
    func test_updateCheckIsAWriteRouteThatStillNeedsTheBearer() async throws {
        let box = UpdateRouteBox()
        let port: UInt16 = 19021
        let server = LocalWebConsoleServer(facade: UpdateConsoleFacade(box: box), port: port)
        try await server.start()
        let token = await server.token
        let checked = post(port: port, path: ConsoleRoute.updateCheck, body: "{}", token: token)
        let got = request(port: port, method: "GET", path: ConsoleRoute.updateCheck, token: token)
        let anonymous = post(port: port, path: ConsoleRoute.updateCheck, body: "{}", token: nil)
        await server.stop()

        XCTAssertEqual(checked?.status, 200, "the check route did not answer")
        XCTAssertTrue(checked?.body.contains("\"outcome\":\"available\"") == true,
                      "the report's outcome must reach the page: \(checked?.body ?? "nil")")
        XCTAssertTrue(checked?.body.contains("\"update\"") == true,
                      "the reply must carry a fresh update snapshot or the panel keeps stale state")
        XCTAssertEqual(got?.status, 405, "a check costs a public fetch; a navigation must not run one")
        XCTAssertEqual(anonymous?.status, 401, "an unauthenticated loopback call is not the operator")
    }

    func test_updateDecisionForwardsOnlyAnAdmissibleVerb() async throws {
        let box = UpdateRouteBox()
        let port: UInt16 = 19022
        let server = LocalWebConsoleServer(facade: UpdateConsoleFacade(box: box), port: port)
        try await server.start()
        let token = await server.token
        let approved = post(port: port, path: ConsoleRoute.updateDecision,
                            body: "{\"verb\":\"approve\"}", token: token)
        let snoozed = post(port: port, path: ConsoleRoute.updateDecision,
                           body: "{\"verb\":\"  snooze  \"}", token: token)
        let unknown = post(port: port, path: ConsoleRoute.updateDecision,
                           body: "{\"verb\":\"delete\"}", token: token)
        let malformed = post(port: port, path: ConsoleRoute.updateDecision,
                             body: "not json", token: token)
        let anonymous = post(port: port, path: ConsoleRoute.updateDecision,
                             body: "{\"verb\":\"approve\"}", token: nil)
        await server.stop()

        XCTAssertEqual(box.all, ["update:approve", "update:snooze"],
                       "the route trims whitespace and forwards nothing else")
        XCTAssertEqual(approved?.status, 200)
        XCTAssertEqual(snoozed?.status, 200, "a padded but admissible verb still reaches the node")
        XCTAssertTrue(approved?.body.contains("\"outcome\":\"snoozed\"") == true,
                      "the verdict travels in the report: \(approved?.body ?? "nil")")
        XCTAssertEqual(unknown?.status, 400, "a verb the page cannot produce is refused before the node")
        XCTAssertEqual(malformed?.status, 400, "an undecodable body is refused before the node")
        XCTAssertEqual(anonymous?.status, 401, "a decision without the bearer never reaches the node")
    }

    func test_discoverRefreshIsPostOnlyAndTheSnapshotCarriesBothCards() async throws {
        let box = UpdateRouteBox()
        let port: UInt16 = 19023
        let server = LocalWebConsoleServer(facade: UpdateConsoleFacade(box: box), port: port)
        try await server.start()
        let token = await server.token
        let refreshed = post(port: port, path: ConsoleRoute.discoverRefresh, body: "{}", token: token)
        let got = request(port: port, method: "GET", path: ConsoleRoute.discoverRefresh, token: token)
        let snapshot = request(port: port, method: "GET", path: ConsoleRoute.snapshot, token: token)
        let anonymous = post(port: port, path: ConsoleRoute.discoverRefresh, body: "{}", token: nil)
        await server.stop()

        XCTAssertEqual(refreshed?.status, 200, "the refresh route did not answer")
        XCTAssertTrue(refreshed?.body.contains("\"outcome\":\"refreshed\"") == true,
                      refreshed?.body ?? "nil")
        XCTAssertTrue(refreshed?.body.contains("\"discover\"") == true,
                      "the reply must carry the aggregator snapshot")
        XCTAssertEqual(got?.status, 405, "a refresh scans the LAN; a navigation must not trigger one")
        XCTAssertEqual(anonymous?.status, 401)
        XCTAssertTrue(snapshot?.body.contains("\"update\"") == true,
                      "the page's poll must carry the update card even when nothing is pending")
        XCTAssertTrue(snapshot?.body.contains("\"discover\"") == true,
                      "the page's poll must carry the Discover card")
    }
}

// MARK: - The one-click generate and per-device revoke routes

private final class PairingRouteBox: @unchecked Sendable {
    private let lock = NSLock()
    private var minted = 0
    private var revoked: [String] = []

    func nextMint() -> Int {
        lock.lock(); defer { lock.unlock() }
        minted += 1
        return minted
    }

    func note(_ key: String) {
        lock.lock(); revoked.append(key); lock.unlock()
    }

    var mintCount: Int { lock.lock(); defer { lock.unlock() }; return minted }
    var revokedKeys: [String] { lock.lock(); defer { lock.unlock() }; return revoked }
}

private struct GeneratePairingFacade: NodeConsoleFacade {
    let box: PairingRouteBox
    let devices: [PairedDevice]

    func snapshot() async -> ConsoleSnapshot {
        var snap = PrivacyConsoleFacade.stubSnapshot()
        snap.pairedDevices = devices
        return snap
    }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func generatePairing() async -> PairingGeneration? {
        let index = box.nextMint()
        let issued = Date(timeIntervalSince1970: 1_766_500_000 + TimeInterval(index * 61))
        let body = Data("{\"link\":\"popopx:/i#gen/\(index)\",\"v\":6}".utf8)
        let offer = PairingOffer(
            code: "\(NodeWire.pairingCodePrefix)-\(TextKit.base64URL(body)).\(String(repeating: "B", count: 86))",
            invitationURI: "popopx:/i#gen/\(index)",
            nodePublicKey: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8",
            issuedAt: issued,
            expiresAt: issued.addingTimeInterval(NodeWire.pairingOfferLifetime)
        )
        return PairingGeneration(
            offer: offer,
            svg: "<svg xmlns=\"http://www.w3.org/2000/svg\" data-gen=\"\(index)\"></svg>"
        )
    }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { box.note(publicKey); return true }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult {
        fatalError("the pairing routes do not run commands")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the pairing routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

extension WebConsoleBindTests {
    private func pairingDevices(at now: Date) -> [PairedDevice] {
        [
            PairedDevice(
                publicKey: "PPXKEY-alice-0001", fingerprint: TextKit.fingerprint("PPXKEY-alice-0001", length: 16),
                label: "Alice iPhone", deviceModel: "iPhone 17", pairedAt: now, lastSeenAt: now
            ),
            PairedDevice(
                publicKey: "PPXKEY-bob-0002", fingerprint: TextKit.fingerprint("PPXKEY-bob-0002", length: 16),
                label: "Bob Pixel", deviceModel: "Pixel 10", pairedAt: now, lastSeenAt: nil
            )
        ]
    }

    private func json(_ body: String?) throws -> [String: Any]? {
        guard let body else { return nil }
        return try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
    }

    func test_generateRouteAnswersTwoDistinctOffersWithTheirSVG() async throws {
        let box = PairingRouteBox()
        let port: UInt16 = 19024
        let server = LocalWebConsoleServer(
            facade: GeneratePairingFacade(box: box, devices: pairingDevices(at: Date())), port: port
        )
        try await server.start()
        let token = await server.token
        let first = post(port: port, path: ConsoleRoute.pairingGenerate, body: "{}", token: token)
        let second = post(port: port, path: ConsoleRoute.pairingGenerate, body: "{}", token: token)
        let got = request(port: port, method: "GET", path: ConsoleRoute.pairingGenerate, token: token)
        let anonymous = post(port: port, path: ConsoleRoute.pairingGenerate, body: "{}", token: nil)
        await server.stop()

        XCTAssertEqual(first?.status, 200, "the generate route did not answer: \(first?.body ?? "nil")")
        XCTAssertEqual(second?.status, 200)
        XCTAssertEqual(got?.status, 405, "retiring the standing offer must never be a navigation")
        XCTAssertEqual(anonymous?.status, 401, "an unauthenticated loopback call is not the operator")
        XCTAssertEqual(box.mintCount, 2, "each click must reach the node exactly once")

        let firstRoot = try XCTUnwrap(try json(first?.body), first?.body ?? "nil")
        let secondRoot = try XCTUnwrap(try json(second?.body))
        let firstOffer = try XCTUnwrap(firstRoot["offer"] as? [String: Any], "reply has no offer")
        let secondOffer = try XCTUnwrap(secondRoot["offer"] as? [String: Any])
        XCTAssertNotEqual(firstOffer["code"] as? String, secondOffer["code"] as? String,
                          "two clicks must mint two credentials")
        XCTAssertEqual(firstRoot["svg"] as? String, "<svg xmlns=\"http://www.w3.org/2000/svg\" data-gen=\"1\"></svg>",
                       "the SVG rides in the same answer, or the page needs a second request")
        XCTAssertEqual(secondRoot["svg"] as? String, "<svg xmlns=\"http://www.w3.org/2000/svg\" data-gen=\"2\"></svg>")
        // The console encoder still derives the public envelope on the way out.
        let link = try XCTUnwrap(firstOffer["pairingLink"] as? String, "the offer has no envelope")
        let code = try XCTUnwrap(firstOffer["code"] as? String)
        XCTAssertTrue(link.hasPrefix(OpaquePairingCodec.linkPrefix))
        XCTAssertEqual(try OpaquePairingCodec.openPairing(link), code)
    }

    func test_revokeRouteForwardsTheKeyAndSnapshotCarriesTheFingerprint() async throws {
        let box = PairingRouteBox()
        let port: UInt16 = 19025
        let now = Date(timeIntervalSince1970: 1_766_500_100)
        let devices = pairingDevices(at: now)
        let server = LocalWebConsoleServer(facade: GeneratePairingFacade(box: box, devices: devices), port: port)
        try await server.start()
        let token = await server.token
        let revoked = post(port: port, path: ConsoleRoute.pairingRevoke,
                           body: "{\"publicKey\":\" PPXKEY-bob-0002 \"}", token: token)
        let missing = post(port: port, path: ConsoleRoute.pairingRevoke, body: "{}", token: token)
        let anonymous = post(port: port, path: ConsoleRoute.pairingRevoke,
                             body: "{\"publicKey\":\"PPXKEY-bob-0002\"}", token: nil)
        let snapshot = request(port: port, method: "GET", path: ConsoleRoute.snapshot, token: token)
        await server.stop()

        XCTAssertEqual(revoked?.status, 200, revoked?.body ?? "nil")
        XCTAssertEqual(box.revokedKeys, ["PPXKEY-bob-0002"], "the route must trim and forward exactly one key")
        XCTAssertEqual(missing?.status, 400, "an empty key dies before the node")
        XCTAssertEqual(anonymous?.status, 401, "a revoke without the bearer never reaches the node")
        XCTAssertEqual(box.revokedKeys, ["PPXKEY-bob-0002"], "refused calls must not reach the node")
        let alice = try XCTUnwrap(devices.first?.fingerprint)
        XCTAssertTrue(snapshot?.body.contains("\"fingerprint\":\"\(alice)\"") == true,
                      "the device list paints the fingerprint, so the poll must carry it")
        XCTAssertTrue(snapshot?.body.contains("PPXKEY-alice-0001") == true,
                      "the other paired device stays in the list")
    }
}

// MARK: - The console configuration export / import routes

/// Holds the one settings document the routes read and rewrite. The facade
/// below runs the real `NodeConfiguration` codec against it, so these cases
/// exercise the shipped envelope and validation instead of a mock of them.
private final class ConfigRouteBox: @unchecked Sendable {
    private let lock = NSLock()
    private var document: NodeSettings
    private var importCount = 0

    init(document: NodeSettings) { self.document = document }

    var current: NodeSettings { lock.lock(); defer { lock.unlock() }; return document }
    var imports: Int { lock.lock(); defer { lock.unlock() }; return importCount }

    func record(_ outcome: ConfigurationImportOutcome) {
        lock.lock(); document = outcome.settings; importCount += 1; lock.unlock()
    }
}

private struct ConfigRouteFacade: NodeConsoleFacade {
    let box: ConfigRouteBox

    func exportConfiguration() async throws -> Data {
        try NodeConfiguration.exportDocument(box.current)
    }

    func importConfiguration(_ data: Data) async throws -> ConfigurationImportOutcome {
        let outcome = try NodeConfiguration.importDocument(data, into: box.current)
        box.record(outcome)
        return outcome
    }

    func snapshot() async -> ConsoleSnapshot {
        fatalError("the configuration routes do not read the snapshot")
    }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult {
        fatalError("the configuration routes do not run commands")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the configuration routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

extension WebConsoleBindTests {
    private func configServer(port: UInt16) -> (LocalWebConsoleServer, ConfigRouteBox) {
        var document = NodeSettings()
        document.nodeName = "Owner Mac"
        document.sentinel.webhookSecret = "local-secret-must-not-leave"
        document.revision = 7
        let box = ConfigRouteBox(document: document)
        return (LocalWebConsoleServer(facade: ConfigRouteFacade(box: box), port: port), box)
    }

    func test_configExportShipsADocumentWithNoSecretInIt() async throws {
        let (server, box) = configServer(port: 19051)
        try await server.start()
        let token = await server.token
        let reply = post(port: 19051, path: ConsoleRoute.configExport, body: "{}", token: token)
        let anonymous = post(port: 19051, path: ConsoleRoute.configExport, body: "{}", token: nil)
        let navigation = request(port: 19051, method: "GET", path: ConsoleRoute.configExport, token: token)
        await server.stop()

        XCTAssertEqual(reply?.status, 200, reply?.body ?? "nil")
        XCTAssertEqual(anonymous?.status, 401, "a configuration download is never anonymous")
        XCTAssertEqual(navigation?.status, 405, "a download must not happen on a navigation")
        XCTAssertTrue(reply?.headers["content-disposition"]?.contains("filename=\"popopx-node-config.json\"") == true,
                      "the browser needs a file name: \(reply?.headers ?? [:])")
        XCTAssertEqual(reply?.headers["cache-control"], "no-store")

        let body = try XCTUnwrap(reply?.body)
        XCTAssertFalse(body.contains(box.current.sentinel.webhookSecret),
                       "the export carried the local secret")
        let root = try XCTUnwrap(try json(body))
        XCTAssertEqual(root["format"] as? String, NodeConfiguration.exportFormat)
        XCTAssertEqual(root["schema_version"] as? Int, NodeConfiguration.exportSchemaVersion)
        XCTAssertEqual(root["secrets_stripped"] as? [String], ["sentinel.webhookSecret"])
        let settings = try XCTUnwrap(root["settings"] as? [String: Any])
        XCTAssertEqual(settings["nodeName"] as? String, "Owner Mac")
        let sentinel = try XCTUnwrap(settings["sentinel"] as? [String: Any])
        XCTAssertEqual(sentinel["webhookSecret"] as? String, "",
                       "the secret slot is blanked in the shipped bytes, not masked")
    }

    func test_configImportAppliesValidDocumentsAndRefusesBadOnes() async throws {
        let (server, box) = configServer(port: 19052)
        try await server.start()
        let token = await server.token

        // A document produced by the node's own exporter with one portable value
        // changed: exactly what another Mac's console would download.
        var incoming = NodeSettings()
        incoming.nodeName = "Imported Mac"
        incoming.revision = 42
        let document = try NodeConfiguration.exportDocument(incoming)

        let applied = post(port: 19052, path: ConsoleRoute.configImport,
                           body: String(decoding: document, as: UTF8.self), token: token)
        let futureSchema = post(port: 19052, path: ConsoleRoute.configImport,
                                body: "{\"format\":\"popopx-node-config\",\"schema_version\":99,\"settings\":{}}",
                                token: token)
        let malformed = post(port: 19052, path: ConsoleRoute.configImport,
                             body: "{\"hello\":\"world\"}", token: token)
        let empty = post(port: 19052, path: ConsoleRoute.configImport, body: "", token: token)
        await server.stop()

        XCTAssertEqual(applied?.status, 200, applied?.body ?? "nil")
        let root = try XCTUnwrap(try json(applied?.body))
        XCTAssertEqual(root["ok"] as? Bool, true)
        XCTAssertEqual(root["revision"] as? Int, 8, "the import is restamped above the local revision")
        XCTAssertEqual(root["preservedLocalSecrets"] as? [String], ["sentinel.webhookSecret"],
                       "the local secret is kept, never replaced by the document's empty slot")
        XCTAssertEqual(box.imports, 1)
        XCTAssertEqual(box.current.nodeName, "Imported Mac", "the portable value was not persisted")
        XCTAssertEqual(box.current.sentinel.webhookSecret, "local-secret-must-not-leave",
                       "import must never blank this Mac's local secret")
        XCTAssertEqual(box.current.revision, 8)

        XCTAssertEqual(futureSchema?.status, 400, "a newer schema must be refused, not half-applied")
        XCTAssertTrue(futureSchema?.body.contains("schema") == true, futureSchema?.body ?? "nil")
        XCTAssertEqual(malformed?.status, 400, "a non-document is a request-body problem")
        XCTAssertEqual(empty?.status, 400, "an empty upload is not a document")
        XCTAssertEqual(box.imports, 1, "refused documents must not touch the store")
        XCTAssertEqual(box.current.revision, 8, "a refusal leaves the revision alone")
    }
}

// MARK: - The engine execution cancel route

/// Records the execution ids the console handed to the facade, which is the
/// whole contract of `/api/engine/invoke` with an `executionId`.
private final class EngineExecutionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [UUID] = []

    func note(_ id: UUID) { lock.lock(); seen.append(id); lock.unlock() }
    var ids: [UUID] { lock.lock(); defer { lock.unlock() }; return seen }
}

private struct CancelableEngineFacade: NodeConsoleFacade {
    let box: EngineExecutionBox

    func invokeEngine(
        _ kind: EngineKind,
        action: String,
        payload: [String: JSONValue],
        executionID: UUID
    ) async -> CommandResult {
        box.note(executionID)
        return CommandResult(engine: kind, ok: true, headline: "invoked \(action)")
    }

    func cancelEngineExecution(_ executionID: UUID) async -> EngineCancellationOutcome {
        box.ids.contains(executionID) ? .cancelled : .notInFlight
    }

    func snapshot() async -> ConsoleSnapshot {
        fatalError("the engine routes do not read the snapshot")
    }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult {
        fatalError("the engine routes do not run commands")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the console always supplies an execution id")
    }
    func openInFinder(path: String) async {}
}

extension WebConsoleBindTests {
    func test_engineCancelRouteCancelsTheInvokedExecutionId() async throws {
        let box = EngineExecutionBox()
        let port: UInt16 = 19053
        let server = LocalWebConsoleServer(facade: CancelableEngineFacade(box: box), port: port)
        try await server.start()
        let token = await server.token
        let executionID = UUID().uuidString

        let invoked = post(
            port: port, path: ConsoleRoute.engineInvoke,
            body: "{\"kind\":\"chrono_ark\",\"action\":\"list\",\"executionId\":\"\(executionID)\"}",
            token: token
        )
        let cancelled = post(
            port: port, path: ConsoleRoute.engineCancel,
            body: "{\"executionId\":\"\(executionID)\"}", token: token
        )
        let unknown = post(
            port: port, path: ConsoleRoute.engineCancel,
            body: "{\"executionId\":\"\(UUID().uuidString)\"}", token: token
        )
        let malformedInvoke = post(
            port: port, path: ConsoleRoute.engineInvoke,
            body: "{\"kind\":\"chrono_ark\",\"action\":\"list\",\"executionId\":\"not-a-uuid\"}",
            token: token
        )
        let malformedCancel = post(
            port: port, path: ConsoleRoute.engineCancel,
            body: "{\"executionId\":\"nope\"}", token: token
        )
        let anonymous = post(
            port: port, path: ConsoleRoute.engineCancel,
            body: "{\"executionId\":\"\(executionID)\"}", token: nil
        )
        let navigation = request(port: port, method: "GET", path: ConsoleRoute.engineCancel, token: token)
        await server.stop()

        XCTAssertEqual(invoked?.status, 200, invoked?.body ?? "nil")
        XCTAssertEqual(box.ids.first?.uuidString.lowercased(), executionID.lowercased(),
                       "the route must forward the caller's execution id, or cancel can never find the run")

        let cancelledRoot = try XCTUnwrap(try json(cancelled?.body), cancelled?.body ?? "nil")
        XCTAssertEqual(cancelled?.status, 200)
        XCTAssertEqual(cancelledRoot["ok"] as? Bool, true)
        XCTAssertEqual(cancelledRoot["outcome"] as? String, "cancelled")

        let unknownRoot = try XCTUnwrap(try json(unknown?.body), unknown?.body ?? "nil")
        XCTAssertEqual(unknown?.status, 200, "a cancel that races completion is a valid request, not a 404")
        XCTAssertEqual(unknownRoot["ok"] as? Bool, false)
        XCTAssertEqual(unknownRoot["outcome"] as? String, "notInFlight")

        XCTAssertEqual(malformedInvoke?.status, 400, "a non-UUID execution id must die at the route boundary")
        XCTAssertEqual(malformedCancel?.status, 400)
        XCTAssertTrue(malformedInvoke?.body.contains("executionId") == true, malformedInvoke?.body ?? "nil")
        XCTAssertEqual(anonymous?.status, 401, "cancelling needs the console bearer")
        XCTAssertEqual(navigation?.status, 405, "cancelling a run must not happen on a navigation")
    }
}

// MARK: - P2 agent pipeline routes

/// A facade that forwards the two new routes into a real `AgentExecutionPipeline`
/// built from real components. Everything the production NodeConsole does with
/// the outcome (hub announcements) is presentation; the gate results below are
/// what the route contract has to preserve.
final class PipelineRouteFacade: NodeConsoleFacade, @unchecked Sendable {
    let pipeline: AgentExecutionPipeline
    let approvals: AgentApprovalGate

    init(pipeline: AgentExecutionPipeline, approvals: AgentApprovalGate) {
        self.pipeline = pipeline
        self.approvals = approvals
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("the agent routes do not read the snapshot") }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult {
        fatalError("the agent routes do not run commands")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the agent routes go through the pipeline, not the engine facade")
    }
    func openInFinder(path: String) async {}

    func agentInvoke(_ request: AgentPipelineInvokeRequest) async -> Result<AgentPipelineInvokeReport, AgentPipelineError> {
        let invocation = AgentInvocationRequest(
            requestID: request.requestId,
            agentID: request.agentId,
            deviceFingerprint: request.deviceFingerprint,
            leaseToken: request.lease,
            toolID: request.toolId,
            arguments: request.arguments,
            idempotencyKey: request.idempotencyKey
        )
        do {
            switch try await pipeline.invoke(invocation) {
            case let .completed(taskID, executionID, result, receiptID, guarantee):
                return .success(AgentPipelineInvokeReport(
                    outcome: "completed",
                    taskId: taskID,
                    executionId: executionID,
                    receiptId: receiptID,
                    guarantee: guarantee.rawValue,
                    result: result
                ))
            case let .waitingApproval(taskID, approvalRequestID):
                return .success(AgentPipelineInvokeReport(
                    outcome: "waitingApproval",
                    taskId: taskID,
                    approvalRequestId: approvalRequestID
                ))
            case let .deduplicated(receipt):
                return .success(AgentPipelineInvokeReport(
                    outcome: "deduplicated",
                    executionId: receipt.executionID,
                    receiptId: receipt.id,
                    guarantee: receipt.guarantee.rawValue
                ))
            }
        } catch let error as AgentPipelineError {
            return .failure(error)
        } catch {
            return .failure(.engineRefused(String(describing: error)))
        }
    }

    func agentApprovalControl(_ request: AgentApprovalControlRequest) async -> AgentApprovalControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch verb {
        case "list":
            return AgentApprovalControlReport(ok: true, verb: verb, detail: "pending", pending: await approvals.pending())
        case "approve", "approved", "deny", "denied":
            let requestID = (request.requestId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !requestID.isEmpty else {
                return AgentApprovalControlReport(ok: false, verb: verb, detail: "requestId is required", pending: await approvals.pending())
            }
            do {
                let receipt = try await approvals.decide(requestID: requestID, verb: verb)
                return AgentApprovalControlReport(
                    ok: true,
                    verb: verb,
                    detail: receipt == nil ? "denied" : "approved",
                    pending: await approvals.pending()
                )
            } catch {
                return AgentApprovalControlReport(ok: false, verb: verb, detail: "\(error)", pending: await approvals.pending())
            }
        default:
            return AgentApprovalControlReport(ok: false, verb: verb, detail: "unknown verb", pending: await approvals.pending())
        }
    }
}

extension WebConsoleBindTests {
    private func makeAgentRoutePipeline(risk: ToolRiskLevel = .readOnly) async throws -> (facade: PipelineRouteFacade, leaseToken: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-route-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let capabilities = AgentCapabilityRegistry(
            ledgerURL: directory.appendingPathComponent("agents.json")
        )
        _ = try await capabilities.registerAgent(id: "agent.alpha", name: "Alpha")
        let leases = AgentLeaseManager(ledgerURL: directory.appendingPathComponent("leases.json"))
        let issued = try await leases.issue(
            label: "route-test",
            ttlSeconds: 3600,
            allowedEngines: [EngineKind.shadowCos.rawValue]
        )
        _ = try await capabilities.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: issued.lease.id,
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing"],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(maxRunsPerHour: 100, maxRuntimeSeconds: 120, maxPayloadBytes: 65_536)
            )
        )
        let tools = ToolRegistry(ledgerURL: directory.appendingPathComponent("tools.json"))
        _ = try await tools.register(ToolDescriptor(
            id: "engine.shadow_cos.briefing",
            name: "Shadow COS briefing",
            version: "1.0.0",
            summary: "Runs one briefing",
            inputSchema: ToolParameterSchema(
                required: ["topic"],
                properties: ["topic": ToolPropertySchema(type: "string", minLength: 1, maxLength: 80)]
            ),
            engineScope: .shadowCos,
            engineAction: "briefing",
            risk: risk,
            timeoutSeconds: 10
        ))
        let approvals = AgentApprovalGate()
        let dedup = DeduplicationStore(ledgerURL: directory.appendingPathComponent("dedup.json"))
        let tasks = AgentTaskStore(ledgerURL: directory.appendingPathComponent("tasks.json"))
        let scheduler = EngineScheduler(maximumConcurrency: 2, maximumCost: 16, defaultTimeoutSeconds: 600)
        let engine = FakeAgentEngine()
        let pipeline = AgentExecutionPipeline(
            capabilities: capabilities,
            tools: tools,
            approvals: approvals,
            dedup: dedup,
            tasks: tasks,
            leases: leases,
            scheduler: scheduler,
            engineProvider: { _ in engine },
            waitGraceSeconds: 1
        )
        return (PipelineRouteFacade(pipeline: pipeline, approvals: approvals), issued.token)
    }

    private func agentInvokeBody(requestID: String, lease: String, toolID: String) -> String {
        "{\"requestId\":\"\(requestID)\",\"agentId\":\"agent.alpha\",\"deviceFingerprint\":\"device-aaa\","
            + "\"lease\":\"\(lease)\",\"toolId\":\"\(toolID)\",\"arguments\":{\"topic\":\"morning\"}}"
    }

    func test_agentInvokeRouteRunsTheRealPipelineEndToEnd() async throws {
        let setup = try await makeAgentRoutePipeline()
        let port: UInt16 = 19061
        let server = LocalWebConsoleServer(facade: setup.facade, port: port)
        try await server.start()
        let token = await server.token

        let body = agentInvokeBody(requestID: "route-req-1", lease: setup.leaseToken, toolID: "engine.shadow_cos.briefing")
        let ok = post(port: port, path: ConsoleRoute.agentInvoke, body: body, token: token)
        let unknownTool = post(
            port: port, path: ConsoleRoute.agentInvoke,
            body: agentInvokeBody(requestID: "route-req-2", lease: setup.leaseToken, toolID: "engine.shadow_cos.nope"),
            token: token
        )
        let missingLease = post(
            port: port, path: ConsoleRoute.agentInvoke,
            body: "{\"requestId\":\"route-req-3\",\"agentId\":\"agent.alpha\",\"deviceFingerprint\":\"device-aaa\",\"lease\":\"\",\"toolId\":\"engine.shadow_cos.briefing\",\"arguments\":{}}",
            token: token
        )
        let anonymous = post(port: port, path: ConsoleRoute.agentInvoke, body: body, token: nil)
        let navigation = request(port: port, method: "GET", path: ConsoleRoute.agentInvoke, token: token)
        await server.stop()

        XCTAssertEqual(ok?.status, 200, ok?.body ?? "nil")
        let root = try XCTUnwrap(try json(ok?.body), ok?.body ?? "nil")
        XCTAssertEqual(root["outcome"] as? String, "completed")
        XCTAssertFalse((root["taskId"] as? String ?? "").isEmpty, "a completed call must name its task")
        XCTAssertFalse((root["receiptId"] as? String ?? "").isEmpty, "every completed call carries a receipt")
        XCTAssertEqual(root["guarantee"] as? String, "atLeastOnce")
        XCTAssertEqual((root["result"] as? [String: Any])?["ok"] as? Bool, true)

        XCTAssertEqual(unknownTool?.status, 400, "an unregistered tool is a request problem")
        XCTAssertEqual(missingLease?.status, 400, "the lease is mandatory at the route boundary")
        XCTAssertEqual(anonymous?.status, 401, "the pipeline routes need the console bearer")
        XCTAssertEqual(navigation?.status, 405, "an agent invoke must not happen on a navigation")
    }

    func test_agentApprovalRouteDecidesPendingRequests() async throws {
        let setup = try await makeAgentRoutePipeline(risk: .sensitive)
        let port: UInt16 = 19062
        let server = LocalWebConsoleServer(facade: setup.facade, port: port)
        try await server.start()
        let token = await server.token

        let firstBody = agentInvokeBody(requestID: "route-approval-1", lease: setup.leaseToken, toolID: "engine.shadow_cos.briefing")
        let first = post(port: port, path: ConsoleRoute.agentInvoke, body: firstBody, token: token)
        let firstRoot = try XCTUnwrap(try json(first?.body), first?.body ?? "nil")
        XCTAssertEqual(first?.status, 200)
        XCTAssertEqual(firstRoot["outcome"] as? String, "waitingApproval")
        let approvalID = try XCTUnwrap(firstRoot["approvalRequestId"] as? String)

        let list = post(port: port, path: ConsoleRoute.agentApproval, body: "{\"verb\":\"list\"}", token: token)
        let listRoot = try XCTUnwrap(try json(list?.body), list?.body ?? "nil")
        XCTAssertEqual(list?.status, 200)
        let pending = listRoot["pending"] as? [[String: Any]]
        XCTAssertEqual(pending?.count, 1)
        XCTAssertEqual(pending?.first?["id"] as? String, approvalID)

        let approve = post(
            port: port, path: ConsoleRoute.agentApproval,
            body: "{\"verb\":\"approve\",\"requestId\":\"\(approvalID)\"}",
            token: token
        )
        let approveRoot = try XCTUnwrap(try json(approve?.body), approve?.body ?? "nil")
        XCTAssertEqual(approveRoot["ok"] as? Bool, true)
        XCTAssertEqual(approveRoot["detail"] as? String, "approved")

        let replay = post(port: port, path: ConsoleRoute.agentInvoke, body: firstBody, token: token)
        let replayRoot = try XCTUnwrap(try json(replay?.body), replay?.body ?? "nil")
        XCTAssertEqual(replay?.status, 200, replay?.body ?? "nil")
        XCTAssertEqual(replayRoot["outcome"] as? String, "completed", "the same request id redeems the approval and runs")

        let secondBody = agentInvokeBody(requestID: "route-approval-2", lease: setup.leaseToken, toolID: "engine.shadow_cos.briefing")
        let second = post(port: port, path: ConsoleRoute.agentInvoke, body: secondBody, token: token)
        let secondRoot = try XCTUnwrap(try json(second?.body), second?.body ?? "nil")
        let secondApprovalID = try XCTUnwrap(secondRoot["approvalRequestId"] as? String)

        let deny = post(
            port: port, path: ConsoleRoute.agentApproval,
            body: "{\"verb\":\"deny\",\"requestId\":\"\(secondApprovalID)\"}",
            token: token
        )
        let denyRoot = try XCTUnwrap(try json(deny?.body), deny?.body ?? "nil")
        XCTAssertEqual(denyRoot["ok"] as? Bool, true)
        XCTAssertEqual(denyRoot["detail"] as? String, "denied")

        let afterDeny = post(port: port, path: ConsoleRoute.agentInvoke, body: secondBody, token: token)
        let unknownVerb = post(port: port, path: ConsoleRoute.agentApproval, body: "{\"verb\":\"maybe\"}", token: token)
        let anonymous = post(port: port, path: ConsoleRoute.agentApproval, body: "{\"verb\":\"list\"}", token: nil)
        await server.stop()

        XCTAssertEqual(afterDeny?.status, 403, afterDeny?.body ?? "nil")
        XCTAssertTrue(afterDeny?.body.contains("denied") == true, afterDeny?.body ?? "nil")
        XCTAssertEqual(unknownVerb?.status, 400)
        XCTAssertEqual(anonymous?.status, 401)
    }

    func test_pipelineRefusalsMapOntoDistinctHTTPStatuses() {
        XCTAssertEqual(LocalWebConsoleServer.consoleError(for: .unknownTool("x")).httpStatus, 400)
        XCTAssertEqual(LocalWebConsoleServer.consoleError(for: .leaseRefused("x")).httpStatus, 403)
        XCTAssertEqual(LocalWebConsoleServer.consoleError(for: .approvalReplay("x")).httpStatus, 403)
        XCTAssertEqual(LocalWebConsoleServer.consoleError(for: .idempotencyRefused("x")).httpStatus, 409)
        XCTAssertEqual(LocalWebConsoleServer.consoleError(for: .schedulingRefused("x")).httpStatus, 409)
        XCTAssertEqual(LocalWebConsoleServer.consoleError(for: .engineUnavailable("x")).httpStatus, 503)
        XCTAssertEqual(LocalWebConsoleServer.consoleError(for: .executionTimedOut("x")).httpStatus, 502)
    }
}
