import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-05e: the revoke route used to answer a fixed `ok:true` after forwarding
/// the key, so revoking an unknown or already-revoked device — or a facade
/// that could not persist the revocation — looked identical to a real revoke.
/// The route now repeats what the facade reports, and the toast follows it.
final class ConsoleRevokeAckTests: XCTestCase {
    private func json(_ reply: (status: Int, body: String)?) -> [String: Any] {
        guard let reply, let data = reply.body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    func testRevokeThatRevokesALiveDeviceIsAcknowledged() async throws {
        let facade = RevokeAckFacade(revokes: true)
        let server = LocalWebConsoleServer(facade: facade, port: 19_240)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let reply = try Probe.http(port: 19_240, method: "POST", path: ConsoleRoute.pairingRevoke,
                                   token: token, json: ["publicKey": "PPXKEY-alice-0001"])
        XCTAssertEqual(reply?.status, 200, reply?.body ?? "nil")
        let body = json(reply)
        XCTAssertEqual(body["ok"] as? Bool, true)
        XCTAssertFalse((body["detail"] as? String ?? "").isEmpty)
        let forwarded = await facade.revokedKeys
        XCTAssertEqual(forwarded, ["PPXKEY-alice-0001"])
    }

    func testRevokeThatChangesNothingIsNotAPretendSuccess() async throws {
        let facade = RevokeAckFacade(revokes: false)
        let server = LocalWebConsoleServer(facade: facade, port: 19_241)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let reply = try Probe.http(port: 19_241, method: "POST", path: ConsoleRoute.pairingRevoke,
                                   token: token, json: ["publicKey": "PPXKEY-ghost-9999"])
        XCTAssertEqual(reply?.status, 200, reply?.body ?? "nil")
        let body = json(reply)
        XCTAssertEqual(body["ok"] as? Bool, false, "an unknown or already-revoked key must say so")
    }

    func testRevokeToastRepeatsTheServerAnswer() {
        let page = WEBConsoleHTML.document
        XCTAssertTrue(page.contains("t(ack && ack.ok ? \"revokeDone\" : \"revokeMissing\")"),
                      "the toast must come from the route's answer, not a fixed success")
        XCTAssertTrue(page.contains("revokeMissing: { zh: "))
    }
}

/// Answers the revoke route from a configured outcome; the whitelist itself is
/// covered by bridge tests, this stub only proves the route repeats it.
private actor RevokeAckFacade: NodeConsoleFacade {
    private let revokes: Bool
    private(set) var revokedKeys: [String] = []

    init(revokes: Bool) { self.revokes = revokes }

    func revokePairing(publicKey: String) async -> Bool {
        revokedKeys.append(publicKey)
        return revokes
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("the revoke route does not read the snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func installStatus() async -> InstallState { InstallState() }
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("the revoke route does not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult { fatalError("the revoke route does not run engines") }
    func openInFinder(path: String) async {}
}

private enum RevokeProbeError: Error { case setup(String) }

private enum Probe {
    static func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        json: [String: Any]? = nil
    ) throws -> (status: Int, body: String)? {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw RevokeProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw RevokeProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw RevokeProbeError.setup("connect errno=\(errno)") }

        var payload = Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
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
        guard sent == outbound.count else { throw RevokeProbeError.setup("send errno=\(errno)") }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        guard let text = String(data: response, encoding: .utf8),
              let headerEnd = text.range(of: "\r\n\r\n") else {
            throw RevokeProbeError.setup("malformed response")
        }
        let head = String(text[..<headerEnd.lowerBound])
        let statusLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw RevokeProbeError.setup("no status line")
        }
        return (status, String(text[headerEnd.upperBound...]))
    }
}
