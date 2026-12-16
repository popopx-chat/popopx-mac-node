import CryptoKit
import Foundation
import XCTest
@testable import PopopxMacNode

private let tipTestNow = Date(timeIntervalSince1970: 1_790_000_000)

// MARK: - Fixtures

private enum TipTestAddress {
    static func make(for coin: TipCoin, seed: String) -> String {
        let digest = Array(SHA256.hash(data: Data(seed.utf8)))
        let payload = Data(digest.prefix(20))
        switch coin {
        case .usdtTRC20:
            return TipBase58Check.encode(version: 0x41, payload: payload)
        case .usdtPolygon:
            return "0x" + payload.map { String(format: "%02x", $0) }.joined()
        case .ltc:
            return TipBase58Check.encode(version: 0x30, payload: payload)
        case .btc:
            return TipBase58Check.encode(version: 0x00, payload: payload)
        }
    }
}

private enum TipRuntimeFixture {
    static func scan(selected: TipRuntimeKind?) -> TipRuntimeScan {
        let candidates = TipRuntimeKind.allCases.map { kind in
            TipRuntimeCandidate(
                kind: kind,
                installed: kind == selected,
                running: kind == selected,
                version: kind == selected ? "1.0.0" : "",
                detail: kind == selected ? "running" : "not found"
            )
        }
        return TipRuntimeScan(candidates: candidates, selected: selected, scannedAt: tipTestNow)
    }

    static func dockerDesktopRunner(context: String = "desktop-linux") -> TipFakeRunner {
        TipFakeRunner { command in
            switch (command.executable, command.arguments) {
            case ("docker", ["--version"]):
                return .success("Docker version 27.0.0, build abc")
            case ("docker", ["version", "--format", "{{.Server.Version}}"]):
                return .success("27.0.0")
            case ("docker", ["context", "show"]):
                return .success(context)
            default:
                return .notLaunched
            }
        }
    }
}

private final class TipFakeRunner: TipCommandRunning, @unchecked Sendable {
    private let handler: @Sendable (TipCommand) -> TipCommandOutcome
    private let lock = NSLock()
    private var recorded: [TipCommand] = []

    init(handler: @escaping @Sendable (TipCommand) -> TipCommandOutcome) {
        self.handler = handler
    }

    func run(_ command: TipCommand) async -> TipCommandOutcome {
        lock.lock()
        recorded.append(command)
        lock.unlock()
        return handler(command)
    }

    var commands: [TipCommand] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private final class TipPrepareGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var didEnter: Bool {
        condition.lock()
        defer { condition.unlock() }
        return entered
    }

    func passThrough() async {
        condition.lock()
        entered = true
        let alreadyOpen = open
        condition.unlock()
        if alreadyOpen { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            condition.lock()
            if open {
                condition.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                condition.unlock()
            }
        }
    }

    func release() {
        condition.lock()
        open = true
        let pending = waiters
        waiters.removeAll()
        condition.unlock()
        for continuation in pending { continuation.resume() }
    }
}

private final class TipInstallerWorld: @unchecked Sendable {
    private let lock = NSLock()
    private var brewInstalled: Bool
    private var orbInstalled: Bool
    private var orbRunning: Bool
    private let failHomebrewInstall: Bool
    private let failOrbLaunch: Bool

    init(brewInstalled: Bool = false, orbInstalled: Bool = false, orbRunning: Bool = false,
         failHomebrewInstall: Bool = false, failOrbLaunch: Bool = false) {
        self.brewInstalled = brewInstalled
        self.orbInstalled = orbInstalled
        self.orbRunning = orbRunning
        self.failHomebrewInstall = failHomebrewInstall
        self.failOrbLaunch = failOrbLaunch
    }

    func handle(_ command: TipCommand) -> TipCommandOutcome {
        lock.lock()
        defer { lock.unlock() }
        switch (command.executable, command.arguments) {
        case ("brew", ["--version"]):
            return brewInstalled ? .success("Homebrew 4.5.0") : .notLaunched
        case ("/bin/bash", let arguments) where arguments.first == "-c":
            if failHomebrewInstall { return .failure(1, error: "raw installer stderr must never surface") }
            brewInstalled = true
            return .success()
        case ("brew", ["install", "--cask", "orbstack"]):
            orbInstalled = true
            return .success()
        case ("/usr/bin/open", ["-g", "-a", "OrbStack"]):
            return .success()
        case ("orbctl", ["start"]):
            if failOrbLaunch { return .failure(1, error: "raw orbctl stderr must never surface") }
            if orbInstalled { orbRunning = true }
            return .success()
        case ("orbctl", ["status"]):
            guard orbInstalled else { return .notLaunched }
            return orbRunning ? .success("started") : .failure(1, error: "raw status stderr must never surface")
        case ("orbctl", ["version"]):
            return orbInstalled ? .success("Version: 1.6.0 (1234)") : .notLaunched
        default:
            return .notLaunched
        }
    }
}

private final class TipEngineWorld: ExternalIMTransport, @unchecked Sendable {
    struct InvoiceRecord: Sendable {
        let id: String
        let coin: TipCoin
        let orderID: String
        let amount: String
        let address: String
    }

    let expectedToken: String
    let expectedPort: UInt16
    private let lock = NSLock()
    private var requests: [ExternalIMHTTPRequest] = []
    private var invoices: [String: InvoiceRecord] = [:]
    private var invoiceStates: [String: TipEngineInvoiceState] = [:]
    private var coinStates: [TipCoin: (state: String, blockHeight: Int?)] = [:]
    private var healthy = true
    private var declineAutoCollect = false
    private var refusedCollectCoins = Set<TipCoin>()
    private var collectedCoins: [TipCoin] = []
    private var sequence = 0

    init(expectedToken: String, expectedPort: UInt16) {
        self.expectedToken = expectedToken
        self.expectedPort = expectedPort
    }

    func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse {
        handle(request)
    }

    func setHealth(_ value: Bool) {
        lock.lock()
        healthy = value
        lock.unlock()
    }

    func setDeclineAutoCollect(_ value: Bool) {
        lock.lock()
        declineAutoCollect = value
        lock.unlock()
    }

    func refuseCollect(_ coin: TipCoin) {
        lock.lock()
        refusedCollectCoins.insert(coin)
        lock.unlock()
    }

    func setCoinState(coin: TipCoin, state: String, blockHeight: Int? = nil) {
        lock.lock()
        coinStates[coin] = (state, blockHeight)
        lock.unlock()
    }

    func clearCoinStates() {
        lock.lock()
        coinStates.removeAll()
        lock.unlock()
    }

    func setInvoiceState(engineInvoiceID: String, status: TipEngineInvoiceStatus, amountPaid: String) {
        lock.lock()
        invoiceStates[engineInvoiceID] = TipEngineInvoiceState(status: status, amountPaid: amountPaid)
        lock.unlock()
    }

    var recordedRequests: [ExternalIMHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    var invoiceRecords: [InvoiceRecord] {
        lock.lock()
        defer { lock.unlock() }
        return Array(invoices.values)
    }

    var collectRequests: [TipCoin] {
        lock.lock()
        defer { lock.unlock() }
        return collectedCoins
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    private func handle(_ request: ExternalIMHTTPRequest) -> ExternalIMHTTPResponse {
        lock.lock()
        defer { lock.unlock() }
        return respond(request)
    }

    private func respond(_ request: ExternalIMHTTPRequest) -> ExternalIMHTTPResponse {
        requests.append(request)
        guard request.url.scheme == "http",
              request.url.host == "127.0.0.1",
              request.url.port == Int(expectedPort) else {
            return reply(500, ["error": "non-loopback or wrong port"])
        }
        guard request.headers["Authorization"] == "Bearer \(expectedToken)" else {
            return reply(401, ["error": "credential refused"])
        }
        let path = request.url.path

        if request.method == "GET" && path == "/api/health" {
            return reply(200, ["ok": healthy, "version": "1.2.3"])
        }
        if request.method == "GET" && path == "/api/coins/status" {
            let rows: [[String: Any]] = TipCoin.allCases.compactMap { coin in
                guard let entry = coinStates[coin] else { return nil }
                var row: [String: Any] = ["coin": coin.rawValue, "state": entry.state]
                if let height = entry.blockHeight { row["blockHeight"] = height }
                return row
            }
            return reply(200, ["coins": rows])
        }
        if request.method == "POST" && path == "/api/invoices" {
            guard let body = request.body,
                  let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let orderID = object["orderId"] as? String,
                  let coinText = object["coin"] as? String,
                  let coin = TipCoin.parse(coinText),
                  let amount = object["amount"] as? String,
                  let expiresAt = object["expiresAt"] as? String,
                  !expiresAt.isEmpty else {
                return reply(400, ["error": "bad invoice request"])
            }
            sequence += 1
            let id = "inv-\(coin.rawValue.lowercased())-\(sequence)"
            let address = TipTestAddress.make(for: coin, seed: "\(orderID)|\(coin.rawValue)|\(sequence)")
            let record = InvoiceRecord(id: id, coin: coin, orderID: orderID, amount: amount, address: address)
            invoices[id] = record
            invoiceStates[id] = TipEngineInvoiceState(status: .unpaid, amountPaid: "0")
            return reply(200, ["id": id, "coin": coin.rawValue, "address": address, "amount": amount])
        }
        if request.method == "GET" && path.hasPrefix("/api/invoices/") {
            let id = String(path.dropFirst("/api/invoices/".count))
            let state = invoiceStates[id] ?? TipEngineInvoiceState(status: .unpaid, amountPaid: "0")
            return reply(200, ["status": state.status.rawValue, "amountPaid": state.amountPaid])
        }
        if request.method == "POST" && path == "/api/wallets/sync" {
            guard let body = request.body,
                  let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                return reply(400, ["error": "bad wallet sync"])
            }
            let auto = object["autoCollect"] as? Bool ?? false
            if declineAutoCollect {
                return reply(200, ["ok": true, "autoCollect": false])
            }
            guard auto else {
                return reply(200, ["ok": false, "autoCollect": false])
            }
            return reply(200, ["ok": true, "autoCollect": true])
        }
        if request.method == "POST" && path == "/api/wallets/collect" {
            guard let body = request.body,
                  let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let coinText = object["coin"] as? String,
                  let coin = TipCoin.parse(coinText) else {
                return reply(400, ["error": "bad collect"])
            }
            collectedCoins.append(coin)
            if refusedCollectCoins.contains(coin) {
                return reply(200, ["ok": false])
            }
            return reply(200, ["ok": true])
        }
        return reply(404, ["error": "not found"])
    }

    private func reply(_ status: Int, _ object: [String: Any]) -> ExternalIMHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return ExternalIMHTTPResponse(status: status, body: data)
    }
}

private struct TipStaticEngineTransport: ExternalIMTransport {
    let status: Int
    let body: String

    func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse {
        ExternalIMHTTPResponse(status: status, body: Data(body.utf8))
    }
}

private struct TipThrowingEngineTransport: ExternalIMTransport {
    struct Boom: Error {}

    func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse {
        throw Boom()
    }
}

private actor TipTestOrchestrator: TipGatewayOrchestrating {
    private var statusValue: TipGatewayStatus
    private var endpointValue: TipEngineEndpoint?
    private var scanValue: TipRuntimeScan
    private var prepareGate: TipPrepareGate?
    private var prepareError: TipGatewayFailure?
    private(set) var reconciledCoins: [[TipCoin]] = []
    private(set) var initializeCoins: [[TipCoin]] = []
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var restartCount = 0
    private(set) var scanCount = 0
    private(set) var prepareCount = 0

    init(status: TipGatewayStatus, endpoint: TipEngineEndpoint?, scan: TipRuntimeScan) {
        self.statusValue = status
        self.endpointValue = endpoint
        self.scanValue = scan
    }

    func setStatus(_ status: TipGatewayStatus) {
        statusValue = status
    }

    func setScan(_ scan: TipRuntimeScan) {
        scanValue = scan
    }

    func setPrepareGate(_ gate: TipPrepareGate?) {
        prepareGate = gate
    }

    func setPrepareError(_ failure: TipGatewayFailure?) {
        prepareError = failure
    }

    func scanRuntimes() async -> TipRuntimeScan {
        scanCount += 1
        return scanValue
    }

    func prepareRuntime() async throws -> TipRuntimeKind {
        prepareCount += 1
        if let prepareGate { await prepareGate.passThrough() }
        if let prepareError { throw prepareError }
        return scanValue.selected ?? .orbStack
    }

    func initialize(coins: [TipCoin]) async throws -> TipGatewayStatus {
        initializeCoins.append(coins)
        statusValue.initialized = true
        statusValue.running = true
        statusValue.state = "running"
        statusValue.enabledCoins = coins
        return statusValue
    }

    func start() async throws -> TipGatewayStatus {
        startCount += 1
        statusValue.running = true
        statusValue.state = "running"
        return statusValue
    }

    func stop() async throws -> TipGatewayStatus {
        stopCount += 1
        statusValue.running = false
        statusValue.state = "stopped"
        return statusValue
    }

    func restart() async throws -> TipGatewayStatus {
        restartCount += 1
        statusValue.running = true
        statusValue.state = "running"
        return statusValue
    }

    func reconcile(coins: [TipCoin]) async throws -> TipGatewayStatus {
        reconciledCoins.append(coins)
        statusValue.enabledCoins = coins
        return statusValue
    }

    func status() async -> TipGatewayStatus {
        statusValue
    }

    func engineEndpoint() async -> TipEngineEndpoint? {
        statusValue.running ? endpointValue : nil
    }
}

private actor TipDeliveryRecorder {
    private var storage: [TipSettlementNotice] = []
    private var accept: Bool

    init(accept: Bool = true) {
        self.accept = accept
    }

    func setAccept(_ value: Bool) {
        accept = value
    }

    func deliver(_ notice: TipSettlementNotice) -> Bool {
        storage.append(notice)
        return accept
    }

    var notices: [TipSettlementNotice] {
        storage
    }

    var count: Int {
        storage.count
    }
}

private actor TipIdleFlag {
    private(set) var value = false

    func set(_ next: Bool) {
        value = next
    }
}

private struct TipTestHarness {
    let root: URL
    let paths: TipGatewayPaths
    let vault: TipCredentialVault
    let storage: VolatileSecretStore
    let orchestrator: TipTestOrchestrator
    let world: TipEngineWorld
    let delivery: TipDeliveryRecorder
    let engine: TipEngineClient
    let service: TipGatewayService
    let signer: TipReceiptSigner
    let token: String
    let port: UInt16
    let startedAt: Date
}

// MARK: - Console stub / probe

private actor TipStubFacade: NodeConsoleFacade {
    private(set) var controlCalls: [TipGatewayControlRequest] = []
    private let snapshotValue: TipGatewaySnapshot

    init(snapshot: TipGatewaySnapshot) {
        self.snapshotValue = snapshot
    }

    func tippingSnapshot() async -> TipGatewaySnapshot {
        snapshotValue
    }

    func tippingControl(
        _ request: TipGatewayControlRequest
    ) async -> Result<TipGatewayControlReport, ChannelFailure> {
        controlCalls.append(request)
        switch request.verb {
        case "fail_invalid": return .failure(.invalid("stub invalid"))
        case "fail_refused": return .failure(.refused("stub refused"))
        case "fail_conflict": return .failure(.conflict("stub conflict"))
        case "fail_unavailable": return .failure(.unavailable("stub unavailable"))
        case "fail_notfound": return .failure(.notFound("stub missing"))
        case "fail_failed": return .failure(.failed("stub failed"))
        default:
            return .success(TipGatewayControlReport(
                ok: true, verb: request.verb, outcome: "ok", detail: "stub detail",
                snapshot: snapshotValue))
        }
    }

    func snapshot() async -> ConsoleSnapshot {
        fatalError("tipping routes do not read the console snapshot")
    }

    nonisolated func events() -> AsyncStream<ConsoleEvent> {
        AsyncStream { $0.finish() }
    }

    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }

    func submitWireCommand(_ text: String) async -> CommandResult {
        fatalError("tipping routes do not run commands")
    }

    func invokeEngine(
        _ kind: EngineKind, action: String, payload: [String: JSONValue]
    ) async -> CommandResult {
        fatalError("tipping routes do not run engines")
    }

    func openInFinder(path: String) async {}
}

private struct TipProbeReply {
    let status: Int
    let headers: [String: String]
    let body: Data
}

private enum TipProbeError: Error {
    case setup(String)
}

private enum TipProbe {
    static func json(_ reply: TipProbeReply) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: reply.body) as? [String: Any] else {
            throw TipProbeError.setup("response is not a JSON object")
        }
        return object
    }

    static func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        json: [String: Any]? = nil
    ) throws -> TipProbeReply {
        var payload = Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw TipProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw TipProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw TipProbeError.setup("connect errno=\(errno)") }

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
        guard sent == outbound.count else { throw TipProbeError.setup("send errno=\(errno)") }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        guard let headerEnd = response.range(of: Data("\r\n\r\n".utf8)) else {
            throw TipProbeError.setup("malformed response")
        }
        guard let head = String(data: response[..<headerEnd.lowerBound], encoding: .utf8) else {
            throw TipProbeError.setup("response head is not UTF-8")
        }
        let lines = head.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw TipProbeError.setup("no status line") }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw TipProbeError.setup("no status code")
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return TipProbeReply(status: status, headers: headers, body: Data(response[headerEnd.upperBound...]))
    }
}

// MARK: - Tests

final class TipGatewayTests: XCTestCase {
    private let forbiddenBrand = "SHK" + "eeper"

    // MARK: Helpers

    private func makeHarness(
        coins: [TipCoin] = [.usdtPolygon],
        configureWallets: Bool = true,
        deliveryAccepted: Bool = true,
        bootstrapped: Bool = true,
        scan: TipRuntimeScan = TipRuntimeFixture.scan(selected: .dockerDesktop)
    ) async throws -> TipTestHarness {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("popopx-tip-tests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = TipGatewayPaths(directory: root)
        let storage = VolatileSecretStore()
        let vault = TipCredentialVault(storage: TipKeychainCredentialStorage(store: storage))
        let minted = try await vault.loadOrCreateToken()
        let token = minted.token
        let startedAt = tipTestNow
        let port: UInt16 = 40_001
        let endpoint = TipEngineEndpoint(port: port, token: token)
        let normalizedCoins = TipCoin.allCases.filter { coins.contains($0) }
        let initialStatus = TipGatewayStatus(
            initialized: bootstrapped, running: bootstrapped,
            runtime: bootstrapped ? .dockerDesktop : nil, port: bootstrapped ? port : nil,
            enabledCoins: bootstrapped ? normalizedCoins : [],
            credentialMasked: bootstrapped ? TipCredentialMask.masked : "—",
            credentialBacking: vault.backingName,
            loopbackOnly: true,
            state: bootstrapped ? "running" : "uninitialized",
            composePresent: bootstrapped,
            updatedAt: startedAt
        )
        let orchestrator = TipTestOrchestrator(
            status: initialStatus, endpoint: endpoint, scan: scan
        )
        let world = TipEngineWorld(expectedToken: token, expectedPort: port)
        for coin in normalizedCoins {
            world.setCoinState(coin: coin, state: "ready", blockHeight: 100)
        }
        let engine = TipEngineClient(
            portProvider: { await orchestrator.engineEndpoint()?.port },
            tokenProvider: { await orchestrator.engineEndpoint()?.token },
            transport: world
        )
        let signer = TipReceiptSigner.loadOrCreate(at: paths.receiptKeyFile)
        let delivery = TipDeliveryRecorder(accept: deliveryAccepted)
        let service = TipGatewayService(
            paths: paths, orchestrator: orchestrator, engine: engine, signer: signer,
            clock: { startedAt },
            delivery: { notice in await delivery.deliver(notice) }
        )
        if bootstrapped && !normalizedCoins.isEmpty {
            _ = try await service.setCoins(normalizedCoins)
            if configureWallets {
                let wallets = normalizedCoins.map { coin in
                    TipWalletInput(
                        coin: coin.rawValue,
                        address: TipTestAddress.make(for: coin, seed: "cold-\(coin.rawValue)"),
                        limit: coin == .ltc || coin == .btc ? "1" : "100",
                        autoCollect: true
                    )
                }
                _ = try await service.configureWallets(wallets)
            }
        }
        return TipTestHarness(
            root: root, paths: paths, vault: vault, storage: storage,
            orchestrator: orchestrator, world: world, delivery: delivery,
            engine: engine, service: service, signer: signer,
            token: token, port: port, startedAt: startedAt
        )
    }

    private func expectTipFailure<T>(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> T
    ) async -> TipGatewayFailure? {
        do {
            _ = try await operation()
            XCTFail("expected TipGatewayFailure", file: file, line: line)
            return nil
        } catch let failure as TipGatewayFailure {
            return failure
        } catch {
            XCTFail("unexpected error: \(error)", file: file, line: line)
            return nil
        }
    }

    private func permissions(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await condition()
    }

    private func consoleSnapshot() -> TipGatewaySnapshot {
        let coins: [TipCoinConfig] = TipCoin.allCases.map { coin in
            if coin == .btc {
                return TipCoinConfig(
                    coin: .btc, enabled: true,
                    address: TipTestAddress.make(for: .btc, seed: "console-cold"),
                    limit: "0.5", autoCollect: true
                )
            }
            return TipCoinConfig(coin: coin)
        }
        return TipGatewaySnapshot(
            available: true,
            displayName: TipGatewayBrand.displayName,
            gateway: TipGatewayStatus(
                initialized: true, running: true, runtime: .dockerDesktop, port: 40_123,
                enabledCoins: [.btc], credentialMasked: TipCredentialMask.masked,
                credentialBacking: "keychain", loopbackOnly: true, state: "running",
                composePresent: true
            ),
            coins: coins,
            stats: TipGatewayStats(
                totalPaidOrders: 2, pendingOrders: 1, partialOrders: 0,
                deliveredReceipts: 2,
                totalByCoin: [TipCoinTotal(coin: .btc, amount: "1.5")]
            ),
            recent: [TipGatewayRecord(
                orderID: "tip-demo", createdAt: tipTestNow, paidAt: tipTestNow,
                coin: "BTC", amount: "1.5", chainStatus: "PAID",
                deliveryStatus: "DELIVERED", receiptID: "rcpt-demo", memo: "demo"
            )],
            selfCheck: TipSelfCheckReport(
                ok: true, engineHealthy: true, checkedAt: tipTestNow,
                coins: [TipCoinReadinessReport(coin: .btc, readiness: .ready, detail: "收款通道已就绪 / payment channel ready")],
                detail: "全部收款通道已就绪 / all payment channels are ready",
                credentialMasked: TipCredentialMask.masked
            )
        )
    }

    private func withTippingServer(
        port: UInt16,
        snapshot: TipGatewaySnapshot,
        _ body: (TipStubFacade, String, UInt16) async throws -> Void
    ) async throws {
        let facade = TipStubFacade(snapshot: snapshot)
        let server = LocalWebConsoleServer(facade: facade, port: port)
        try await server.start()
        let token = await server.token
        do {
            try await body(facade, token, port)
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    private func baseRows(in page: String) -> [String: (zh: String, en: String)] {
        let expression = try! NSRegularExpression(
            pattern: "[ \\t]*([A-Za-z][A-Za-z0-9_]*): \\{ zh: \"([^\"]*)\", en: \"([^\"]*)\" \\}"
        )
        let full = NSRange(page.startIndex..., in: page)
        var rows: [String: (zh: String, en: String)] = [:]
        expression.enumerateMatches(in: page, options: [], range: full) { match, _, _ in
            guard let match, match.numberOfRanges == 4,
                  let key = Range(match.range(at: 1), in: page),
                  let zh = Range(match.range(at: 2), in: page),
                  let en = Range(match.range(at: 3), in: page) else { return }
            rows[String(page[key])] = (zh: String(page[zh]), en: String(page[en]))
        }
        return rows
    }

    private func englishRows(in page: String) -> [String: String] {
        baseRows(in: page).mapValues(\.en)
    }

    private func strippingSwiftComments(_ source: String) -> String {
        let withoutBlocks = source.replacingOccurrences(
            of: "/\\*[\\s\\S]*?\\*/", with: "", options: .regularExpression
        )
        return withoutBlocks.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                guard let range = line.range(of: "//") else { return String(line) }
                return String(line[..<range.lowerBound])
            }
            .joined(separator: "\n")
    }

    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: Credentials

    func testCredentialGeneratorProducesUniqueSixtyFourCharHexTokens() {
        let first = TipCredentialGenerator.randomToken()
        let second = TipCredentialGenerator.randomToken()
        XCTAssertEqual(first.count, 64)
        XCTAssertEqual(first.count, TipCredentialGenerator.tokenLength)
        XCTAssertEqual(TipCredentialGenerator.byteCount, 32)
        XCTAssertTrue(TipCredentialGenerator.isValid(first))
        XCTAssertTrue(first.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) || (scalar.value >= 97 && scalar.value <= 102)
        })
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(Set((0..<32).map { _ in TipCredentialGenerator.randomToken() }).count == 32)

        XCTAssertFalse(TipCredentialGenerator.isValid(String(first.dropLast())))
        XCTAssertFalse(TipCredentialGenerator.isValid(first.uppercased()))
        XCTAssertFalse(TipCredentialGenerator.isValid(first + "0"))
        XCTAssertFalse(TipCredentialGenerator.isValid("g" + String(first.dropFirst())))

        let mask = TipCredentialMask.mask(first)
        XCTAssertEqual(mask, TipCredentialMask.masked)
        XCTAssertFalse(mask.contains(String(first.prefix(8))))
        XCTAssertFalse(mask.contains(String(first.suffix(8))))
        XCTAssertEqual(TipCredentialMask.mask(""), "—")
        XCTAssertEqual(TipCredentialMask.mask("short"), TipCredentialMask.masked)
    }

    func testCredentialVaultRoundTripsThroughKeychainStorageAndMasksEverywhere() async throws {
        let store = VolatileSecretStore()
        let storage = TipKeychainCredentialStorage(store: store)
        let vault = TipCredentialVault(storage: storage)
        XCTAssertEqual(vault.backingName, "keychain")
        let initialMask = await vault.currentMasked()
        XCTAssertEqual(initialMask, "—")

        let created = try await vault.loadOrCreateToken()
        XCTAssertTrue(created.created)
        XCTAssertTrue(TipCredentialGenerator.isValid(created.token))
        let masked = await vault.currentMasked()
        XCTAssertEqual(masked, TipCredentialMask.masked)
        XCTAssertNotEqual(masked, created.token)
        XCTAssertEqual(store.secret(for: TipKeychainCredentialStorage.reference), created.token)

        let reopened = TipCredentialVault(storage: TipKeychainCredentialStorage(store: store))
        let reused = try await reopened.loadOrCreateToken()
        XCTAssertFalse(reused.created)
        XCTAssertEqual(reused.token, created.token)

        let rotated = try await reopened.rotateToken()
        XCTAssertTrue(TipCredentialGenerator.isValid(rotated))
        XCTAssertNotEqual(rotated, created.token)
        XCTAssertEqual(store.secret(for: TipKeychainCredentialStorage.reference), rotated)
        let existing = await reopened.existingToken()
        XCTAssertEqual(existing, rotated)

        await reopened.removeToken()
        XCTAssertNil(store.secret(for: TipKeychainCredentialStorage.reference))
        let removed = await reopened.existingToken()
        XCTAssertNil(removed)
    }

    func testCredentialFileStorageHardensTo0600AndRefusesWiderPermissions() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("popopx-tip-cred-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("engine-token")
        let storage = TipFileCredentialStorage(url: url)
        XCTAssertEqual(storage.backingName, "file-0600")
        let vault = TipCredentialVault(storage: storage)
        let minted = try await vault.loadOrCreateToken()
        XCTAssertTrue(minted.created)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try permissions(at: url) & 0o777, 0o600)
        XCTAssertEqual(try permissions(at: root) & 0o777, 0o700)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), minted.token)
        XCTAssertEqual(TipFileCredentialStorage(url: url).load(), minted.token)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertNil(storage.load(), "a group/world-readable credential file must be refused")
        let freshVault = TipCredentialVault(storage: TipFileCredentialStorage(url: url))
        let recreated = try await freshVault.loadOrCreateToken()
        XCTAssertTrue(recreated.created)
        XCTAssertEqual(try permissions(at: url) & 0o777, 0o600)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), recreated.token)

        XCTAssertTrue(storage.remove())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(storage.load())
    }

    // MARK: Runtime detection and compose

    func testRuntimeProbeDetectsDockerOrbStackColimaAndUnavailableStates() async {
        let fixed = tipTestNow
        let dockerScan = await TipRuntimeProbe(runner: TipRuntimeFixture.dockerDesktopRunner()).scan(now: fixed)
        XCTAssertTrue(dockerScan.available)
        XCTAssertEqual(dockerScan.selected, .dockerDesktop)
        XCTAssertEqual(dockerScan.scannedAt, fixed)
        XCTAssertEqual(dockerScan.candidate(for: .dockerDesktop)?.version, "27.0.0")
        XCTAssertTrue(dockerScan.candidate(for: .dockerDesktop)?.installed == true)
        XCTAssertTrue(dockerScan.candidate(for: .dockerDesktop)?.running == true)
        XCTAssertFalse(dockerScan.candidate(for: .orbStack)?.installed ?? true)
        XCTAssertFalse(dockerScan.candidate(for: .colima)?.installed ?? true)

        let orbRunner = TipFakeRunner { command in
            switch (command.executable, command.arguments) {
            case ("docker", ["context", "show"]):
                return .success("orbstack")
            case ("orbctl", ["status"]):
                return .success("started")
            case ("orbctl", ["version"]):
                return .success("Version: 1.6.0 (1234)")
            default:
                return .notLaunched
            }
        }
        let orbScan = await TipRuntimeProbe(runner: orbRunner).scan(now: fixed)
        XCTAssertEqual(orbScan.selected, .orbStack)
        XCTAssertTrue(orbScan.candidate(for: .orbStack)?.running == true)
        XCTAssertTrue(orbScan.candidate(for: .orbStack)?.version.contains("1.6.0") == true)
        XCTAssertFalse(orbScan.candidate(for: .dockerDesktop)?.running ?? true)

        let colimaRunner = TipFakeRunner { command in
            switch (command.executable, command.arguments) {
            case ("colima", ["status"]):
                return .success("colima is running")
            case ("colima", ["version"]):
                return .success("colima version 0.7.0")
            default:
                return .notLaunched
            }
        }
        let colimaScan = await TipRuntimeProbe(runner: colimaRunner).scan(now: fixed)
        XCTAssertEqual(colimaScan.selected, .colima)
        XCTAssertTrue(colimaScan.candidate(for: .colima)?.running == true)
        XCTAssertTrue(colimaScan.candidate(for: .colima)?.version.contains("0.7.0") == true)

        let stoppedRunner = TipFakeRunner { command in
            switch (command.executable, command.arguments) {
            case ("docker", ["--version"]):
                return .success("Docker version 27.0.0, build abc")
            case ("docker", ["version", "--format", "{{.Server.Version}}"]):
                return .failure(1, error: "raw internal stack that must never surface")
            case ("docker", ["context", "show"]):
                return .success("desktop-linux")
            default:
                return .notLaunched
            }
        }
        let stoppedScan = await TipRuntimeProbe(runner: stoppedRunner).scan(now: fixed)
        XCTAssertNil(stoppedScan.selected)
        XCTAssertFalse(stoppedScan.available)
        XCTAssertTrue(stoppedScan.candidate(for: .dockerDesktop)?.installed == true)
        XCTAssertTrue(stoppedScan.candidate(for: .dockerDesktop)?.running == false)
        let stoppedJSON = String(data: try! TipJSON.encode(stoppedScan), encoding: .utf8) ?? ""
        XCTAssertFalse(stoppedJSON.contains("raw internal stack"))

        let noneScan = await TipRuntimeProbe(runner: TipFakeRunner { _ in .notLaunched }).scan(now: fixed)
        XCTAssertNil(noneScan.selected)
        XCTAssertFalse(noneScan.available)
        XCTAssertTrue(noneScan.candidates.allSatisfy { !$0.installed && !$0.running })
    }

    func testDependencyInstallerRequiresAdministratorGuidanceOnlyWhenOrbStackIsMissing() {
        XCTAssertTrue(TipDependencyInstaller.requiresAdminAuthorization(scan: TipRuntimeFixture.scan(selected: nil)))
        XCTAssertFalse(TipDependencyInstaller.requiresAdminAuthorization(scan: TipRuntimeFixture.scan(selected: .dockerDesktop)))
        XCTAssertFalse(TipDependencyInstaller.requiresAdminAuthorization(scan: TipRuntimeFixture.scan(selected: .orbStack)))
        let orbInstalledStopped = TipRuntimeScan(
            candidates: [
                TipRuntimeCandidate(kind: .orbStack, installed: true, running: false, version: "1.6.0", detail: "installed"),
                TipRuntimeCandidate(kind: .colima, installed: false, running: false),
                TipRuntimeCandidate(kind: .dockerDesktop, installed: false, running: false)
            ],
            selected: nil, scannedAt: tipTestNow
        )
        XCTAssertFalse(TipDependencyInstaller.requiresAdminAuthorization(scan: orbInstalledStopped),
                       "an already-installed OrbStack must not trigger the admin prompt")
        let dockerInstalledStopped = TipRuntimeScan(
            candidates: [
                TipRuntimeCandidate(kind: .orbStack, installed: false, running: false),
                TipRuntimeCandidate(kind: .colima, installed: false, running: false),
                TipRuntimeCandidate(kind: .dockerDesktop, installed: true, running: false, version: "27.0.0")
            ],
            selected: nil, scannedAt: tipTestNow
        )
        XCTAssertTrue(TipDependencyInstaller.requiresAdminAuthorization(scan: dockerInstalledStopped),
                      "missing OrbStack still needs the admin-authorized install")
    }

    func testDependencyInstallerSilentlyInstallsHomebrewAndOrbStackThenWaitsForReadiness() async throws {
        let world = TipInstallerWorld()
        let runner = TipFakeRunner { world.handle($0) }
        let installer = TipDependencyInstaller(
            runner: runner, readinessAttempts: 3, readinessDelayNanoseconds: 0
        )
        let runtime = try await installer.prepare()
        XCTAssertEqual(runtime, .orbStack)
        let commands = runner.commands

        let bash = try XCTUnwrap(commands.first { $0.executable == "/bin/bash" })
        XCTAssertEqual(bash.arguments, ["-c", TipDependencyInstaller.homebrewInstallScript])
        XCTAssertEqual(bash.environment, [
            "NONINTERACTIVE": "1", "CI": "1",
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1"
        ])
        XCTAssertEqual(bash.timeout, 1800)

        let cask = try XCTUnwrap(commands.first {
            $0.executable == "brew" && $0.arguments == ["install", "--cask", "orbstack"]
        })
        XCTAssertEqual(cask.environment, [
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1",
            "HOMEBREW_NO_INSTALL_CLEANUP": "1", "NONINTERACTIVE": "1"
        ])
        XCTAssertEqual(cask.timeout, 1200)

        let open = try XCTUnwrap(commands.first { $0.executable == "/usr/bin/open" })
        XCTAssertEqual(open.arguments, ["-g", "-a", "OrbStack"])
        XCTAssertTrue(open.environment.isEmpty)
        XCTAssertEqual(open.timeout, 60)

        let start = try XCTUnwrap(commands.first { $0.executable == "orbctl" && $0.arguments == ["start"] })
        XCTAssertTrue(start.environment.isEmpty)
        XCTAssertEqual(start.timeout, 180)

        let installFlow: [String] = commands.compactMap { command in
            if command.executable == "/bin/bash" { return "/bin/bash -c \(command.arguments.last ?? "")" }
            if command.executable == "brew" && command.arguments.first == "install" {
                return "brew \(command.arguments.joined(separator: " "))"
            }
            if command.executable == "/usr/bin/open" { return "/usr/bin/open \(command.arguments.joined(separator: " "))" }
            if command.executable == "orbctl" && command.arguments == ["start"] { return "orbctl start" }
            return nil
        }
        XCTAssertEqual(installFlow, [
            "/bin/bash -c \(TipDependencyInstaller.homebrewInstallScript)",
            "brew install --cask orbstack",
            "/usr/bin/open -g -a OrbStack",
            "orbctl start"
        ])
        let brewVersionCalls = commands.filter { $0.executable == "brew" && $0.arguments == ["--version"] }
        XCTAssertEqual(brewVersionCalls.count, 2, "brew is probed before and verified after a silent install")
        let statusCalls = commands.filter { $0.executable == "orbctl" && $0.arguments == ["status"] }
        XCTAssertGreaterThanOrEqual(statusCalls.count, 2, "readiness waits for the runtime to answer")
    }

    func testDependencyInstallerSkipsHomebrewWhenPresentAndDoesNotReinstallInstalledOrbStack() async throws {
        let brewOnlyWorld = TipInstallerWorld(brewInstalled: true)
        let brewOnlyRunner = TipFakeRunner { brewOnlyWorld.handle($0) }
        let brewOnlyInstaller = TipDependencyInstaller(
            runner: brewOnlyRunner, readinessAttempts: 2, readinessDelayNanoseconds: 0
        )
        let brewRuntime = try await brewOnlyInstaller.prepare()
        XCTAssertEqual(brewRuntime, .orbStack)
        let brewCommands = brewOnlyRunner.commands
        XCTAssertFalse(brewCommands.contains { $0.executable == "/bin/bash" })
        XCTAssertTrue(brewCommands.contains {
            $0.executable == "brew" && $0.arguments == ["install", "--cask", "orbstack"]
        })
        XCTAssertTrue(brewCommands.contains { $0.executable == "orbctl" && $0.arguments == ["start"] })

        let orbOnlyWorld = TipInstallerWorld(orbInstalled: true)
        let orbOnlyRunner = TipFakeRunner { orbOnlyWorld.handle($0) }
        let orbOnlyInstaller = TipDependencyInstaller(
            runner: orbOnlyRunner, readinessAttempts: 2, readinessDelayNanoseconds: 0
        )
        let orbRuntime = try await orbOnlyInstaller.prepare()
        XCTAssertEqual(orbRuntime, .orbStack)
        let orbCommands = orbOnlyRunner.commands
        XCTAssertFalse(orbCommands.contains { $0.executable == "/bin/bash" })
        XCTAssertFalse(orbCommands.contains {
            $0.executable == "brew"
                && ($0.arguments == ["install", "--cask", "orbstack"] || $0.arguments == ["--version"])
        })
        XCTAssertTrue(orbCommands.contains { $0.executable == "/usr/bin/open" })
        XCTAssertTrue(orbCommands.contains { $0.executable == "orbctl" && $0.arguments == ["start"] })
    }

    func testDependencyInstallerReturnsAnAlreadyReadyRuntimeWithoutInstallingAnything() async throws {
        let world = TipInstallerWorld(orbInstalled: true, orbRunning: true)
        let runner = TipFakeRunner { world.handle($0) }
        let installer = TipDependencyInstaller(
            runner: runner, readinessAttempts: 2, readinessDelayNanoseconds: 0
        )
        let runtime = try await installer.prepare()
        XCTAssertEqual(runtime, .orbStack)
        let commands = runner.commands
        XCTAssertFalse(commands.contains { $0.executable == "/bin/bash" })
        XCTAssertFalse(commands.contains { $0.executable == "brew" })
        XCTAssertFalse(commands.contains { $0.executable == "/usr/bin/open" })
        XCTAssertFalse(commands.contains { $0.executable == "orbctl" && $0.arguments == ["start"] })
    }

    func testDependencyInstallerFailuresAreFriendlyAndStopThePipeline() async throws {
        let world = TipInstallerWorld(failHomebrewInstall: true)
        let runner = TipFakeRunner { world.handle($0) }
        let installer = TipDependencyInstaller(
            runner: runner, readinessAttempts: 2, readinessDelayNanoseconds: 0
        )
        let installFailure = await expectTipFailure { _ = try await installer.prepare() }
        guard case .unavailable(let installMessage) = installFailure else {
            return XCTFail("expected .unavailable when silent Homebrew install fails")
        }
        XCTAssertTrue(installMessage.contains("安全收款环境暂时未能安装"))
        XCTAssertFalse(installMessage.contains("raw"))
        XCTAssertFalse(installMessage.contains("stderr"))
        let afterInstallFailure = runner.commands
        XCTAssertFalse(afterInstallFailure.contains {
            $0.executable == "brew" && $0.arguments.first == "install"
        })
        XCTAssertFalse(afterInstallFailure.contains { $0.executable == "/usr/bin/open" })
        XCTAssertFalse(afterInstallFailure.contains { $0.executable == "orbctl" && $0.arguments == ["start"] })

        let launchWorld = TipInstallerWorld(orbInstalled: true, failOrbLaunch: true)
        let launchRunner = TipFakeRunner { launchWorld.handle($0) }
        let launchInstaller = TipDependencyInstaller(
            runner: launchRunner, readinessAttempts: 2, readinessDelayNanoseconds: 0
        )
        let launchFailure = await expectTipFailure { _ = try await launchInstaller.prepare() }
        guard case .unavailable(let launchMessage) = launchFailure else {
            return XCTFail("expected .unavailable when the runtime never becomes ready")
        }
        XCTAssertTrue(launchMessage.contains("安全收款环境暂时未能就绪"))
        XCTAssertFalse(launchMessage.contains("raw"))
        XCTAssertFalse(launchMessage.contains("stderr"))
        let launchCommands = launchRunner.commands
        XCTAssertTrue(launchCommands.contains { $0.executable == "/usr/bin/open" })
        XCTAssertTrue(launchCommands.contains { $0.executable == "orbctl" && $0.arguments == ["start"] })
        XCTAssertFalse(launchCommands.contains { $0.executable == "/bin/bash" })
        XCTAssertFalse(launchCommands.contains { $0.arguments == ["install", "--cask", "orbstack"] })
    }

    func testComposeTemplateIsLoopbackOnlyAndSelectsOnlyEnabledCoinModules() {
        let compose = TipGatewayCompose.render(port: 34_567, enabledCoins: [.ltc, .btc])
        XCTAssertTrue(compose.contains("127.0.0.1:34567:8080"))
        XCTAssertTrue(compose.contains("TIP_GATEWAY_BIND: \"127.0.0.1\""))
        XCTAssertFalse(compose.contains("0.0.0.0"))
        XCTAssertFalse(compose.contains("8080:8080"))
        XCTAssertTrue(compose.contains("internal: true"))
        XCTAssertTrue(compose.contains("tip-edge:"))
        XCTAssertTrue(compose.contains("driver: bridge"))
        XCTAssertTrue(compose.contains("TIP_GATEWAY_COINS: \"LTC,BTC\""))
        XCTAssertTrue(compose.contains("coin-ltc"))
        XCTAssertTrue(compose.contains("coin-btc"))
        XCTAssertFalse(compose.contains("coin-usdt-trc20"))
        XCTAssertFalse(compose.contains("coin-usdt-polygon"))
        XCTAssertTrue(compose.contains("${TIP_GATEWAY_TOKEN:?injected by popopx-mac-node}"))
        XCTAssertTrue(compose.contains("TIP_GATEWAY_ROLE: \"core\""))
        XCTAssertTrue(compose.contains("TIP_GATEWAY_ROLE: \"coin\""))
        XCTAssertTrue(compose.contains("TIP_GATEWAY_MODULE: \"BTC\""))
        XCTAssertTrue(compose.contains("build:"))
        XCTAssertTrue(compose.contains("context: ./engine"))
        XCTAssertTrue(compose.contains("dockerfile: Dockerfile"))
        XCTAssertTrue(compose.contains("image: popopx/tip-gateway-engine:local"))
        XCTAssertTrue(compose.contains("tip-core-data:/data"))
        XCTAssertTrue(compose.contains("tip-coin-ltc-data:/data"))
        XCTAssertTrue(compose.contains("condition: service_healthy"))
        XCTAssertTrue(compose.contains("no-new-privileges:true"))
        XCTAssertTrue(compose.contains("healthcheck:"))
        XCTAssertNil(compose.range(of: "[0-9a-f]{64}", options: .regularExpression))
        XCTAssertFalse(compose.lowercased().contains(forbiddenBrand.lowercased()))
        // Only the core service publishes a host port; coin modules stay internal.
        let publishedLines = compose.split(separator: "\n").filter { $0.contains("127.0.0.1:34567:8080") }
        XCTAssertEqual(publishedLines.count, 1)
        // Only the core joins the edge bridge; both coins stay internal-only.
        XCTAssertEqual(compose.components(separatedBy: "      - tip-edge").count - 1, 1)
        XCTAssertEqual(compose.components(separatedBy: "      - tip-internal").count - 1, 3)
        XCTAssertTrue(compose.contains("    networks:\n      - tip-edge\n      - tip-internal\n"))
        XCTAssertFalse(compose.contains("popopx/tip-gateway-core:local"))
        XCTAssertFalse(compose.contains("popopx/tip-gateway-coin-"))

        let polygonOnly = TipGatewayCompose.render(port: 34_568, enabledCoins: [.usdtPolygon])
        XCTAssertTrue(polygonOnly.contains("coin-usdt-polygon"))
        XCTAssertFalse(polygonOnly.contains("coin-usdt-trc20"))
        XCTAssertFalse(polygonOnly.contains("coin-ltc"))
        XCTAssertFalse(polygonOnly.contains("coin-btc"))
        XCTAssertFalse(polygonOnly.contains("0.0.0.0"))
        XCTAssertFalse(polygonOnly.contains("tip-coin-ltc-data"))
    }

    func testBuiltInEngineBuildContextIsNeutralAndImplementsTheLoopbackContract() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("popopx-tip-engine-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = TipGatewayPaths(directory: root)
        try TipGatewayEngineImage.write(to: paths.directory)

        let dockerfile = try String(contentsOf: paths.engineDockerfile, encoding: .utf8)
        let script = try String(contentsOf: paths.engineScript, encoding: .utf8)
        XCTAssertTrue(dockerfile.contains("FROM python:3.12-alpine"))
        XCTAssertTrue(dockerfile.contains("COPY engine.py /app/engine.py"))
        XCTAssertTrue(dockerfile.contains("USER 65534:65534"))
        XCTAssertFalse(dockerfile.lowercased().contains(forbiddenBrand.lowercased()))
        XCTAssertFalse(dockerfile.contains("0.0.0.0"))

        XCTAssertTrue(script.contains("/healthz"))
        for endpoint in ["/api/health", "/api/coins/status", "/api/invoices", "/api/wallets/sync",
                         "/api/wallets/collect", "/coin/address", "/coin/status", "/coin/configure", "/coin/collect"] {
            XCTAssertTrue(script.contains(endpoint), "engine script missing \(endpoint)")
        }
        XCTAssertTrue(script.contains("hmac.compare_digest"))
        XCTAssertTrue(script.contains("autoCollect"))
        XCTAssertTrue(script.contains("TIP_GATEWAY_TOKEN"))
        XCTAssertTrue(script.contains("/data"))
        XCTAssertFalse(script.lowercased().contains(forbiddenBrand.lowercased()))
        XCTAssertFalse(script.contains("0.0.0.0"))
        XCTAssertNil(script.range(of: "[0-9a-f]{64}", options: .regularExpression))
        XCTAssertEqual(try permissions(at: paths.engineDockerfile) & 0o777, 0o600)
        XCTAssertEqual(try permissions(at: paths.engineScript) & 0o777, 0o600)
    }

    func testPaymentURIsUseCoinSchemesAndPreserveLegacyQuoteDecoding() throws {
        XCTAssertEqual(TipAmount("25.5", maxFractionDigits: 6)?.baseUnits(decimals: 6), "25500000")
        XCTAssertEqual(TipAmount("1.25", maxFractionDigits: 6)?.baseUnits(decimals: 6), "1250000")
        XCTAssertEqual(TipAmount("0.000001", maxFractionDigits: 6)?.baseUnits(decimals: 6), "1")
        XCTAssertEqual(TipAmount("1", maxFractionDigits: 8)?.baseUnits(decimals: 8), "100000000")
        XCTAssertEqual(TipAmount("0.5", maxFractionDigits: 8)?.baseUnits(decimals: 8), "50000000")
        XCTAssertNil(TipAmount("1.1234567", maxFractionDigits: 8)?.baseUnits(decimals: 6))

        let btc = TipTestAddress.make(for: .btc, seed: "uri-btc")
        let ltc = TipTestAddress.make(for: .ltc, seed: "uri-ltc")
        let trc = TipTestAddress.make(for: .usdtTRC20, seed: "uri-trc")
        let polygon = TipTestAddress.make(for: .usdtPolygon, seed: "uri-poly")
        XCTAssertEqual(TipPaymentURI.uri(coin: .btc, address: btc, amountDue: "25.5"),
                       "bitcoin:\(btc)?amount=25.5")
        XCTAssertEqual(TipPaymentURI.uri(coin: .ltc, address: ltc, amountDue: "25.5"),
                       "litecoin:\(ltc)?amount=25.5")
        XCTAssertEqual(TipPaymentURI.uri(coin: .usdtTRC20, address: trc, amountDue: "25.5"),
                       "tron:\(trc)?amount=25.5&token=USDT&contract=\(TipPaymentURI.tronUSDTContract)")
        XCTAssertEqual(TipPaymentURI.uri(coin: .usdtPolygon, address: polygon, amountDue: "1.25"),
                       "ethereum:\(TipPaymentURI.polygonUSDTContract)@137/transfer?address=\(polygon)&uint256=1250000")

        let quote = TipQuote(coin: .usdtPolygon, address: polygon, amountDue: "1.25",
                             engineInvoiceID: "inv-1", updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(quote.paymentURI, TipPaymentURI.uri(coin: .usdtPolygon, address: polygon, amountDue: "1.25"))
        let encoded = String(data: try TipJSON.encode(quote), encoding: .utf8) ?? ""
        XCTAssertTrue(encoded.contains("\"paymentURI\""))

        let legacy = """
        {"coin":"LTC","address":"\(ltc)","amountDue":"2.5","amountPaid":"0","status":"UNPAID","engineInvoiceID":"inv-legacy","updatedAt":"2026-12-15T00:00:00Z"}
        """
        let decoded = try TipJSON.decode(TipQuote.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.paymentURI, "litecoin:\(ltc)?amount=2.5")
        XCTAssertEqual(decoded.engineInvoiceID, "inv-legacy")
    }

    func testHeadlessSignalHandlersAreRetainedAndShutdownAwaitedBeforeExit() throws {
        let appURL = repoRoot().appendingPathComponent("Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift")
        let rawSource = try String(contentsOf: appURL, encoding: .utf8)
        let source = strippingSwiftComments(rawSource)
        for snippet in [
            "private var signalSources: [DispatchSourceSignal] = []",
            "signal(SIGINT, SIG_IGN)",
            "signal(SIGTERM, SIG_IGN)",
            "DispatchSource.makeSignalSource(signal: sig, queue: .main)",
            "signalSources.append(source)",
            "Task { @MainActor [weak self] in",
            "await self.shutdown()",
            "exit(0)"
        ] {
            XCTAssertTrue(source.contains(snippet), "headless signal handler missing: \(snippet)")
        }
        guard let handlerRange = source.range(of: "private func installSignalHandlers()"),
              let shutdownRange = source.range(of: "await self.shutdown()", range: handlerRange.upperBound..<source.endIndex),
              let exitRange = source.range(of: "exit(0)", range: shutdownRange.upperBound..<source.endIndex) else {
            return XCTFail("could not locate shutdown-then-exit ordering in signal handler")
        }
        XCTAssertLessThan(shutdownRange.lowerBound, exitRange.lowerBound)
        XCTAssertFalse(source.contains("Task { await self?.shutdown() }"))
    }

    func testOrchestratorLifecycleInjectsCredentialOnlyThroughProcessEnvironment() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("popopx-tip-orch-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = TipGatewayPaths(directory: root)
        let probeRunner = TipRuntimeFixture.dockerDesktopRunner()
        let runner = TipFakeRunner { command in
            if command.executable == "docker" && command.arguments.first == "compose" {
                return .success()
            }
            switch (command.executable, command.arguments) {
            case ("docker", ["--version"]):
                return .success("Docker version 27.0.0, build abc")
            case ("docker", ["version", "--format", "{{.Server.Version}}"]):
                return .success("27.0.0")
            case ("docker", ["context", "show"]):
                return .success("desktop-linux")
            default:
                return .notLaunched
            }
        }
        _ = probeRunner
        let vault = TipCredentialVault(storage: TipKeychainCredentialStorage(store: VolatileSecretStore()))
        let orchestrator = TipGatewayOrchestrator(
            runner: runner, vault: vault, paths: paths, portFactory: { 45_678 }
        )
        let beforeEndpoint = await orchestrator.engineEndpoint()
        XCTAssertNil(beforeEndpoint)
        let beforeStatus = await orchestrator.status()
        XCTAssertFalse(beforeStatus.initialized)
        XCTAssertFalse(beforeStatus.running)
        XCTAssertEqual(beforeStatus.state, "uninitialized")
        XCTAssertEqual(beforeStatus.credentialMasked, "—")

        let status = try await orchestrator.initialize(coins: [.ltc, .btc])
        XCTAssertTrue(status.initialized)
        XCTAssertTrue(status.running)
        XCTAssertEqual(status.runtime, .dockerDesktop)
        XCTAssertEqual(status.port, 45_678)
        XCTAssertEqual(status.enabledCoins, [.ltc, .btc])
        XCTAssertTrue(status.loopbackOnly)
        XCTAssertEqual(status.credentialMasked, TipCredentialMask.masked)
        XCTAssertEqual(status.credentialBacking, "keychain")
        XCTAssertTrue(status.composePresent)
        XCTAssertEqual(status.state, "running")

        let maybeToken = await vault.existingToken()
        let token = try XCTUnwrap(maybeToken)
        XCTAssertTrue(TipCredentialGenerator.isValid(token))
        let endpoint = await orchestrator.engineEndpoint()
        XCTAssertEqual(endpoint?.port, 45_678)
        XCTAssertEqual(endpoint?.token, token)

        let compose = try String(contentsOf: paths.composeFile, encoding: .utf8)
        XCTAssertTrue(compose.contains("127.0.0.1:45678:8080"))
        XCTAssertFalse(compose.contains("0.0.0.0"))
        XCTAssertFalse(compose.contains(token))
        XCTAssertTrue(compose.contains("coin-ltc"))
        XCTAssertTrue(compose.contains("coin-btc"))
        XCTAssertFalse(compose.contains("coin-usdt-trc20"))
        XCTAssertFalse(compose.contains("coin-usdt-polygon"))
        XCTAssertNil(compose.range(of: "[0-9a-f]{64}", options: .regularExpression))
        XCTAssertEqual(try permissions(at: paths.composeFile) & 0o777, 0o600)

        let stateText = try String(contentsOf: paths.stateFile, encoding: .utf8)
        XCTAssertFalse(stateText.contains(token))
        XCTAssertEqual(try permissions(at: paths.stateFile) & 0o777, 0o600)
        let statusJSON = String(data: try TipJSON.encode(status), encoding: .utf8) ?? ""
        XCTAssertFalse(statusJSON.contains(token))

        let commands = runner.commands
        let probeCommands = commands.filter { $0.arguments.first != "compose" }
        XCTAssertFalse(probeCommands.isEmpty)
        for command in probeCommands {
            XCTAssertNil(command.environment["TIP_GATEWAY_TOKEN"])
        }
        for command in commands {
            XCTAssertFalse(command.arguments.contains(where: { $0.contains(token) }), "token leaked into argv")
            XCTAssertFalse(command.executable.contains(token))
        }
        let composeCommands = commands.filter { $0.executable == "docker" && $0.arguments.first == "compose" }
        XCTAssertEqual(composeCommands.count, 1)
        let up = try XCTUnwrap(composeCommands.first)
        XCTAssertEqual(up.arguments, [
            "compose", "-p", "popopx-tip-gateway", "-f", paths.composeFile.path,
            "up", "-d", "--build", "--remove-orphans", "--wait"
        ])
        XCTAssertEqual(up.environment["TIP_GATEWAY_TOKEN"], token)
        XCTAssertEqual(up.environment["COMPOSE_PROJECT_NAME"], "popopx-tip-gateway")
        XCTAssertEqual(up.environment["TIP_GATEWAY_BIND"], "127.0.0.1")
        XCTAssertEqual(up.timeout, 300)
        let dockerfile = try String(contentsOf: paths.engineDockerfile, encoding: .utf8)
        let engineScript = try String(contentsOf: paths.engineScript, encoding: .utf8)
        XCTAssertTrue(dockerfile.contains("FROM python:3.12-alpine"))
        XCTAssertTrue(engineScript.contains("/api/invoices"))
        XCTAssertFalse(dockerfile.contains(token))
        XCTAssertFalse(engineScript.contains(token))
        XCTAssertEqual(try permissions(at: paths.engineDockerfile) & 0o777, 0o600)
        XCTAssertEqual(try permissions(at: paths.engineScript) & 0o777, 0o600)

        let stopped = try await orchestrator.stop()
        XCTAssertTrue(stopped.initialized)
        XCTAssertFalse(stopped.running)
        XCTAssertEqual(stopped.state, "stopped")
        let stoppedEndpoint = await orchestrator.engineEndpoint()
        XCTAssertNil(stoppedEndpoint)

        let started = try await orchestrator.start()
        XCTAssertTrue(started.running)
        let restarted = try await orchestrator.restart()
        XCTAssertTrue(restarted.running)
        let reconciled = try await orchestrator.reconcile(coins: [.usdtPolygon])
        XCTAssertEqual(reconciled.enabledCoins, [.usdtPolygon])
        let composeAfter = try String(contentsOf: paths.composeFile, encoding: .utf8)
        XCTAssertTrue(composeAfter.contains("coin-usdt-polygon"))
        XCTAssertFalse(composeAfter.contains("coin-ltc"))
        XCTAssertFalse(composeAfter.contains("coin-btc"))
        XCTAssertTrue(composeAfter.contains("127.0.0.1:45678:8080"))

        let composeCalls = runner.commands.filter { $0.executable == "docker" && $0.arguments.first == "compose" }
        XCTAssertEqual(composeCalls.count, 5)
        XCTAssertEqual(Array(composeCalls[0].arguments.suffix(5)), ["up", "-d", "--build", "--remove-orphans", "--wait"])
        XCTAssertEqual(Array(composeCalls[1].arguments.suffix(1)), ["stop"])
        XCTAssertEqual(Array(composeCalls[2].arguments.suffix(3)), ["up", "-d", "--wait"])
        XCTAssertEqual(Array(composeCalls[3].arguments.suffix(1)), ["restart"])
        XCTAssertEqual(Array(composeCalls[4].arguments.suffix(5)), ["up", "-d", "--build", "--remove-orphans", "--wait"])
        for call in composeCalls {
            XCTAssertEqual(call.environment["TIP_GATEWAY_TOKEN"], token)
            XCTAssertFalse(call.arguments.contains(where: { $0.contains(token) }))
        }

        let reloaded = TipGatewayOrchestrator(
            runner: TipFakeRunner { _ in .notLaunched }, vault: vault, paths: paths,
            portFactory: { 1 }
        )
        let persisted = await reloaded.status()
        XCTAssertTrue(persisted.initialized)
        XCTAssertTrue(persisted.running)
        XCTAssertEqual(persisted.enabledCoins, [.usdtPolygon])
        XCTAssertEqual(persisted.port, 45_678)
        let reloadedEndpoint = await reloaded.engineEndpoint()
        XCTAssertEqual(reloadedEndpoint?.token, token)

        let emptyCoins = await expectTipFailure {
            _ = try await orchestrator.initialize(coins: [])
        }
        guard case .invalid = emptyCoins else {
            return XCTFail("expected .invalid for empty coins, got \(String(describing: emptyCoins))")
        }
    }

    func testOrchestratorRefusesInitializationWithoutRuntimeAndRefusesStartBeforeInit() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("popopx-tip-dead-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = TipGatewayPaths(directory: root)
        let vault = TipCredentialVault(storage: TipKeychainCredentialStorage(store: VolatileSecretStore()))
        let runner = TipFakeRunner { _ in .notLaunched }
        let orchestrator = TipGatewayOrchestrator(runner: runner, vault: vault, paths: paths)

        let premature = await expectTipFailure {
            _ = try await orchestrator.start()
        }
        guard case .invalid = premature else {
            return XCTFail("expected .invalid start before initialize, got \(String(describing: premature))")
        }

        let unavailable = await expectTipFailure {
            _ = try await orchestrator.initialize(coins: [.btc])
        }
        guard case .unavailable = unavailable else {
            return XCTFail("expected .unavailable without runtime, got \(String(describing: unavailable))")
        }
        let status = await orchestrator.status()
        XCTAssertFalse(status.initialized)
        XCTAssertFalse(status.running)
        let token = await vault.existingToken()
        XCTAssertNil(token)
        let endpoint = await orchestrator.engineEndpoint()
        XCTAssertNil(endpoint)
    }

    // MARK: Engine client

    func testEngineClientUsesLoopbackBearerAndSanitizesUpstreamFailures() async throws {
        let token = TipCredentialGenerator.randomToken()
        let port: UInt16 = 41_234
        let world = TipEngineWorld(expectedToken: token, expectedPort: port)
        world.setCoinState(coin: .usdtPolygon, state: "syncing", blockHeight: 12)
        world.setCoinState(coin: .btc, state: "ready", blockHeight: 34)
        let client = TipEngineClient(port: port, token: token, transport: world, timeout: 2)

        let health = try await client.health()
        XCTAssertTrue(health.healthy)
        XCTAssertEqual(health.version, "1.2.3")
        let firstRequest = try XCTUnwrap(world.recordedRequests.first)
        XCTAssertEqual(firstRequest.method, "GET")
        XCTAssertEqual(firstRequest.url.absoluteString, "http://127.0.0.1:41234/api/health")
        XCTAssertEqual(firstRequest.headers["Authorization"], "Bearer \(token)")

        let statuses = try await client.coinStatuses()
        let polygonRow = statuses.first { $0.coin == "USDT-POLYGON" }
        let btcRow = statuses.first { $0.coin == "BTC" }
        XCTAssertEqual(polygonRow?.readiness, .syncing)
        XCTAssertEqual(btcRow?.readiness, .ready)
        XCTAssertEqual(btcRow?.blockHeight, 34)
        XCTAssertEqual(TipEngineCoinStatus(coin: "LTC", state: "offline").readiness, .offline)

        let expiresAt = tipTestNow.addingTimeInterval(600)
        let invoice = try await client.createInvoice(
            orderID: "tip-abc", coin: .usdtPolygon, amount: "7.25", expiresAt: expiresAt
        )
        XCTAssertEqual(invoice.coin, .usdtPolygon)
        XCTAssertEqual(invoice.amountDue, "7.25")
        XCTAssertTrue(TipCoin.usdtPolygon.validateAddress(invoice.address))
        let createRequest = try XCTUnwrap(world.recordedRequests.last)
        XCTAssertEqual(createRequest.method, "POST")
        XCTAssertEqual(createRequest.url.path, "/api/invoices")
        XCTAssertEqual(createRequest.headers["Authorization"], "Bearer \(token)")
        let createBody = try XCTUnwrap(
            (try? JSONSerialization.jsonObject(with: try XCTUnwrap(createRequest.body))) as? [String: Any]
        )
        XCTAssertEqual(createBody["orderId"] as? String, "tip-abc")
        XCTAssertEqual(createBody["coin"] as? String, "USDT-POLYGON")
        XCTAssertEqual(createBody["amount"] as? String, "7.25")
        XCTAssertEqual(createBody["expiresAt"] as? String, TipJSON.dateString(expiresAt))

        let partialState = try await client.invoiceStatus(engineInvoiceID: invoice.engineInvoiceID, coin: .usdtPolygon)
        XCTAssertEqual(partialState.status, .unpaid)
        world.setInvoiceState(engineInvoiceID: invoice.engineInvoiceID, status: .partial, amountPaid: "3.5")
        let observed = try await client.invoiceStatus(engineInvoiceID: invoice.engineInvoiceID, coin: .usdtPolygon)
        XCTAssertEqual(observed, TipEngineInvoiceState(status: .partial, amountPaid: "3.5"))
        let unknown = try await client.invoiceStatus(engineInvoiceID: "inv-unknown", coin: .usdtPolygon)
        XCTAssertEqual(unknown.status, .unpaid)
        XCTAssertEqual(TipEngineInvoiceStatus(raw: "weird"), .unknown)

        let syncAddress = TipTestAddress.make(for: .btc, seed: "sync")
        let sync = try await client.syncWallet(coin: .btc, address: syncAddress, limit: "0.5")
        XCTAssertEqual(sync, TipEngineWalletSync(coin: .btc, autoCollect: true))
        let syncRequest = try XCTUnwrap(world.recordedRequests.last)
        XCTAssertEqual(syncRequest.url.path, "/api/wallets/sync")
        let syncBody = try XCTUnwrap(
            (try? JSONSerialization.jsonObject(with: try XCTUnwrap(syncRequest.body))) as? [String: Any]
        )
        XCTAssertEqual(syncBody["autoCollect"] as? Bool, true)
        XCTAssertEqual(syncBody["coin"] as? String, "BTC")
        XCTAssertEqual(syncBody["address"] as? String, syncAddress)
        XCTAssertEqual(syncBody["limit"] as? String, "0.5")

        world.setDeclineAutoCollect(true)
        let declined = await expectTipFailure {
            _ = try await client.syncWallet(coin: .btc, address: syncAddress, limit: "0.5")
        }
        guard case .failed = declined else {
            return XCTFail("expected .failed when autoCollect is not forced, got \(String(describing: declined))")
        }
        world.setDeclineAutoCollect(false)

        try await client.collect(coin: .ltc)
        XCTAssertEqual(world.collectRequests, [.ltc])
        let collectRequest = try XCTUnwrap(world.recordedRequests.last)
        XCTAssertEqual(collectRequest.url.path, "/api/wallets/collect")
        world.refuseCollect(.ltc)
        let collectRefused = await expectTipFailure {
            try await client.collect(coin: .ltc)
        }
        guard case .failed = collectRefused else {
            return XCTFail("expected .failed for refused collect, got \(String(describing: collectRefused))")
        }

        let noToken = TipEngineClient(port: port, token: nil, transport: world)
        let missingCredential = await expectTipFailure { _ = try await noToken.health() }
        guard case .unavailable = missingCredential else {
            return XCTFail("expected .unavailable without token")
        }
        let noPort = TipEngineClient(
            portProvider: { nil }, tokenProvider: { token }, transport: world
        )
        let missingPort = await expectTipFailure { _ = try await noPort.health() }
        guard case .unavailable = missingPort else {
            return XCTFail("expected .unavailable without port")
        }
        let badToken = TipEngineClient(port: port, token: "abc", transport: world)
        let invalidCredential = await expectTipFailure { _ = try await badToken.health() }
        guard case .unavailable = invalidCredential else {
            return XCTFail("expected .unavailable for malformed token")
        }
        let throwing = TipEngineClient(port: port, token: token, transport: TipThrowingEngineTransport())
        let unreachable = await expectTipFailure { _ = try await throwing.health() }
        guard case .unavailable = unreachable else {
            return XCTFail("expected .unavailable for transport error")
        }

        let planted = forbiddenBrand
        let leakBody = "{\"error\":\"boom \(planted) stacktrace line\"}"
        let classes: [(status: Int, expected: String, body: String)] = [
            (400, "invalid", leakBody), (422, "invalid", leakBody),
            (401, "refused", leakBody), (403, "refused", leakBody),
            (404, "notFound", leakBody), (409, "conflict", leakBody),
            (503, "unavailable", leakBody), (500, "failed", leakBody)
        ]
        for entry in classes {
            let failing = TipEngineClient(
                port: port, token: token,
                transport: TipStaticEngineTransport(status: entry.status, body: entry.body)
            )
            let failure = await expectTipFailure { _ = try await failing.health() }
            guard let failure else { continue }
            switch (entry.expected, failure) {
            case ("invalid", .invalid), ("refused", .refused), ("notFound", .notFound),
                 ("conflict", .conflict), ("unavailable", .unavailable), ("failed", .failed):
                break
            default:
                XCTFail("HTTP \(entry.status) mapped to \(failure)")
            }
            XCTAssertFalse(failure.message.contains("boom"), "upstream body leaked: \(failure.message)")
            XCTAssertFalse(failure.message.lowercased().contains(planted.lowercased()))
            XCTAssertFalse(failure.message.contains("stacktrace"))
            XCTAssertFalse(failure.message.contains(token))
        }
        let malformed = TipEngineClient(
            port: port, token: token,
            transport: TipStaticEngineTransport(status: 200, body: "not-json")
        )
        let malformedFailure = await expectTipFailure { _ = try await malformed.health() }
        guard case .failed = malformedFailure else {
            return XCTFail("expected .failed for malformed payload")
        }

        let fixtureAddress = TipTestAddress.make(for: .ltc, seed: "x")
        let mismatched = TipEngineClient(
            port: port, token: token,
            transport: TipStaticEngineTransport(
                status: 200,
                body: "{\"id\":\"inv-1\",\"coin\":\"BTC\",\"address\":\"\(fixtureAddress)\",\"amount\":\"1\"}"
            )
        )
        let mismatchFailure = await expectTipFailure {
            _ = try await mismatched.createInvoice(orderID: "tip-x", coin: .ltc, amount: "1", expiresAt: expiresAt)
        }
        guard case .failed = mismatchFailure else {
            return XCTFail("expected .failed for mismatched coin echo")
        }
        let badID = TipEngineClient(
            port: port, token: token,
            transport: TipStaticEngineTransport(
                status: 200,
                body: "{\"id\":\"bad id!\",\"coin\":\"LTC\",\"address\":\"\(fixtureAddress)\",\"amount\":\"1\"}"
            )
        )
        let badIDFailure = await expectTipFailure {
            _ = try await badID.createInvoice(orderID: "tip-x", coin: .ltc, amount: "1", expiresAt: expiresAt)
        }
        guard case .failed = badIDFailure else {
            return XCTFail("expected .failed for invalid invoice id")
        }
    }

    // MARK: Models

    func testAddressValidationExactAmountsAndOrderStatusTransitions() {
        for coin in TipCoin.allCases {
            let address = TipTestAddress.make(for: coin, seed: "valid-\(coin.rawValue)")
            XCTAssertTrue(coin.validateAddress(address), "\(coin.rawValue) fixture must validate")
            XCTAssertFalse(coin.validateAddress(""), "\(coin.rawValue) empty address")
            XCTAssertFalse(coin.validateAddress("not-an-address"), "\(coin.rawValue) junk address")
            if coin == .usdtPolygon {
                let nonHex = String(address.dropLast()) + "g"
                XCTAssertFalse(coin.validateAddress(nonHex), "\(coin.rawValue) non-hex address")
                XCTAssertFalse(coin.validateAddress(String(address.dropLast())), "\(coin.rawValue) short address")
            } else {
                let tampered = String(address.dropLast()) + (address.last == "1" ? "2" : "1")
                XCTAssertFalse(coin.validateAddress(tampered), "\(coin.rawValue) checksum tamper")
            }
        }
        let trc = TipTestAddress.make(for: .usdtTRC20, seed: "trc")
        let ltc = TipTestAddress.make(for: .ltc, seed: "ltc")
        let btc = TipTestAddress.make(for: .btc, seed: "btc")
        XCTAssertFalse(TipCoin.ltc.validateAddress(trc))
        XCTAssertFalse(TipCoin.btc.validateAddress(ltc))
        XCTAssertFalse(TipCoin.usdtPolygon.validateAddress(String(trc)))
        XCTAssertTrue(TipCoin.ltc.validateAddress(" \(ltc) "))

        XCTAssertEqual(TipCoin.parse(" usdt-trc20 "), .usdtTRC20)
        XCTAssertEqual(TipCoin.parseList(["btc", "LTC", "BTC"]), [.btc, .ltc])
        XCTAssertNil(TipCoin.parseList(["doge"]))
        XCTAssertNil(TipCoin.parseList([]))

        let tenth = TipAmount("0.10", maxFractionDigits: 2)
        XCTAssertEqual(tenth?.description, "0.1")
        XCTAssertNil(TipAmount("1.234", maxFractionDigits: 2))
        XCTAssertEqual(TipAmount("12.5"), TipAmount("12.50"))
        XCTAssertTrue(TipAmount("0.09")! < TipAmount("0.1")!)
        XCTAssertTrue(TipAmount("12.5")! >= TipAmount("12.50")!)
        XCTAssertNil(TipAmount("abc"))
        XCTAssertNil(TipAmount("-1"))
        XCTAssertNil(TipAmount(""))
        XCTAssertFalse(TipAmount("0")!.isPositive)
        XCTAssertEqual(TipAmount("0.1")!.adding(TipAmount("0.2")!), TipAmount("0.3"))
        XCTAssertEqual(TipAmount("12.5")!.scaledString(decimals: 6), "12.500000")
        XCTAssertNil(TipAmount("12.1234567")!.scaledString(decimals: 6))

        XCTAssertTrue(TipOrderStatus.canTransition(from: .unpaid, to: .partial))
        XCTAssertTrue(TipOrderStatus.canTransition(from: .partial, to: .paid))
        XCTAssertTrue(TipOrderStatus.canTransition(from: .unpaid, to: .paid))
        XCTAssertTrue(TipOrderStatus.canTransition(from: .unpaid, to: .expired))
        XCTAssertTrue(TipOrderStatus.canTransition(from: .partial, to: .expired))
        XCTAssertTrue(TipOrderStatus.canTransition(from: .paid, to: .paid))
        XCTAssertTrue(TipOrderStatus.canTransition(from: .expired, to: .expired))
        XCTAssertNil(TipOrderStatus.transition(from: .paid, to: .partial))
        XCTAssertNil(TipOrderStatus.transition(from: .paid, to: .expired))
        XCTAssertNil(TipOrderStatus.transition(from: .expired, to: .paid))
        XCTAssertEqual(TipOrderStatus.transition(from: .unpaid, to: .partial), .partial)
        XCTAssertEqual(TipOrderStatus.transition(from: .partial, to: .paid), .paid)
    }

    // MARK: Invoice creation and wallet sync

    func testMultiCoinInvoiceCreationBuildsIndependentSubaddressesAndStructuredCards() async throws {
        let harness = try await makeHarness(coins: [.usdtTRC20, .usdtPolygon, .ltc, .btc])
        let generationBefore = harness.service.pendingNotifier.currentGeneration
        let order = try await harness.service.createOrder(
            TipOrderRequest(
                amount: "25.5", memo: "  coffee tip  ", expiresInSeconds: 600,
                coins: ["USDT-TRC20", "LTC", "BTC"]
            ),
            payer: "payer-key", originServiceID: "tipping", originCommandID: "cmd-1",
            now: harness.startedAt
        )
        XCTAssertEqual(order.status, .unpaid)
        XCTAssertEqual(order.requestedAmount, "25.5")
        XCTAssertEqual(order.memo, "coffee tip")
        XCTAssertEqual(order.payer, "payer-key")
        XCTAssertEqual(order.originServiceID, "tipping")
        XCTAssertEqual(order.originCommandID, "cmd-1")
        XCTAssertEqual(order.expiresAt, harness.startedAt.addingTimeInterval(600))
        XCTAssertEqual(order.quotes.map(\.coin), [.usdtTRC20, .ltc, .btc])
        XCTAssertEqual(Set(order.quotes.map(\.address)).count, 3)
        XCTAssertEqual(Set(order.quotes.map(\.engineInvoiceID)).count, 3)
        for quote in order.quotes {
            XCTAssertEqual(quote.amountDue, "25.5")
            XCTAssertEqual(quote.amountPaid, "0")
            XCTAssertEqual(quote.status, .unpaid)
            XCTAssertTrue(quote.coin.validateAddress(quote.address))
            XCTAssertFalse(quote.paymentURI.isEmpty)
            XCTAssertTrue(quote.paymentURI.contains(quote.address))
            XCTAssertTrue(quote.paymentURI.contains("25.5"))
            XCTAssertEqual(quote.updatedAt, harness.startedAt)
        }
        XCTAssertGreaterThan(harness.service.pendingNotifier.currentGeneration, generationBefore)
        let activeAfterCreate = await harness.service.hasActivePendingOrders(now: harness.startedAt)
        XCTAssertTrue(activeAfterCreate)

        let records = harness.world.invoiceRecords
        XCTAssertEqual(records.count, 3)
        let createRequests = harness.world.recordedRequests.filter { $0.url.path == "/api/invoices" }
        XCTAssertEqual(createRequests.count, 3)
        for quote in order.quotes {
            let record = records.first { $0.coin == quote.coin }
            XCTAssertEqual(record?.id, quote.engineInvoiceID)
            XCTAssertEqual(record?.orderID, order.id)
            XCTAssertEqual(record?.amount, "25.5")
            XCTAssertEqual(record?.address, quote.address)
        }
        for request in createRequests {
            XCTAssertEqual(request.url.host, "127.0.0.1")
            XCTAssertEqual(request.url.port, Int(harness.port))
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(harness.token)")
            let body = try XCTUnwrap(
                (try? JSONSerialization.jsonObject(with: try XCTUnwrap(request.body))) as? [String: Any]
            )
            XCTAssertEqual(body["orderId"] as? String, order.id)
            XCTAssertEqual(body["amount"] as? String, "25.5")
            XCTAssertEqual(body["expiresAt"] as? String, TipJSON.dateString(order.expiresAt))
        }

        XCTAssertTrue(order.id.hasPrefix("tip-"))
        let card = order.card
        XCTAssertEqual(card.orderID, order.id)
        XCTAssertEqual(card.displayName, TipGatewayBrand.displayName)
        XCTAssertEqual(card.createdAt, order.createdAt)
        XCTAssertEqual(card.expiresAt, order.expiresAt)
        XCTAssertEqual(card.memo, "coffee tip")
        XCTAssertEqual(card.status, "UNPAID")
        XCTAssertEqual(card.quotes, order.cardQuotes)
        XCTAssertEqual(card.quotes.count, 3)
        XCTAssertTrue(card.quotes.allSatisfy { !$0.paymentURI.isEmpty })
        let body = TipGatewayText.invoiceBody(order: order)
        XCTAssertTrue(body.contains(TipGatewayBrand.displayName))
        XCTAssertTrue(body.contains(order.id))
        XCTAssertTrue(body.contains("25.5"))
        XCTAssertTrue(body.contains("coffee tip"))
        for quote in order.quotes {
            XCTAssertTrue(body.contains(quote.coin.rawValue))
            XCTAssertTrue(body.contains(quote.address))
            XCTAssertTrue(body.contains("付款链接 / Payment link: \(quote.paymentURI)"))
        }
        let encoded = String(data: try TipJSON.encode(order), encoding: .utf8) ?? ""
        XCTAssertTrue(encoded.contains("\"paymentURI\""))
        XCTAssertFalse(encoded.contains(harness.token))
        XCTAssertFalse(body.contains(harness.token))

        let defaultExpiry = try await harness.service.createOrder(
            TipOrderRequest(amount: "1", coins: ["LTC"]), now: harness.startedAt
        )
        XCTAssertEqual(defaultExpiry.expiresAt, harness.startedAt.addingTimeInterval(900))
        XCTAssertEqual(defaultExpiry.quotes.map(\.coin), [.ltc])

        let zero = await expectTipFailure {
            _ = try await harness.service.createOrder(TipOrderRequest(amount: "0"), now: harness.startedAt)
        }
        guard case .invalid = zero else { return XCTFail("zero amount must be invalid") }
        let badPrecision = await expectTipFailure {
            _ = try await harness.service.createOrder(
                TipOrderRequest(amount: "1.1234567", coins: ["USDT-POLYGON"]),
                now: harness.startedAt
            )
        }
        guard case .invalid = badPrecision else { return XCTFail("7 decimals on a 6-decimal coin must be invalid") }
        let shortExpiry = await expectTipFailure {
            _ = try await harness.service.createOrder(
                TipOrderRequest(amount: "1", expiresInSeconds: 59), now: harness.startedAt
            )
        }
        guard case .invalid = shortExpiry else { return XCTFail("expiry below 60s must be invalid") }
        let longExpiry = await expectTipFailure {
            _ = try await harness.service.createOrder(
                TipOrderRequest(amount: "1", expiresInSeconds: 3601), now: harness.startedAt
            )
        }
        guard case .invalid = longExpiry else { return XCTFail("expiry over 3600s must be invalid") }
        let unknownCoin = await expectTipFailure {
            _ = try await harness.service.createOrder(
                TipOrderRequest(amount: "1", coins: ["DOGE"]), now: harness.startedAt
            )
        }
        guard case .invalid = unknownCoin else { return XCTFail("unknown coin must be invalid") }
    }

    func testWalletConfigurationSyncForcesAutoCollectAndValidatesInputs() async throws {
        let harness = try await makeHarness(coins: [.usdtTRC20, .btc], configureWallets: false)
        let unconfiguredOrder = await expectTipFailure {
            _ = try await harness.service.createOrder(
                TipOrderRequest(amount: "1", coins: ["BTC"]), now: harness.startedAt
            )
        }
        guard case .refused = unconfiguredOrder else {
            return XCTFail("order before wallet configuration must be refused")
        }

        let trcAddress = TipTestAddress.make(for: .usdtTRC20, seed: "cold-trc")
        let btcAddress = TipTestAddress.make(for: .btc, seed: "cold-btc")
        let config = try await harness.service.configureWallets([
            TipWalletInput(coin: "USDT-TRC20", address: "  \(trcAddress)  ", limit: "100.00", autoCollect: false),
            TipWalletInput(coin: "BTC", address: btcAddress, limit: "0.50000000", autoCollect: nil)
        ])
        XCTAssertTrue(config.configured)
        XCTAssertTrue(config.coins.allSatisfy(\.autoCollect))
        XCTAssertEqual(config.enabledCoins, [.usdtTRC20, .btc])
        let trcConfig = try XCTUnwrap(config.config(for: .usdtTRC20))
        let btcConfig = try XCTUnwrap(config.config(for: .btc))
        XCTAssertEqual(trcConfig.address, trcAddress)
        XCTAssertEqual(trcConfig.limit, "100")
        XCTAssertTrue(trcConfig.autoCollect)
        XCTAssertTrue(trcConfig.isConfigured)
        XCTAssertEqual(btcConfig.address, btcAddress)
        XCTAssertEqual(btcConfig.limit, "0.5")
        XCTAssertTrue(btcConfig.autoCollect)
        XCTAssertTrue(btcConfig.isConfigured)

        let syncRequests = harness.world.recordedRequests.filter { $0.url.path == "/api/wallets/sync" }
        XCTAssertEqual(syncRequests.count, 2)
        for request in syncRequests {
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(harness.token)")
            let body = try XCTUnwrap(
                (try? JSONSerialization.jsonObject(with: try XCTUnwrap(request.body))) as? [String: Any]
            )
            XCTAssertEqual(body["autoCollect"] as? Bool, true, "autoCollect must be forced on")
            if body["coin"] as? String == "USDT-TRC20" {
                XCTAssertEqual(body["address"] as? String, trcAddress)
                XCTAssertEqual(body["limit"] as? String, "100")
            } else {
                XCTAssertEqual(body["coin"] as? String, "BTC")
                XCTAssertEqual(body["address"] as? String, btcAddress)
                XCTAssertEqual(body["limit"] as? String, "0.5")
            }
        }
        let reconciles = await harness.orchestrator.reconciledCoins
        XCTAssertEqual(reconciles.last, [.usdtTRC20, .btc])
        XCTAssertEqual(reconciles.count, 2, "setCoins and configureWallets each reconcile once")

        let snapshot = await harness.service.snapshot(now: harness.startedAt)
        XCTAssertTrue(snapshot.coins.allSatisfy(\.autoCollect))
        XCTAssertEqual(snapshot.coins.filter(\.enabled).map(\.coin), [.usdtTRC20, .btc])
        XCTAssertTrue(snapshot.coins.filter(\.enabled).allSatisfy(\.isConfigured))
        let configText = try String(contentsOf: harness.paths.configFile, encoding: .utf8)
        XCTAssertFalse(configText.contains(harness.token))
        XCTAssertEqual(try permissions(at: harness.paths.configFile) & 0o777, 0o600)

        let order = try await harness.service.createOrder(
            TipOrderRequest(amount: "2.5", memo: "now configured"), now: harness.startedAt
        )
        XCTAssertEqual(order.quotes.map(\.coin), [.usdtTRC20, .btc])

        let requestCountBeforeInvalid = harness.world.requestCount
        let missing = await expectTipFailure {
            _ = try await harness.service.configureWallets([
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: "100")
            ])
        }
        guard case .invalid = missing else { return XCTFail("missing enabled wallet must be invalid") }
        let badAddress = await expectTipFailure {
            _ = try await harness.service.configureWallets([
                TipWalletInput(coin: "USDT-TRC20", address: btcAddress, limit: "100"),
                TipWalletInput(coin: "BTC", address: btcAddress, limit: "0.5")
            ])
        }
        guard case .invalid = badAddress else { return XCTFail("wrong-network address must be invalid") }
        let zeroLimit = await expectTipFailure {
            _ = try await harness.service.configureWallets([
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: "0"),
                TipWalletInput(coin: "BTC", address: btcAddress, limit: "0.5")
            ])
        }
        guard case .invalid = zeroLimit else { return XCTFail("zero limit must be invalid") }
        let precisionLimit = await expectTipFailure {
            _ = try await harness.service.configureWallets([
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: "0.1234567"),
                TipWalletInput(coin: "BTC", address: btcAddress, limit: "0.5")
            ])
        }
        guard case .invalid = precisionLimit else { return XCTFail("over-precision limit must be invalid") }
        let unknownCoin = await expectTipFailure {
            _ = try await harness.service.configureWallets([
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: "100"),
                TipWalletInput(coin: "BTC", address: btcAddress, limit: "0.5"),
                TipWalletInput(coin: "DOGE", address: btcAddress, limit: "1")
            ])
        }
        guard case .invalid = unknownCoin else { return XCTFail("unknown coin must be invalid") }
        let disabledCoin = await expectTipFailure {
            _ = try await harness.service.configureWallets([
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: "100"),
                TipWalletInput(coin: "BTC", address: btcAddress, limit: "0.5"),
                TipWalletInput(coin: "LTC", address: TipTestAddress.make(for: .ltc, seed: "x"), limit: "1")
            ])
        }
        guard case .invalid = disabledCoin else { return XCTFail("disabled coin must be invalid") }
        let duplicate = await expectTipFailure {
            _ = try await harness.service.configureWallets([
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: "100"),
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: "100"),
                TipWalletInput(coin: "BTC", address: btcAddress, limit: "0.5")
            ])
        }
        guard case .invalid = duplicate else { return XCTFail("duplicate wallet must be invalid") }
        XCTAssertEqual(harness.world.requestCount, requestCountBeforeInvalid, "validation failures must not reach the engine")

        let reconcileCountBeforeDecline = reconciles.count
        harness.world.setDeclineAutoCollect(true)
        let declined = await expectTipFailure {
            _ = try await harness.service.configureWallets([
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: "100", autoCollect: false),
                TipWalletInput(coin: "BTC", address: btcAddress, limit: "0.5", autoCollect: false)
            ])
        }
        guard case .failed = declined else {
            return XCTFail("engine refusing forced autoCollect must fail")
        }
        harness.world.setDeclineAutoCollect(false)
        let reconcilesAfterDecline = await harness.orchestrator.reconciledCoins
        XCTAssertEqual(reconcilesAfterDecline.count, reconcileCountBeforeDecline)
        let stillConfigured = await harness.service.snapshot(now: harness.startedAt)
        XCTAssertTrue(stillConfigured.coins.first { $0.coin == .usdtTRC20 }?.autoCollect == true)
        let btcCollect = try await harness.service.manualCollect(coin: "BTC")
        XCTAssertTrue(btcCollect.ok)
    }

    func testWalletSyncRefusesWhenNoCoinEnabledAndManualCollectReportsPartialFailure() async throws {
        let empty = try await makeHarness(coins: [])
        let noCoins = await expectTipFailure {
            _ = try await empty.service.configureWallets([
                TipWalletInput(coin: "BTC", address: TipTestAddress.make(for: .btc, seed: "x"), limit: "1")
            ])
        }
        guard case .invalid = noCoins else { return XCTFail("no enabled coin must be invalid") }
        let collectUnconfigured = await expectTipFailure {
            _ = try await empty.service.manualCollect(coin: nil)
        }
        guard case .refused = collectUnconfigured else { return XCTFail("collect before configure must refuse") }

        let harness = try await makeHarness(coins: [.usdtTRC20, .usdtPolygon, .ltc, .btc])
        harness.world.refuseCollect(.ltc)
        let partial = try await harness.service.manualCollect(coin: nil)
        XCTAssertFalse(partial.ok)
        XCTAssertEqual(partial.rows.count, 4)
        let ltcRow = partial.rows.first { $0.coin == .ltc }
        XCTAssertEqual(ltcRow?.ok, false)
        XCTAssertEqual(ltcRow?.detail, "提现暂时未能完成，请稍后重试 / the withdrawal could not be completed. Please try again.")
        XCTAssertEqual(partial.rows.filter(\.ok).count, 3)
        XCTAssertFalse(partial.detail.contains(harness.token))
        XCTAssertEqual(Set(harness.world.collectRequests), Set(TipCoin.allCases))
        let invalidCoin = await expectTipFailure {
            _ = try await harness.service.manualCollect(coin: "DOGE")
        }
        guard case .invalid = invalidCoin else { return XCTFail("unknown collect coin must be invalid") }
    }

    // MARK: Polling state machine

    func testPollingStateMachineWalksUnpaidPartialPaidIdempotentlyWithStrictSettlement() async throws {
        let harness = try await makeHarness(coins: [.usdtPolygon, .ltc])
        let now = harness.startedAt
        let order = try await harness.service.createOrder(
            TipOrderRequest(
                amount: "12.5", memo: "coffee", expiresInSeconds: 300,
                coins: ["USDT-POLYGON", "LTC"]
            ),
            payer: "payer-key", originServiceID: "smp-origin", originCommandID: "cmd-42",
            now: now
        )
        let polygonQuote = try XCTUnwrap(order.quotes.first { $0.coin == .usdtPolygon })
        let ltcQuote = try XCTUnwrap(order.quotes.first { $0.coin == .ltc })

        let first = try await harness.service.pollOnce(now: now)
        XCTAssertFalse(first.slept)
        XCTAssertEqual(first.activeOrders, 1)
        XCTAssertEqual(first.checkedQuotes, 2)
        XCTAssertEqual(first.errors, 0)
        XCTAssertTrue(first.transitions.isEmpty)
        XCTAssertTrue(first.settlements.isEmpty)
        let maybeOrderAfterFirst = try await harness.service.order(id: order.id)
        let orderAfterFirst = try XCTUnwrap(maybeOrderAfterFirst)
        XCTAssertEqual(orderAfterFirst.status, .unpaid)
        XCTAssertNil(orderAfterFirst.receipt)

        harness.world.setInvoiceState(
            engineInvoiceID: polygonQuote.engineInvoiceID, status: .partial, amountPaid: "5"
        )
        let partial = try await harness.service.pollOnce(now: now.addingTimeInterval(12))
        XCTAssertEqual(partial.transitions.count, 1)
        XCTAssertEqual(partial.transitions.first?.from, .unpaid)
        XCTAssertEqual(partial.transitions.first?.to, .partial)
        XCTAssertEqual(partial.transitions.first?.coin, "USDT-POLYGON")
        XCTAssertEqual(partial.transitions.first?.amount, "5")
        XCTAssertTrue(partial.settlements.isEmpty)
        let maybeOrderAfterPartial = try await harness.service.order(id: order.id)
        let orderAfterPartial = try XCTUnwrap(maybeOrderAfterPartial)
        XCTAssertEqual(orderAfterPartial.status, .partial)
        XCTAssertEqual(orderAfterPartial.quotes.first { $0.coin == .usdtPolygon }?.status, .partial)
        XCTAssertEqual(orderAfterPartial.quotes.first { $0.coin == .usdtPolygon }?.amountPaid, "5")
        XCTAssertEqual(orderAfterPartial.quotes.first { $0.coin == .ltc }?.status, .unpaid)
        let deliveryAfterPartial = await harness.delivery.count
        XCTAssertEqual(deliveryAfterPartial, 0)

        harness.world.setInvoiceState(
            engineInvoiceID: polygonQuote.engineInvoiceID, status: .paid, amountPaid: "12.4"
        )
        let underpaid = try await harness.service.pollOnce(now: now.addingTimeInterval(24))
        XCTAssertTrue(underpaid.settlements.isEmpty, "PAID below the amount due must never settle")
        XCTAssertTrue(underpaid.transitions.contains { $0.to == .paid } == false)
        let maybeOrderAfterUnderpaid = try await harness.service.order(id: order.id)
        let orderAfterUnderpaid = try XCTUnwrap(maybeOrderAfterUnderpaid)
        XCTAssertEqual(orderAfterUnderpaid.status, .partial)
        XCTAssertNil(orderAfterUnderpaid.receipt)

        harness.world.setInvoiceState(
            engineInvoiceID: polygonQuote.engineInvoiceID, status: .paid, amountPaid: "0"
        )
        let zeroPaid = try await harness.service.pollOnce(now: now.addingTimeInterval(36))
        XCTAssertTrue(zeroPaid.settlements.isEmpty, "PAID with zero paid amount must not settle")
        let maybeOrderAfterZero = try await harness.service.order(id: order.id)
        let orderAfterZero = try XCTUnwrap(maybeOrderAfterZero)
        XCTAssertEqual(orderAfterZero.status, .partial)
        XCTAssertNil(orderAfterZero.receipt)

        harness.world.setInvoiceState(
            engineInvoiceID: polygonQuote.engineInvoiceID, status: .unpaid, amountPaid: "12.5"
        )
        let unpaidButFunded = try await harness.service.pollOnce(now: now.addingTimeInterval(42))
        XCTAssertTrue(unpaidButFunded.settlements.isEmpty, "non-PAID status must not settle even when funded")
        let maybeOrderAfterUnpaidFunded = try await harness.service.order(id: order.id)
        let orderAfterUnpaidFunded = try XCTUnwrap(maybeOrderAfterUnpaidFunded)
        XCTAssertEqual(orderAfterUnpaidFunded.status, .partial)
        XCTAssertNil(orderAfterUnpaidFunded.receipt)

        harness.world.setInvoiceState(
            engineInvoiceID: polygonQuote.engineInvoiceID, status: .partial, amountPaid: "5"
        )
        harness.world.setInvoiceState(
            engineInvoiceID: ltcQuote.engineInvoiceID, status: .paid, amountPaid: "13.0"
        )
        let settleAt = now.addingTimeInterval(48)
        let settledReport = try await harness.service.pollOnce(now: settleAt)
        XCTAssertEqual(settledReport.activeOrders, 1)
        XCTAssertEqual(settledReport.settlements.count, 1)
        let settlement = try XCTUnwrap(settledReport.settlements.first)
        XCTAssertEqual(settlement.orderID, order.id)
        XCTAssertEqual(settlement.coin, "LTC")
        XCTAssertEqual(settlement.amountPaid, "13")
        XCTAssertTrue(settlement.delivered)
        XCTAssertTrue(settledReport.transitions.contains {
            $0.from == .partial && $0.to == .paid && $0.coin == "LTC" && $0.amount == "13"
        })
        let maybeSettledOrder = try await harness.service.order(id: order.id)
        let settledOrder = try XCTUnwrap(maybeSettledOrder)
        XCTAssertEqual(settledOrder.status, .paid)
        XCTAssertEqual(settledOrder.paidCoin, "LTC")
        XCTAssertEqual(settledOrder.paidAmount, "13")
        XCTAssertEqual(settledOrder.paidAt, settleAt)
        XCTAssertEqual(settledOrder.deliveryStatus, .delivered)
        XCTAssertEqual(settledOrder.quotes.first { $0.coin == .ltc }?.status, .paid)
        XCTAssertEqual(settledOrder.quotes.first { $0.coin == .usdtPolygon }?.status, .partial)
        let receipt = try XCTUnwrap(settledOrder.receipt)
        XCTAssertEqual(settledOrder.receiptID, receipt.receiptID)
        XCTAssertEqual(receipt.orderID, order.id)
        XCTAssertEqual(receipt.coin, "LTC")
        XCTAssertEqual(receipt.amountDue, "12.5")
        XCTAssertEqual(receipt.amountPaid, "13")
        XCTAssertEqual(receipt.address, ltcQuote.address)
        XCTAssertEqual(receipt.paidAt, settleAt)
        XCTAssertEqual(receipt.signerPublicKey, harness.service.receiptSignerPublicKey)
        XCTAssertTrue(receipt.verifies)
        XCTAssertTrue(harness.signer.validate(receipt))

        let notices = await harness.delivery.notices
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices.first?.order.id, order.id)
        XCTAssertEqual(notices.first?.order.deliveryStatus, .pending)
        XCTAssertEqual(notices.first?.receipt, receipt)
        XCTAssertEqual(notices.first?.receipt.verifies, true)

        let snapshot = await harness.service.snapshot(now: settleAt)
        XCTAssertEqual(snapshot.stats.totalPaidOrders, 1)
        XCTAssertEqual(snapshot.stats.deliveredReceipts, 1)
        XCTAssertEqual(snapshot.stats.pendingOrders, 0)
        XCTAssertEqual(snapshot.stats.totalByCoin, [TipCoinTotal(coin: .ltc, amount: "13")])
        let recent = try XCTUnwrap(snapshot.recent.first)
        XCTAssertEqual(recent.orderID, order.id)
        XCTAssertEqual(recent.coin, "LTC")
        XCTAssertEqual(recent.amount, "13")
        XCTAssertEqual(recent.chainStatus, "PAID")
        XCTAssertEqual(recent.deliveryStatus, "DELIVERED")
        XCTAssertEqual(recent.receiptID, receipt.receiptID)
        XCTAssertEqual(recent.paidAt, settleAt)

        let settlementBody = TipGatewayText.settlementBody(order: settledOrder, receipt: receipt)
        XCTAssertTrue(settlementBody.contains("感谢打赏"))
        XCTAssertTrue(settlementBody.contains(TipGatewayBrand.displayName))
        XCTAssertTrue(settlementBody.contains(order.id))
        XCTAssertTrue(settlementBody.contains("12.5"))
        XCTAssertTrue(settlementBody.contains("13"))
        XCTAssertTrue(settlementBody.contains(receipt.receiptID))
        XCTAssertTrue(settlementBody.contains(receipt.signerPublicKey))
        XCTAssertFalse(settlementBody.contains(harness.token))
        let statusBody = TipGatewayText.statusBody(order: settledOrder)
        XCTAssertTrue(statusBody.contains("已到账 / Received"))
        XCTAssertFalse(statusBody.contains("PAID"))
        XCTAssertTrue(statusBody.contains("13 LTC"))
        XCTAssertTrue(statusBody.contains(receipt.receiptID))
        XCTAssertFalse(statusBody.contains(harness.token))

        let requestsBeforeRepeat = harness.world.requestCount
        let repeatPoll = try await harness.service.pollOnce(now: settleAt.addingTimeInterval(12))
        XCTAssertTrue(repeatPoll.slept)
        XCTAssertEqual(repeatPoll.activeOrders, 0)
        XCTAssertEqual(repeatPoll.checkedQuotes, 0)
        XCTAssertTrue(repeatPoll.settlements.isEmpty)
        XCTAssertTrue(repeatPoll.transitions.isEmpty)
        XCTAssertEqual(harness.world.requestCount, requestsBeforeRepeat, "settled order must not be polled again")
        let noticesAfterRepeat = await harness.delivery.count
        XCTAssertEqual(noticesAfterRepeat, 1)
        let maybeOrderAfterRepeat = try await harness.service.order(id: order.id)
        let orderAfterRepeat = try XCTUnwrap(maybeOrderAfterRepeat)
        XCTAssertEqual(orderAfterRepeat.receiptID, receipt.receiptID)
        XCTAssertEqual(orderAfterRepeat.receipt, receipt)
        XCTAssertEqual(orderAfterRepeat.deliveryStatus, .delivered)

        let ledgerData = try Data(contentsOf: harness.paths.ledgerFile)
        XCTAssertEqual(try permissions(at: harness.paths.ledgerFile) & 0o777, 0o600)
        let ledger = try TipJSON.decode(TipGatewayLedger.self, from: ledgerData)
        let persisted = try XCTUnwrap(ledger.orders.first { $0.id == order.id })
        XCTAssertEqual(persisted.status, .paid)
        XCTAssertEqual(persisted.receipt, receipt)
        XCTAssertEqual(persisted.deliveryStatus, .delivered)
        let ledgerText = String(data: ledgerData, encoding: .utf8) ?? ""
        XCTAssertFalse(ledgerText.contains(harness.token))

        let reloaded = TipGatewayService(
            paths: harness.paths, orchestrator: harness.orchestrator,
            engine: harness.engine, signer: harness.signer, clock: { tipTestNow }
        )
        let reloadedOrder = try await reloaded.order(id: order.id)
        XCTAssertEqual(reloadedOrder?.receiptID, receipt.receiptID)
        XCTAssertEqual(reloadedOrder?.status, .paid)
        let secondPoll = try await reloaded.pollOnce(now: settleAt.addingTimeInterval(20))
        XCTAssertTrue(secondPoll.slept)
        XCTAssertTrue(secondPoll.settlements.isEmpty)
    }

    func testReceiptDeliveryFailureIsRecordedOnceAndNotRetried() async throws {
        let harness = try await makeHarness(coins: [.usdtPolygon], deliveryAccepted: false)
        let now = harness.startedAt
        let order = try await harness.service.createOrder(
            TipOrderRequest(amount: "1.5", expiresInSeconds: 300, coins: ["USDT-POLYGON"]),
            originServiceID: "smp-origin", originCommandID: "cmd-fail", now: now
        )
        let quote = try XCTUnwrap(order.quotes.first)
        harness.world.setInvoiceState(engineInvoiceID: quote.engineInvoiceID, status: .paid, amountPaid: "1.5")
        let report = try await harness.service.pollOnce(now: now.addingTimeInterval(12))
        XCTAssertEqual(report.settlements.count, 1)
        XCTAssertEqual(report.settlements.first?.delivered, false)
        let maybeSettled = try await harness.service.order(id: order.id)
        let settled = try XCTUnwrap(maybeSettled)
        XCTAssertEqual(settled.status, .paid)
        XCTAssertEqual(settled.deliveryStatus, .failed)
        XCTAssertNotNil(settled.receipt)
        XCTAssertTrue(settled.receipt?.verifies == true)
        let receiptID = try XCTUnwrap(settled.receiptID)
        let notices = await harness.delivery.count
        XCTAssertEqual(notices, 1)

        let repeatPoll = try await harness.service.pollOnce(now: now.addingTimeInterval(24))
        XCTAssertTrue(repeatPoll.slept)
        XCTAssertTrue(repeatPoll.settlements.isEmpty)
        let maybeAfterRepeat = try await harness.service.order(id: order.id)
        let afterRepeat = try XCTUnwrap(maybeAfterRepeat)
        XCTAssertEqual(afterRepeat.receiptID, receiptID)
        XCTAssertEqual(afterRepeat.deliveryStatus, .failed)
        let noticesAfterRepeat = await harness.delivery.count
        XCTAssertEqual(noticesAfterRepeat, 1)

        let snapshot = await harness.service.snapshot(now: now.addingTimeInterval(24))
        XCTAssertEqual(snapshot.stats.totalPaidOrders, 1)
        XCTAssertEqual(snapshot.stats.deliveredReceipts, 0)
        XCTAssertEqual(snapshot.recent.first?.deliveryStatus, "FAILED")
    }

    func testExpiredOrdersSweepLocallyWithoutEngineCalls() async throws {
        let harness = try await makeHarness(coins: [.ltc])
        let now = harness.startedAt
        let idleReport = try await harness.service.pollOnce(now: now)
        XCTAssertTrue(idleReport.slept)
        XCTAssertEqual(idleReport.activeOrders, 0)
        XCTAssertEqual(idleReport.checkedQuotes, 0)
        XCTAssertEqual(idleReport.expiredOrders, 0)
        XCTAssertTrue(idleReport.transitions.isEmpty)

        let order = try await harness.service.createOrder(
            TipOrderRequest(amount: "1", coins: ["LTC"]), now: now
        )
        let firstPollAt = now.addingTimeInterval(12)
        let first = try await harness.service.pollOnce(now: firstPollAt)
        XCTAssertFalse(first.slept)
        XCTAssertEqual(first.checkedQuotes, 1)
        XCTAssertEqual(harness.world.requestsForPath("/api/invoices/").count, 1)

        let requestsBeforeExpiry = harness.world.requestCount
        let expiryPoll = try await harness.service.pollOnce(now: order.expiresAt.addingTimeInterval(1))
        XCTAssertTrue(expiryPoll.slept)
        XCTAssertEqual(expiryPoll.activeOrders, 0)
        XCTAssertEqual(expiryPoll.expiredOrders, 1)
        XCTAssertEqual(expiryPoll.checkedQuotes, 0)
        XCTAssertEqual(expiryPoll.transitions.count, 1)
        XCTAssertEqual(expiryPoll.transitions.first?.from, .unpaid)
        XCTAssertEqual(expiryPoll.transitions.first?.to, .expired)
        XCTAssertTrue(expiryPoll.settlements.isEmpty)
        XCTAssertEqual(harness.world.requestCount, requestsBeforeExpiry, "expiry must be decided locally")

        let maybeExpired = try await harness.service.order(id: order.id)
        let expired = try XCTUnwrap(maybeExpired)
        XCTAssertEqual(expired.status, .expired)
        XCTAssertEqual(expired.quotes.first?.status, .expired)
        XCTAssertEqual(expired.deliveryStatus, .none)
        let snapshot = await harness.service.snapshot(now: order.expiresAt.addingTimeInterval(1))
        XCTAssertEqual(snapshot.stats.pendingOrders, 0)
        XCTAssertEqual(snapshot.recent.first?.chainStatus, "EXPIRED")
        XCTAssertEqual(snapshot.recent.first?.deliveryStatus, "NONE")
        let hasPending = await harness.service.hasActivePendingOrders(now: order.expiresAt.addingTimeInterval(1))
        XCTAssertFalse(hasPending)
    }

    func testEngineReportedExpiredMarksOrderExpired() async throws {
        let harness = try await makeHarness(coins: [.usdtPolygon])
        let now = harness.startedAt
        let order = try await harness.service.createOrder(
            TipOrderRequest(amount: "2", expiresInSeconds: 300, coins: ["USDT-POLYGON"]), now: now
        )
        let quote = try XCTUnwrap(order.quotes.first)
        harness.world.setInvoiceState(engineInvoiceID: quote.engineInvoiceID, status: .expired, amountPaid: "0")
        let report = try await harness.service.pollOnce(now: now.addingTimeInterval(12))
        XCTAssertTrue(report.settlements.isEmpty)
        XCTAssertTrue(report.transitions.contains { $0.from == .unpaid && $0.to == .expired })
        let maybeExpired = try await harness.service.order(id: order.id)
        let expired = try XCTUnwrap(maybeExpired)
        XCTAssertEqual(expired.status, .expired)
        XCTAssertEqual(expired.quotes.first?.status, .expired)
    }

    // MARK: Self-check and collection

    func testSelfCheckBadgesAndManualCollection() async throws {
        let harness = try await makeHarness(coins: [.usdtTRC20, .usdtPolygon, .ltc, .btc])
        let now = harness.startedAt
        let healthy = await harness.service.selfCheck(now: now)
        XCTAssertTrue(healthy.ok)
        XCTAssertTrue(healthy.engineHealthy)
        XCTAssertEqual(healthy.credentialMasked, TipCredentialMask.masked)
        XCTAssertEqual(healthy.coins.count, 4)
        XCTAssertTrue(healthy.coins.allSatisfy { $0.readiness == .ready && $0.badge == "收款通道就绪" })
        let healthyJSON = String(data: try TipJSON.encode(healthy), encoding: .utf8) ?? ""
        XCTAssertFalse(healthyJSON.contains(harness.token))

        harness.world.setCoinState(coin: .usdtPolygon, state: "syncing")
        harness.world.setCoinState(coin: .ltc, state: "offline")
        let mixed = await harness.service.selfCheck(now: now)
        XCTAssertFalse(mixed.ok)
        XCTAssertTrue(mixed.engineHealthy)
        XCTAssertEqual(mixed.coins.first { $0.coin == .usdtPolygon }?.readiness, .syncing)
        XCTAssertEqual(mixed.coins.first { $0.coin == .usdtPolygon }?.badge, "正在接通")
        XCTAssertEqual(mixed.coins.first { $0.coin == .ltc }?.readiness, .offline)
        XCTAssertEqual(mixed.coins.first { $0.coin == .ltc }?.badge, "暂时离线")
        XCTAssertEqual(mixed.coins.first { $0.coin == .usdtTRC20 }?.badge, "收款通道就绪")
        XCTAssertEqual(mixed.coins.first { $0.coin == .btc }?.badge, "收款通道就绪")

        harness.world.clearCoinStates()
        harness.world.setCoinState(coin: .usdtTRC20, state: "ready")
        harness.world.setCoinState(coin: .usdtPolygon, state: "syncing")
        harness.world.setCoinState(coin: .btc, state: "ready")
        let missingRow = await harness.service.selfCheck(now: now)
        XCTAssertFalse(missingRow.ok)
        XCTAssertEqual(missingRow.coins.first { $0.coin == .ltc }?.readiness, .offline)
        XCTAssertEqual(missingRow.coins.first { $0.coin == .ltc }?.badge, "暂时离线")
        XCTAssertTrue(missingRow.coins.first { $0.coin == .ltc }?.detail.contains("正在等待收款通道响应") == true)

        harness.world.setHealth(false)
        let unhealthy = await harness.service.selfCheck(now: now)
        XCTAssertFalse(unhealthy.ok)
        XCTAssertFalse(unhealthy.engineHealthy)
        XCTAssertTrue(unhealthy.coins.allSatisfy { $0.readiness == .offline && $0.badge == "暂时离线" })
        XCTAssertEqual(unhealthy.credentialMasked, TipCredentialMask.masked)
        harness.world.setHealth(true)

        for coin in TipCoin.allCases {
            harness.world.setCoinState(coin: coin, state: "ready")
        }
        let recovered = await harness.service.selfCheck(now: now)
        XCTAssertTrue(recovered.ok)
        XCTAssertTrue(recovered.coins.allSatisfy { $0.readiness == .ready })

        let collect = try await harness.service.manualCollect(coin: nil)
        XCTAssertTrue(collect.ok)
        XCTAssertEqual(collect.rows.count, 4)
        XCTAssertTrue(collect.rows.allSatisfy(\.ok))
        XCTAssertEqual(Set(harness.world.collectRequests), Set(TipCoin.allCases))
        let btcOnly = try await harness.service.manualCollect(coin: "btc")
        XCTAssertTrue(btcOnly.ok)
        XCTAssertEqual(btcOnly.rows.map(\.coin), [.btc])
        XCTAssertFalse(btcOnly.detail.contains(harness.token))

        let status = await harness.orchestrator.status()
        var stopped = status
        stopped.running = false
        stopped.state = "stopped"
        await harness.orchestrator.setStatus(stopped)
        let offline = await harness.service.selfCheck(now: now)
        XCTAssertFalse(offline.ok)
        XCTAssertFalse(offline.engineHealthy)
        XCTAssertTrue(offline.coins.allSatisfy { $0.readiness == .offline })
        XCTAssertEqual(offline.credentialMasked, TipCredentialMask.masked)
    }

    // MARK: Control plane

    func testControlPlaneDrivesWizardAndDashboardVerbs() async throws {
        let harness = try await makeHarness(coins: [.usdtPolygon])
        let now = harness.startedAt

        let status = try await harness.service.control(TipGatewayControlRequest(verb: "status"))
        XCTAssertTrue(status.ok)
        XCTAssertEqual(status.verb, "status")
        XCTAssertEqual(status.snapshot?.available, true)
        XCTAssertEqual(status.snapshot?.displayName, TipGatewayBrand.displayName)
        XCTAssertEqual(status.snapshot?.gateway.loopbackOnly, true)
        let statusJSON = String(data: try TipJSON.encode(status), encoding: .utf8) ?? ""
        XCTAssertFalse(statusJSON.contains(harness.token))

        let scan = try await harness.service.control(TipGatewayControlRequest(verb: "scan_runtimes"))
        XCTAssertTrue(scan.ok)
        XCTAssertEqual(scan.runtimeScan?.selected, .dockerDesktop)
        let scanCount = await harness.orchestrator.scanCount
        XCTAssertEqual(scanCount, 1)

        let check = try await harness.service.control(TipGatewayControlRequest(verb: "self_check"))
        XCTAssertTrue(check.ok)
        XCTAssertEqual(check.selfCheck?.credentialMasked, TipCredentialMask.masked)
        XCTAssertEqual(check.selfCheck?.coins.first?.badge, "收款通道就绪")

        let setCoins = try await harness.service.control(
            TipGatewayControlRequest(verb: "set_coins", coins: ["BTC"])
        )
        XCTAssertTrue(setCoins.ok)
        let enabledAfterSet = setCoins.snapshot?.coins.filter(\.enabled).map(\.coin)
        XCTAssertEqual(enabledAfterSet, [.btc])
        let reconciledAfterSet = await harness.orchestrator.reconciledCoins
        XCTAssertEqual(reconciledAfterSet.last, [.btc])

        let btcAddress = TipTestAddress.make(for: .btc, seed: "control-btc")
        let wallets = try await harness.service.control(
            TipGatewayControlRequest(
                verb: "configure_wallets",
                wallets: [TipWalletInput(coin: "BTC", address: btcAddress, limit: "0.1", autoCollect: false)]
            )
        )
        XCTAssertTrue(wallets.ok)
        XCTAssertTrue(wallets.snapshot?.coins.allSatisfy(\.autoCollect) == true)
        let btcConfig = wallets.snapshot?.coins.first { $0.coin == .btc }
        XCTAssertEqual(btcConfig?.isConfigured, true)
        XCTAssertEqual(btcConfig?.address, btcAddress)
        let reconcileAfterWallets = await harness.orchestrator.reconciledCoins
        XCTAssertEqual(reconcileAfterWallets.last, [.btc])

        let created = try await harness.service.control(
            TipGatewayControlRequest(
                verb: "create_order", coins: ["BTC"], amount: "0.25",
                memo: "control", expiresInSeconds: 300
            )
        )
        XCTAssertTrue(created.ok)
        let order = try XCTUnwrap(created.order)
        XCTAssertEqual(order.quotes.map(\.coin), [.btc])
        XCTAssertEqual(order.quotes.first?.amountDue, "0.25")
        XCTAssertEqual(created.card?.orderID, order.id)
        XCTAssertEqual(created.card?.displayName, TipGatewayBrand.displayName)

        let queried = try await harness.service.control(
            TipGatewayControlRequest(verb: "order_status", orderId: order.id)
        )
        XCTAssertEqual(queried.order?.id, order.id)
        let missingOrder = await expectTipFailure {
            _ = try await harness.service.control(
                TipGatewayControlRequest(verb: "order_status", orderId: "tip-missing")
            )
        }
        guard case .notFound = missingOrder else { return XCTFail("unknown order must be notFound") }

        let poll = try await harness.service.control(TipGatewayControlRequest(verb: "poll"))
        XCTAssertEqual(poll.poll?.slept, false)
        XCTAssertEqual(poll.poll?.checkedQuotes, 1)
        XCTAssertEqual(poll.poll?.settlements.count, 0)
        let quote = try XCTUnwrap(order.quotes.first)
        harness.world.setInvoiceState(engineInvoiceID: quote.engineInvoiceID, status: .paid, amountPaid: "0.3")
        let settled = try await harness.service.control(TipGatewayControlRequest(verb: "poll"))
        XCTAssertEqual(settled.poll?.settlements.count, 1)
        XCTAssertEqual(settled.poll?.settlements.first?.delivered, true)
        XCTAssertEqual(settled.snapshot?.stats.totalPaidOrders, 1)

        let collect = try await harness.service.control(
            TipGatewayControlRequest(verb: "manual_collect", coin: "BTC")
        )
        XCTAssertEqual(collect.collect?.ok, true)
        XCTAssertEqual(collect.collect?.rows.map(\.coin), [.btc])

        let stopped = try await harness.service.control(TipGatewayControlRequest(verb: "stop"))
        XCTAssertEqual(stopped.snapshot?.gateway.running, false)
        let started = try await harness.service.control(TipGatewayControlRequest(verb: "start"))
        XCTAssertEqual(started.snapshot?.gateway.running, true)
        let restarted = try await harness.service.control(TipGatewayControlRequest(verb: "restart"))
        XCTAssertEqual(restarted.snapshot?.gateway.running, true)
        let stopCount = await harness.orchestrator.stopCount
        let startCount = await harness.orchestrator.startCount
        let restartCount = await harness.orchestrator.restartCount
        XCTAssertEqual(stopCount, 1)
        XCTAssertEqual(startCount, 1)
        XCTAssertEqual(restartCount, 1)

        let initialized = try await harness.service.control(
            TipGatewayControlRequest(verb: "initialize", coins: ["LTC"])
        )
        XCTAssertTrue(initialized.ok)
        XCTAssertEqual(initialized.snapshot?.coins.filter(\.enabled).map(\.coin), [.ltc])
        let initializeCalls = await harness.orchestrator.initializeCoins
        XCTAssertEqual(initializeCalls.last, [.ltc])

        let invalidVerb = await expectTipFailure {
            _ = try await harness.service.control(TipGatewayControlRequest(verb: "bogus"))
        }
        guard case .invalid = invalidVerb else { return XCTFail("unknown verb must be invalid") }
        let missingCoins = await expectTipFailure {
            _ = try await harness.service.control(TipGatewayControlRequest(verb: "set_coins", coins: []))
        }
        guard case .invalid = missingCoins else { return XCTFail("empty coins must be invalid") }
        let missingWallets = await expectTipFailure {
            _ = try await harness.service.control(TipGatewayControlRequest(verb: "configure_wallets"))
        }
        guard case .invalid = missingWallets else { return XCTFail("missing wallets must be invalid") }
        let missingAmount = await expectTipFailure {
            _ = try await harness.service.control(TipGatewayControlRequest(verb: "create_order"))
        }
        guard case .invalid = missingAmount else { return XCTFail("missing amount must be invalid") }
        _ = now
    }

    func testOneClickSetupRunsSilentlyWithProgressGuidanceAndDeduplicates() async throws {
        let gate = TipPrepareGate()
        let harness = try await makeHarness(bootstrapped: false, scan: TipRuntimeFixture.scan(selected: nil))
        await harness.orchestrator.setPrepareGate(gate)
        let control = try await harness.service.control(TipGatewayControlRequest(verb: "one_click_enable"))
        XCTAssertTrue(control.ok)
        XCTAssertEqual(control.verb, "one_click_enable")
        let started = try XCTUnwrap(control.snapshot?.setup)
        XCTAssertTrue(started.active)
        XCTAssertEqual(started.phase, .preparing)
        XCTAssertEqual(started.step, 1)
        XCTAssertEqual(started.totalSteps, 3)
        XCTAssertTrue(started.requiresAdminAuthorization)
        XCTAssertTrue(started.detail.contains("正在准备安全收款环境"))
        XCTAssertFalse(started.detail.contains("docker"))
        XCTAssertFalse(started.detail.contains("orbstack"))
        let controlJSON = String(data: try TipJSON.encode(control), encoding: .utf8) ?? ""
        XCTAssertFalse(controlJSON.contains(harness.token))
        let entered = await waitUntil { gate.didEnter }
        XCTAssertTrue(entered)
        let firstPrepareCount = await harness.orchestrator.prepareCount
        XCTAssertEqual(firstPrepareCount, 1)

        let repeated = try await harness.service.control(TipGatewayControlRequest(verb: "quick_start"))
        XCTAssertEqual(repeated.snapshot?.setup?.phase, .preparing)
        XCTAssertEqual(repeated.snapshot?.setup?.step, 1)
        let repeatedPrepareCount = await harness.orchestrator.prepareCount
        XCTAssertEqual(repeatedPrepareCount, 1, "a second click while active must not start another pipeline")
        let repeatedInitialize = await harness.orchestrator.initializeCoins
        XCTAssertTrue(repeatedInitialize.isEmpty)
        let startingJSON = String(data: try TipJSON.encode(repeated), encoding: .utf8) ?? ""
        XCTAssertFalse(startingJSON.contains(harness.token))

        gate.release()
        let ready = await waitUntil {
            let current = await harness.service.snapshot()
            return current.setup?.phase == .ready
        }
        XCTAssertTrue(ready)
        let snap = await harness.service.snapshot(now: harness.startedAt)
        let setup = try XCTUnwrap(snap.setup)
        XCTAssertFalse(setup.active)
        XCTAssertEqual(setup.phase, .ready)
        XCTAssertEqual(setup.step, 3)
        XCTAssertFalse(setup.requiresAdminAuthorization)
        XCTAssertTrue(setup.detail.contains("安全收款环境已就绪"))
        XCTAssertTrue(snap.gateway.initialized)
        XCTAssertTrue(snap.gateway.running)
        let initializedCoins = await harness.orchestrator.initializeCoins
        XCTAssertEqual(initializedCoins, [TipCoin.allCases])
        let prepareAfter = await harness.orchestrator.prepareCount
        XCTAssertEqual(prepareAfter, 1)
        XCTAssertEqual(snap.coins.filter(\.enabled).map(\.coin), TipCoin.allCases)
        let readyJSON = String(data: try TipJSON.encode(snap), encoding: .utf8) ?? ""
        XCTAssertFalse(readyJSON.contains(harness.token))
        let configText = try String(contentsOf: harness.paths.configFile, encoding: .utf8)
        XCTAssertFalse(configText.contains(harness.token))
        XCTAssertEqual(try permissions(at: harness.paths.configFile) & 0o777, 0o600)
    }

    func testOneClickSetupOmitsAdminGuidanceWhenRuntimeIsReady() async throws {
        let harness = try await makeHarness(
            bootstrapped: false, scan: TipRuntimeFixture.scan(selected: .orbStack)
        )
        let control = try await harness.service.control(TipGatewayControlRequest(verb: "one_click"))
        XCTAssertTrue(control.ok)
        XCTAssertEqual(control.verb, "one_click")
        XCTAssertEqual(control.snapshot?.setup?.requiresAdminAuthorization, false)
        let ready = await waitUntil {
            let current = await harness.service.snapshot()
            return current.setup?.phase == .ready
        }
        XCTAssertTrue(ready)
        let snap = await harness.service.snapshot(now: harness.startedAt)
        XCTAssertEqual(snap.setup?.phase, .ready)
        XCTAssertEqual(snap.setup?.requiresAdminAuthorization, false)
        XCTAssertTrue(snap.gateway.initialized)
        XCTAssertTrue(snap.gateway.running)
        let prepareCount = await harness.orchestrator.prepareCount
        XCTAssertEqual(prepareCount, 1)
        let initializedCoins = await harness.orchestrator.initializeCoins
        XCTAssertEqual(initializedCoins, [TipCoin.allCases])
    }

    func testOneClickSetupReportsFriendlyFailureWithoutRawDetailAndCanRetry() async throws {
        let gate = TipPrepareGate()
        let harness = try await makeHarness(
            bootstrapped: false, scan: TipRuntimeFixture.scan(selected: .dockerDesktop)
        )
        await harness.orchestrator.setPrepareGate(gate)
        await harness.orchestrator.setPrepareError(.unavailable(
            "安全收款环境暂时未能安装，请检查网络后重试 / the secure payment environment could not be installed. Please check your connection and try again."
        ))
        let started = try await harness.service.control(TipGatewayControlRequest(verb: "one_click_enable"))
        XCTAssertEqual(started.snapshot?.setup?.phase, .preparing)
        XCTAssertEqual(started.snapshot?.setup?.requiresAdminAuthorization, false)
        let entered = await waitUntil { gate.didEnter }
        XCTAssertTrue(entered)
        gate.release()
        let failed = await waitUntil {
            let current = await harness.service.snapshot()
            return current.setup?.phase == .failed
        }
        XCTAssertTrue(failed)
        let failedSnap = await harness.service.snapshot(now: harness.startedAt)
        let failedSetup = try XCTUnwrap(failedSnap.setup)
        XCTAssertFalse(failedSetup.active)
        XCTAssertEqual(failedSetup.phase, .failed)
        XCTAssertEqual(failedSetup.step, 1)
        XCTAssertFalse(failedSetup.requiresAdminAuthorization)
        XCTAssertTrue(failedSetup.detail.contains("安全收款环境暂时未能安装"))
        XCTAssertFalse(failedSetup.detail.contains("raw"))
        XCTAssertFalse(failedSetup.detail.contains("stderr"))
        XCTAssertFalse(failedSnap.gateway.initialized)
        XCTAssertFalse(failedSnap.gateway.running)
        let failedInitializes = await harness.orchestrator.initializeCoins
        XCTAssertTrue(failedInitializes.isEmpty)
        let failedJSON = String(data: try TipJSON.encode(failedSnap), encoding: .utf8) ?? ""
        XCTAssertFalse(failedJSON.contains(harness.token))

        let retryGate = TipPrepareGate()
        await harness.orchestrator.setPrepareGate(retryGate)
        await harness.orchestrator.setPrepareError(nil)
        let retried = try await harness.service.control(TipGatewayControlRequest(verb: "quick_start"))
        XCTAssertTrue(retried.ok)
        XCTAssertTrue(retried.snapshot?.setup?.active == true)
        let retryEntered = await waitUntil { retryGate.didEnter }
        XCTAssertTrue(retryEntered)
        retryGate.release()
        let ready = await waitUntil {
            let current = await harness.service.snapshot()
            return current.setup?.phase == .ready
        }
        XCTAssertTrue(ready)
        let readySnap = await harness.service.snapshot(now: harness.startedAt)
        XCTAssertEqual(readySnap.setup?.phase, .ready)
        XCTAssertTrue(readySnap.gateway.initialized)
        XCTAssertTrue(readySnap.gateway.running)
        let prepareCount = await harness.orchestrator.prepareCount
        XCTAssertEqual(prepareCount, 2)
        let initializedCoins = await harness.orchestrator.initializeCoins
        XCTAssertEqual(initializedCoins, [TipCoin.allCases])
    }

    func testSaveAndStartValidatesForcesAutoCollectAndPersistsConsumerWallets() async throws {
        let harness = try await makeHarness(coins: [])
        let trcAddress = TipTestAddress.make(for: .usdtTRC20, seed: "save-start-trc")
        let btcAddress = TipTestAddress.make(for: .btc, seed: "save-start-btc")
        let ltcAddress = TipTestAddress.make(for: .ltc, seed: "save-start-ltc")
        let polygonAddress = TipTestAddress.make(for: .usdtPolygon, seed: "save-start-poly")

        let empty = await expectTipFailure { _ = try await harness.service.saveAndStart([]) }
        guard case .invalid = empty else { return XCTFail("empty wallet selection must be invalid") }
        let unknownCoin = await expectTipFailure {
            _ = try await harness.service.saveAndStart([
                TipWalletInput(coin: "DOGE", address: btcAddress, limit: "")
            ])
        }
        guard case .invalid = unknownCoin else { return XCTFail("unknown coin must be invalid") }
        let duplicate = await expectTipFailure {
            _ = try await harness.service.saveAndStart([
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: ""),
                TipWalletInput(coin: "USDT-TRC20", address: trcAddress, limit: "")
            ])
        }
        guard case .invalid = duplicate else { return XCTFail("duplicate coin must be invalid") }
        let badAddress = await expectTipFailure {
            _ = try await harness.service.saveAndStart([
                TipWalletInput(coin: "USDT-TRC20", address: btcAddress, limit: "")
            ])
        }
        guard case .invalid = badAddress else { return XCTFail("wrong-network address must be invalid") }
        let badLimit = await expectTipFailure {
            _ = try await harness.service.saveAndStart([
                TipWalletInput(coin: "BTC", address: btcAddress, limit: "-1")
            ])
        }
        guard case .invalid = badLimit else { return XCTFail("invalid limit must be invalid") }
        XCTAssertEqual(harness.world.requestCount, 0, "validation failures must not reach the engine")
        let reconcilesBefore = await harness.orchestrator.reconciledCoins
        XCTAssertTrue(reconcilesBefore.isEmpty)

        let config = try await harness.service.saveAndStart([
            TipWalletInput(coin: "BTC", address: btcAddress, limit: "", autoCollect: false),
            TipWalletInput(coin: "USDT-TRC20", address: "  \(trcAddress)  ", limit: "", autoCollect: false)
        ])
        XCTAssertTrue(config.configured)
        XCTAssertTrue(config.coins.allSatisfy(\.autoCollect))
        XCTAssertEqual(config.enabledCoins, [.usdtTRC20, .btc])
        let trc = try XCTUnwrap(config.config(for: .usdtTRC20))
        let btc = try XCTUnwrap(config.config(for: .btc))
        XCTAssertTrue(trc.enabled)
        XCTAssertEqual(trc.address, trcAddress)
        XCTAssertEqual(trc.limit, "100")
        XCTAssertTrue(trc.autoCollect)
        XCTAssertTrue(trc.isConfigured)
        XCTAssertTrue(btc.enabled)
        XCTAssertEqual(btc.address, btcAddress)
        XCTAssertEqual(btc.limit, "0.01")
        XCTAssertTrue(btc.autoCollect)
        XCTAssertTrue(btc.isConfigured)
        XCTAssertFalse(config.config(for: .ltc)?.enabled ?? true)
        XCTAssertFalse(config.config(for: .usdtPolygon)?.enabled ?? true)

        let syncRequests = harness.world.recordedRequests.filter { $0.url.path == "/api/wallets/sync" }
        XCTAssertEqual(syncRequests.count, 2)
        for request in syncRequests {
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(harness.token)")
            let body = try XCTUnwrap(
                (try? JSONSerialization.jsonObject(with: try XCTUnwrap(request.body))) as? [String: Any]
            )
            XCTAssertEqual(body["autoCollect"] as? Bool, true, "autoCollect must be forced on")
            if body["coin"] as? String == "USDT-TRC20" {
                XCTAssertEqual(body["address"] as? String, trcAddress)
                XCTAssertEqual(body["limit"] as? String, "100")
            } else {
                XCTAssertEqual(body["coin"] as? String, "BTC")
                XCTAssertEqual(body["address"] as? String, btcAddress)
                XCTAssertEqual(body["limit"] as? String, "0.01")
            }
        }
        let reconciles = await harness.orchestrator.reconciledCoins
        XCTAssertEqual(reconciles, [[.usdtTRC20, .btc]])
        let configText = try String(contentsOf: harness.paths.configFile, encoding: .utf8)
        XCTAssertFalse(configText.contains(harness.token))
        XCTAssertEqual(try permissions(at: harness.paths.configFile) & 0o777, 0o600)

        let snapshot = await harness.service.snapshot(now: harness.startedAt)
        XCTAssertEqual(snapshot.coins.filter(\.enabled).map(\.coin), [.usdtTRC20, .btc])
        XCTAssertTrue(snapshot.coins.filter(\.enabled).allSatisfy(\.isConfigured))
        XCTAssertTrue(snapshot.coins.allSatisfy(\.autoCollect))
        XCTAssertEqual(snapshot.coins.first { $0.coin == .btc }?.limit, "0.01")

        let narrowed = try await harness.service.saveAndStart([
            TipWalletInput(coin: "LTC", address: ltcAddress, limit: "2", autoCollect: true)
        ])
        XCTAssertEqual(narrowed.enabledCoins, [.ltc])
        XCTAssertEqual(narrowed.config(for: .ltc)?.limit, "2")
        XCTAssertFalse(narrowed.config(for: .btc)?.enabled ?? true)
        let reconcilesAfterNarrow = await harness.orchestrator.reconciledCoins
        XCTAssertEqual(reconcilesAfterNarrow, [[.usdtTRC20, .btc], [.ltc]])

        let polygonConfig = try await harness.service.saveAndStart([
            TipWalletInput(coin: "USDT-POLYGON", address: polygonAddress, limit: "")
        ])
        XCTAssertEqual(polygonConfig.enabledCoins, [.usdtPolygon])
        XCTAssertEqual(polygonConfig.config(for: .usdtPolygon)?.limit, "100")
        XCTAssertFalse(polygonConfig.config(for: .ltc)?.enabled ?? true)
    }

    func testSaveAndStartControlVerbUsesPlainResponsesAndRefusesBeforeActivation() async throws {
        let harness = try await makeHarness(coins: [])
        let ltcAddress = TipTestAddress.make(for: .ltc, seed: "control-consumer-ltc")
        let polygonAddress = TipTestAddress.make(for: .usdtPolygon, seed: "control-consumer-poly")

        let missing = await expectTipFailure {
            _ = try await harness.service.control(TipGatewayControlRequest(verb: "save_and_start"))
        }
        guard case .invalid(let missingMessage) = missing else {
            return XCTFail("missing wallets must be invalid")
        }
        XCTAssertTrue(missingMessage.contains("请至少选择一种收款币种"))
        XCTAssertEqual(harness.world.requestCount, 0)
        let reconcilesBefore = await harness.orchestrator.reconciledCoins
        XCTAssertTrue(reconcilesBefore.isEmpty)

        let alias = try await harness.service.control(TipGatewayControlRequest(
            verb: "save_wallets_and_start",
            wallets: [TipWalletInput(coin: "LTC", address: ltcAddress, limit: "", autoCollect: false)]
        ))
        XCTAssertTrue(alias.ok)
        XCTAssertTrue(alias.detail.contains("收款钱包已保存"))
        XCTAssertEqual(alias.snapshot?.coins.filter(\.enabled).map(\.coin), [.ltc])
        XCTAssertEqual(alias.snapshot?.coins.first { $0.coin == .ltc }?.limit, "1")
        XCTAssertEqual(alias.snapshot?.coins.first { $0.coin == .ltc }?.autoCollect, true)
        let firstReconciles = await harness.orchestrator.reconciledCoins
        XCTAssertEqual(firstReconciles, [[.ltc]])
        let ltcSync = harness.world.recordedRequests.last { $0.url.path == "/api/wallets/sync" }
        let ltcBody = try XCTUnwrap(
            (try? JSONSerialization.jsonObject(with: try XCTUnwrap(ltcSync?.body))) as? [String: Any]
        )
        XCTAssertEqual(ltcBody["limit"] as? String, "1")
        XCTAssertEqual(ltcBody["autoCollect"] as? Bool, true)

        let primary = try await harness.service.control(TipGatewayControlRequest(
            verb: "save_and_start",
            wallets: [TipWalletInput(coin: "USDT-POLYGON", address: polygonAddress, limit: "", autoCollect: false)]
        ))
        XCTAssertTrue(primary.ok)
        XCTAssertTrue(primary.detail.contains("收款钱包已保存"))
        XCTAssertEqual(primary.snapshot?.coins.filter(\.enabled).map(\.coin), [.usdtPolygon])
        XCTAssertEqual(primary.snapshot?.coins.first { $0.coin == .usdtPolygon }?.limit, "100")
        XCTAssertFalse(primary.snapshot?.coins.first { $0.coin == .ltc }?.enabled ?? true)
        let secondReconciles = await harness.orchestrator.reconciledCoins
        XCTAssertEqual(secondReconciles, [[.ltc], [.usdtPolygon]])
        let aliasJSON = String(data: try TipJSON.encode(alias), encoding: .utf8) ?? ""
        XCTAssertFalse(aliasJSON.contains(harness.token))

        let fresh = try await makeHarness(
            bootstrapped: false, scan: TipRuntimeFixture.scan(selected: .dockerDesktop)
        )
        let refused = await expectTipFailure {
            _ = try await fresh.service.saveAndStart([
                TipWalletInput(coin: "LTC", address: ltcAddress, limit: "")
            ])
        }
        guard case .refused(let refusedMessage) = refused else {
            return XCTFail("wallet save before activation must be refused")
        }
        XCTAssertTrue(refusedMessage.contains("请先完成第 1 步"))
        XCTAssertEqual(fresh.world.requestCount, 0)
        let freshReconciles = await fresh.orchestrator.reconciledCoins
        XCTAssertTrue(freshReconciles.isEmpty)
    }

    // MARK: Poller

    func testPendingNotifierSleepsWakesAndHonoursCancellation() async throws {
        XCTAssertEqual(TipGatewayPoller.defaultIntervalSeconds, 12)
        XCTAssertTrue((10...15).contains(TipGatewayPoller.defaultIntervalSeconds))
        let notifier = TipPendingNotifier()

        let flag = TipIdleFlag()
        let generation = notifier.currentGeneration
        let sleeper = Task {
            await notifier.wait(since: generation)
            await flag.set(true)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        let beforeNotify = await flag.value
        XCTAssertFalse(beforeNotify, "wait must stay suspended until a notification arrives")
        notifier.notify()
        await sleeper.value
        let afterNotify = await flag.value
        XCTAssertTrue(afterNotify)
        XCTAssertGreaterThan(notifier.currentGeneration, generation)

        let alreadyMoved = notifier.currentGeneration
        let immediate = TipIdleFlag()
        let immediateTask = Task {
            await notifier.wait(since: alreadyMoved &- 1)
            await immediate.set(true)
        }
        await immediateTask.value
        let immediateValue = await immediate.value
        XCTAssertTrue(immediateValue, "wait must return immediately when the generation already moved")

        let cancelGeneration = notifier.currentGeneration
        let waiting = Task {
            await notifier.wait(since: cancelGeneration)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        waiting.cancel()
        await waiting.value
    }

    func testPollerSleepsWhenIdleWakesOnPendingOrderAndSettlesOverSMP() async throws {
        let harness = try await makeHarness(coins: [.usdtPolygon])
        let now = harness.startedAt
        let service = harness.service
        let poller = TipGatewayPoller(
            service: service, intervalSeconds: 0.05, clock: { now }
        )
        let task = Task { await poller.run() }
        defer { task.cancel() }
        try await Task.sleep(nanoseconds: 80_000_000)
        let idleRequests = harness.world.requestCount
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(harness.world.requestCount, idleRequests, "idle poller must not call the engine")

        let order = try await service.createOrder(
            TipOrderRequest(amount: "1.5", expiresInSeconds: 300, coins: ["USDT-POLYGON"]),
            payer: "payer-key", originServiceID: "smp-origin", originCommandID: "cmd-poller",
            now: now
        )
        let quote = try XCTUnwrap(order.quotes.first)
        let polled = await waitUntil(timeout: 2) {
            harness.world.recordedRequests.contains {
                $0.method == "GET" && $0.url.path == "/api/invoices/\(quote.engineInvoiceID)"
            }
        }
        XCTAssertTrue(polled, "a pending order must wake the poller and query the engine")

        harness.world.setInvoiceState(engineInvoiceID: quote.engineInvoiceID, status: .paid, amountPaid: "1.5")
        let settled = await waitUntil(timeout: 2) {
            let current = try? await service.order(id: order.id)
            let delivered = await harness.delivery.count
            return current?.status == .paid && delivered == 1
        }
        XCTAssertTrue(settled, "the poller must settle a strict PAID invoice and deliver the receipt")

        let requestsAfterSettle = await waitUntil(timeout: 1) {
            let receipts = await harness.delivery.notices
            let current = try? await service.order(id: order.id)
            return receipts.count == 1 && current?.deliveryStatus == .delivered
        }
        XCTAssertTrue(requestsAfterSettle)
        try await Task.sleep(nanoseconds: 80_000_000)
        let settledRequests = harness.world.requestCount
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(harness.world.requestCount, settledRequests, "poller must go back to sleep once nothing is pending")

        let deliveredNotices = await harness.delivery.notices
        let notice = try XCTUnwrap(deliveredNotices.first)
        XCTAssertEqual(notice.order.id, order.id)
        XCTAssertEqual(notice.order.originServiceID, "smp-origin")
        XCTAssertEqual(notice.order.originCommandID, "cmd-poller")
        XCTAssertTrue(notice.receipt.verifies)
        let maybeFinalOrder = try await service.order(id: order.id)
        let finalOrder = try XCTUnwrap(maybeFinalOrder)
        XCTAssertEqual(finalOrder.status, .paid)
        XCTAssertEqual(finalOrder.deliveryStatus, .delivered)
        XCTAssertEqual(finalOrder.receipt?.receiptID, notice.receipt.receiptID)

        task.cancel()
        await task.value
    }

    // MARK: White-label

    func testWhiteLabelZeroLeakAcrossSourcesConsoleTranslationsAndRuntimeSurfaces() async throws {
        let forbidden = forbiddenBrand.lowercased()
        let detector: (String) -> Bool = { $0.lowercased().contains(forbidden) }
        XCTAssertTrue(detector("prefix " + forbiddenBrand + " suffix"), "scanner control must fire on a planted token")
        XCTAssertTrue(detector("XX" + forbidden.uppercased() + "YY"), "scanner is case-insensitive")
        XCTAssertFalse(detector(TipGatewayBrand.displayName))
        XCTAssertFalse(detector(TipGatewayBrand.cardLabel))

        let root = repoRoot()
        let sources = root.appendingPathComponent("Sources", isDirectory: true)
        var scanned = 0
        if let enumerator = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                guard url.pathExtension == "swift" else { continue }
                let text = try String(contentsOf: url, encoding: .utf8)
                scanned += 1
                XCTAssertFalse(detector(text), "\(url.path) carries the forbidden third-party brand")
            }
        }
        XCTAssertGreaterThan(scanned, 50, "source scan found only \(scanned) Swift files")
        for relative in ["README.md", ".github/workflows/ci.yml"] {
            let url = root.appendingPathComponent(relative)
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(detector(text), "\(relative) carries the forbidden third-party brand")
        }

        let page = WEBConsoleHTML.document
        XCTAssertFalse(detector(page), "served console page carries the forbidden third-party brand")
        XCTAssertTrue(page.contains("Tip payments"))
        let baseRows = englishRows(in: page)
        let tipBaseKeys = baseRows.keys.filter { $0.hasPrefix("tip") }
        XCTAssertGreaterThanOrEqual(tipBaseKeys.count, 85, "the tipping i18n table shrank to \(tipBaseKeys.count) keys")
        let catalogs: [(name: String, rows: [ConsoleTranslations.Row])] = [
            ("pt-BR", ConsoleTranslations.portugueseRows),
            ("ko", ConsoleTranslations.koreanRows),
            ("ar", ConsoleTranslations.arabicRows)
        ]
        for catalog in catalogs {
            let values = Dictionary(catalog.rows.map { ($0.key, $0.text) }, uniquingKeysWith: { first, _ in first })
            for key in tipBaseKeys {
                let text = values[key]
                XCTAssertNotNil(text, "\(catalog.name) is missing \(key)")
                if let text {
                    XCTAssertFalse(detector(text), "\(catalog.name).\(key) leaks the forbidden brand")
                    XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }

        XCTAssertFalse(detector(TipGatewayCompose.render(port: 40_000, enabledCoins: TipCoin.allCases)))
        let harness = try await makeHarness(coins: [.usdtTRC20, .usdtPolygon, .ltc, .btc])
        let snapshot = await harness.service.snapshot(now: harness.startedAt)
        let snapshotJSON = String(data: try TipJSON.encode(snapshot), encoding: .utf8) ?? ""
        XCTAssertFalse(detector(snapshotJSON))
        let order = try await harness.service.createOrder(
            TipOrderRequest(amount: "1.25", memo: "white label", expiresInSeconds: 300),
            originServiceID: "tipping", now: harness.startedAt
        )
        let surfaces: [String] = [
            TipGatewayBrand.displayName,
            TipGatewayBrand.cardLabel,
            TipGatewayBrand.shortName,
            TipGatewayText.invoiceBody(order: order),
            TipGatewayText.statusBody(order: order),
            order.card.displayName,
            String(data: try TipJSON.encode(order.card), encoding: .utf8) ?? "",
            String(data: try TipJSON.encode(order), encoding: .utf8) ?? "",
            String(data: try TipJSON.encode(await harness.service.selfCheck(now: harness.startedAt)), encoding: .utf8) ?? "",
            String(data: try TipJSON.encode(TipRuntimeFixture.scan(selected: .orbStack)), encoding: .utf8) ?? ""
        ]
        for (index, text) in surfaces.enumerated() {
            XCTAssertFalse(detector(text), "runtime surface \(index) leaks the forbidden brand")
        }
        let control = try await harness.service.control(TipGatewayControlRequest(verb: "status"))
        let controlJSON = String(data: try TipJSON.encode(control), encoding: .utf8) ?? ""
        XCTAssertFalse(detector(controlJSON))
        XCTAssertFalse(controlJSON.contains(harness.token))
        for text in [TipGatewayText.invoiceBody(order: order), TipGatewayText.statusBody(order: order)] {
            XCTAssertFalse(text.contains(harness.token))
            XCTAssertTrue(text.contains(TipGatewayBrand.displayName))
        }
    }

    // MARK: Console routes and wizard

    func testConsoleTippingRoutesEnforceAuthMethodDisciplineAndTypedErrors() async throws {
        let snapshot = consoleSnapshot()
        try await withTippingServer(port: 19_293, snapshot: snapshot) { facade, token, port in
            let anonymousRead = try TipProbe.http(
                port: port, method: "GET", path: ConsoleRoute.tippingSnapshot, token: nil
            )
            XCTAssertEqual(anonymousRead.status, 401)
            let anonymousWrite = try TipProbe.http(
                port: port, method: "POST", path: ConsoleRoute.tippingControl, token: nil,
                json: ["verb": "status"]
            )
            XCTAssertEqual(anonymousWrite.status, 401)

            let read = try TipProbe.http(
                port: port, method: "GET", path: ConsoleRoute.tippingSnapshot, token: token
            )
            XCTAssertEqual(read.status, 200)
            XCTAssertTrue(read.headers["content-type"]?.contains("application/json") == true)
            let body = try TipProbe.json(read)
            XCTAssertEqual(body["available"] as? Bool, true)
            XCTAssertEqual(body["displayName"] as? String, TipGatewayBrand.displayName)
            let selfCheck = body["selfCheck"] as? [String: Any]
            XCTAssertEqual(selfCheck?["credentialMasked"] as? String, TipCredentialMask.masked)
            XCTAssertEqual(selfCheck?["ok"] as? Bool, true)
            let stats = body["stats"] as? [String: Any]
            XCTAssertEqual(stats?["totalPaidOrders"] as? Int, 2)
            XCTAssertEqual(stats?["pendingOrders"] as? Int, 1)
            let recent = body["recent"] as? [[String: Any]]
            XCTAssertEqual(recent?.first?["orderID"] as? String, "tip-demo")
            XCTAssertEqual(recent?.first?["deliveryStatus"] as? String, "DELIVERED")

            let wrongReadMethod = try TipProbe.http(
                port: port, method: "POST", path: ConsoleRoute.tippingSnapshot, token: token,
                json: ["verb": "status"]
            )
            XCTAssertEqual(wrongReadMethod.status, 405)
            XCTAssertEqual(wrongReadMethod.headers["allow"], "GET, HEAD")
            let wrongWriteMethod = try TipProbe.http(
                port: port, method: "GET", path: ConsoleRoute.tippingControl, token: token
            )
            XCTAssertEqual(wrongWriteMethod.status, 405)
            XCTAssertEqual(wrongWriteMethod.headers["allow"], "POST")

            let decodedBeforeFacade = await facade.controlCalls.count
            let missingVerb = try TipProbe.http(
                port: port, method: "POST", path: ConsoleRoute.tippingControl, token: token,
                json: ["verb": "   "]
            )
            XCTAssertEqual(missingVerb.status, 400)
            let emptyBody = try TipProbe.http(
                port: port, method: "POST", path: ConsoleRoute.tippingControl, token: token,
                json: [:]
            )
            XCTAssertEqual(emptyBody.status, 400)
            let afterRejected = await facade.controlCalls.count
            XCTAssertEqual(afterRejected, decodedBeforeFacade, "invalid control requests must not reach the facade")

            let ok = try TipProbe.http(
                port: port, method: "POST", path: ConsoleRoute.tippingControl, token: token,
                json: ["verb": "self_check"]
            )
            XCTAssertEqual(ok.status, 200)
            let report = try TipProbe.json(ok)
            XCTAssertEqual(report["ok"] as? Bool, true)
            XCTAssertEqual(report["verb"] as? String, "self_check")
            let calls = await facade.controlCalls
            XCTAssertEqual(calls.last?.verb, "self_check")

            let failures: [(verb: String, status: Int, needle: String)] = [
                ("fail_invalid", 400, "stub invalid"),
                ("fail_refused", 403, "stub refused"),
                ("fail_conflict", 409, "stub conflict"),
                ("fail_unavailable", 503, "stub unavailable"),
                ("fail_notfound", 404, "stub missing"),
                ("fail_failed", 500, "stub failed")
            ]
            for entry in failures {
                let reply = try TipProbe.http(
                    port: port, method: "POST", path: ConsoleRoute.tippingControl, token: token,
                    json: ["verb": entry.verb]
                )
                XCTAssertEqual(reply.status, entry.status, entry.verb)
                let errorBody = try TipProbe.json(reply)
                let message = errorBody["error"] as? String ?? ""
                XCTAssertTrue(message.contains(entry.needle), "\(entry.verb) lost typed detail: \(message)")
            }
        }
    }

    func testConsoleTipCompletionFormsCarryAllWizardStepsAndHandlers() {
        let page = WEBConsoleHTML.document
        for id in [
            "tip-badge", "tip-warning", "tip-quick-start", "tip-progress", "tip-progress-bar",
            "tip-stages", "tip-admin-box", "tip-wallet-step", "tip-locked-note", "tip-coins",
            "tip-wallets", "tip-save-wallets", "tip-wallet-note", "tip-advanced", "tip-limits",
            "tip-pause", "tip-resume", "tip-restart", "tip-self-check", "tip-checks",
            "tip-stats", "tip-collect", "tip-poll", "tip-collect-note", "tip-recent"
        ] {
            XCTAssertTrue(page.contains("id=\"\(id)\""), "missing tipping element id=\(id)")
        }
        for handler in [
            "PPX.tipQuickStart()", "PPX.tipLifecycle('start')", "PPX.tipLifecycle('stop')",
            "PPX.tipLifecycle('restart')", "PPX.tipSaveWallets()", "PPX.tipSelfCheck()",
            "PPX.tipCollect()", "PPX.tipPoll()", "PPX.tippingRefresh(true)"
        ] {
            XCTAssertTrue(page.contains("data-ppx-click=\"\(handler)\""), "missing handler \(handler)")
        }
        for key in [
            "tipTitle", "tipDesc", "tipPrivacyNote", "tipStep1Title", "tipStep1Help",
            "tipQuickStart", "tipAdminPromptTitle", "tipAdminPrompt", "tipAdminWaiting",
            "tipStep2Title", "tipStep2Help", "tipStep2Locked", "tipStep2Available",
            "tipCoinsLabel", "tipAutoCollectNote", "tipSaveAndStart", "tipAdvanced",
            "tipDefaultLimitNote", "tipLimitLabel", "tipAdvancedService", "tipPause",
            "tipResume", "tipRestart", "tipSelfCheck", "tipRefresh", "tipDashboardTitle",
            "tipRecentTitle", "tipCollect", "tipPoll"
        ] {
            XCTAssertTrue(page.contains("data-i18n=\"\(key)\""), "missing i18n hook \(key)")
        }
        for key in ["tipColTime", "tipColCoin", "tipColAmount", "tipColStatus", "tipColDelivery"] {
            XCTAssertTrue(page.contains("t(\"\(key)\")"), "missing recent-list column key \(key)")
        }
        XCTAssertTrue(page.contains("function tipQuickStart()"))
        XCTAssertTrue(page.contains("function tipSaveWallets()"))
        XCTAssertTrue(page.contains("function tipSelfCheck()"))
        XCTAssertTrue(page.contains("function tipCollect()"))
        XCTAssertTrue(page.contains("function tipPoll()"))
        XCTAssertTrue(page.contains("function tipFriendlyErrorKey(error)"))
        XCTAssertTrue(page.contains("function tipShowCollect(report)"))
        XCTAssertTrue(page.contains("tipQuickStart: tipQuickStart"))
        XCTAssertTrue(page.contains("tipSaveWallets: tipSaveWallets"))
        XCTAssertTrue(page.contains("tippingRefresh: tippingRefresh"))
        XCTAssertTrue(page.contains("tippingSnapshot: \"/api/tipping\""))
        XCTAssertTrue(page.contains("tippingControl: \"/api/tipping/control\""))
        XCTAssertTrue(page.contains("api(ROUTE.tippingSnapshot, { method: \"GET\" })"))
        XCTAssertTrue(page.contains("api(ROUTE.tippingControl, { method: \"POST\", json: fields })"))
        XCTAssertTrue(page.contains("autoCollect: true"))
        XCTAssertTrue(page.contains("one_click_enable"))
        XCTAssertTrue(page.contains("save_and_start"))
        XCTAssertTrue(page.contains("fetchTipping(true)"))
        XCTAssertTrue(page.contains("renderTippingPanel()"))
        for removed in [
            "id=\"tip-scan\"", "id=\"tip-init\"", "id=\"tip-runtimes\"", "id=\"tip-engine\"",
            "id=\"tip-save-coins\"", "PPX.tipScan()", "PPX.tipInit()", "PPX.tipSaveCoins()",
            "function tipScan()", "function tipInit()", "function tipSaveCoins()",
            "tipScan: tipScan", "tipInit: tipInit", "tipSaveCoins: tipSaveCoins",
            "tipStep3Title", "tipStep4Title"
        ] {
            XCTAssertFalse(page.contains(removed), "legacy technical tipping surface survived: \(removed)")
        }
        let startMarker = "/* ----------------------------------------------- tip payments wizard */"
        let endMarker = "function tippingRefresh(force) { return fetchTipping(force !== false); }"
        guard let start = page.range(of: startMarker),
              let end = page.range(of: endMarker, range: start.lowerBound..<page.endIndex) else {
            return XCTFail("tipping wizard script region is missing")
        }
        let tipJS = String(page[start.lowerBound..<end.upperBound])
        for raw in ["report.detail", "error.message", "setup.detail", "selfCheck.detail",
                    "runtimeScan", "TIP_GATEWAY", "fail("] {
            XCTAssertFalse(tipJS.contains(raw), "tipping script may surface raw technical detail: \(raw)")
        }
        for jargon in ["docker", "orbstack", "colima", "homebrew", "127.0.0.1", "8080", "container",
                       "runtime", "loopback", "credential", "token", "port", "compose"] {
            let pattern = "\\b" + jargon + "\\b"
            let range = NSRange(tipJS.startIndex..., in: tipJS)
            let hit = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
                .firstMatch(in: tipJS, range: range)
            XCTAssertNil(hit, "tipping script copy leaks technical jargon: \(jargon)")
        }
    }

    // MARK: SMP parser, localization, app wiring

    func testSMPTippingCommandParsingAndAppCompositionWiring() throws {
        XCTAssertTrue(NodeWire.isKnownService(TippingCommand.serviceID))
        XCTAssertFalse(NodeWire.isKnownService("bogus"))
        let payload = "{\"amount\":\"2.5\",\"memo\":\"coffee\"}"
        let text = "::popopx_sys::NODE_CMD::tipping::tip::\(payload)"
        let command = NodeWire.parseCommand(text, senderPublicKey: "phone-key", authenticated: true)
        XCTAssertEqual(command?.serviceId, "tipping")
        XCTAssertEqual(command?.action, "tip")
        XCTAssertEqual(command?.payload, payload)
        XCTAssertEqual(command?.authenticated, true)
        XCTAssertEqual(command?.senderPublicKey, "phone-key")
        let decoded = try JSONDecoder().decode(TipOrderRequest.self, from: Data((command?.payload ?? "").utf8))
        XCTAssertEqual(decoded.amount, "2.5")
        XCTAssertEqual(decoded.memo, "coffee")
        XCTAssertNotNil(NodeWire.parseCommand(
            "::popopx_sys::NODE_CMD::tipping::status::{\"orderId\":\"tip-1\"}",
            senderPublicKey: "phone-key", authenticated: true
        ))
        XCTAssertNil(NodeWire.parseCommand(
            "::popopx_sys::NODE_CMD::unknown::tip::{\"amount\":\"1\"}",
            senderPublicKey: "phone-key", authenticated: true
        ))
        XCTAssertTrue(TippingCommand.createActions.contains("tip"))
        XCTAssertTrue(TippingCommand.statusActions.contains("status"))

        XCTAssertEqual(AppPaths.tipGateway.lastPathComponent, "tip-gateway")
        let appURL = repoRoot().appendingPathComponent("Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift")
        let rawSource = try String(contentsOf: appURL, encoding: .utf8)
        let source = strippingSwiftComments(rawSource)
        let requiredSnippets: [(String, String)] = [
            ("configureTipping call", "await configureTipping()"),
            ("configureTipping definition", "private func configureTipping() async"),
            ("keychain credential storage", "TipKeychainCredentialStorage(store: HubSecrets.makeStore())"),
            ("0600 file fallback", "TipFileCredentialStorage(url: paths.credentialFile)"),
            ("orchestrator construction", "TipGatewayOrchestrator("),
            ("engine loopback provider", "await orchestrator.engineEndpoint()?.port"),
            ("engine token provider", "await orchestrator.engineEndpoint()?.token"),
            ("poller start", "TipGatewayPoller(service: service).run()"),
            ("poller property", "private var tipGatewayPoller: Task<Void, Never>?"),
            ("poller cancel", "tipGatewayPoller?.cancel()"),
            ("SMP tipping route", "if command.serviceId == TippingCommand.serviceID"),
            ("SMP create actions", "TippingCommand.createActions.contains(action)"),
            ("SMP status actions", "TippingCommand.statusActions.contains(action)"),
            ("invoice card body", "TipGatewayText.invoiceBody(order: order)"),
            ("status body", "TipGatewayText.statusBody(order: order)"),
            ("settlement body", "TipGatewayText.settlementBody(order: order, receipt: receipt)"),
            ("delivery callback", "deliverTipSettlement(notice)"),
            ("settlement verify guard", "receipt.verifies else { return false }"),
            ("settlement delivery target", "signaling.deliver(result, to: order.originServiceID)"),
            ("settlement card label", "cardLabel: TipGatewayBrand.cardLabel"),
            ("facade snapshot", "public func tippingSnapshot() async -> TipGatewaySnapshot"),
            ("facade control", "public func tippingControl("),
            ("assembled event", "tip payments assembled")
        ]
        for (name, snippet) in requiredSnippets {
            XCTAssertTrue(source.contains(snippet), "app wiring missing \(name): \(snippet)")
        }
    }

    func testTippingLocalizationCoversEveryConsoleCatalog() throws {
        let page = WEBConsoleHTML.document
        let rows = baseRows(in: page)
        let base = rows.mapValues(\.en)
        let tipKeys = Set(base.keys.filter { $0.hasPrefix("tip") })
        XCTAssertGreaterThanOrEqual(tipKeys.count, 85)
        for key in ["tipTitle", "tipDesc", "tipPrivacyNote", "tipStep1Title", "tipStep1Help",
                    "tipQuickStart", "tipStagePreparing", "tipStageActivating", "tipStageReady",
                    "tipAdminPrompt", "tipReadyTitle", "tipStep2Title", "tipSaveAndStart",
                    "tipAdvanced", "tipLimitLabel", "tipDashboardTitle", "tipSelfCheck",
                    "tipCollect", "tipPoll", "tipCollectDone", "tipErrorNetwork",
                    "tipErrorInput", "tipErrorUnexpected", "tipSetupFailed",
                    "tipReadinessReady", "tipOrderPaid", "tipDeliveryDelivered"] {
            XCTAssertTrue(tipKeys.contains(key), "base i18n table lost \(key)")
        }
        XCTAssertEqual(base["tipStep1Title"], "Step 1 · Turn on payments")
        XCTAssertEqual(base["tipStep2Title"], "Step 2 · Set up my receiving wallet")
        XCTAssertEqual(base["tipQuickStart"], "Turn on tip payments")
        XCTAssertEqual(base["tipSaveAndStart"], "Save and start accepting tips")
        XCTAssertEqual(base["tipAdvanced"], "Advanced settings")
        XCTAssertEqual(base["tipCollect"], "Withdraw to my wallet now")
        XCTAssertEqual(base["tipPoll"], "Sync latest payments")
        XCTAssertEqual(base["tipErrorNetwork"], "The network is recovering and will retry automatically")
        XCTAssertTrue(base["tipAdminPrompt"]?.contains("Mac login password") == true)
        XCTAssertFalse(base["tipDesc"]?.contains("127.0.0.1") == true)
        XCTAssertFalse(base["tipStep1Help"]?.contains("64") == true)
        XCTAssertEqual(rows["tipQuickStart"]?.zh, "一键开启打赏收款")
        XCTAssertEqual(rows["tipSaveAndStart"]?.zh, "保存并开始收款")
        XCTAssertEqual(rows["tipCollect"]?.zh, "立即提现到我的钱包")
        XCTAssertTrue(rows["tipAdminPrompt"]?.zh.contains("Mac 开机密码") == true)

        let catalogs: [(name: String, script: ClosedRange<UInt32>, rows: [ConsoleTranslations.Row])] = [
            ("ko", 0xAC00...0xD7AF, ConsoleTranslations.koreanRows),
            ("ar", 0x0600...0x06FF, ConsoleTranslations.arabicRows)
        ]
        for catalog in catalogs {
            let values = Dictionary(catalog.rows.map { ($0.key, $0.text) }, uniquingKeysWith: { first, _ in first })
            for key in tipKeys {
                guard let text = values[key] else {
                    XCTFail("\(catalog.name) missing \(key)")
                    continue
                }
                XCTAssertTrue(text.unicodeScalars.contains { catalog.script.contains($0.value) },
                              "\(catalog.name).\(key) lacks its script: \(text)")
            }
        }
        let portuguese = Dictionary(
            ConsoleTranslations.portugueseRows.map { ($0.key, $0.text) },
            uniquingKeysWith: { first, _ in first }
        )
        XCTAssertEqual(tipKeys.subtracting(portuguese.keys), [])
        let arabic = Dictionary(
            ConsoleTranslations.arabicRows.map { ($0.key, $0.text) },
            uniquingKeysWith: { first, _ in first }
        )
        let korean = Dictionary(
            ConsoleTranslations.koreanRows.map { ($0.key, $0.text) },
            uniquingKeysWith: { first, _ in first }
        )
        let leaked = (Array(portuguese.values) + Array(arabic.values) + Array(korean.values))
            .filter { $0.lowercased().contains(forbiddenBrand.lowercased()) }
        XCTAssertTrue(leaked.isEmpty, "translations leak forbidden brand: \(leaked)")
    }

    func testTippingCopyIsPlainCommercialLanguageAcrossAllLocales() throws {
        let page = WEBConsoleHTML.document
        let base = baseRows(in: page)
        let tipKeys = base.keys.filter { $0.hasPrefix("tip") }.sorted()
        XCTAssertGreaterThanOrEqual(tipKeys.count, 85)
        var values: [(label: String, text: String)] = []
        for key in tipKeys {
            guard let row = base[key] else { continue }
            values.append(("zh.\(key)", row.zh))
            values.append(("en.\(key)", row.en))
        }
        let catalogs: [(name: String, rows: [ConsoleTranslations.Row])] = [
            ("pt-BR", ConsoleTranslations.portugueseRows),
            ("ko", ConsoleTranslations.koreanRows),
            ("ar", ConsoleTranslations.arabicRows)
        ]
        for catalog in catalogs {
            let map = Dictionary(catalog.rows.map { ($0.key, $0.text) }, uniquingKeysWith: { first, _ in first })
            for key in tipKeys {
                if let text = map[key] { values.append(("\(catalog.name).\(key)", text)) }
            }
        }
        XCTAssertGreaterThan(values.count, 400, "plain-language scan lost its corpus")

        let rules: [(name: String, pattern: String, options: NSRegularExpression.Options, positiveControl: String)] = [
            ("endpoint/tool names",
             "127\\.0\\.0\\.1|localhost|docker|orbstack|colima|homebrew|https?://|8080|TIP_GATEWAY|compose|keychain|loopback",
             [.caseInsensitive], "127.0.0.1:8080 docker compose"),
            ("zh developer terms",
             "容器|端口|运行时|环境变量|归集|冷钱包|轮询|回环|凭据|自托管|节点|引擎|令牌|网桥|镜像|命令行|终端|错误码",
             [], "容器端口与运行时"),
            ("en developer terms",
             "\\b(?:container|port|runtime|collect|cold wallet|engine|gateway|poll|loopback|credential|token|compose|self-hosted|cli|terminal|shell|daemon|debug|log|error code|status code)\\b",
             [.caseInsensitive], "Docker container port and runtime"),
            ("pt developer terms",
             "\\b(?:cont[eê]iner|porta|runtime|tempo de execu[cç][aã]o|coleta|coletar|motor|gateway|credencial|token|loopback|terminal|shell|daemon|depura[cç][aã]o|c[oó]digo de erro)\\b",
             [.caseInsensitive], "contêiner na porta com runtime"),
            ("ko developer terms",
             "컨테이너|포트|런타임|환경 변수|노드|엔진|게이트웨이|토큰|루프백|자격 증명|셀프 호스팅|터미널|셸|데몬|오류 코드",
             [], "컨테이너 포트 런타임"),
            ("ar developer terms",
             "حاوية|منفذ|بيئة التشغيل|متغير|عقدة|محرك|بوابة|رمز|اعتماد|حلقة|طرفية|صدفة|خادم|رمز الخطأ",
             [], "حاوية منفذ بيئة التشغيل")
        ]
        for rule in rules {
            let regex = try NSRegularExpression(pattern: rule.pattern, options: rule.options)
            let controlRange = NSRange(rule.positiveControl.startIndex..., in: rule.positiveControl)
            XCTAssertNotNil(regex.firstMatch(in: rule.positiveControl, range: controlRange),
                            "\(rule.name) positive control was not detected")
            let hits = values.filter { value in
                let range = NSRange(value.text.startIndex..., in: value.text)
                return regex.firstMatch(in: value.text, range: range) != nil
            }
            XCTAssertTrue(hits.isEmpty, "\(rule.name) leaked into ordinary-user tip copy: \(hits.map { "\($0.label)=\($0.text)" })")
        }
    }
}

private extension TipEngineWorld {
    func requestsForPath(_ prefix: String) -> [ExternalIMHTTPRequest] {
        recordedRequests.filter { $0.url.path.hasPrefix(prefix) }
    }
}
