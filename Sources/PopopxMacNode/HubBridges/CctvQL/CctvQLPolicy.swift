//
//  CctvQLPolicy.swift
//  PopopxMacNode — the constants and walls behind
//  「私人视觉与安防连接器 / Frigate / cctvQL」.
//
//  cctvQL is an MIT-licensed MCP service the owner installs and runs themselves;
//  this repository bundles no Python runtime and no copy of it. The connector
//  template only *describes* the one registry entry that becomes reachable once
//  the owner has a running service and flips the card's switch.
//
//  Four rules shape everything in this file:
//
//  * **Camera allowlist, not a camera convention.** Every camera-scoped call must
//    name a camera that is in the owner's list; an empty list means no
//    camera-scoped call is admissible. The name check is exact after
//    normalisation, so `front_door` cannot be spelled around.
//  * **Two reading tiers.** Health and event-text queries run directly and are
//    wrapped by `ToolOutputSanitizer` at the bridge. Snapshots, clip reads and
//    PTZ move the wall: they always become proposals and run once, after the
//    owner's phone approval (HMAC receipt). PTZ additionally needs its own
//    switch, off by default.
//  * **Biometrics are off in v1, permanently.** Any tool name or argument key
//    that looks like face recognition is refused before a proposal exists; the
//    snapshot reports `biometricsEnabled: false` rather than omitting the field.
//  * **Nothing about the video leaves the LAN by this node's hand.** The only
//    endpoints this file allows are loopback cctvQL and private-network Frigate
//    hosts; approved captures are sealed by `DeliverablePublisher` and the
//    plaintext workspace is CSPRNG-erased immediately.
//

import Foundation

public enum CctvQLPolicy {
    /// The registry id of the connector template. Stable: it is written into
    /// `config/mcp_servers.json` and matched by the gate and the notifier.
    public static let connectorID = "cctvql_frigate_connector"

    /// The device-registry id of the camera surface this connector mounts.
    public static let deviceID = "cctv.frigate"

    public static let displayName = "私人视觉与安防连接器（Frigate / cctvQL 可选扩展）"
    public static let displayNameEnglish = "Private vision & security connector (optional Frigate / cctvQL extension)"

    /// The vendor tool the owner installs. The node only ever executes it from a
    /// verified absolute path; it never bundles, downloads or upgrades it.
    public static let vendorTool = "cctvql"

    /// The loopback endpoint a locally started `cctvql mcp` server listens on by
    /// default. Shown as the placeholder; never dialled by this node itself.
    public static let defaultEndpoint = "http://127.0.0.1:8765/mcp"

    /// The argument that puts cctvql into its MCP server mode, plus the optional
    /// Frigate base URL it should talk to.
    public static func mcpArguments(frigateURL: String = "") -> [String] {
        frigateURL.isEmpty ? ["mcp"] : ["mcp", "--frigate", frigateURL]
    }

    /// Candidate locations, in probe order. The first executable wins. These are
    /// where `pip install --user` and Homebrew put binaries, not a `$PATH` walk.
    public static func defaultSearchPaths(home: String = NSHomeDirectory()) -> [String] {
        [
            home + "/.local/bin/cctvql",
            "/opt/homebrew/bin/cctvql",
            "/usr/local/bin/cctvql"
        ]
    }

    /// Install guidance shown by the card. The command is the project's own
    /// published install step; this node never runs it.
    public static let installRecipe = """
    未检测到本机 cctvQL。它是由你自行安装的 MIT 开源服务：
    1) pip install cctvql
    2) cctvql mcp（或让它监听一个 127.0.0.1 的 MCP 端点），再回到本卡片点击「重新检测」。
    本节点不内置 Python 运行时、不捆绑、不下载任何外部二进制。
    / cctvQL was not found. It is an MIT-licensed service you install yourself: run pip install cctvql, start cctvql mcp (or point it at a loopback MCP endpoint), then click Detect again. This node ships no Python runtime, bundles nothing and downloads nothing.
    """

    // MARK: Tool tiering

    /// Reads: health and event text, constrained by the camera allowlist. The
    /// bridge wraps every result in `ToolOutputSanitizer` because a camera name
    /// or event label is still text a camera server authored.
    public static let readTools: [String] = [
        "list_cameras", "camera_health", "recent_activity", "who_was_at", "ask_cameras"
    ]

    /// Sensitive reads: a snapshot is pixels and a clip is video. Both always
    /// become proposals.
    public static let snapshotTools: [String] = ["latest_snapshot", "read_clip"]

    /// Control: moving a camera is a physical act. Proposal plus the separate
    /// `allowPTZ` switch, which defaults off.
    public static let controlTools: [String] = ["point_camera"]

    /// The exact allow-list written into the registry entry. Enumerating every
    /// name means a server that adds a ninth tool is not reachable through the
    /// empty-list-is-read-only widening.
    public static var declaredTools: [String] { readTools + snapshotTools + controlTools }

    /// Unknown names tighten to `.mutating`: a tool this file did not classify
    /// can never run silently as a read.
    public static func tier(forTool name: String) -> MCPToolSafety {
        let folded = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return readTools.contains(folded) ? .readOnly : .mutating
    }

    /// Which registry capability gates this tool. Used for the phone's one-tap
    /// revocation: denying `camera.snapshot` refuses all three capture-ish tools
    /// before a card is minted.
    public static func capability(forTool name: String) -> String {
        let folded = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if snapshotTools.contains(folded) || controlTools.contains(folded) {
            return DeviceCapabilities.cameraSnapshot
        }
        if ["recent_activity", "who_was_at", "ask_cameras"].contains(folded) {
            return DeviceCapabilities.cameraEvents
        }
        return DeviceCapabilities.cameraHealth
    }

    /// What each tool does, for the card's tier list.
    public static func toolMeaning(_ name: String) -> String {
        switch name.lowercased() {
        case "list_cameras": return "只读：列出授权摄像头名称 / read: list authorized camera names"
        case "camera_health": return "只读：摄像头在线与健康状态 / read: camera health and reachability"
        case "recent_activity": return "只读：事件文本记录（按摄像头白名单） / read: event text within the camera allowlist"
        case "who_was_at": return "只读：指定摄像头的到访事件文本 / read: arrival event text for one authorized camera"
        case "ask_cameras": return "只读：对事件文本提问，不读取画面 / read: ask about event text, never pixels"
        case "latest_snapshot": return "敏感读取：最新截图，逐次手机批准后加密回传 / sensitive: latest frame, sealed after one phone approval"
        case "read_clip": return "敏感读取：事件录像片段，逐次手机批准 / sensitive: event clip, one phone approval each"
        case "point_camera": return "控制：云台移动，默认禁用且逐次批准 / control: PTZ move, off by default and always approved"
        default: return "未分类工具，按写类处理 / unclassified, treated as a write"
        }
    }

    // MARK: Argument walls

    public static let readArgumentAllowList: Set<String> = [
        "camera", "cameras", "since", "until", "limit", "window", "zone", "label", "object", "query", "question"
    ]

    public static let snapshotArgumentAllowList: Set<String> = [
        "camera", "cameras", "timestamp", "time", "event_id", "label", "object", "zone", "since", "until", "limit"
    ]

    public static let controlArgumentAllowList: Set<String> = [
        "camera", "cameras", "preset", "pan", "tilt", "zoom"
    ]

    /// Keys that mean "pick the person out". v1 refuses them outright; there is
    /// no allowlist in which one of these would be acceptable.
    public static let biometricKeyTokens: [String] = [
        "face", "facial", "biometric", "recogni", "identity", "embedding", "personid", "person_id"
    ]

    /// Tools whose name itself names biometrics. Refused before the declared
    /// check so the reason says *why*, not just "unknown".
    public static func isBiometricTool(_ name: String) -> Bool {
        let folded = name.lowercased().filter { $0.isLetter || $0.isNumber }
        return ["face", "facial", "biometric", "recogni"].contains { folded.contains($0) }
    }

    /// One camera name, or nil. Names are identifiers (Frigate spells them
    /// `front_door`), so anything outside the identifier alphabet is dropped at
    /// every seam instead of being escaped once and trusted later.
    public static func normalisedCameraName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64,
              trimmed.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return trimmed
    }

    /// Every camera name a tool call mentions, in argument order.
    public static func cameraNames(in arguments: [String: JSONValue]) -> [String] {
        var names: [String] = []
        for key in ["camera", "cameras"] {
            switch arguments[key] {
            case .string(let single)?:
                names.append(single)
            case .array(let items)?:
                for item in items {
                    if case .string(let name) = item { names.append(name) }
                }
            default:
                break
            }
        }
        return names
    }

    /// Tools that make no sense without naming one authorized camera.
    public static let cameraRequiredTools: Set<String> = [
        "who_was_at", "ask_cameras", "latest_snapshot", "read_clip", "point_camera"
    ]

    /// The full verdict for one call: biometrics first, then the declared set,
    /// then the phone-side capability denial, then PTZ, then the argument
    /// allow-list, then the camera allowlist and numeric bounds.
    public static func refusal(
        toolName: String,
        arguments: [String: JSONValue],
        state: CctvQLGateSnapshot
    ) -> String? {
        let folded = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if isBiometricTool(folded) {
            return "本连接器在 v1 永久禁用生物识别与人脸识别 / biometrics and face recognition are permanently disabled in this connector"
        }
        guard declaredTools.contains(folded) else {
            return "cctvQL 只允许八个已声明工具 / cctvQL permits only its eight declared tools: \(toolName)"
        }
        let capability = capability(forTool: folded)
        if state.denied.contains(capability) {
            return "能力「\(capability)」已在手机端撤销 / capability \"\(capability)\" was revoked from the phone"
        }
        if controlTools.contains(folded) && !state.allowPTZ {
            return "云台控制默认关闭；需先在控制台开启 allow_ptz / PTZ is off by default; enable allow_ptz in the console first"
        }
        let allow: Set<String>
        if readTools.contains(folded) {
            allow = readArgumentAllowList
        } else if snapshotTools.contains(folded) {
            allow = snapshotArgumentAllowList
        } else {
            allow = controlArgumentAllowList
        }
        for key in arguments.keys where !allow.contains(key) {
            return "参数「\(key)」不在允许清单中 / argument \"\(key)\" is not in the allow-list"
        }
        for key in arguments.keys {
            let normalised = key.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }
            if biometricKeyTokens.contains(where: { normalised.contains($0) }) {
                return "参数「\(key)」涉及生物识别，本连接器拒绝 / argument \"\(key)\" is biometric; this connector refuses it"
            }
        }
        let cameraNames = cameraNames(in: arguments)
        for name in cameraNames {
            guard let normalised = normalisedCameraName(name), state.cameras.contains(normalised) else {
                return "摄像头「\(name)」不在授权白名单内 / camera \"\(name)\" is not in the authorized allowlist"
            }
        }
        if cameraRequiredTools.contains(folded), cameraNames.isEmpty {
            return "该工具必须指定一个授权摄像头 / this tool must name one authorized camera"
        }
        if folded == "recent_activity", cameraNames.isEmpty, state.cameras.isEmpty {
            return "摄像头白名单为空时不能整体查询事件 / with an empty camera allowlist, a global event query is refused"
        }
        if folded == "point_camera" {
            for key in ["pan", "tilt", "zoom"] {
                switch arguments[key] {
                case nil, .int, .double:
                    break
                default:
                    return "参数「\(key)」必须是数字 / argument \"\(key)\" must be numeric"
                }
                if let value = arguments[key]?.doubleValue, !(-360.0...360.0).contains(value) {
                    return "参数「\(key)」超出范围 / argument \"\(key)\" is out of range"
                }
            }
        }
        return nil
    }

    // MARK: Statements shown on the card

    public static let boundaryStatement = "cctvQL 由你本机安装并运行（MIT 开源）。节点只连接 127.0.0.1 回环端点与局域网白名单内的 Frigate 地址；不内置 Python 运行时、不捆绑、不下载任何外部二进制；原始监控视频永远不出局域网。 / cctvQL is installed and run by you (MIT). This node only reaches the loopback endpoint and allow-listed LAN Frigate hosts; it ships no Python runtime, bundles and downloads nothing, and raw surveillance video never leaves the local network."
    public static let biometricsStatement = "v1 永久禁用生物识别与人脸识别：相关工具名与参数在提案生成之前即被拒绝，快照卡片也不提供识别结果。 / Biometrics and face recognition are permanently disabled in v1: related tool names and arguments are refused before a proposal exists, and no recognition result is attached to a capture."
    public static let approvalStatement = "latest_snapshot、read_clip 与 point_camera 一律拦截为待审批提案并推送到手机，经 HMAC 回执批准后单次放行；批准的截图/片段在本地打包后经 DeliverablePublisher 加密回传，临时明文工作区立即以 CSPRNG 抹除。 / latest_snapshot, read_clip and point_camera always become proposals pushed to the phone and run once after an HMAC approval; approved captures are packed locally, sealed by DeliverablePublisher, and the plaintext workspace is CSPRNG-erased immediately."
    public static let tierStatement = "list_cameras、camera_health、recent_activity、who_was_at、ask_cameras 在摄像头白名单内只读执行，结果由 ToolOutputSanitizer 包装；latest_snapshot、read_clip、point_camera 一律待批；未声明工具按写类拒绝。 / The five read tools run within the camera allowlist and are wrapped by ToolOutputSanitizer; latest_snapshot, read_clip and point_camera always wait for approval; undeclared tools are refused as writes."
    public static let cameraStatement = "任何未列入白名单的摄像头名称都会被拒绝；手机端可按能力撤销 camera.health / camera.events / camera.snapshot，或一键移除单路/全部摄像头。 / Any camera outside the allowlist is refused; camera.health / camera.events / camera.snapshot can be revoked per capability from the phone, and one camera or every camera can be removed at once."
}

// MARK: - Gate state

/// The runtime half of the wall: what the owner has authorized right now. The
/// connector writes it on every settings apply; the registry sync writes the
/// denied capability set; the gate reads it synchronously, because
/// `MCPToolGate.refusal` runs inside the bridge's actor before a proposal is
/// minted or an approved call re-executes.
public struct CctvQLGateSnapshot: Sendable, Equatable {
    public var cameras: [String]
    public var allowPTZ: Bool
    public var denied: Set<String>

    public init(cameras: [String] = [], allowPTZ: Bool = false, denied: Set<String> = []) {
        self.cameras = cameras
        self.allowPTZ = allowPTZ
        self.denied = denied
    }
}

public final class CctvQLGateState: @unchecked Sendable {
    private let lock = NSLock()
    private var camerasStorage: [String] = []
    private var allowPTZStorage = false
    private var deniedStorage: Set<String> = []

    public init() {}

    public func update(cameras: [String], allowPTZ: Bool) {
        lock.withLock {
            camerasStorage = cameras
            allowPTZStorage = allowPTZ
        }
    }

    public func updateDenied(_ ids: Set<String>) {
        lock.withLock { deniedStorage = ids }
    }

    public var snapshot: CctvQLGateSnapshot {
        lock.withLock {
            CctvQLGateSnapshot(cameras: camerasStorage, allowPTZ: allowPTZStorage, denied: deniedStorage)
        }
    }
}

/// Tightens cctvQL's eight declared tools and nothing else.
public struct CctvQLToolGate: MCPToolGate {
    private let state: CctvQLGateState

    public init(state: CctvQLGateState) {
        self.state = state
    }

    public func effectiveSafety(serverID: String, tool: MCPTool) -> MCPToolSafety {
        guard serverID == CctvQLPolicy.connectorID else { return tool.safety }
        return CctvQLPolicy.tier(forTool: tool.name)
    }

    public func refusal(serverID: String, toolName: String, arguments: [String: JSONValue]) -> String? {
        guard serverID == CctvQLPolicy.connectorID else { return nil }
        return CctvQLPolicy.refusal(toolName: toolName, arguments: arguments, state: state.snapshot)
    }

    public func declaredSafety(serverID: String, tool: MCPTool) -> MCPToolSafety? {
        guard serverID == CctvQLPolicy.connectorID else { return nil }
        return CctvQLPolicy.tier(forTool: tool.name)
    }
}
