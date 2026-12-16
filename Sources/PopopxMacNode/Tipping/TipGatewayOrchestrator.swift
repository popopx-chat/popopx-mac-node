//
//  TipGatewayOrchestrator.swift
//  PopopxMacNode — embedded lightweight container orchestration for the
//  node-hosted tip gateway.
//
//  The generated compose template lives under Application Support and is
//  loopback-only: the single published port binds 127.0.0.1, coin modules
//  expose no host port, and the internal network is not routable outside.
//  Only the enabled coin modules are rendered, so no unused heavy component is
//  ever started. The engine credential is injected through the process
//  environment of the runtime command and never written into the template.
//

import Foundation

public struct TipGatewayPaths: Sendable, Equatable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var composeFile: URL { directory.appendingPathComponent("compose.yml") }
    public var stateFile: URL { directory.appendingPathComponent("state.json") }
    public var configFile: URL { directory.appendingPathComponent("config.json") }
    public var ledgerFile: URL { directory.appendingPathComponent("ledger.json") }
    public var credentialFile: URL { directory.appendingPathComponent("engine-token") }
    public var receiptKeyFile: URL { directory.appendingPathComponent("receipt-signing.key") }
    public var engineDirectory: URL {
        directory.appendingPathComponent(TipGatewayEngineImage.buildDirectoryName, isDirectory: true)
    }
    public var engineDockerfile: URL {
        engineDirectory.appendingPathComponent(TipGatewayEngineImage.dockerfileName)
    }
    public var engineScript: URL {
        engineDirectory.appendingPathComponent(TipGatewayEngineImage.scriptName)
    }
}

public struct TipGatewayStatus: Codable, Sendable, Equatable {
    public var initialized: Bool
    public var running: Bool
    public var runtime: TipRuntimeKind?
    public var port: UInt16?
    public var enabledCoins: [TipCoin]
    public var credentialMasked: String
    public var credentialBacking: String
    public var loopbackOnly: Bool
    public var state: String
    public var composePresent: Bool
    public var updatedAt: Date?

    public init(initialized: Bool = false, running: Bool = false, runtime: TipRuntimeKind? = nil,
                port: UInt16? = nil, enabledCoins: [TipCoin] = [], credentialMasked: String = "—",
                credentialBacking: String = "", loopbackOnly: Bool = true,
                state: String = "uninitialized", composePresent: Bool = false, updatedAt: Date? = nil) {
        self.initialized = initialized
        self.running = running
        self.runtime = runtime
        self.port = port
        self.enabledCoins = enabledCoins
        self.credentialMasked = credentialMasked
        self.credentialBacking = credentialBacking
        self.loopbackOnly = loopbackOnly
        self.state = state
        self.composePresent = composePresent
        self.updatedAt = updatedAt
    }
}

/// The loopback endpoint handed to the engine client only. Deliberately not
/// `Codable`: no report encoder can serialise this token by accident.
public struct TipEngineEndpoint: Sendable, Equatable {
    public let port: UInt16
    public let token: String

    public init(port: UInt16, token: String) {
        self.port = port
        self.token = token
    }
}

public enum TipGatewayCompose {
    public static let projectName = "popopx-tip-gateway"
    public static let coreServiceName = "tip-gateway-core"
    public static let bindHost = "127.0.0.1"
    public static let containerPort = 8080

    public static let healthcheckCommand =
        "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/healthz', timeout=2)"

    public static func render(port: UInt16, enabledCoins: [TipCoin]) -> String {
        let coins = TipCoin.allCases.filter { enabledCoins.contains($0) }
        func buildBlock(indent: String) -> [String] {
            [
                "\(indent)build:",
                "\(indent)  context: ./\(TipGatewayEngineImage.buildDirectoryName)",
                "\(indent)  dockerfile: \(TipGatewayEngineImage.dockerfileName)",
                "\(indent)image: \(TipGatewayEngineImage.imageTag)"
            ]
        }
        func hardenedBlock(indent: String) -> [String] {
            [
                "\(indent)read_only: true",
                "\(indent)tmpfs:",
                "\(indent)  - /tmp",
                "\(indent)security_opt:",
                "\(indent)  - no-new-privileges:true",
                "\(indent)cap_drop:",
                "\(indent)  - ALL",
                "\(indent)healthcheck:",
                "\(indent)  test: [\"CMD\", \"python3\", \"-c\", \"\(healthcheckCommand)\"]",
                "\(indent)  interval: 5s",
                "\(indent)  timeout: 3s",
                "\(indent)  retries: 12",
                "\(indent)  start_period: 3s"
            ]
        }
        var lines: [String] = [
            "# POPOPX Self-Hosted Tip Gateway — generated local compose template.",
            "# Loopback only: the published port binds 127.0.0.1 and coin modules expose no host port.",
            "# The core joins the minimal edge bridge solely so Docker can publish that loopback port;",
            "# every coin module stays on the internal-only network.",
            "# Every service builds from the neutral ./engine context written alongside this file.",
            "name: \(projectName)",
            "services:",
            "  \(coreServiceName):"
        ]
        lines.append(contentsOf: buildBlock(indent: "    "))
        lines.append(contentsOf: [
            "    restart: unless-stopped",
            "    ports:",
            "      - \"\(bindHost):\(port):\(containerPort)\"",
            "    environment:",
            "      TIP_GATEWAY_TOKEN: \"${TIP_GATEWAY_TOKEN:?injected by popopx-mac-node}\"",
            "      TIP_GATEWAY_BIND: \"\(bindHost)\"",
            "      TIP_GATEWAY_ROLE: \"core\"",
            "      TIP_GATEWAY_COINS: \"\(coins.map(\.rawValue).joined(separator: ","))\""
        ])
        lines.append(contentsOf: hardenedBlock(indent: "    "))
        lines.append(contentsOf: [
            "    volumes:",
            "      - tip-core-data:/data",
            "    networks:",
            "      - tip-edge",
            "      - tip-internal"
        ])
        var volumeNames = ["  tip-core-data:"]
        for coin in coins {
            lines.append(contentsOf: [
                "  \(coin.moduleName):"
            ])
            lines.append(contentsOf: buildBlock(indent: "    "))
            lines.append(contentsOf: [
                "    restart: unless-stopped",
                "    environment:",
                "      TIP_GATEWAY_TOKEN: \"${TIP_GATEWAY_TOKEN:?injected by popopx-mac-node}\"",
                "      TIP_GATEWAY_BIND: \"\(bindHost)\"",
                "      TIP_GATEWAY_ROLE: \"coin\"",
                "      TIP_GATEWAY_MODULE: \"\(coin.rawValue)\""
            ])
            lines.append(contentsOf: hardenedBlock(indent: "    "))
            lines.append(contentsOf: [
                "    volumes:",
                "      - tip-\(coin.moduleName)-data:/data",
                "    networks:",
                "      - tip-internal",
                "    depends_on:",
                "      \(coreServiceName):",
                "        condition: service_healthy"
            ])
            volumeNames.append("  tip-\(coin.moduleName)-data:")
        }
        lines.append(contentsOf: ["volumes:"] + volumeNames)
        lines.append(contentsOf: [
            "networks:",
            "  tip-edge:",
            "    driver: bridge",
            "  tip-internal:",
            "    internal: true"
        ])
        return lines.joined(separator: "\n") + "\n"
    }
}

public protocol TipGatewayOrchestrating: Sendable {
    func scanRuntimes() async -> TipRuntimeScan
    func prepareRuntime() async throws -> TipRuntimeKind
    func initialize(coins: [TipCoin]) async throws -> TipGatewayStatus
    func start() async throws -> TipGatewayStatus
    func stop() async throws -> TipGatewayStatus
    func restart() async throws -> TipGatewayStatus
    func reconcile(coins: [TipCoin]) async throws -> TipGatewayStatus
    func status() async -> TipGatewayStatus
    func engineEndpoint() async -> TipEngineEndpoint?
}

public extension TipGatewayOrchestrating {
    func prepareRuntime() async throws -> TipRuntimeKind {
        let scan = await scanRuntimes()
        guard let selected = scan.selected else {
            throw TipGatewayFailure.unavailable(
                "安全收款环境暂时未能就绪，请稍后重试 / the secure payment environment is not ready yet. Please try again.")
        }
        return selected
    }
}

public actor TipGatewayOrchestrator: TipGatewayOrchestrating {
    struct State: Codable, Sendable, Equatable {
        var port: UInt16
        var enabledCoins: [TipCoin]
        var runtime: TipRuntimeKind?
        var initialized: Bool
        var running: Bool
        var updatedAt: Date
    }

    private let runner: any TipCommandRunning
    private let vault: TipCredentialVault
    private let paths: TipGatewayPaths
    private let portFactory: @Sendable () -> UInt16
    private let probe: TipRuntimeProbe
    private let installer: TipDependencyInstaller
    private var state: State?

    public init(runner: any TipCommandRunning,
                vault: TipCredentialVault,
                paths: TipGatewayPaths,
                portFactory: @escaping @Sendable () -> UInt16 = { TipGatewayOrchestrator.randomPort() },
                installer: TipDependencyInstaller? = nil) {
        self.runner = runner
        self.vault = vault
        self.paths = paths
        self.portFactory = portFactory
        self.probe = TipRuntimeProbe(runner: runner)
        self.installer = installer ?? TipDependencyInstaller(runner: runner)
    }

    public static func randomPort() -> UInt16 {
        UInt16.random(in: 20_000...60_000)
    }

    // MARK: State

    private func loadState() -> State? {
        if let state { return state }
        guard FileManager.default.fileExists(atPath: paths.stateFile.path),
              let data = try? Data(contentsOf: paths.stateFile),
              let decoded = try? TipJSON.decode(State.self, from: data) else {
            return nil
        }
        state = decoded
        return decoded
    }

    private func persist(_ next: State) throws {
        do {
            let data = try TipJSON.encode(next)
            try HardenedFileWrite.write(data, to: paths.stateFile)
            state = next
        } catch {
            throw TipGatewayFailure.failed("收款状态暂时无法保存，请稍后重试 / the payment state could not be saved. Please try again.")
        }
    }

    private func writeCompose(_ text: String) throws {
        do {
            try HardenedFileWrite.write(Data(text.utf8), to: paths.composeFile)
        } catch {
            throw TipGatewayFailure.failed("收款环境暂时无法准备，请稍后重试 / the payment environment could not be prepared. Please try again.")
        }
    }

    private func writeEngineImage() throws {
        do {
            try TipGatewayEngineImage.write(to: paths.directory)
        } catch {
            throw TipGatewayFailure.failed("收款环境暂时无法准备，请稍后重试 / the payment environment could not be prepared. Please try again.")
        }
    }

    private func runCompose(token: String, arguments: [String], operation: String) async throws {
        let command = TipCommand(
            executable: "docker",
            arguments: ["compose", "-p", TipGatewayCompose.projectName, "-f", paths.composeFile.path] + arguments,
            environment: [
                "TIP_GATEWAY_TOKEN": token,
                "COMPOSE_PROJECT_NAME": TipGatewayCompose.projectName,
                "TIP_GATEWAY_BIND": TipGatewayCompose.bindHost
            ],
            timeout: 300
        )
        let outcome = await runner.run(command)
        if outcome.ok { return }
        if !outcome.launched || outcome.exitCode == 127 {
            throw TipGatewayFailure.unavailable("安全收款环境暂时未能就绪，请稍后重试 / the secure payment environment is not ready yet. Please try again.")
        }
        if outcome.timedOut {
            throw TipGatewayFailure.unavailable("安全收款环境响应超时，请稍后重试 / the secure payment environment timed out. Please try again.")
        }
        _ = operation
        throw TipGatewayFailure.failed("收款操作暂时未能完成，请稍后重试 / the payment operation could not be completed. Please try again.")
    }

    // MARK: Protocol

    public func scanRuntimes() async -> TipRuntimeScan {
        await probe.scan()
    }

    public func prepareRuntime() async throws -> TipRuntimeKind {
        try await installer.prepare()
    }

    public func status() async -> TipGatewayStatus {
        let saved = loadState()
        let tokenExists = await vault.existingToken() != nil
        let composePresent = FileManager.default.fileExists(atPath: paths.composeFile.path)
        let initialized = saved?.initialized ?? false
        let running = saved?.running ?? false
        let stateLabel = !initialized ? "uninitialized" : (running ? "running" : "stopped")
        return TipGatewayStatus(
            initialized: initialized,
            running: running,
            runtime: saved?.runtime,
            port: saved?.port,
            enabledCoins: saved?.enabledCoins ?? [],
            credentialMasked: tokenExists ? TipCredentialMask.masked : "—",
            credentialBacking: vault.backingName,
            loopbackOnly: true,
            state: stateLabel,
            composePresent: composePresent,
            updatedAt: saved?.updatedAt
        )
    }

    public func engineEndpoint() async -> TipEngineEndpoint? {
        guard let saved = loadState(), saved.initialized, saved.running,
              let token = await vault.existingToken() else { return nil }
        return TipEngineEndpoint(port: saved.port, token: token)
    }

    public func initialize(coins: [TipCoin]) async throws -> TipGatewayStatus {
        let normalized = TipCoin.allCases.filter { coins.contains($0) }
        guard !normalized.isEmpty else {
            throw TipGatewayFailure.invalid("至少启用一个币种 / at least one coin must be enabled")
        }
        let runtime = try await prepareRuntime()
        let token = try await vault.loadOrCreateToken().token
        let existing = loadState()
        let port = existing?.port ?? portFactory()
        let rendered = TipGatewayCompose.render(port: port, enabledCoins: normalized)
        do {
            try writeEngineImage()
            try writeCompose(rendered)
            try await runCompose(token: token, arguments: ["up", "-d", "--build", "--remove-orphans", "--wait"], operation: "initialize")
        } catch {
            let attempted = State(
                port: port, enabledCoins: normalized, runtime: runtime,
                initialized: false, running: false, updatedAt: Date()
            )
            try? persist(attempted)
            throw error
        }
        let next = State(
            port: port, enabledCoins: normalized, runtime: runtime,
            initialized: true, running: true, updatedAt: Date()
        )
        try persist(next)
        return await status()
    }

    public func start() async throws -> TipGatewayStatus {
        guard let saved = loadState(), saved.initialized else {
            throw TipGatewayFailure.invalid("请先完成第 1 步「一键开启收款」 / complete step 1 first to turn on payments")
        }
        guard FileManager.default.fileExists(atPath: paths.composeFile.path) else {
            throw TipGatewayFailure.failed("收款环境暂时无法恢复，请稍后重试 / the payment environment could not be restored. Please try again.")
        }
        _ = try await prepareRuntime()
        let token = try await vault.loadOrCreateToken().token
        try writeEngineImage()
        try await runCompose(token: token, arguments: ["up", "-d", "--wait"], operation: "start")
        var next = saved
        next.running = true
        next.updatedAt = Date()
        try persist(next)
        return await status()
    }

    public func stop() async throws -> TipGatewayStatus {
        guard let saved = loadState(), saved.initialized else {
            return await status()
        }
        guard saved.running else {
            return await status()
        }
        let token = try await vault.loadOrCreateToken().token
        try await runCompose(token: token, arguments: ["stop"], operation: "stop")
        var next = saved
        next.running = false
        next.updatedAt = Date()
        try persist(next)
        return await status()
    }

    public func restart() async throws -> TipGatewayStatus {
        guard let saved = loadState(), saved.initialized else {
            throw TipGatewayFailure.invalid("请先完成第 1 步「一键开启收款」 / complete step 1 first to turn on payments")
        }
        guard FileManager.default.fileExists(atPath: paths.composeFile.path) else {
            throw TipGatewayFailure.failed("收款环境暂时无法恢复，请稍后重试 / the payment environment could not be restored. Please try again.")
        }
        _ = try await prepareRuntime()
        let token = try await vault.loadOrCreateToken().token
        try writeEngineImage()
        try await runCompose(token: token, arguments: ["restart"], operation: "restart")
        var next = saved
        next.running = true
        next.updatedAt = Date()
        try persist(next)
        return await status()
    }

    public func reconcile(coins: [TipCoin]) async throws -> TipGatewayStatus {
        let normalized = TipCoin.allCases.filter { coins.contains($0) }
        guard !normalized.isEmpty else {
            throw TipGatewayFailure.invalid("至少启用一个币种 / at least one coin must be enabled")
        }
        let existing = loadState()
        if let saved = existing, saved.initialized {
            _ = try await prepareRuntime()
            let token = try await vault.loadOrCreateToken().token
            let rendered = TipGatewayCompose.render(port: saved.port, enabledCoins: normalized)
            try writeEngineImage()
            try writeCompose(rendered)
            try await runCompose(token: token, arguments: ["up", "-d", "--build", "--remove-orphans", "--wait"], operation: "reconcile")
            var next = saved
            next.enabledCoins = normalized
            next.updatedAt = Date()
            try persist(next)
        } else {
            let port = existing?.port ?? portFactory()
            let next = State(
                port: port, enabledCoins: normalized, runtime: existing?.runtime,
                initialized: false, running: false, updatedAt: Date()
            )
            try persist(next)
        }
        return await status()
    }
}
