//
//  DeviceRegistryComposer.swift
//  PopopxMacNode — turns what the five bridges already report about themselves into
//  `DeviceCapabilityDescriptor` rows.
//
//  The composer is pure: a facts value in, descriptors out. The app re-composes on
//  every refresh instead of teaching each bridge about the registry, so a bridge
//  that is disabled simply disappears from the list and nothing has to remember to
//  deregister it.
//

import Foundation

public struct DeviceMCPServerFact: Sendable, Equatable {
    public var id: String
    public var label: String
    public var enabled: Bool
    public var connected: Bool
    public var toolCount: Int
    public var mutatingCount: Int

    public init(id: String, label: String = "", enabled: Bool = true, connected: Bool = false, toolCount: Int = 0, mutatingCount: Int = 0) {
        self.id = id
        self.label = label
        self.enabled = enabled
        self.connected = connected
        self.toolCount = toolCount
        self.mutatingCount = mutatingCount
    }
}

/// Everything the bridges know, flattened. Defaults describe an unwired node, so a
/// caller only fills the fields it actually has.
public struct DeviceRegistryFacts: Sendable, Equatable {
    public var computeReady: Bool
    public var computeDetail: String
    public var homeEnabled: Bool
    public var homeReachable: Bool
    public var mqttConfigured: Bool
    public var mqttConnected: Bool
    public var calendarConfigured: Bool
    public var calendarState: String
    public var calendarServerCount: Int
    /// Present only while the optional Frigate/cctvQL connector is on; a
    /// switched-off connector adds no row, exactly like a switched-off bridge.
    public var cctvEnabled: Bool
    public var cctvConnected: Bool
    public var cctvCameraCount: Int
    /// Present only while at least one external-IM platform is on. `connected`
    /// means at least one platform has the credentials its inbound channel needs.
    public var imEnabled: Bool
    public var imConnected: Bool
    public var imPlatformCount: Int
    public var mcpServers: [DeviceMCPServerFact]

    public init(
        computeReady: Bool = true,
        computeDetail: String = "",
        homeEnabled: Bool = false,
        homeReachable: Bool = false,
        mqttConfigured: Bool = false,
        mqttConnected: Bool = false,
        calendarConfigured: Bool = false,
        calendarState: String = "",
        calendarServerCount: Int = 0,
        cctvEnabled: Bool = false,
        cctvConnected: Bool = false,
        cctvCameraCount: Int = 0,
        imEnabled: Bool = false,
        imConnected: Bool = false,
        imPlatformCount: Int = 0,
        mcpServers: [DeviceMCPServerFact] = []
    ) {
        self.computeReady = computeReady
        self.computeDetail = computeDetail
        self.homeEnabled = homeEnabled
        self.homeReachable = homeReachable
        self.mqttConfigured = mqttConfigured
        self.mqttConnected = mqttConnected
        self.calendarConfigured = calendarConfigured
        self.calendarState = calendarState
        self.calendarServerCount = calendarServerCount
        self.cctvEnabled = cctvEnabled
        self.cctvConnected = cctvConnected
        self.cctvCameraCount = cctvCameraCount
        self.imEnabled = imEnabled
        self.imConnected = imConnected
        self.imPlatformCount = imPlatformCount
        self.mcpServers = mcpServers
    }
}

public enum DeviceRegistryComposer {
    public static let localDeviceID = "mac.local"
    public static let homeDeviceID = "home.assistant"
    public static let mqttDeviceID = "mqtt.bridge"
    public static let calendarDeviceID = "calendar.caldav"

    public static func mcpDeviceID(_ serverID: String) -> String {
        "mcp.\(serverID)"
    }

    public static func compose(_ facts: DeviceRegistryFacts) -> [DeviceCapabilityDescriptor] {
        [local(facts), home(facts), mqtt(facts), calendar(facts)]
            + (facts.cctvEnabled ? [cctv(facts)] : [])
            + (facts.imEnabled ? [externalIM(facts)] : [])
            + facts.mcpServers.map(mcp)
    }

    /// The optional external-IM bridge row. Receiving is a read that is always
    /// fenced as untrusted text; sending is a write that always defaults to
    /// `ask`. One row serves all three platforms because a phone revoking
    /// `im.send` must refuse the next Telegram, WhatsApp and WeCom card alike.
    private static func externalIM(_ facts: DeviceRegistryFacts) -> DeviceCapabilityDescriptor {
        let status = facts.imConnected ? DeviceConnection.connected : DeviceConnection.unavailable
        let detail = facts.imConnected
            ? "\(facts.imPlatformCount) 个平台已开启；入站文本标记为不可信，外发逐次手机批准 / \(facts.imPlatformCount) platform(s) on; inbound text is fenced as untrusted and every send needs phone approval"
            : "已开启但尚无平台具备完整入站凭据 / on, but no platform has a complete inbound credential set yet"
        return DeviceCapabilityDescriptor(
            deviceID: ExternalIMPolicy.deviceID,
            deviceType: DeviceType.imBridge.rawValue,
            label: "外部 IM 官方桥接 / external IM bridges",
            connection: DeviceConnection(status: status, detail: detail),
            capabilities: [
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.imReceive,
                    title: "入站消息 / inbound messages",
                    detail: "只读：所有正文经 ToolOutputSanitizer 剥离控制符并标记 <untrusted_external_im> / read: every body is stripped and fenced as <untrusted_external_im>"
                ),
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.imSend,
                    title: "外发消息 / outbound messages",
                    detail: "写类：每次发送都是一张 HMAC 一次性审批卡，平台×会话×正文绑定 / write: every send is one HMAC one-shot card bound to platform × conversation × body"
                )
            ]
        )
    }

    private static func local(_ facts: DeviceRegistryFacts) -> DeviceCapabilityDescriptor {
        let connection = facts.computeReady
            ? DeviceConnection(status: DeviceConnection.ready, detail: facts.computeDetail)
            : DeviceConnection(status: DeviceConnection.unavailable, detail: facts.computeDetail)
        return DeviceCapabilityDescriptor(
            deviceID: localDeviceID,
            deviceType: DeviceType.macCompute.rawValue,
            label: "本机沙箱工作区 / local sandbox workspace",
            connection: connection,
            capabilities: [
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.computeSandbox,
                    title: "沙箱计算 / sandboxed compute",
                    detail: "0700 任务工作区，交付后按保留策略清除 / 0700 task workspace, erased by retention policy"
                ),
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.sensorCapture,
                    title: "传感器采集 / sensor capture",
                    detail: "相机、麦克风、位置按次授权；未授权不采集 / camera, microphone and location are authorized per use; nothing captures before approval"
                )
            ]
        )
    }

    private static func home(_ facts: DeviceRegistryFacts) -> DeviceCapabilityDescriptor {
        let status: String
        let detail: String
        if !facts.homeEnabled {
            status = DeviceConnection.disabled
            detail = "Home Assistant 桥未启用 / bridge not enabled"
        } else if facts.homeReachable {
            status = DeviceConnection.connected
            detail = "服务调用记为写类操作，逐次审批 / service calls count as writes and need one-shot approval"
        } else {
            status = DeviceConnection.unavailable
            detail = "已配置但当前不可达 / configured, currently unreachable"
        }
        return DeviceCapabilityDescriptor(
            deviceID: homeDeviceID,
            deviceType: DeviceType.homeAssistant.rawValue,
            label: "Home Assistant",
            connection: DeviceConnection(status: status, detail: detail),
            capabilities: [
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.homeControl,
                    title: "家居控制 / home control",
                    detail: "所有服务调用默认 ask / every service call defaults to ask"
                )
            ]
        )
    }

    private static func mqtt(_ facts: DeviceRegistryFacts) -> DeviceCapabilityDescriptor {
        let status: String
        if !facts.mqttConfigured {
            status = DeviceConnection.disabled
        } else if facts.mqttConnected {
            status = DeviceConnection.connected
        } else {
            status = DeviceConnection.unavailable
        }
        return DeviceCapabilityDescriptor(
            deviceID: mqttDeviceID,
            deviceType: DeviceType.mqttBroker.rawValue,
            label: "MQTT 桥 / broker bridge",
            connection: DeviceConnection(
                status: status,
                detail: facts.mqttConfigured ? "主题与主机不入库 / topics and broker host are not persisted" : "未配置 / not configured"
            ),
            capabilities: [
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.mqttRead,
                    title: "订阅读取 / subscribe",
                    detail: "只读主题订阅 / read-only topic subscription"
                ),
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.mqttPublish,
                    title: "发布消息 / publish",
                    detail: "发布属于写类，默认 ask / publishing is a write and defaults to ask"
                )
            ]
        )
    }

    private static func calendar(_ facts: DeviceRegistryFacts) -> DeviceCapabilityDescriptor {
        let status: String
        let detail: String
        if !facts.calendarConfigured {
            status = DeviceConnection.disabled
            detail = "CalDAV 未配置 / not configured"
        } else if facts.calendarServerCount > 0 {
            status = DeviceConnection.connected
            detail = "\(facts.calendarServerCount) 个日历账户；账户地址不入库 / \(facts.calendarServerCount) calendar account(s); account URLs are not persisted"
        } else {
            status = DeviceConnection.unavailable
            detail = facts.calendarState.isEmpty ? "已配置但未连接 / configured, not connected" : facts.calendarState
        }
        return DeviceCapabilityDescriptor(
            deviceID: calendarDeviceID,
            deviceType: DeviceType.calDav.rawValue,
            label: "CalDAV 日历 / calendar",
            connection: DeviceConnection(status: status, detail: detail),
            capabilities: [
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.calendarRead,
                    title: "日程读取 / calendar read",
                    detail: "事件写入仍走隐私提案 / event writes still use the privacy proposal ledger"
                ),
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.calendarNegotiate,
                    title: "双人协商写入 / negotiated meeting write",
                    detail: "对端只看到空闲时段；达成共识后需主人一次性批准才写入 / peers see free slots only; a meeting is written once the owner approves"
                )
            ]
        )
    }

    /// The optional camera surface. Its three capabilities are the phone's
    /// revocation granularity: health and event text are reads, snapshots and
    /// clips are one capture capability so one tap can refuse them all. The row
    /// exists only while the connector is on, so a disabled card leaves no trace
    /// in the directory.
    private static func cctv(_ facts: DeviceRegistryFacts) -> DeviceCapabilityDescriptor {
        let status = facts.cctvConnected ? DeviceConnection.connected : DeviceConnection.unavailable
        let detail = facts.cctvConnected
            ? "\(facts.cctvCameraCount) 路授权摄像头；原始视频不出局域网 / \(facts.cctvCameraCount) authorized camera(s); raw video stays on the LAN"
            : "连接器已开启但 cctvQL 服务当前不可用 / the connector is on but cctvQL is currently unavailable"
        return DeviceCapabilityDescriptor(
            deviceID: CctvQLPolicy.deviceID,
            deviceType: DeviceType.visionCamera.rawValue,
            label: "Frigate / cctvQL 摄像头 / cameras",
            connection: DeviceConnection(status: status, detail: detail),
            capabilities: [
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.cameraHealth,
                    title: "摄像头健康 / camera health",
                    detail: "只读：list_cameras 与 camera_health / read: list_cameras and camera_health"
                ),
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.cameraEvents,
                    title: "事件文本 / event text",
                    detail: "只读：事件记录按摄像头白名单，结果包装为不可信文本 / reads: event text within the allowlist, wrapped as untrusted text"
                ),
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.cameraSnapshot,
                    title: "截图与录像 / snapshots & clips",
                    detail: "敏感：latest_snapshot、read_clip 与 point_camera 逐次手机批准 / sensitive: one phone approval per capture or PTZ move"
                )
            ]
        )
    }

    private static func mcp(_ server: DeviceMCPServerFact) -> DeviceCapabilityDescriptor {        let status: String
        if !server.enabled {
            status = DeviceConnection.disabled
        } else if server.connected {
            status = DeviceConnection.ready
        } else {
            status = DeviceConnection.unavailable
        }
        return DeviceCapabilityDescriptor(
            deviceID: mcpDeviceID(server.id),
            deviceType: DeviceType.mcpServer.rawValue,
            label: server.label.isEmpty ? server.id : server.label,
            connection: DeviceConnection(
                status: status,
                detail: "\(server.toolCount) 个工具，其中 \(server.mutatingCount) 个写类 / \(server.toolCount) tools, \(server.mutatingCount) mutating"
            ),
            capabilities: [
                DeviceCapabilityEntry(
                    id: DeviceCapabilities.mcpTool,
                    title: "MCP 工具 / tools",
                    detail: "调用结果一律包装为不可信外部文本 / results are always wrapped as untrusted external text"
                )
            ]
        )
    }
}
