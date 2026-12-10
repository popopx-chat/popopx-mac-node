import Foundation
import XCTest
@testable import PopopxMacNode

/// PAP v1 wire surface on the real listener: bearer gate, method discipline,
/// decode-before-facade, channel routing and the URL policy for registration.
final class PAPConsoleRoutesTests: XCTestCase {
    private let port: UInt16 = 19_290

    private func withServer(
        _ body: (PAPStubFacade, _ token: String) async throws -> Void
    ) async throws {
        let facade = PAPStubFacade()
        let server = LocalWebConsoleServer(facade: facade, port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(facade, token)
    }

    private func envelopeJSON(capability: String) -> [String: Any] {
        [
            "pap_version": PAPProtocol.version,
            "message_id": "pap-msg-\(UUID().uuidString.lowercased())",
            "task_id": "pap-task-\(UUID().uuidString.lowercased())",
            "sender": "popopx-bot-studio",
            "sender_key": "c3R1Yi1rZXk",
            "target_node": "",
            "capability": capability,
            "issued_at": "2026-12-10T00:00:00Z",
            "payload": ["prompt": "", "text": "hello.", "model": "", "media_base64": ""],
            "payload_sha256": "00",
            "signature": "00"
        ]
    }

    func testReadRoutesRefuseAnonymousCallers() async throws {
        try await withServer { _, _ in
            let capabilities = try PAPProbe.http(
                port: port, method: "GET", path: ConsoleRoute.papCapabilities, token: nil)
            XCTAssertEqual(capabilities.status, 401)
            let status = try PAPProbe.http(
                port: port, method: "GET", path: ConsoleRoute.papStatus, token: nil)
            XCTAssertEqual(status.status, 401)
            let tasks = try PAPProbe.http(
                port: port, method: "POST", path: ConsoleRoute.papTasks, token: nil,
                json: envelopeJSON(capability: PAPCapability.summarization.rawValue))
            XCTAssertEqual(tasks.status, 401)
        }
    }

    func testMethodDisciplineIsGetForReadsAndPostForWrites() async throws {
        try await withServer { _, token in
            for path in [ConsoleRoute.papCapabilities, ConsoleRoute.papStatus] {
                let read = try PAPProbe.http(port: port, method: "GET", path: path, token: token)
                XCTAssertEqual(read.status, 200, "GET \(path)")
                let write = try PAPProbe.http(port: port, method: "POST", path: path, token: token)
                XCTAssertEqual(write.status, 405, "POST \(path)")
            }
            for path in [ConsoleRoute.papTasks, ConsoleRoute.papRegistryTasks, ConsoleRoute.papRegistration] {
                let read = try PAPProbe.http(port: port, method: "GET", path: path, token: token)
                XCTAssertEqual(read.status, 405, "GET \(path)")
            }
        }
    }

    func testMalformedEnvelopeDiesBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let empty = try PAPProbe.http(
                port: port, method: "POST", path: ConsoleRoute.papTasks, token: token)
            XCTAssertEqual(empty.status, 400)
            let undecodable = try PAPProbe.http(
                port: port, method: "POST", path: ConsoleRoute.papTasks, token: token,
                json: ["pap_version": PAPProtocol.version])
            XCTAssertEqual(undecodable.status, 400)
            let calls = await facade.receivedCount
            XCTAssertEqual(calls, 0, "a malformed envelope must never reach the facade")
        }
    }

    func testUnknownCapabilityMapsTo400WithTheStructuredCode() async throws {
        try await withServer { facade, token in
            let reply = try PAPProbe.http(
                port: port, method: "POST", path: ConsoleRoute.papTasks, token: token,
                json: envelopeJSON(capability: "video.render"))
            XCTAssertEqual(reply.status, 400)
            let body = try PAPProbe.json(reply)
            let error = body["error"] as? String ?? ""
            XCTAssertTrue(error.contains("unknown_capability"), "the wire must name the refusal, got \(error)")
            let calls = await facade.receivedCount
            XCTAssertEqual(calls, 1, "the envelope reaches the facade, which refuses it by capability")
        }
    }

    func testBothChannelsReachTheFacadeWithTheirChannel() async throws {
        try await withServer { facade, token in
            let direct = try PAPProbe.http(
                port: port, method: "POST", path: ConsoleRoute.papTasks, token: token,
                json: envelopeJSON(capability: PAPCapability.summarization.rawValue))
            XCTAssertEqual(direct.status, 200)
            let relayed = try PAPProbe.http(
                port: port, method: "POST", path: ConsoleRoute.papRegistryTasks, token: token,
                json: envelopeJSON(capability: PAPCapability.summarization.rawValue))
            XCTAssertEqual(relayed.status, 200)
            let channels = await facade.channels
            XCTAssertEqual(channels, [.local, .registered])
            let body = try PAPProbe.json(direct)
            XCTAssertEqual(body["pap_version"] as? String, PAPProtocol.version)
            XCTAssertEqual(body["status"] as? String, "succeeded")
        }
    }

    func testRegistrationValidatesTheRegistryURLAtTheWire() async throws {
        try await withServer { facade, token in
            let missing = try PAPProbe.http(
                port: port, method: "POST", path: ConsoleRoute.papRegistration, token: token,
                json: [:])
            XCTAssertEqual(missing.status, 400)
            let plain = try PAPProbe.http(
                port: port, method: "POST", path: ConsoleRoute.papRegistration, token: token,
                json: ["registry_url": "http://registry.example/pap/nodes"])
            XCTAssertEqual(plain.status, 400, "an external plain-http registry dies at the wire")
            let callsBefore = await facade.registrations.count
            XCTAssertEqual(callsBefore, 0, "no registration may reach the facade before the URL is valid")

            let valid = try PAPProbe.http(
                port: port, method: "POST", path: ConsoleRoute.papRegistration, token: token,
                json: ["registry_url": "https://registry.example/pap/nodes"])
            XCTAssertEqual(valid.status, 200)
            let registrations = await facade.registrations
            XCTAssertEqual(registrations, ["https://registry.example/pap/nodes"])
        }
    }
}

// MARK: - Stub facade

private actor PAPStubFacade: NodeConsoleFacade {
    private(set) var channels: [PAPTaskChannel] = []
    private(set) var receivedCount = 0
    private(set) var registrations: [String] = []

    func papSnapshot() async -> PAPWorkerSnapshot { .empty }

    func papReceiveTask(
        _ envelope: PAPTaskEnvelope,
        channel: PAPTaskChannel
    ) async -> Result<PAPTaskReceipt, PAPSurfaceFailure> {
        receivedCount += 1
        channels.append(channel)
        guard envelope.capability == PAPCapability.summarization.rawValue else {
            return .failure(.refused(
                "unknown_capability: \(envelope.capability)",
                category: .userInput
            ))
        }
        let now = PAPProtocol.timestamp(Date())
        return .success(PAPTaskReceipt(
            ok: true,
            messageID: envelope.messageID,
            taskID: envelope.taskID,
            capability: envelope.capability,
            status: .succeeded,
            result: PAPTaskResult(
                outputSHA256: String(repeating: "a", count: 64),
                outputBytes: 1,
                outputCharacters: 1
            ),
            errorCode: nil,
            detail: "stub \(channel.rawValue)",
            metrics: PAPTimingMetrics(
                receivedAt: now,
                startedAt: now,
                finishedAt: now,
                queueMilliseconds: 0,
                executionMilliseconds: 0,
                totalMilliseconds: 0
            ),
            callback: PAPCallbackReport(
                attempted: false,
                delivered: false,
                statusCode: nil,
                detail: "stub"
            )
        ))
    }

    func papRegisterCapabilities(registryURL: String) async -> Result<PAPRegistrationReport, PAPSurfaceFailure> {
        registrations.append(registryURL)
        return .success(PAPRegistrationReport(
            ok: true,
            registryURL: registryURL,
            statusCode: 200,
            detail: "stub registration",
            capabilities: PAPCapability.allCases.map(\.rawValue),
            issuedAt: PAPProtocol.timestamp(Date())
        ))
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("PAP routes do not read the console snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("PAP routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("PAP routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

// MARK: - Raw-socket probe

private struct PAPReply {
    let status: Int
    let body: String
}

private enum PAPProbeError: Error {
    case setup(String)
}

private enum PAPProbe {
    static func json(_ reply: PAPReply) throws -> [String: Any] {
        guard let data = reply.body.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PAPProbeError.setup("response is not a JSON object")
        }
        return object
    }

    static func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        json: [String: Any]? = nil
    ) throws -> PAPReply {
        var payload = Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw PAPProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw PAPProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw PAPProbeError.setup("connect errno=\(errno)") }

        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
        if let token { request += "X-PPX-Token: \(token)\r\n" }
        if !payload.isEmpty {
            request += "Content-Type: application/json\r\nContent-Length: \(payload.count)\r\n"
        } else if method == "POST" {
            request += "Content-Length: 0\r\n"
        }
        request += "\r\n"
        var outbound = Data(request.utf8)
        outbound.append(payload)
        let sent = outbound.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, outbound.count, 0) }
        guard sent == outbound.count else { throw PAPProbeError.setup("send errno=\(errno)") }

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
            throw PAPProbeError.setup("malformed response")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw PAPProbeError.setup("no status line")
        }
        return PAPReply(status: status, body: String(text[headerEnd.upperBound...]))
    }
}
