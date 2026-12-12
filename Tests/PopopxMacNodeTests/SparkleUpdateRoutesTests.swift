import Foundation
import XCTest
@testable import PopopxMacNode

/// The signed auto-update wire surface: the four routes keep the token gate,
/// the GET/POST discipline (status is a cached read; check, policy and force
/// change updater state), and the policy string is validated before the facade.
final class SparkleUpdateRoutesTests: XCTestCase {
    private let port: UInt16 = 19_296

    private func withServer(
        _ body: (SparkleStubFacade, _ token: String) async throws -> Void
    ) async throws {
        let facade = SparkleStubFacade()
        let server = LocalWebConsoleServer(facade: facade, port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(facade, token)
    }

    private var routes: [(name: String, path: String, read: Bool)] {
        [
            ("status", ConsoleRoute.sparkleStatus, true),
            ("check", ConsoleRoute.sparkleCheck, false),
            ("policy", ConsoleRoute.sparklePolicy, false),
            ("force", ConsoleRoute.sparkleForce, false),
        ]
    }

    func testEverySparkleRouteRequiresTheConsoleToken() async throws {
        try await withServer { facade, _ in
            for route in routes {
                let method = route.read ? "GET" : "POST"
                let reply = try SparkleProbe.http(
                    port: port, method: method, path: route.path, token: nil,
                    json: route.path == ConsoleRoute.sparklePolicy ? ["policy": "auto"] : nil)
                XCTAssertEqual(reply.status, 401, "\(route.name)")
            }
            let calls = await facade.calls
            XCTAssertTrue(calls.isEmpty, "an anonymous call must never reach the facade")
        }
    }

    func testStatusIsAReadAndTheThreeMutatorsAreWrites() async throws {
        try await withServer { _, token in
            let read = try SparkleProbe.http(
                port: port, method: "GET", path: ConsoleRoute.sparkleStatus, token: token)
            XCTAssertEqual(read.status, 200)
            let written = try SparkleProbe.http(
                port: port, method: "POST", path: ConsoleRoute.sparkleStatus, token: token)
            XCTAssertEqual(written.status, 405, "a poll must never start an update cycle")
            for route in routes where !route.read {
                let viaGet = try SparkleProbe.http(
                    port: port, method: "GET", path: route.path, token: token)
                XCTAssertEqual(viaGet.status, 405, "GET \(route.name)")
            }
        }
    }

    func testStatusAnswersWithTheFacadesOwnCard() async throws {
        try await withServer { _, token in
            let reply = try SparkleProbe.http(
                port: port, method: "GET", path: ConsoleRoute.sparkleStatus, token: token)
            XCTAssertEqual(reply.status, 200)
            let body = try SparkleProbe.json(reply)
            XCTAssertEqual(body["assembled"] as? Bool, true)
            XCTAssertEqual(body["configured"] as? Bool, true)
            XCTAssertEqual(body["policy"] as? String, UpdatePolicy.auto.rawValue)
            XCTAssertEqual(body["activeTasks"] as? Int, 2)
            XCTAssertEqual(body["installDeferred"] as? Bool, true)
            XCTAssertEqual(body["pendingVersion"] as? String, "1.4.0")
            XCTAssertEqual(body["buildSHA"] as? String, "abc123def456")
            XCTAssertEqual(body["feedHost"] as? String, "github.com")
            let audit = body["auditEvents"] as? [[String: Any]] ?? []
            XCTAssertEqual(audit.count, 1)
            XCTAssertEqual(audit.first?["kind"] as? String, SparkleUpdateEventKind.installDeferred.rawValue)
            XCTAssertEqual(audit.first?["severity"] as? String, SentinelSeverity.notice.rawValue)
        }
    }

    func testCheckReachesTheFacadeAndReturnsThePostCheckStatus() async throws {
        try await withServer { facade, token in
            let reply = try SparkleProbe.http(
                port: port, method: "POST", path: ConsoleRoute.sparkleCheck, token: token, json: [:])
            XCTAssertEqual(reply.status, 200)
            let body = try SparkleProbe.json(reply)
            XCTAssertEqual(body["lastOutcome"] as? String, "available")
            let calls = await facade.calls
            XCTAssertEqual(calls, [.check])
        }
    }

    func testAnUnknownOrMissingPolicyDiesBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let missing = try SparkleProbe.http(
                port: port, method: "POST", path: ConsoleRoute.sparklePolicy, token: token, json: [:])
            XCTAssertEqual(missing.status, 400)
            let unknown = try SparkleProbe.http(
                port: port, method: "POST", path: ConsoleRoute.sparklePolicy, token: token,
                json: ["policy": "automatic_everything"])
            XCTAssertEqual(unknown.status, 400)
            let wrongType = try SparkleProbe.http(
                port: port, method: "POST", path: ConsoleRoute.sparklePolicy, token: token,
                json: ["policy": 42])
            XCTAssertEqual(wrongType.status, 400)
            let calls = await facade.calls
            XCTAssertTrue(calls.isEmpty, "an invalid policy must never reach the facade")
        }
    }

    func testAllThreePoliciesRoundTripThroughTheRoute() async throws {
        try await withServer { facade, token in
            for policy in UpdatePolicy.allCases {
                let reply = try SparkleProbe.http(
                    port: port, method: "POST", path: ConsoleRoute.sparklePolicy, token: token,
                    json: ["policy": policy.rawValue])
                XCTAssertEqual(reply.status, 200, policy.rawValue)
                let body = try SparkleProbe.json(reply)
                XCTAssertEqual(body["policy"] as? String, policy.rawValue)
            }
            // The route trims the string it validates, so a stray space is not a refusal.
            let padded = try SparkleProbe.http(
                port: port, method: "POST", path: ConsoleRoute.sparklePolicy, token: token,
                json: ["policy": "  security_only  "])
            XCTAssertEqual(padded.status, 200)
            let calls = await facade.calls
            XCTAssertEqual(calls, [
                .setPolicy(.manual), .setPolicy(.securityOnly), .setPolicy(.auto),
                .setPolicy(.securityOnly),
            ])
        }
    }

    func testForceReachesTheFacade() async throws {
        try await withServer { facade, token in
            let reply = try SparkleProbe.http(
                port: port, method: "POST", path: ConsoleRoute.sparkleForce, token: token, json: [:])
            XCTAssertEqual(reply.status, 200)
            let body = try SparkleProbe.json(reply)
            XCTAssertEqual(body["forcedInstallArmed"] as? Bool, true)
            let calls = await facade.calls
            XCTAssertEqual(calls, [.force])
        }
    }
}

// MARK: - Stub facade

private actor SparkleStubFacade: NodeConsoleFacade {
    enum Call: Equatable {
        case check
        case setPolicy(UpdatePolicy)
        case force
    }

    private(set) var calls: [Call] = []
    private var policy: UpdatePolicy = .auto

    private func status(
        lastOutcome: String? = "up_to_date",
        armed: Bool = false
    ) -> SparkleUpdateStatus {
        SparkleUpdateStatus(
            assembled: true,
            configured: true,
            policy: policy.rawValue,
            currentVersion: "1.0.3",
            bundleVersion: "5",
            buildSHA: "abc123def456",
            feedHost: "github.com",
            keyFingerprint: "ab12cd34ef",
            lastOutcome: lastOutcome,
            pendingVersion: "1.4.0",
            installDeferred: true,
            deferredSince: "2026-12-12T00:00:00Z",
            deferredTaskIDs: ["task-live", "task-queued"],
            activeTasks: 2,
            runningTasks: 1,
            awaitingApprovalTasks: 1,
            forcedInstallArmed: armed,
            auditEvents: [
                SparkleUpdateAuditEvent(
                    at: "2026-12-12T00:00:00Z",
                    kind: .installDeferred,
                    detail: "stub: two active tasks",
                    evidence: ["blocking": "2"]
                )
            ],
            note: "stub signed-update card"
        )
    }

    func sparkleUpdateStatus() async -> SparkleUpdateStatus {
        status()
    }

    func sparkleUpdateCheck() async -> SparkleUpdateStatus {
        calls.append(.check)
        return status(lastOutcome: "available")
    }

    func sparkleUpdateSetPolicy(_ policy: UpdatePolicy) async -> SparkleUpdateStatus {
        calls.append(.setPolicy(policy))
        self.policy = policy
        return status()
    }

    func sparkleUpdateForceInstall() async -> SparkleUpdateStatus {
        calls.append(.force)
        return status(armed: true)
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("sparkle routes do not read the console snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("sparkle routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("sparkle routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

// MARK: - Raw-socket probe

private struct SparkleReply {
    let status: Int
    let body: String
}

private enum SparkleProbeError: Error {
    case setup(String)
}

private enum SparkleProbe {
    static func json(_ reply: SparkleReply) throws -> [String: Any] {
        guard let data = reply.body.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SparkleProbeError.setup("response is not a JSON object")
        }
        return object
    }

    static func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        json: [String: Any]? = nil
    ) throws -> SparkleReply {
        var payload = Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw SparkleProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw SparkleProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw SparkleProbeError.setup("connect errno=\(errno)") }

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
        guard sent == outbound.count else { throw SparkleProbeError.setup("send errno=\(errno)") }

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
            throw SparkleProbeError.setup("malformed response")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw SparkleProbeError.setup("no status line")
        }
        return SparkleReply(status: status, body: String(text[headerEnd.upperBound...]))
    }
}
