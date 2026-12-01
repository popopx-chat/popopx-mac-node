//
//  DeviceCapabilityModels.swift
//  PopopxMacNode — the vocabulary of the device and capability registry.
//
//  Five things this node can already do — its own sandboxed compute, Home
//  Assistant, MQTT, CalDAV and every registered MCP server — are described in one
//  shape so the phone's 「发现」 flow can answer "what is mounted here" without a
//  second directory per bridge.
//
//  Two rules are encoded in the types rather than in prose:
//
//  * every capability carries its own `permissions` policy (`allow` / `ask` /
//    `deny`), so revoking the camera does not revoke the calendar;
//  * capture-shaped capabilities default to `ask`. `sensor.capture`,
//    `camera.capture`, `audio.capture`, `location.read` and `home.control` are
//    the ids the registry refuses to default-open, because a default-open sensor
//    is background surveillance with a settings page.
//

import Foundation

public enum DeviceCapabilityPermission: String, Codable, Sendable, CaseIterable, Equatable {
    case allow
    case ask
    case deny

    public var labelZh: String {
        switch self {
        case .allow: return "允许"
        case .ask: return "逐次询问"
        case .deny: return "禁止"
        }
    }

    public var labelEn: String {
        switch self {
        case .allow: return "allow"
        case .ask: return "ask each time"
        case .deny: return "deny"
        }
    }
}

public enum DeviceType: String, Codable, Sendable, CaseIterable, Equatable {
    case macCompute = "mac.compute"
    case homeAssistant = "home.assistant"
    case mqttBroker = "mqtt.broker"
    case calDav = "caldav.calendar"
    case mcpServer = "mcp.server"
    /// The optional Frigate/cctvQL connector's camera surface. It is its own
    /// type rather than `mcp.server` so the phone can revoke camera access
    /// without revoking the MCP tools of every other server.
    case visionCamera = "cctv.frigate"
    /// The optional Telegram / WhatsApp / WeCom bridge. One row for all three
    /// platforms: the phone revokes `im.send` or `im.receive` once and every
    /// enabled platform follows.
    case imBridge = "im.bridge"
}

/// The capability identifiers the registry reasons about. Bridges may add their
/// own rows; only these names carry built-in default policy.
public enum DeviceCapabilities {
    public static let computeSandbox = "compute.sandbox"
    public static let sensorCapture = "sensor.capture"
    public static let cameraCapture = "camera.capture"
    public static let audioCapture = "audio.capture"
    public static let locationRead = "location.read"
    public static let homeControl = "home.control"
    public static let mqttPublish = "mqtt.publish"
    public static let mqttRead = "mqtt.read"
    public static let calendarRead = "calendar.read"
    /// The A2A negotiation's write capability: agreeing a slot is a read, but
    /// putting the meeting on the calendar is a write and defaults to `ask`.
    public static let calendarNegotiate = "calendar.negotiate"
    public static let mcpTool = "mcp.tool"
    /// The three capabilities behind the optional Frigate/cctvQL connector:
    /// health and event text are reads, a snapshot or clip is a capture.
    public static let cameraHealth = "camera.health"
    public static let cameraEvents = "camera.events"
    public static let cameraSnapshot = "camera.snapshot"
    /// The two directions of the optional external-IM bridges. Receiving is a
    /// read whose text is fenced as untrusted; sending is a write and starts at
    /// `ask`, where the "ask" is a one-shot HMAC card on the phone.
    public static let imReceive = "im.receive"
    public static let imSend = "im.send"

    /// The ids that may never default to `allow`. `sensor.capture` is the umbrella
    /// the three concrete capture ids roll up to; all four concrete captures are
    /// listed so a bridge naming one directly is caught by the same rule.
    /// `camera.snapshot` is the cctvQL connector's pixels-and-video capability,
    /// so it starts at `ask` even though the connector itself starts off.
    public static let sensitive: Set<String> = [
        sensorCapture, cameraCapture, audioCapture, locationRead, homeControl, cameraSnapshot
    ]

    public static func isSensitive(_ id: String) -> Bool {
        sensitive.contains(id)
    }

    /// Writes and captures default to `ask`; reads and local compute default to
    /// `allow`. Anything a bridge invents is treated as a read only when it is not
    /// in this table — a new id whose author forgot the policy is visible as
    /// `allow`, which the console renders, rather than silently prompting.
    public static func defaultPermission(for id: String) -> DeviceCapabilityPermission {
        if isSensitive(id) { return .ask }
        switch id {
        case mqttPublish, mcpTool, calendarNegotiate, imSend:
            return .ask
        default:
            return .allow
        }
    }
}

public struct DeviceConnection: Codable, Sendable, Equatable {
    public static let connected = "connected"
    public static let ready = "ready"
    public static let disabled = "disabled"
    public static let unavailable = "unavailable"

    public var status: String
    public var detail: String

    public init(status: String, detail: String = "") {
        self.status = status
        self.detail = detail
    }
}

public struct DeviceCapabilityEntry: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    /// The owner's per-capability policy. `ask` means every use mints a one-shot
    /// approval card; `deny` refuses before a card exists.
    public var permissions: DeviceCapabilityPermission
    public var sensitive: Bool
    public var detail: String

    public init(
        id: String,
        title: String,
        permissions: DeviceCapabilityPermission? = nil,
        sensitive: Bool? = nil,
        detail: String = ""
    ) {
        self.id = id
        self.title = title
        self.permissions = permissions ?? DeviceCapabilities.defaultPermission(for: id)
        self.sensitive = sensitive ?? DeviceCapabilities.isSensitive(id)
        self.detail = detail
    }
}

/// One device (or one bridge) in the registry. `device_id` and `device_type` are
/// the wire spellings; the JSON a phone reads uses exactly those keys.
public struct DeviceCapabilityDescriptor: Codable, Sendable, Equatable {
    public var deviceID: String
    public var deviceType: String
    public var label: String
    public var connection: DeviceConnection
    public var capabilities: [DeviceCapabilityEntry]

    public init(
        deviceID: String,
        deviceType: String,
        label: String,
        connection: DeviceConnection,
        capabilities: [DeviceCapabilityEntry]
    ) {
        self.deviceID = deviceID
        self.deviceType = deviceType
        self.label = label
        self.connection = connection
        self.capabilities = capabilities
    }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case deviceType = "device_type"
        case label
        case connection
        case capabilities
    }

    public func capability(_ id: String) -> DeviceCapabilityEntry? {
        capabilities.first { $0.id == id }
    }
}

/// The console card and the phone's 「发现」 read the same snapshot. Labels and
/// details are for the owner's eyes; `summaryFrame()` is the export that leaves
/// the machine and carries ids, permissions and status only.
public struct DeviceRegistrySnapshot: Codable, Sendable, Equatable {
    public var schema: String
    public var devices: [DeviceCapabilityDescriptor]
    public var pendingApprovals: [OneShotApprovalCard]
    public var generatedAt: String
    public var boundary: String

    public init(
        schema: String = DeviceCapabilityRegistry.schemaIdentifier,
        devices: [DeviceCapabilityDescriptor],
        pendingApprovals: [OneShotApprovalCard] = [],
        generatedAt: String = "",
        boundary: String = DeviceRegistrySnapshot.boundaryText
    ) {
        self.schema = schema
        self.devices = devices
        self.pendingApprovals = pendingApprovals
        self.generatedAt = generatedAt
        self.boundary = boundary
    }

    public static let boundaryText =
        "能力目录只描述本机已装配的桥接与权限；凭据、主机名与文件路径不进入导出帧 / the directory describes mounted bridges and policy only; credentials, host names and paths never enter the export frame"

    public static let disabled = DeviceRegistrySnapshot(devices: [])
}

/// What a paired phone may receive. No labels, no destinations, no detail prose:
/// a capability id and its permission are the whole fact, so a copied frame
/// cannot leak the owner's LAN layout or a server's command line.
public struct DeviceRegistrySummaryFrame: Codable, Sendable, Equatable {
    public var schema: String
    public var type: String
    public var generatedAt: String
    public var devices: [DeviceSummary]

    public init(
        schema: String = DeviceCapabilityRegistry.schemaIdentifier,
        type: String = "capability_summary",
        generatedAt: String,
        devices: [DeviceSummary]
    ) {
        self.schema = schema
        self.type = type
        self.generatedAt = generatedAt
        self.devices = devices
    }

    public struct DeviceSummary: Codable, Sendable, Equatable {
        public var deviceID: String
        public var deviceType: String
        public var connection: String
        public var capabilities: [String]
        public var permissions: [String: String]

        public init(
            deviceID: String,
            deviceType: String,
            connection: String,
            capabilities: [String],
            permissions: [String: String]
        ) {
            self.deviceID = deviceID
            self.deviceType = deviceType
            self.connection = connection
            self.capabilities = capabilities
            self.permissions = permissions
        }

        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id"
            case deviceType = "device_type"
            case connection
            case capabilities
            case permissions
        }
    }

    /// The frame minus its timestamp. Two frames whose devices, capabilities,
    /// connection states and permissions agree are the same directory however far
    /// apart they were stamped, so this — not the encoded frame — is the key a
    /// publisher compares before pushing another card.
    public var contentFingerprint: String {
        Self.contentFingerprint(devices: devices)
    }

    public static func contentFingerprint(devices: [DeviceSummary]) -> String {
        let lines = devices.map { device in
            let permissions = device.permissions
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: ",")
            return "\(device.deviceID)|\(device.deviceType)|\(device.connection)|"
                + "\(device.capabilities.joined(separator: ","))|\(permissions)"
        }
        return Digest.sha256Hex(lines.joined(separator: "\n"))
    }
}

/// What a successful sensor authorization is. Only the registry mints one, and
/// only after `OneShotApprovalGate.authorize` has consumed an approval — except
/// for the owner's explicit `allow` policy, whose `singleUse` flag is false so the
/// distinction stays visible to the caller and the audit row.
public struct SensorCaptureAuthorization: Sendable, Equatable {
    public let deviceID: String
    public let capability: String
    public let target: String
    public let authorizedAt: Date
    public let singleUse: Bool
    public let approvalID: String

    init(deviceID: String, capability: String, target: String, authorizedAt: Date, singleUse: Bool, approvalID: String) {
        self.deviceID = deviceID
        self.capability = capability
        self.target = target
        self.authorizedAt = authorizedAt
        self.singleUse = singleUse
        self.approvalID = approvalID
    }
}

public enum SensorCaptureRequest: Sendable, Equatable {
    /// The owner's policy refuses this capability outright.
    case denied(String)
    /// Nothing runs until `decideCapture` approves and `consumeCapture` redeems.
    case pending(OneShotApprovalTicket)
    /// The owner's standing `allow` policy covers this use.
    case allowed(SensorCaptureAuthorization)
}

// MARK: - Console control payloads

public struct DeviceRegistryControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var deviceID: String?
    public var capability: String?
    public var permission: String?
    public var approvalID: String?

    public init(
        verb: String,
        deviceID: String? = nil,
        capability: String? = nil,
        permission: String? = nil,
        approvalID: String? = nil
    ) {
        self.verb = verb
        self.deviceID = deviceID
        self.capability = capability
        self.permission = permission
        self.approvalID = approvalID
    }
}

public struct DeviceRegistryControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var outcome: String
    public var detail: String
    public var registry: DeviceRegistrySnapshot

    public init(ok: Bool, verb: String, outcome: String, detail: String, registry: DeviceRegistrySnapshot) {
        self.ok = ok
        self.verb = verb
        self.outcome = outcome
        self.detail = detail
        self.registry = registry
    }
}
