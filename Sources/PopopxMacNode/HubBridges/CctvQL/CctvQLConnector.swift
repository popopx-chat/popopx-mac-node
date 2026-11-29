//
//  CctvQLConnector.swift
//  PopopxMacNode — detection + registry lifecycle for the optional Frigate/cctvQL
//  template.
//
//  Three deliberate properties, mirroring the Delistd connector:
//
//  * **Detection is a stat or a URL check, not a spawn.** A stdio transport is
//    answered by probing a short fixed list of absolute paths for a regular,
//    executable file; an HTTP transport is answered by validating the loopback
//    endpoint with `EdgeBoundary`. The node never runs `cctvql --version`,
//    never walks `$PATH`, and never dials the endpoint from here.
//  * **Registration edits one entry in one document.** Enabling writes one
//    server entry with the eight declared tool names; a stdio entry also writes
//    its verified absolute command into `mcp.allowedCommands`. Disabling removes
//    the entry and *keeps* the allow-list line — an allow-list edit is the
//    owner's act.
//  * **The gate is not stored here.** Tiering, the camera allowlist, PTZ and
//    biometrics live in `CctvQLPolicy`/`CctvQLToolGate`; this actor only keeps
//    the runtime gate state in sync and puts the entry where the existing
//    `MCPBridge` will find it.
//

import Foundation

public actor CctvQLConnector {
    public struct Detection: Sendable, Equatable {
        public var installed: Bool
        /// The resolved stdio binary, when one was found.
        public var path: String
        /// `stdio`, `http`, or empty when nothing is usable.
        public var transport: String
        public var candidates: [String]
        public var detail: String

        public init(
            installed: Bool = false,
            path: String = "",
            transport: String = "",
            candidates: [String] = [],
            detail: String = ""
        ) {
            self.installed = installed
            self.path = path
            self.transport = transport
            self.candidates = candidates
            self.detail = detail
        }
    }

    public struct State: Sendable, Equatable {
        public var config: CctvQLConfig
        public var detection: Detection
        public var registered: Bool
        public var detail: String

        public init(config: CctvQLConfig, detection: Detection, registered: Bool, detail: String) {
            self.config = config
            self.detection = detection
            self.registered = registered
            self.detail = detail
        }
    }

    private let registry: MCPServerRegistry
    private let gateState: CctvQLGateState
    private let searchPaths: [String]
    private let fileManager: FileManager
    private var config: CctvQLConfig = .disabled
    private var detection: Detection
    private var registered = false
    private var detail = ""

    /// `searchPaths` is injectable so tests can point at a temporary directory
    /// with a real 0o755 fixture, or at a path that provably does not exist.
    public init(
        registry: MCPServerRegistry,
        gateState: CctvQLGateState,
        searchPaths: [String] = CctvQLPolicy.defaultSearchPaths(),
        fileManager: FileManager = .default
    ) {
        self.registry = registry
        self.gateState = gateState
        self.searchPaths = searchPaths
        self.fileManager = fileManager
        self.detection = Detection(candidates: searchPaths, detail: "尚未检测 / not probed yet")
    }

    public var currentState: State {
        State(config: config, detection: detection, registered: registered, detail: detail)
    }

    // MARK: Detection

    /// Recomputes transport detection. Cheap (a few `stat`s or one URL parse),
    /// so `detect` — the console's 重新检测 verb — may call it freely.
    @discardableResult
    public func detect() -> Detection {
        var candidates: [String] = []
        if !config.binaryPath.isEmpty { candidates.append(config.binaryPath) }
        candidates.append(contentsOf: searchPaths)

        for candidate in candidates {
            guard candidate.hasPrefix("/") else { continue }
            if let resolved = executableRegularFile(candidate) {
                detection = Detection(
                    installed: true,
                    path: resolved,
                    transport: MCPServerConfig.Transport.stdio.rawValue,
                    candidates: candidates,
                    detail: resolved == candidate
                        ? "已找到 cctvql 可执行文件 / cctvql executable found"
                        : "已找到 cctvql 可执行文件（解析符号链接）/ cctvql executable found (symlink resolved)"
                )
                return detection
            }
        }
        if !config.endpoint.isEmpty,
           (try? EdgeBoundary.resolve(url: config.endpoint, policy: .loopbackOnly)) != nil {
            detection = Detection(
                installed: true,
                path: "",
                transport: MCPServerConfig.Transport.http.rawValue,
                candidates: candidates,
                detail: "将使用本机回环 MCP 端点 / the loopback MCP endpoint will be used"
            )
            return detection
        }
        let note = config.binaryPath.isEmpty
            ? "未检测到 cctvql，且未配置回环端点 / cctvql was not found and no loopback endpoint is configured"
            : "指定的路径不可执行，且未配置回环端点 / the configured path is not an executable and no loopback endpoint is configured"
        detection = Detection(installed: false, path: "", transport: "", candidates: candidates, detail: note)
        return detection
    }

    /// A directory is `X_OK` too; only a regular file (after symlink resolution)
    /// counts as the program.
    private func executableRegularFile(_ path: String) -> String? {
        let resolved = (path as NSString).resolvingSymlinksInPath
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: resolved, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              fileManager.isExecutableFile(atPath: resolved) else { return nil }
        return resolved
    }

    // MARK: Reconcile

    /// Applies a config: normalises it, re-detects, updates the runtime gate
    /// state, then registers or unregisters the one entry this connector owns.
    @discardableResult
    public func apply(config newConfig: CctvQLConfig) async -> State {
        config = newConfig.normalised
        gateState.update(cameras: config.cameras, allowPTZ: config.allowPTZ)
        detect()
        await reconcile()
        return currentState
    }

    /// The registry sync calls this when the owner denies or restores a
    /// `camera.*` capability from the phone.
    public func updateDeniedCapabilities(_ ids: Set<String>) {
        gateState.updateDenied(ids)
    }

    private func reconcile() async {
        let shouldRegister = config.enabled && detection.installed
        var document = await registry.document
        let existingIndex = document.servers.firstIndex { $0.id == CctvQLPolicy.connectorID }

        if shouldRegister {
            let entry: MCPServerConfig
            var commands = document.allowedCommands
            switch detection.transport {
            case MCPServerConfig.Transport.stdio.rawValue:
                if !commands.contains(detection.path) {
                    guard commands.count < MCPServersDocument.maximumAllowedCommands else {
                        registered = false
                        detail = "mcp.allowedCommands 已满，无法加入 cctvql 路径 / mcp.allowedCommands is full (\(MCPServersDocument.maximumAllowedCommands)); cctvql was not registered"
                        return
                    }
                    commands.append(detection.path)
                }
                entry = MCPServerConfig(
                    id: CctvQLPolicy.connectorID,
                    label: CctvQLPolicy.displayName,
                    transport: .stdio,
                    command: detection.path,
                    arguments: CctvQLPolicy.mcpArguments(frigateURL: config.frigateURL),
                    environmentNames: [],
                    url: "",
                    allowedTools: CctvQLPolicy.declaredTools,
                    enabled: true
                )
            default:
                entry = MCPServerConfig(
                    id: CctvQLPolicy.connectorID,
                    label: CctvQLPolicy.displayName,
                    transport: .http,
                    command: "",
                    arguments: [],
                    environmentNames: [],
                    url: config.endpoint,
                    allowedTools: CctvQLPolicy.declaredTools,
                    enabled: true
                )
            }
            if let index = existingIndex {
                document.servers[index] = entry
            } else {
                guard document.servers.count < MCPServersDocument.maximumServers else {
                    registered = false
                    detail = "MCP 服务器数量已达上限，未注册 cctvQL / too many MCP servers; cctvQL was not registered"
                    return
                }
                document.servers.append(entry)
            }
            document.allowedCommands = commands
            if let failure = await registry.save(document) {
                registered = false
                detail = "写入 mcp_servers.json 失败 / saving mcp_servers.json failed: \(failure)"
                return
            }
            registered = true
            detail = detection.transport == MCPServerConfig.Transport.http.rawValue
                ? "已注册本机回环 cctvQL 端点 / registered the loopback cctvQL endpoint: " + config.endpoint
                : "已注册本机 cctvql / registered the local cctvql: " + detection.path
            return
        }

        // Not usable: remove only our entry. The allow-list line stays, per the
        // GodsEye precedent — an allow-list is a list of what the Mac may
        // execute, and pruning it is the owner's edit.
        if let index = existingIndex {
            document.servers.remove(at: index)
            if let failure = await registry.save(document) {
                detail = "写入 mcp_servers.json 失败 / saving mcp_servers.json failed: \(failure)"
                return
            }
        }
        registered = false
        if config.enabled && !detection.installed {
            detail = "已开启连接器，但未检测到可用的 cctvQL 传输，注册未发生 / the connector is on, but no cctvQL transport is usable; nothing was registered"
        } else if config.enabled {
            detail = "连接器已开启，等待可用的 cctvQL 传输 / the connector is on, waiting for a usable cctvQL transport"
        } else {
            detail = "连接器已关闭，不会探测或外发 / the connector is off; nothing is probed or sent"
        }
    }

    // MARK: Snapshot

    /// The console card's view, merging policy statements with live state. The
    /// app supplies the pending-proposal count so the card can name it without
    /// the connector holding the ledger.
    public func snapshot(config supplied: CctvQLConfig, pendingProposals: Int) -> CctvQLSnapshot {
        var snapshot = CctvQLSnapshot.off(supplied, detection: detection, pending: pendingProposals)
        snapshot.registered = registered
        snapshot.usable = supplied.enabled && detection.installed && registered
        snapshot.detail = detail
        return snapshot
    }
}
