import Foundation
import XCTest
@testable import PopopxMacNode

/// ROUND_P4_2 / R-55: a failing console security audit is no longer silent.
/// A refused protocol upgrade bumps the sink's `failureCount`; the health page
/// reports it as `consoleSecurity.state == "degraded"` and the doctor surfaces
/// it with a disk/permissions hint. These tests poison the sink on purpose and
/// read the same wire documents the console reads.
final class ConsoleSecurityAuditAlertTests: XCTestCase {
    private let poisonedPort: UInt16 = 19_411
    private let healthyPort: UInt16 = 19_412
    private let absentPort: UInt16 = 19_413

    private func makeAuditURL(poisoned: Bool) throws -> (root: URL, url: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let logs = root.appendingPathComponent("logs", isDirectory: true)
        if poisoned {
            // A regular file where the directory must be: ensureDirectory throws,
            // so every append is a counted failure instead of a silent no-op.
            try Data("not a directory".utf8).write(to: logs)
        } else {
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        }
        return (root, logs.appendingPathComponent("console-security.jsonl"))
    }

    private func healthJSON(port: UInt16, token: String) throws -> [String: Any] {
        let reply = try Probe.http(port: port, method: "GET", path: ConsoleRoute.health,
                                   headers: ["X-PPX-Token": token])
        XCTAssertEqual(reply.status, 200, "health must answer — body: \(reply.body)")
        let data = try XCTUnwrap(reply.body.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testPoisonedAuditSinkDegradesHealthAndDoctor() async throws {
        let (root, url) = try makeAuditURL(poisoned: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = LocalWebConsoleServer(
            facade: AuditStubFacade(), port: poisonedPort,
            securityAudit: RequestAuditLog(url: url))
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let refused = try Probe.http(
            port: poisonedPort, method: "GET", path: ConsoleRoute.health,
            headers: ["X-PPX-Token": token, "Upgrade": "websocket"])
        XCTAssertEqual(refused.status, 400, "the upgrade boundary still refuses — body: \(refused.body)")

        let reported = await server.securityAuditStatus()
        let status = try XCTUnwrap(reported,
                                   "a server built with a sink always reports its health")
        XCTAssertGreaterThanOrEqual(status.failures, 1,
                                    "the refused upgrade's audit row could not reach disk and must be counted")
        XCTAssertEqual(status.state, "degraded")

        let health = try healthJSON(port: poisonedPort, token: token)
        XCTAssertEqual(health["ok"] as? Bool, true,
                       "an audit failure degrades a card; it does not take the node down")
        let audit = try XCTUnwrap(health["consoleSecurity"] as? [String: Any],
                                  "health must carry the audit block — got keys \(health.keys)")
        XCTAssertEqual(audit["state"] as? String, "degraded")
        XCTAssertGreaterThanOrEqual(audit["failures"] as? Int ?? 0, 1)
        XCTAssertFalse((audit["lastError"] as? String ?? "").isEmpty,
                       "the reason is part of the contract, not just the count")

        let probe = await LiveIntegrationDoctor.consoleSecurityAuditProbe { [weak server] in
            await server?.securityAuditStatus()
        }.run()
        XCTAssertEqual(probe.state, .failed, "a degraded sink must fail the doctor probe")
        XCTAssertTrue(probe.detail.contains("磁盘") && probe.detail.contains("权限"),
                      "the detail must tell the operator what to check, got: \(probe.detail)")
    }

    func testWritableAuditSinkReportsOK() async throws {
        let (root, url) = try makeAuditURL(poisoned: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = LocalWebConsoleServer(
            facade: AuditStubFacade(), port: healthyPort,
            securityAudit: RequestAuditLog(url: url))
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let refused = try Probe.http(
            port: healthyPort, method: "GET", path: ConsoleRoute.health,
            headers: ["X-PPX-Token": token, "Upgrade": "websocket"])
        XCTAssertEqual(refused.status, 400)

        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(written.contains("wsUpgradeRefused-noEndpoint"),
                      "the control case must really write the row, got: \(written)")

        let reported = await server.securityAuditStatus()
        let status = try XCTUnwrap(reported)
        XCTAssertEqual(status.failures, 0)
        XCTAssertEqual(status.state, "ok")

        let health = try healthJSON(port: healthyPort, token: token)
        let audit = try XCTUnwrap(health["consoleSecurity"] as? [String: Any])
        XCTAssertEqual(audit["state"] as? String, "ok")
        XCTAssertEqual(audit["failures"] as? Int, 0)

        let probe = await LiveIntegrationDoctor.consoleSecurityAuditProbe { [weak server] in
            await server?.securityAuditStatus()
        }.run()
        XCTAssertEqual(probe.state, .ok)
    }

    func testHealthOmitsAuditBlockWhenNoSinkIsAssembled() async throws {
        let server = LocalWebConsoleServer(facade: AuditStubFacade(), port: absentPort)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let status = await server.securityAuditStatus()
        XCTAssertNil(status, "no sink means nil, never a fabricated OK")

        let health = try healthJSON(port: absentPort, token: token)
        XCTAssertNil(health["consoleSecurity"],
                     "the block is omitted rather than encoded empty — got \(health.keys)")

        let probe = await LiveIntegrationDoctor.consoleSecurityAuditProbe { nil }.run()
        XCTAssertEqual(probe.state, .skipped,
                       "an unassembled sink is skipped, not failed and not OK")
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

private actor AuditStubFacade: NodeConsoleFacade {
    func snapshot() async -> ConsoleSnapshot { AuditStubFacade.stubSnapshot() }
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
        fatalError("the audit tests do not run commands")
    }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the audit tests do not run engines")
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
            consoleURL: "http://127.0.0.1:19412/"
        )
    }
}
