import Foundation
import XCTest
@testable import PopopxMacNode

/// The unified runtime's wire surface: DTO mappers copy the runtime's own
/// fields (no invented state), and the three routes keep the token gate and
/// the GET/POST discipline — reads never spend runtime state, writes do.
final class ExecutionRuntimeRoutesTests: XCTestCase {
    private let port: UInt16 = 19_295

    // MARK: - Mappers

    func testStatusReportCopiesTheSnapshotVerbatim() {
        let started = Date(timeIntervalSince1970: 1_900_000)
        let summary = CoordinatorTaskSummary(
            taskID: "task-1",
            correlationID: "corr-1",
            engine: EngineKind.soloAutopilot.rawValue,
            action: "run",
            deviceID: "operator-console",
            origin: .soloPipeline,
            state: "running",
            detail: "step 1 of 2",
            startedAt: started,
            finishedAt: nil
        )
        let snapshot = CoordinatorSnapshot(
            stateCounts: ["running": 1, "completed": 2],
            activeTasks: [summary],
            recentTerminal: [],
            runtimeWarning: "ledger is read-only",
            principalCounters: ["issued": 3],
            decisionCounters: ["redeemed": 2, "refused": 1],
            sentinelEventCount: 4
        )
        let report = ExecutionRuntimeStatusReport(snapshot)
        XCTAssertTrue(report.assembled)
        XCTAssertEqual(report.stateCounts, ["running": 1, "completed": 2])
        XCTAssertEqual(report.runtimeWarning, "ledger is read-only")
        XCTAssertEqual(report.principalCounters, ["issued": 3])
        XCTAssertEqual(report.decisionCounters, ["redeemed": 2, "refused": 1])
        XCTAssertEqual(report.sentinelEventCount, 4)
        XCTAssertEqual(report.activeTasks.count, 1)
        let row = report.activeTasks[0]
        XCTAssertEqual(row.taskID, "task-1")
        XCTAssertEqual(row.correlationID, "corr-1")
        XCTAssertEqual(row.engine, EngineKind.soloAutopilot.rawValue)
        XCTAssertEqual(row.origin, CoordinatorOrigin.soloPipeline.rawValue)
        XCTAssertEqual(row.startedAt, started)
        XCTAssertNil(row.finishedAt)
    }

    func testAbsentStatusIsHonestlyUnassembled() {
        let report = ExecutionRuntimeStatusReport.absent
        XCTAssertFalse(report.assembled)
        XCTAssertTrue(report.activeTasks.isEmpty)
        XCTAssertTrue(report.recentTerminal.isEmpty)
        XCTAssertEqual(report.sentinelEventCount, 0)
    }

    func testCancelReportCopiesPhaseAndHonestyFlag() {
        let stopping = CancellationReport(
            taskID: "task-2",
            phase: .executionStopping,
            detail: "cancellation requested; the loopback model may finish its current generation",
            engineMayKeepRunning: true
        )
        let report = ExecutionRuntimeCancelReport(stopping)
        XCTAssertEqual(report.taskID, "task-2")
        XCTAssertEqual(report.phase, ExecutionCancellationPhase.executionStopping.rawValue)
        XCTAssertTrue(report.engineMayKeepRunning)

        let failed = ExecutionRuntimeCancelReport.failed(taskID: "task-3", detail: "unknown task")
        XCTAssertEqual(failed.phase, ExecutionCancellationPhase.cancellationFailed.rawValue)
        XCTAssertFalse(failed.engineMayKeepRunning)
    }

    func testSoloReportIsOkOnlyWhenThePipelineCompleted() {
        let completed = SoloPipelineReport(
            taskID: "task-4",
            outcome: .completed,
            detail: "2 steps completed",
            steps: [
                SoloStepReceipt(
                    index: 0, capability: .readWorkspaceFile, resource: "notes.txt",
                    state: "completed", detail: "read 12 bytes"),
                SoloStepReceipt(
                    index: 1, capability: .generateScript, resource: "script.sh",
                    state: "completed", detail: "engine wrote the script")
            ]
        )
        let report = ExecutionRuntimeSoloReport(completed)
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.outcome, SoloPipelineOutcome.completed.rawValue)
        XCTAssertEqual(report.steps.map(\.capability),
                       [SoloCapability.readWorkspaceFile.rawValue, SoloCapability.generateScript.rawValue])

        let blocked = SoloPipelineReport(taskID: "task-5", outcome: .blocked, detail: "denied", steps: [])
        XCTAssertFalse(ExecutionRuntimeSoloReport(blocked).ok)
        XCTAssertFalse(ExecutionRuntimeSoloReport.refused("no runtime").ok)
        XCTAssertEqual(ExecutionRuntimeSoloReport.refused("no runtime").outcome,
                       SoloPipelineOutcome.refused.rawValue)
    }

    // MARK: - Routes over the real listener

    private func withServer(
        _ body: (RuntimeStubFacade, _ token: String) async throws -> Void
    ) async throws {
        let facade = RuntimeStubFacade()
        let server = LocalWebConsoleServer(facade: facade, port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(facade, token)
    }

    func testRuntimeRoutesRequireTheConsoleToken() async throws {
        try await withServer { facade, _ in
            let status = try RuntimeProbe.http(
                port: port, method: "GET", path: ConsoleRoute.runtimeStatus, token: nil)
            XCTAssertEqual(status.status, 401)
            let cancel = try RuntimeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.runtimeCancel, token: nil,
                json: ["taskID": "task-live"])
            XCTAssertEqual(cancel.status, 401)
            let solo = try RuntimeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.runtimeSolo, token: nil,
                json: ["plan": "render"])
            XCTAssertEqual(solo.status, 401)
            let calls = await facade.calls
            XCTAssertTrue(calls.isEmpty, "an anonymous call must never reach the facade")
        }
    }

    func testStatusIsAReadAndCancelAndSoloAreWrites() async throws {
        try await withServer { _, token in
            let read = try RuntimeProbe.http(
                port: port, method: "GET", path: ConsoleRoute.runtimeStatus, token: token)
            XCTAssertEqual(read.status, 200)
            let written = try RuntimeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.runtimeStatus, token: token)
            XCTAssertEqual(written.status, 405, "a poll must never spend runtime state")
            for path in [ConsoleRoute.runtimeCancel, ConsoleRoute.runtimeSolo] {
                let viaGet = try RuntimeProbe.http(port: port, method: "GET", path: path, token: token)
                XCTAssertEqual(viaGet.status, 405, "GET \(path)")
            }
        }
    }

    func testStatusAnswersWithTheFacadesOwnReport() async throws {
        try await withServer { _, token in
            let reply = try RuntimeProbe.http(
                port: port, method: "GET", path: ConsoleRoute.runtimeStatus, token: token)
            XCTAssertEqual(reply.status, 200)
            let body = try RuntimeProbe.json(reply)
            XCTAssertEqual(body["assembled"] as? Bool, true)
            let active = body["activeTasks"] as? [[String: Any]] ?? []
            XCTAssertEqual(active.count, 1)
            XCTAssertEqual(active.first?["taskID"] as? String, "task-live")
            XCTAssertEqual(active.first?["origin"] as? String, CoordinatorOrigin.soloPipeline.rawValue)
            XCTAssertEqual(body["sentinelEventCount"] as? Int, 2)
        }
    }

    func testCancelDecodesTheBodyBeforeTheFacade() async throws {
        try await withServer { facade, token in
            let empty = try RuntimeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.runtimeCancel, token: token)
            XCTAssertEqual(empty.status, 400)
            let missingID = try RuntimeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.runtimeCancel, token: token,
                json: ["reason": "owner"])
            XCTAssertEqual(missingID.status, 400)
            let calls = await facade.calls
            XCTAssertTrue(calls.isEmpty, "a malformed body must never reach the facade")

            let valid = try RuntimeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.runtimeCancel, token: token,
                json: ["taskID": "task-live", "reason": "owner cancelled"])
            XCTAssertEqual(valid.status, 200)
            let body = try RuntimeProbe.json(valid)
            XCTAssertEqual(body["phase"] as? String, ExecutionCancellationPhase.executionStopping.rawValue)
            XCTAssertEqual(body["engineMayKeepRunning"] as? Bool, true)
            let recorded = await facade.calls
            XCTAssertEqual(recorded, [.cancel(taskID: "task-live", reason: "owner cancelled")])
        }
    }

    func testSoloPlanReachesTheFacadeAndTheReportComesBack() async throws {
        try await withServer { facade, token in
            let reply = try RuntimeProbe.http(
                port: port, method: "POST", path: ConsoleRoute.runtimeSolo, token: token,
                json: ["plan": "read notes.txt and render intro.mp4"])
            XCTAssertEqual(reply.status, 200)
            let body = try RuntimeProbe.json(reply)
            XCTAssertEqual(body["ok"] as? Bool, true)
            XCTAssertEqual(body["outcome"] as? String, SoloPipelineOutcome.completed.rawValue)
            XCTAssertEqual(body["taskID"] as? String, "task-solo")
            let steps = body["steps"] as? [[String: Any]] ?? []
            XCTAssertEqual(steps.count, 1)
            XCTAssertEqual(steps.first?["capability"] as? String,
                           SoloCapability.readWorkspaceFile.rawValue)
            let recorded = await facade.calls
            XCTAssertEqual(recorded, [.solo(plan: "read notes.txt and render intro.mp4")])
        }
    }
}

// MARK: - Stub facade

private actor RuntimeStubFacade: NodeConsoleFacade {
    enum Call: Equatable {
        case cancel(taskID: String, reason: String)
        case solo(plan: String)
    }

    private(set) var calls: [Call] = []

    func executionRuntimeStatus() async -> ExecutionRuntimeStatusReport {
        ExecutionRuntimeStatusReport(
            assembled: true,
            note: "stub runtime",
            stateCounts: ["running": 1],
            activeTasks: [ExecutionRuntimeTaskRow(
                taskID: "task-live",
                correlationID: "corr-live",
                engine: EngineKind.soloAutopilot.rawValue,
                action: "run",
                deviceID: "operator-console",
                origin: CoordinatorOrigin.soloPipeline.rawValue,
                state: "running",
                detail: "step 1",
                startedAt: Date(timeIntervalSince1970: 1_900_000),
                finishedAt: nil
            )],
            recentTerminal: [],
            runtimeWarning: nil,
            principalCounters: [:],
            decisionCounters: ["redeemed": 1],
            sentinelEventCount: 2
        )
    }

    func executionRuntimeCancel(taskID: String, reason: String) async -> ExecutionRuntimeCancelReport {
        calls.append(.cancel(taskID: taskID, reason: reason))
        guard taskID == "task-live" else {
            return .failed(taskID: taskID, detail: "stub: unknown task")
        }
        return ExecutionRuntimeCancelReport(
            taskID: taskID,
            phase: ExecutionCancellationPhase.executionStopping.rawValue,
            detail: "stub: cancellation requested",
            engineMayKeepRunning: true
        )
    }

    func executionRuntimeSolo(plan: String) async -> ExecutionRuntimeSoloReport {
        calls.append(.solo(plan: plan))
        return ExecutionRuntimeSoloReport(SoloPipelineReport(
            taskID: "task-solo",
            outcome: .completed,
            detail: "stub: 1 step completed",
            steps: [SoloStepReceipt(
                index: 0, capability: .readWorkspaceFile, resource: "notes.txt",
                state: "completed", detail: "read 12 bytes")]
        ))
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("runtime routes do not read the console snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("runtime routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("runtime routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

// MARK: - Raw-socket probe

private struct RuntimeReply {
    let status: Int
    let body: String
}

private enum RuntimeProbeError: Error {
    case setup(String)
}

private enum RuntimeProbe {
    static func json(_ reply: RuntimeReply) throws -> [String: Any] {
        guard let data = reply.body.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RuntimeProbeError.setup("response is not a JSON object")
        }
        return object
    }

    static func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        json: [String: Any]? = nil
    ) throws -> RuntimeReply {
        var payload = Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw RuntimeProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw RuntimeProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw RuntimeProbeError.setup("connect errno=\(errno)") }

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
        guard sent == outbound.count else { throw RuntimeProbeError.setup("send errno=\(errno)") }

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
            throw RuntimeProbeError.setup("malformed response")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw RuntimeProbeError.setup("no status line")
        }
        return RuntimeReply(status: status, body: String(text[headerEnd.upperBound...]))
    }
}
