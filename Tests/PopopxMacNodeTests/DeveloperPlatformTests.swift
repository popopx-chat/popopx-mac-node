import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-10: the developer metadata surface. The library side proves the dry-run
/// reuses the registry's own checks and writes nothing; the route side proves
/// the wire has no verb that registers, enables or executes anything.
final class DeveloperToolCatalogTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-devcat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func descriptor(
        id: String = "engine.shadow_cos.briefing",
        version: String = "1.0.0",
        engine: EngineKind = .shadowCos,
        action: String = "briefing",
        risk: ToolRiskLevel = .sensitive
    ) -> ToolDescriptor {
        ToolDescriptor(
            id: id, name: "Daily briefing", version: version,
            summary: "Test descriptor",
            inputSchema: ToolParameterSchema(additionalProperties: true),
            engineScope: engine, engineAction: action, risk: risk)
    }

    func testVerifyAcceptsABuiltInShapedDescriptor() {
        let report = DeveloperToolCatalog.verifyReport(descriptor: descriptor())
        XCTAssertTrue(report.ok, "\(report.issues)")
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertTrue(report.detail.contains("未注册"),
                      "a dry run must say it did not register: \(report.detail)")
    }

    func testVerifyNamesAnUnroutedAction() {
        let report = DeveloperToolCatalog.verifyReport(
            descriptor: descriptor(action: "export_video"))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.issues.contains { $0.contains("does not route action") },
                      "\(report.issues)")
    }

    func testVerifyRefusesARiskDowngradeOnADestructiveAction() {
        let report = DeveloperToolCatalog.verifyReport(
            descriptor: descriptor(
                id: "engine.zerotrace_studio.shred",
                engine: .zerotraceStudio, action: "shred", risk: .readOnly))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.issues.contains { $0.contains("destructive") }, "\(report.issues)")
    }

    func testVerifyRefusesASchemaOutsideTheClosedSubset() {
        var candidate = descriptor()
        candidate.version = "1.0"
        candidate.inputSchema = ToolParameterSchema(
            properties: ["query": ToolPropertySchema(type: "text")])
        let report = DeveloperToolCatalog.verifyReport(descriptor: candidate)
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.issues.contains { $0.contains("x.y.z") }, "\(report.issues)")
        XCTAssertTrue(report.issues.contains { $0.contains("unsupported type 'text'") },
                      "\(report.issues)")
    }

    func testVerifyWritesNothingAndRegistrationStillWorks() async throws {
        let ledger = root.appendingPathComponent("agent-tools.json")
        let registry = ToolRegistry(ledgerURL: ledger)

        let report = DeveloperToolCatalog.verifyReport(descriptor: descriptor())
        XCTAssertTrue(report.ok)
        let afterVerify = await registry.allTools()
        let auditAfterVerify = await registry.auditEvents()
        XCTAssertTrue(afterVerify.isEmpty, "a dry run must not add a tool")
        XCTAssertTrue(auditAfterVerify.isEmpty, "a dry run must not add an audit event")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path),
                       "a dry run must not create the ledger")

        // Control: the same surface does register when asked in-process, so
        // the emptiness above is a fact about verify, not about a dead store.
        _ = try await registry.register(descriptor(), source: "test")
        let afterRegister = await registry.allTools()
        XCTAssertEqual(afterRegister.map(\.id), ["engine.shadow_cos.briefing"])
    }

    func testListReportIsSortedClampedAndCountsEverything() {
        let tools = [
            descriptor(id: "engine.c.briefing", action: "briefing"),
            descriptor(id: "engine.a.briefing", action: "briefing"),
            descriptor(id: "engine.b.briefing", action: "briefing"),
        ]
        let report = DeveloperToolCatalog.listReport(
            tools: tools, limit: 2, warning: nil, readOnly: false)
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.total, 3, "total counts the whole catalog, not the page")
        XCTAssertEqual(report.tools.map(\.id), ["engine.a.briefing", "engine.b.briefing"])
        XCTAssertEqual(report.tools.first?.requiresOwnerApproval, true,
                       "price the risk the registry priced")

        XCTAssertEqual(DeveloperToolCatalog.clampedLimit(0), 1)
        XCTAssertEqual(DeveloperToolCatalog.clampedLimit(9_999), ToolRegistry.toolLimit)
        XCTAssertEqual(DeveloperToolCatalog.clampedLimit(nil), 100)
    }
}

/// The wire side: auth, method discipline, and a verb list that has no way to
/// register or execute anything.
final class DeveloperToolRoutesTests: XCTestCase {
    private let port: UInt16 = 19_261

    private func withServer(
        _ body: (DevToolsStubFacade, _ token: String) async throws -> Void
    ) async throws {
        let facade = DevToolsStubFacade()
        let server = LocalWebConsoleServer(facade: facade, port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(facade, token)
    }

    private func descriptorJSON() -> [String: Any] {
        [
            "id": "engine.shadow_cos.briefing",
            "name": "Daily briefing",
            "version": "1.0.0",
            "summary": "Candidate descriptor",
            "inputSchema": ["type": "object", "required": [], "properties": [:],
                            "additionalProperties": true],
            "requiredOperations": ["engine.invoke"],
            "engineScope": "shadow_cos",
            "engineAction": "briefing",
            "risk": "sensitive",
            "timeoutSeconds": 120,
            "maxPayloadBytes": 262_144,
            "externalSideEffect": "none",
            "availability": "available",
            "owner": "developer",
            "builtIn": false,
        ]
    }

    func testAnonymousCallerIsRefused() async throws {
        try await withServer { _, _ in
            let reply = try DevToolsProbe.http(
                port: port, method: "POST", path: ConsoleRoute.toolCatalog,
                token: nil, json: ["verb": "list"])
            XCTAssertEqual(reply.status, 401)
        }
    }

    func testRouteIsPostOnly() async throws {
        try await withServer { _, token in
            let reply = try DevToolsProbe.http(
                port: port, method: "GET", path: ConsoleRoute.toolCatalog, token: token)
            XCTAssertEqual(reply.status, 405)
        }
    }

    func testNoVerbCanRegisterOrExecute() async throws {
        try await withServer { facade, token in
            for verb in ["register", "enable", "invoke", "publish"] {
                let reply = try DevToolsProbe.http(
                    port: port, method: "POST", path: ConsoleRoute.toolCatalog,
                    token: token, json: ["verb": verb])
                XCTAssertEqual(reply.status, 400, "verb \(verb) must die at the wire")
            }
            let calls = await facade.toolCalls
            XCTAssertEqual(calls, 0)
        }
    }

    func testVerifyWithoutADescriptorDiesBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let reply = try DevToolsProbe.http(
                port: port, method: "POST", path: ConsoleRoute.toolCatalog,
                token: token, json: ["verb": "verify"])
            XCTAssertEqual(reply.status, 400)
            let calls = await facade.toolCalls
            XCTAssertEqual(calls, 0)
        }
    }

    func testVerifyForwardsTheCandidateAndReturnsIssues() async throws {
        try await withServer { facade, token in
            let reply = try DevToolsProbe.http(
                port: port, method: "POST", path: ConsoleRoute.toolCatalog,
                token: token, json: ["verb": " Verify ", "descriptor": descriptorJSON()])
            XCTAssertEqual(reply.status, 200)
            let recorded = await facade.lastRequest
            let forwarded = try XCTUnwrap(recorded)
            XCTAssertEqual(forwarded.verb, "verify")
            XCTAssertEqual(forwarded.descriptor?.id, "engine.shadow_cos.briefing")
            XCTAssertEqual(forwarded.descriptor?.engineScope, .shadowCos)
            let body = try DevToolsProbe.json(reply)
            XCTAssertEqual(body["ok"] as? Bool, false)
            XCTAssertEqual(body["issues"] as? [String], ["engine shadow_cos does not route action 'nope'"])
        }
    }

    func testListForwardsTheClampedLimit() async throws {
        try await withServer { facade, token in
            let reply = try DevToolsProbe.http(
                port: port, method: "POST", path: ConsoleRoute.toolCatalog,
                token: token, json: ["verb": "list", "limit": 9_999])
            XCTAssertEqual(reply.status, 200)
            let recorded = await facade.lastRequest
            let forwarded = try XCTUnwrap(recorded)
            XCTAssertEqual(forwarded.limit, ToolRegistry.toolLimit)
            let body = try DevToolsProbe.json(reply)
            XCTAssertEqual(body["ok"] as? Bool, true)
            XCTAssertEqual(body["total"] as? Int, 1)
        }
    }
}

private actor DevToolsStubFacade: NodeConsoleFacade {
    private(set) var toolCalls = 0
    private(set) var lastRequest: ToolCatalogRequest?

    func toolCatalogControl(_ request: ToolCatalogRequest) async -> ToolCatalogReport {
        toolCalls += 1
        lastRequest = request
        if request.verb == "verify" {
            return ToolCatalogReport(
                ok: false, verb: "verify", detail: "stub verify",
                issues: ["engine shadow_cos does not route action 'nope'"])
        }
        let descriptor = ToolDescriptor(
            id: "engine.shadow_cos.briefing", name: "Daily briefing", version: "1.0.0",
            summary: "stub", inputSchema: ToolParameterSchema(additionalProperties: true),
            engineScope: .shadowCos, engineAction: "briefing", risk: .sensitive)
        return DeveloperToolCatalog.listReport(
            tools: [descriptor], limit: request.limit ?? 100, warning: nil, readOnly: false)
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("developer routes do not read the snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("developer routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("developer routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

private struct DevToolsReply {
    let status: Int
    let body: String
}

private enum DevToolsProbeError: Error { case setup(String) }

private enum DevToolsProbe {
    static func json(_ reply: DevToolsReply) throws -> [String: Any] {
        guard let data = reply.body.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw DevToolsProbeError.setup("response is not a JSON object") }
        return object
    }

    static func http(
        port: UInt16, method: String, path: String, token: String?,
        json: [String: Any]? = nil
    ) throws -> DevToolsReply {
        var payload = Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw DevToolsProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw DevToolsProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw DevToolsProbeError.setup("connect errno=\(errno)") }

        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
        if let token { request += "X-PPX-Token: \(token)\r\n" }
        if !payload.isEmpty {
            request += "Content-Type: application/octet-stream\r\nContent-Length: \(payload.count)\r\n"
        } else if method == "POST" {
            request += "Content-Length: 0\r\n"
        }
        request += "\r\n"
        var outbound = Data(request.utf8)
        outbound.append(payload)
        let sent = outbound.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, outbound.count, 0) }
        guard sent == outbound.count else { throw DevToolsProbeError.setup("send errno=\(errno)") }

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
            throw DevToolsProbeError.setup("malformed response")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw DevToolsProbeError.setup("no status line")
        }
        return DevToolsReply(status: status, body: String(text[headerEnd.upperBound...]))
    }
}
