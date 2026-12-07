import XCTest
@testable import PopopxMacNode

/// P1-02 bridge wiring: a paired cancel must overtake the run it targets.
/// The command router awaits every queued command to completion, so the
/// bridge hands the reserved cancel action to the execution registry directly
/// instead of appending it to the serial backlog. These tests pin the split:
/// the cancel never enters the queue when a handler is installed, an
/// unhandled bridge still queues the cancel rather than dropping it, and
/// ordinary commands never take the direct road.
final class BridgeCancelRoutingTests: XCTestCase {
    // MARK: - Harness

    private func makeBridge() -> MacNodePopopxBridge {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-bridge-cancel-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        return MacNodePopopxBridge(settings: settings, hub: ConsoleEventHub())
    }

    private actor CommandCollector {
        private var commands: [NodeCommand] = []
        func append(_ command: NodeCommand) { commands.append(command) }
        var ids: [String] { commands.map(\.id) }
        var isEmpty: Bool { commands.isEmpty }
    }

    private func waitUntil(
        _ condition: () async -> Bool,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition not met within \(timeout)s", file: file, line: line)
    }

    /// First command a fresh subscriber sees. The bridge replays its backlog
    /// to every new subscriber, so this answer proves what the queue holds,
    /// not merely what arrived after subscription.
    private func firstCommand(
        from bridge: MacNodePopopxBridge,
        timeout: TimeInterval = 2
    ) async -> NodeCommand? {
        let stream = bridge.incomingCommands()
        return await withTaskGroup(of: NodeCommand?.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func cancelCommand(id: String, sender: String = "phone-a") -> NodeCommand {
        NodeCommand(
            id: id,
            serviceId: "chrono_ark",
            action: NodeWire.cancelExecutionAction,
            payload: "{}",
            senderPublicKey: sender,
            authenticated: true
        )
    }

    // MARK: - Tests

    func testCancelBypassesTheSerialBacklogForTheDirectHandler() async throws {
        let bridge = makeBridge()
        let collector = CommandCollector()
        await bridge.setExecutionCancelHandler { command in
            await collector.append(command)
        }

        await bridge.dispatchOrQueue(cancelCommand(id: "cancel-1"))
        try await waitUntil { await collector.ids.contains("cancel-1") }
        await bridge.dispatchOrQueue(
            NodeCommand(id: "run-2", serviceId: "chrono_ark", action: "list", payload: "{}", senderPublicKey: "phone-a")
        )

        guard let first = await firstCommand(from: bridge) else {
            return XCTFail("the ordinary command must be queued and replayed to a fresh subscriber")
        }
        XCTAssertEqual(first.id, "run-2", "the cancel must not sit in the backlog ahead of the run it overtakes")
        let direct = await collector.ids
        XCTAssertEqual(direct, ["cancel-1"], "exactly the cancel takes the direct road")
    }

    func testCancelWithoutAHandlerFallsThroughToTheQueue() async throws {
        let bridge = makeBridge()

        await bridge.dispatchOrQueue(cancelCommand(id: "cancel-only"))

        guard let first = await firstCommand(from: bridge) else {
            return XCTFail("a bridge without a handler must keep the old road, not drop the cancel")
        }
        XCTAssertEqual(first.id, "cancel-only", "the fallback submit keeps the cancel in the serial backlog")
        XCTAssertEqual(first.action, NodeWire.cancelExecutionAction, "the queued command is the cancel itself")
    }

    func testOrdinaryCommandsNeverTakeTheDirectHandler() async throws {
        let bridge = makeBridge()
        let collector = CommandCollector()
        await bridge.setExecutionCancelHandler { command in
            await collector.append(command)
        }

        await bridge.dispatchOrQueue(
            NodeCommand(id: "run-3", serviceId: "chrono_ark", action: "list", payload: "{}", senderPublicKey: "phone-a")
        )

        guard let first = await firstCommand(from: bridge) else {
            return XCTFail("ordinary commands must be queued")
        }
        XCTAssertEqual(first.id, "run-3")
        try await Task.sleep(for: .milliseconds(150))
        let direct = await collector.isEmpty
        XCTAssertTrue(direct, "business work goes through the router and its authentication gate, never the direct handler")
    }
}
