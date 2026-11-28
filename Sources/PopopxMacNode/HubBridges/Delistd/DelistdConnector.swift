//
//  DelistdConnector.swift
//  PopopxMacNode — detection + registry lifecycle for the optional Delistd template.
//
//  Three deliberate properties:
//
//  * **Detection is a stat, not a spawn.** The node answers "is delistd installed?"
//    by checking a short fixed list of absolute paths for a regular, executable
//    file. It never runs `delistd --version`, never walks `$PATH`, and never touches
//    the network — an uninstalled feature has no side effects.
//  * **Registration edits one entry in one document.** Enabling writes the verified
//    absolute command into `mcp.allowedCommands` and one server entry with the four
//    declared tool names. Disabling removes the entry and *keeps* the allow-list
//    line, mirroring `GodsEyeViewMCPAdapter`: an allow-list edit is the owner's
//    act. `.normalised` re-sorts and caps the allow-list, so a full list refuses
//    the registration instead of silently evicting someone else's command.
//  * **The gate is not stored here.** Tiering and the PII wall live in
//    `DelistdPolicy`/`DelistdToolGate`; this actor only puts the entry where the
//    existing `MCPBridge` will find it.
//

import Foundation

public actor DelistdConnector {
    public struct Detection: Sendable, Equatable {
        public var installed: Bool
        public var path: String
        public var candidates: [String]
        public var detail: String

        public init(installed: Bool = false, path: String = "", candidates: [String] = [], detail: String = "") {
            self.installed = installed
            self.path = path
            self.candidates = candidates
            self.detail = detail
        }
    }

    public struct State: Sendable, Equatable {
        public var config: DelistdConfig
        public var detection: Detection
        public var registered: Bool
        public var detail: String

        public init(config: DelistdConfig, detection: Detection, registered: Bool, detail: String) {
            self.config = config
            self.detection = detection
            self.registered = registered
            self.detail = detail
        }
    }

    private let registry: MCPServerRegistry
    private let searchPaths: [String]
    private let fileManager: FileManager
    private var config: DelistdConfig = .disabled
    private var detection: Detection
    private var registered = false
    private var detail = ""

    /// `searchPaths` is injectable so tests can point at a temporary directory with a
    /// real 0o755 fixture, or at a path that provably does not exist.
    public init(
        registry: MCPServerRegistry,
        searchPaths: [String] = DelistdPolicy.defaultSearchPaths(),
        fileManager: FileManager = .default
    ) {
        self.registry = registry
        self.searchPaths = searchPaths
        self.fileManager = fileManager
        self.detection = Detection(candidates: searchPaths, detail: "尚未检测 / not probed yet")
    }

    public var currentState: State {
        State(config: config, detection: detection, registered: registered, detail: detail)
    }

    // MARK: Detection

    /// Recomputes install detection. Cheap (four `stat`s at most), so `detect` — the
    /// console's 重新检测 verb — may call it freely.
    @discardableResult
    public func detect() -> Detection {
        var candidates: [String] = []
        if !config.binaryPath.isEmpty { candidates.append(config.binaryPath) }
        candidates.append(contentsOf: searchPaths)

        var note = ""
        for candidate in candidates {
            guard candidate.hasPrefix("/") else { continue }
            if let resolved = executableRegularFile(candidate) {
                detection = Detection(
                    installed: true,
                    path: resolved,
                    candidates: candidates,
                    detail: resolved == candidate
                        ? "已找到可执行文件 / executable found"
                        : "已找到可执行文件（解析符号链接）/ executable found (symlink resolved)"
                )
                return detection
            }
        }
        if !config.binaryPath.isEmpty {
            note = "指定的路径不可执行，已回退到默认探测 / the configured path is not an executable; fell back to the default probe. "
        }
        detection = Detection(
            installed: false,
            path: "",
            candidates: candidates,
            detail: note + "未检测到 delistd / delistd was not found"
        )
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

    /// Applies a config: normalises it, re-detects, then registers or unregisters the
    /// one entry this connector owns.
    @discardableResult
    public func apply(config newConfig: DelistdConfig) async -> State {
        config = newConfig.normalised
        detect()
        await reconcile()
        return currentState
    }

    private func reconcile() async {
        let shouldRegister = config.enabled && detection.installed && !detection.path.isEmpty
        var document = await registry.document
        let existingIndex = document.servers.firstIndex { $0.id == DelistdPolicy.connectorID }

        if shouldRegister {
            var commands = document.allowedCommands
            if !commands.contains(detection.path) {
                guard commands.count < MCPServersDocument.maximumAllowedCommands else {
                    registered = false
                    detail = "mcp.allowedCommands 已满，无法加入 delistd 路径 / mcp.allowedCommands is full (\(MCPServersDocument.maximumAllowedCommands)); delistd was not registered"
                    return
                }
                commands.append(detection.path)
            }
            let entry = MCPServerConfig(
                id: DelistdPolicy.connectorID,
                label: DelistdPolicy.displayName,
                transport: .stdio,
                command: detection.path,
                arguments: DelistdPolicy.mcpArguments,
                environmentNames: [],
                url: "",
                allowedTools: DelistdPolicy.declaredTools,
                enabled: true
            )
            if let index = existingIndex {
                document.servers[index] = entry
            } else {
                guard document.servers.count < MCPServersDocument.maximumServers else {
                    registered = false
                    detail = "MCP 服务器数量已达上限，未注册 delistd / too many MCP servers; delistd was not registered"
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
            detail = "已注册本机 delistd / registered the local delistd: " + detection.path
            return
        }

        // Not usable: remove only our entry. The allow-list line stays, per the
        // GodsEye precedent — an allow-list is a list of what the Mac may execute,
        // and pruning it is the owner's edit.
        if let index = existingIndex {
            document.servers.remove(at: index)
            if let failure = await registry.save(document) {
                detail = "写入 mcp_servers.json 失败 / saving mcp_servers.json failed: \(failure)"
                return
            }
        }
        registered = false
        if config.enabled && !detection.installed {
            detail = "已开启连接器，但未检测到 delistd，注册未发生 / the connector is on, but delistd was not found; nothing was registered"
        } else if config.enabled {
            detail = "连接器已开启，等待有效路径 / the connector is on, waiting for a usable path"
        } else {
            detail = "连接器已关闭，不会探测或外发 / the connector is off; nothing is probed or sent"
        }
    }

    // MARK: Snapshot

    /// The console card's view, merging policy statements with live state. The app
    /// supplies the pending-proposal count so the card can name it without the
    /// connector holding the ledger.
    public func snapshot(config supplied: DelistdConfig, pendingProposals: Int) -> DelistdSnapshot {
        var snapshot = DelistdSnapshot.off(supplied, detection: detection, pending: pendingProposals)
        snapshot.registered = registered
        snapshot.usable = supplied.enabled && detection.installed && registered
        snapshot.detail = detail
        return snapshot
    }
}
