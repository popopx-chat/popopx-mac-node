import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-07/08/09: the four new control routes on the real listener — auth,
/// method discipline, validation before the facade, and verb normalisation.
/// Each route's business rules are re-checked by the service layer; this suite
/// proves the wire cannot bypass them and that a malformed request never
/// reaches the facade.
final class PhaseHConsoleRoutesTests: XCTestCase {
    private let port: UInt16 = 19_260

    private func withServer(
        _ body: (PhaseHStubFacade, _ token: String) async throws -> Void
    ) async throws {
        let facade = PhaseHStubFacade()
        let server = LocalWebConsoleServer(facade: facade, port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(facade, token)
    }

    func testAllFourRoutesRefuseAnonymousCallers() async throws {
        try await withServer { _, _ in
            let notifications = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.notificationsControl,
                token: nil, json: ["verb": "list"])
            XCTAssertEqual(notifications.status, 401)
            let backup = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.backupControl,
                token: nil, json: ["verb": "list"])
            XCTAssertEqual(backup.status, 401)
            let create = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.backupCreate, token: nil)
            XCTAssertEqual(create.status, 401)
            let metrics = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.metricsControl,
                token: nil, json: ["verb": "status"])
            XCTAssertEqual(metrics.status, 401)
        }
    }

    func testAllFourRoutesArePostOnly() async throws {
        try await withServer { _, token in
            for path in [ConsoleRoute.notificationsControl, ConsoleRoute.backupControl,
                         ConsoleRoute.backupCreate, ConsoleRoute.metricsControl] {
                let reply = try PhaseHProbe.http(
                    port: port, method: "GET", path: path, token: token)
                XCTAssertEqual(reply.status, 405, "GET \(path) must be refused")
            }
        }
    }

    func testUnknownVerbsDieBeforeTheFacade() async throws {
        try await withServer { facade, token in
            for (path, verb) in [
                (ConsoleRoute.notificationsControl, "reindex"),
                (ConsoleRoute.backupControl, "sync"),
                (ConsoleRoute.metricsControl, "growth"),
            ] {
                let reply = try PhaseHProbe.http(
                    port: port, method: "POST", path: path, token: token,
                    json: ["verb": verb])
                XCTAssertEqual(reply.status, 400, "\(verb) must die at the wire")
            }
            let counts = await facade.callCounts
            XCTAssertEqual(counts.notifications + counts.backup + counts.metrics, 0,
                           "no unknown verb may reach the facade")
        }
    }

    func testMalformedNotificationRequestsDieBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let setEnabled = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.notificationsControl,
                token: token, json: ["verb": "setenabled"])
            XCTAssertEqual(setEnabled.status, 400)
            let mute = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.notificationsControl,
                token: token, json: ["verb": "mute"])
            XCTAssertEqual(mute.status, 400)
            let low = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.notificationsControl,
                token: token, json: ["verb": "retention", "days": 0])
            XCTAssertEqual(low.status, 400)
            let high = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.notificationsControl,
                token: token, json: ["verb": "retention",
                                     "days": NodeNotificationLimits.maximumRetentionDays + 1])
            XCTAssertEqual(high.status, 400)
            let calls = await facade.callCounts
            XCTAssertEqual(calls.notifications, 0)
        }
    }

    func testNotificationControlNormalisesAndClamps() async throws {
        try await withServer { facade, token in
            let reply = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.notificationsControl,
                token: token, json: ["verb": "  List ", "limit": 9_999])
            XCTAssertEqual(reply.status, 200)
            let recorded = await facade.lastNotification
            let forwarded = try XCTUnwrap(recorded)
            XCTAssertEqual(forwarded.verb, "list", "the verb must be trimmed and lowercased")
            XCTAssertEqual(forwarded.limit, NodeNotificationLimits.maximumReportLimit,
                           "a request may not widen the report limit past the cap")
            XCTAssertNil(forwarded.category, "a blank category must not be forwarded")
            let body = try PhaseHProbe.json(reply)
            XCTAssertEqual(body["ok"] as? Bool, true)
            XCTAssertEqual(body["detail"] as? String, "stub notification")
        }
    }

    func testRestoreWithoutConfirmDiesBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let reply = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.backupControl,
                token: token, json: ["verb": "restore", "snapshot": "snap.json"])
            XCTAssertEqual(reply.status, 400, "restore without confirm must be refused")
            let calls = await facade.callCounts
            XCTAssertEqual(calls.backup, 0)
        }
    }

    func testVerifyWithoutSnapshotDiesBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let reply = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.backupControl,
                token: token, json: ["verb": "verify"])
            XCTAssertEqual(reply.status, 400)
            let calls = await facade.callCounts
            XCTAssertEqual(calls.backup, 0)
        }
    }

    func testOverlongSnapshotNameDiesBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let longName = String(repeating: "a", count: NodeBackupLimits.maximumNameLength + 1) + ".json"
            let reply = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.backupControl,
                token: token, json: ["verb": "verify", "snapshot": longName])
            XCTAssertEqual(reply.status, 400)
            let calls = await facade.callCounts
            XCTAssertEqual(calls.backup, 0)
        }
    }

    func testBackupControlNormalisesAndForwards() async throws {
        try await withServer { facade, token in
            let reply = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.backupControl,
                token: token, json: ["verb": " Restore ", "snapshot": " snap.json ",
                                     "confirm": true])
            XCTAssertEqual(reply.status, 200)
            let recorded = await facade.lastBackup
            let forwarded = try XCTUnwrap(recorded)
            XCTAssertEqual(forwarded.verb, "restore")
            XCTAssertEqual(forwarded.snapshot, "snap.json")
            XCTAssertEqual(forwarded.confirm, true)
            let body = try PhaseHProbe.json(reply)
            XCTAssertEqual(body["ok"] as? Bool, true)
            XCTAssertEqual(body["detail"] as? String, "stub backup")
        }
    }

    func testBackupCreateNeedsNoBody() async throws {
        try await withServer { facade, token in
            let reply = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.backupCreate, token: token)
            XCTAssertEqual(reply.status, 200)
            let calls = await facade.callCounts
            XCTAssertEqual(calls.create, 1)
            let body = try PhaseHProbe.json(reply)
            XCTAssertEqual(body["verb"] as? String, "create")
        }
    }

    func testMetricsControlNormalisesAndForwards() async throws {
        try await withServer { facade, token in
            let reply = try PhaseHProbe.http(
                port: port, method: "POST", path: ConsoleRoute.metricsControl,
                token: token, json: ["verb": " Status "])
            XCTAssertEqual(reply.status, 200)
            let recorded = await facade.lastMetrics
            let forwarded = try XCTUnwrap(recorded)
            XCTAssertEqual(forwarded.verb, "status")
            let body = try PhaseHProbe.json(reply)
            XCTAssertEqual(body["ok"] as? Bool, true)
            XCTAssertEqual(body["detail"] as? String, "stub metrics")
        }
    }
}

/// Records what reached the facade; every other surface is unused.
private actor PhaseHStubFacade: NodeConsoleFacade {
    private(set) var callCounts = (notifications: 0, backup: 0, create: 0, metrics: 0)
    private(set) var lastNotification: NotificationControlRequest?
    private(set) var lastBackup: BackupControlRequest?
    private(set) var lastMetrics: MetricsControlRequest?

    func notificationsControl(_ request: NotificationControlRequest) async -> NotificationControlReport {
        callCounts.notifications += 1
        lastNotification = request
        return NotificationControlReport(ok: true, verb: request.verb, detail: "stub notification")
    }

    func backupControl(_ request: BackupControlRequest) async -> BackupControlReport {
        callCounts.backup += 1
        lastBackup = request
        return BackupControlReport(ok: true, verb: request.verb, detail: "stub backup")
    }

    func backupCreate() async -> BackupControlReport {
        callCounts.create += 1
        return BackupControlReport(ok: true, verb: "create", detail: "stub create")
    }

    func metricsControl(_ request: MetricsControlRequest) async -> MetricsControlReport {
        callCounts.metrics += 1
        lastMetrics = request
        return MetricsControlReport(ok: true, verb: request.verb, detail: "stub metrics")
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("phase H routes do not read the snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("phase H routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("phase H routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

private struct PhaseHReply {
    let status: Int
    let body: String
}

private enum PhaseHProbeError: Error { case setup(String) }

private enum PhaseHProbe {
    static func json(_ reply: PhaseHReply) throws -> [String: Any] {
        guard let data = reply.body.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw PhaseHProbeError.setup("response is not a JSON object") }
        return object
    }

    static func http(
        port: UInt16, method: String, path: String, token: String?,
        json: [String: Any]? = nil
    ) throws -> PhaseHReply {
        var payload = Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw PhaseHProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw PhaseHProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw PhaseHProbeError.setup("connect errno=\(errno)") }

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
        guard sent == outbound.count else { throw PhaseHProbeError.setup("send errno=\(errno)") }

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
            throw PhaseHProbeError.setup("malformed response")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw PhaseHProbeError.setup("no status line")
        }
        return PhaseHReply(status: status, body: String(text[headerEnd.upperBound...]))
    }
}
