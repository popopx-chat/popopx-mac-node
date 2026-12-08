import Foundation
import XCTest
@testable import PopopxMacNode

/// ROUND_P4_2: the served console page runs under a per-response CSP nonce.
///
/// These tests read the bytes that actually leave the listener — not the Swift
/// source — because the two failure modes that matter (a header without a nonce,
/// a tag with a different nonce) only exist on the wire.
final class ConsoleCSPNonceTests: XCTestCase {
    private let port: UInt16 = 19_410

    private func withServer(
        _ body: (LocalWebConsoleServer, _ token: String) async throws -> Void
    ) async throws {
        let server = LocalWebConsoleServer(facade: CSPStubFacade(), port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(server, token)
    }

    private func page(token: String) throws -> Reply {
        try Probe.http(port: port, method: "GET", path: "/", headers: ["X-PPX-Token": token])
    }

    /// One directive's value, e.g. `script-src` → `'self' 'nonce-…'`.
    private func directive(_ csp: String, _ name: String) -> String? {
        for part in csp.components(separatedBy: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed == name { return "" }
            if trimmed.hasPrefix(name + " ") {
                return String(trimmed.dropFirst(name.count + 1))
            }
        }
        return nil
    }

    private func nonce(in directive: String) -> String? {
        guard let head = directive.range(of: "'nonce-"),
              let tail = directive[head.upperBound...].firstIndex(of: "'")
        else { return nil }
        return String(directive[head.upperBound..<tail])
    }

    func testPolicyForbidsInlineAndNamesANonce() async throws {
        try await withServer { _, token in
            let reply = try page(token: token)
            XCTAssertEqual(reply.status, 200)
            let csp = try XCTUnwrap(reply.header("content-security-policy"),
                                    "every page carries a CSP header — headers: \(reply.headers.keys)")
            XCTAssertFalse(csp.contains("unsafe-inline"),
                           "inline execution must be impossible, got: \(csp)")
            XCTAssertFalse(csp.contains("unsafe-eval"),
                           "string-eval must stay forbidden, got: \(csp)")
            let scriptSrc = try XCTUnwrap(directive(csp, "script-src"))
            let styleSrc = try XCTUnwrap(directive(csp, "style-src"))
            XCTAssertNotNil(nonce(in: scriptSrc), "script-src must name a nonce, got: \(scriptSrc)")
            XCTAssertNotNil(nonce(in: styleSrc), "style-src must name a nonce, got: \(styleSrc)")
            XCTAssertEqual(directive(csp, "script-src-attr"), "'none'",
                           "inline event attributes are refused by the policy itself")
            XCTAssertEqual(directive(csp, "style-src-attr"), "'none'",
                           "inline style attributes are refused by the policy itself")
            XCTAssertEqual(directive(csp, "default-src"), "'self'")
        }
    }

    func testHeaderNonceMatchesBothTagsStrictly() async throws {
        try await withServer { _, token in
            let reply = try page(token: token)
            let csp = try XCTUnwrap(reply.header("content-security-policy"))
            let scriptNonce = try XCTUnwrap(nonce(in: try XCTUnwrap(directive(csp, "script-src"))))
            let styleNonce = try XCTUnwrap(nonce(in: try XCTUnwrap(directive(csp, "style-src"))))
            XCTAssertEqual(scriptNonce, styleNonce,
                           "one document, one nonce: the script and style policies must agree")
            let html = reply.body
            XCTAssertTrue(html.contains("<script nonce=\"\(scriptNonce)\">"),
                          "the script tag must carry exactly the header's nonce")
            XCTAssertTrue(html.contains("<style nonce=\"\(styleNonce)\">"),
                          "the style tag must carry exactly the header's nonce")
            let appearances = html.components(separatedBy: "nonce=\"").count - 1
            XCTAssertEqual(appearances, 2,
                           "exactly the two real tags carry a nonce attribute, found \(appearances)")
            XCTAssertFalse(html.contains(LocalWebConsoleServer.noncePageMarker),
                           "the serve-time marker must never reach the browser")
        }
    }

    func testEveryResponseMintsAFreshNonce() async throws {
        try await withServer { _, token in
            func nonceOf(_ reply: Reply) throws -> String {
                let csp = try XCTUnwrap(reply.header("content-security-policy"))
                return try XCTUnwrap(nonce(in: try XCTUnwrap(directive(csp, "script-src"))))
            }
            let first = try nonceOf(try page(token: token))
            let second = try nonceOf(try page(token: token))
            XCTAssertNotEqual(first, second,
                              "a reused nonce lets an injected attribute outlive the response")
            for value in [first, second] {
                XCTAssertGreaterThanOrEqual(value.count, 20,
                                            "128 bits of base64url is 22 characters, got \(value)")
                let allowed = CharacterSet(charactersIn:
                    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
                XCTAssertNil(value.unicodeScalars.first { !allowed.contains($0) },
                             "the nonce must be base64url so it fits CSP's grammar: \(value)")
            }
        }
    }

    func testServedMarkupCarriesNoInlineHandlersOrStyles() async throws {
        try await withServer { _, token in
            let html = try page(token: token).body
            let eventNames = [
                "onclick", "onchange", "oninput", "onsubmit", "onkeydown", "onkeyup",
                "onfocus", "onblur", "ondblclick", "onmousedown", "onmouseup",
                "onmouseover", "onmouseout", "onpaste", "oncopy", "oncut",
                "ondrag", "ondrop", "ondragover", "onwheel", "onscroll",
                "oncontextmenu", "onauxclick", "onpointerdown", "onpointerup",
                "ontouchstart", "ontouchend", "onanimationend", "ontransitionend"
            ]
            for name in eventNames {
                XCTAssertFalse(html.contains(name + "=\""),
                               "inline \(name) would be dead under script-src-attr 'none' — move it to data-ppx-*")
            }
            XCTAssertEqual(html.components(separatedBy: " style=\"").count - 1, 0,
                           "an inline style attribute is refused by style-src-attr 'none'")
            XCTAssertFalse(html.contains("javascript:"),
                           "a javascript: target is inline script by another name")

            let clicks = matches(in: html, pattern: "data-ppx-click=\"([^\"]*)\"")
            let changes = matches(in: html, pattern: "data-ppx-change=\"([^\"]*)\"")
            let styles = matches(in: html, pattern: "data-ppx-style=\"([^\"]*)\"")
            XCTAssertGreaterThanOrEqual(clicks.count, 90, "the delegation seam must carry the buttons")
            XCTAssertGreaterThanOrEqual(changes.count, 3, "the select controls must ride the seam")
            XCTAssertGreaterThanOrEqual(styles.count, 50, "the layout styles must ride the seam")

            let grammar = try NSRegularExpression(pattern: "^PPX\\.([A-Za-z0-9_]+)\\((.*)\\)$")
            for expression in clicks + changes {
                let range = NSRange(expression.startIndex..., in: expression)
                XCTAssertNotNil(grammar.firstMatch(in: expression, range: range),
                                "outside the closed grammar: \(expression)")
                guard let open = expression.firstIndex(of: "("),
                      let close = expression.lastIndex(of: ")"), open < close else { continue }
                let raw = expression[expression.index(after: open)..<close]
                    .trimmingCharacters(in: .whitespaces)
                if raw.isEmpty { continue }
                for argument in raw.components(separatedBy: ",") {
                    let value = argument.trimmingCharacters(in: .whitespaces)
                    XCTAssertTrue(isGrammarArgument(value), "unknown argument form: \(value)")
                }
            }
            for style in styles {
                XCTAssertFalse(style.contains("<"), "a style value cannot smuggle markup: \(style)")
            }
        }
    }

    func testServedPageKeepsTheDelegationAndAlertRuntime() async throws {
        try await withServer { _, token in
            let html = try page(token: token).body
            for literal in [
                "function ppxRun(",
                "function ppxDelegated(",
                "function hydratePpxStyles(",
                "data-ppx-click",
                "data-ppx-change",
                "id=\"sec-alert\"",
                "id=\"sec-alert-text\"",
                "watchSecurityAudit",
                "health.consoleSecurity",
                "secAlert",
                "secAlertHint"
            ] {
                XCTAssertTrue(html.contains(literal),
                              "the served page must keep the runtime literal \(literal)")
            }
            XCTAssertTrue(html.contains("addEventListener(\"click\""),
                          "the delegated click listener is what makes data-ppx-click work")
            XCTAssertTrue(html.contains("addEventListener(\"change\""),
                          "the delegated change listener is what makes data-ppx-change work")
        }
    }

    private func isGrammarArgument(_ value: String) -> Bool {
        if ["this", "this.value", "true", "false"].contains(value) { return true }
        if Int(value) != nil { return true }
        if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
            let inner = value.dropFirst().dropLast()
            return !inner.contains("'") && !inner.contains(",")
        }
        return false
    }

    private func matches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges == 2,
                  let captured = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[captured])
        }
    }
}

// MARK: - Harness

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

/// Minimal facade: the index and health routes read only the snapshot; every
/// other requirement is either unused or has a protocol default.
private actor CSPStubFacade: NodeConsoleFacade {
    func snapshot() async -> ConsoleSnapshot { CSPStubFacade.stubSnapshot() }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func installStatus() async -> InstallState { InstallState() }
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult {
        fatalError("the CSP tests do not run commands")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the CSP tests do not run engines")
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
            consoleURL: "http://127.0.0.1:19410/"
        )
    }
}
