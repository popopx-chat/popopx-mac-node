//
//  DirectVideoChannelModels.swift
//  PopopxMacNode — native direct video channel: settings, runtime, control and
//  registration types. Wire JSON for the client-facing endpoints is built in
//  `DirectVideoChannelService`; nothing sensitive lives in any type here.
//

import Foundation

// MARK: - Delivery mode

/// The three-way video channel delivery switch. Each mode decides which of the
/// two independent lanes run: the local direct lane (`DirectVideoChannelService`
/// on the node's LAN port) and the commercial `Service Suite` bridge lane. The
/// two lanes never share tokens, sessions or ledgers — switching a mode only
/// starts or stops a lane, it never re-labels the other lane's state.
public enum VideoChannelDeliveryMode: String, Codable, Sendable, CaseIterable, Hashable {
    /// Local direct only: the direct endpoints run, the suite bridge stays off.
    case directOnly = "directOnly"
    /// Commercial gateway only: the suite bridge runs, direct endpoints refuse.
    case suiteBridgeOnly = "suiteBridgeOnly"
    /// Both lanes run independently (the recommended default).
    case dualHybrid = "dualHybrid"

    public static let recommended: VideoChannelDeliveryMode = .dualHybrid

    public var allowsDirect: Bool { self != .suiteBridgeOnly }
    public var allowsSuiteBridge: Bool { self != .directOnly }

    public var titleZh: String {
        switch self {
        case .directOnly: return "仅本地直连"
        case .suiteBridgeOnly: return "仅商业网关"
        case .dualHybrid: return "双模并行（推荐）"
        }
    }

    public var titleEn: String {
        switch self {
        case .directOnly: return "Direct only"
        case .suiteBridgeOnly: return "Service Suite bridge only"
        case .dualHybrid: return "Dual hybrid (recommended)"
        }
    }

    public func title(_ language: ConsoleLanguage) -> String {
        switch language {
        case .chineseSimplified, .chineseTraditional: return titleZh
        default: return titleEn
        }
    }
}

// MARK: - Runtime configuration

/// Everything the delivery runtime needs to run both lanes. Persisted settings
/// feed `mode` and `directChannelEnabled`; the bind host/port, gateway origin
/// and identity overrides are supplied by the composition root (app or CLI).
public struct RuntimeConfig: Codable, Sendable, Equatable {
    public var mode: VideoChannelDeliveryMode
    public var directChannelEnabled: Bool
    public var bindHost: String
    public var bindPort: UInt16
    public var gatewayOrigin: String?
    public var serviceId: String?
    public var channelName: String?
    public var suiteBridgeOrigin: String?

    public init(
        mode: VideoChannelDeliveryMode = .dualHybrid,
        directChannelEnabled: Bool = true,
        bindHost: String = "0.0.0.0",
        bindPort: UInt16 = 18_920,
        gatewayOrigin: String? = nil,
        serviceId: String? = nil,
        channelName: String? = nil,
        suiteBridgeOrigin: String? = nil
    ) {
        self.mode = mode
        self.directChannelEnabled = directChannelEnabled
        self.bindHost = bindHost
        self.bindPort = bindPort
        self.gatewayOrigin = gatewayOrigin
        self.serviceId = serviceId
        self.channelName = channelName
        self.suiteBridgeOrigin = suiteBridgeOrigin
    }

    public var directActive: Bool { directChannelEnabled && mode.allowsDirect }
    public var suiteBridgeActive: Bool { mode.allowsSuiteBridge }
}

/// The observed state of both lanes after a config application.
public struct ChannelDeliveryStatus: Codable, Sendable, Equatable {
    public var mode: VideoChannelDeliveryMode
    public var directActive: Bool
    public var suiteBridgeActive: Bool
    public var bindHost: String
    public var bindPort: Int
    public var gatewayOrigin: String?
    public var serviceId: String?
    public var suiteBridgeTokenCount: Int
    public var directEnabled: Bool

    public init(
        mode: VideoChannelDeliveryMode,
        directActive: Bool,
        suiteBridgeActive: Bool,
        bindHost: String,
        bindPort: Int,
        gatewayOrigin: String?,
        serviceId: String?,
        suiteBridgeTokenCount: Int,
        directEnabled: Bool
    ) {
        self.mode = mode
        self.directActive = directActive
        self.suiteBridgeActive = suiteBridgeActive
        self.bindHost = bindHost
        self.bindPort = bindPort
        self.gatewayOrigin = gatewayOrigin
        self.serviceId = serviceId
        self.suiteBridgeTokenCount = suiteBridgeTokenCount
        self.directEnabled = directEnabled
    }
}

/// Hot-switchable delivery runtime shared by the console and the CLI. It owns
/// the mode, flips the direct service's enabled switch synchronously and keeps
/// the suite-bridge token lane in memory, completely separate from every
/// direct invite (`bct_`), session (`bcs_`) or pairing (`pw_`) value.
public actor ChannelDeliveryRuntime {
    private let direct: DirectVideoChannelService?
    private let clock: @Sendable () -> Date
    private var config: RuntimeConfig
    private var suiteBridgeTokens: [String: SuiteBridgeToken] = [:]
    private var suiteBridgeTokenOrder: [String] = []

    private struct SuiteBridgeToken {
        var id: String
        var tokenHash: String
        var issuedAtMs: Int
        var expiresAtMs: Int?
        var revokedAtMs: Int?
    }

    public init(
        config: RuntimeConfig = RuntimeConfig(),
        directChannel: DirectVideoChannelService? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = config
        self.direct = directChannel
        self.clock = now
    }

    /// Applies a config immediately. A direct lane that is switched off refuses
    /// every direct endpoint (503) and a suite-bridge lane that is switched off
    /// revokes its own tokens — neither touches the other lane's state.
    @discardableResult
    public func apply(_ newConfig: RuntimeConfig) async -> ChannelDeliveryStatus {
        config = newConfig
        let directActive = newConfig.directActive
        await direct?.setEnabled(directActive)
        await direct?.setDefaultGatewayOrigin(newConfig.gatewayOrigin)
        if !newConfig.suiteBridgeActive {
            revokeAllSuiteBridgeTokensLocked()
        }
        return await status()
    }

    public func currentConfig() -> RuntimeConfig { config }

    public func status() async -> ChannelDeliveryStatus {
        let directEnabled = await direct?.isEnabled ?? false
        let activeTokens = suiteBridgeTokens.values.filter { token in
            token.revokedAtMs == nil && (token.expiresAtMs == nil || token.expiresAtMs! > nowMs())
        }.count
        let serviceId = await direct?.status().serviceId ?? config.serviceId
        return ChannelDeliveryStatus(
            mode: config.mode,
            directActive: directEnabled && config.directActive,
            suiteBridgeActive: config.suiteBridgeActive,
            bindHost: config.bindHost,
            bindPort: Int(config.bindPort),
            gatewayOrigin: config.gatewayOrigin,
            serviceId: serviceId,
            suiteBridgeTokenCount: config.suiteBridgeActive ? activeTokens : 0,
            directEnabled: directEnabled
        )
    }

    // MARK: Suite bridge lane (independent from direct tokens)

    /// Mints a suite-bridge token. Only the bridge lane is active while this
    /// succeeds; the token prefix is deliberately distinct from direct invites
    /// (`bct_`) and direct sessions (`bcs_`).
    public func issueSuiteBridgeToken(ttlSeconds: Int? = nil) -> String? {
        guard config.suiteBridgeActive else { return nil }
        let token = "sbs_" + MeshCrypto.base64URL(MeshCrypto.randomBytes(24))
        let now = nowMs()
        var expiresAtMs: Int?
        if let ttlSeconds {
            let bounded = min(max(ttlSeconds, 1), 30 * 24 * 60 * 60)
            expiresAtMs = now + bounded * 1_000
        }
        let record = SuiteBridgeToken(
            id: "sbt_" + MeshCrypto.randomToken(8),
            tokenHash: Digest.sha256Hex(token),
            issuedAtMs: now,
            expiresAtMs: expiresAtMs,
            revokedAtMs: nil
        )
        suiteBridgeTokens[record.id] = record
        suiteBridgeTokenOrder.append(record.id)
        trimSuiteBridgeTokens()
        return token
    }

    public func validateSuiteBridgeToken(_ token: String) -> Bool {
        guard config.suiteBridgeActive else { return false }
        let hash = Digest.sha256Hex(token)
        guard let record = suiteBridgeTokens.values.first(where: { $0.tokenHash == hash }),
              record.revokedAtMs == nil else {
            return false
        }
        if let expiresAtMs = record.expiresAtMs, expiresAtMs <= nowMs() { return false }
        return true
    }

    public func revokeSuiteBridgeTokens() {
        revokeAllSuiteBridgeTokensLocked()
    }

    public func revokeSuiteBridgeToken(_ token: String) -> Bool {
        let hash = Digest.sha256Hex(token)
        guard let record = suiteBridgeTokens.values.first(where: { $0.tokenHash == hash }),
              record.revokedAtMs == nil else {
            return false
        }
        suiteBridgeTokens[record.id]?.revokedAtMs = nowMs()
        return true
    }

    public func suiteBridgeTokenCount() -> Int {
        suiteBridgeTokens.values.filter { $0.revokedAtMs == nil }.count
    }

    private func revokeAllSuiteBridgeTokensLocked() {
        let now = nowMs()
        for (id, record) in suiteBridgeTokens where record.revokedAtMs == nil {
            suiteBridgeTokens[id]?.revokedAtMs = now
        }
    }

    private func trimSuiteBridgeTokens() {
        while suiteBridgeTokenOrder.count > 256 {
            let oldest = suiteBridgeTokenOrder.removeFirst()
            suiteBridgeTokens.removeValue(forKey: oldest)
        }
    }

    private func nowMs() -> Int {
        Int(clock().timeIntervalSince1970 * 1_000)
    }
}

// MARK: - Control plane types

public struct DirectChannelControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var channel: String?
    public var title: String?
    public var detail: String?
    public var description: String?
    public var label: String?
    public var singleUse: Bool?
    public var expiresInSeconds: Int?
    public var inviteId: String?
    public var approvalId: String?
    public var source: String?
    public var video: String?
    public var channelId: String?
    public var queueId: Int?
    public var queueName: String?
    public var mode: VideoChannelDeliveryMode?
    public var directChannelEnabled: Bool?
    public var pixelSize: Int?
    public var gatewayOrigin: String?

    public init(
        verb: String,
        channel: String? = nil,
        title: String? = nil,
        detail: String? = nil,
        description: String? = nil,
        label: String? = nil,
        singleUse: Bool? = nil,
        expiresInSeconds: Int? = nil,
        inviteId: String? = nil,
        approvalId: String? = nil,
        source: String? = nil,
        video: String? = nil,
        channelId: String? = nil,
        queueId: Int? = nil,
        queueName: String? = nil,
        mode: VideoChannelDeliveryMode? = nil,
        directChannelEnabled: Bool? = nil,
        pixelSize: Int? = nil,
        gatewayOrigin: String? = nil
    ) {
        self.verb = verb
        self.channel = channel
        self.title = title
        self.detail = detail
        self.description = description
        self.label = label
        self.singleUse = singleUse
        self.expiresInSeconds = expiresInSeconds
        self.inviteId = inviteId
        self.approvalId = approvalId
        self.source = source
        self.video = video
        self.channelId = channelId
        self.queueId = queueId
        self.queueName = queueName
        self.mode = mode
        self.directChannelEnabled = directChannelEnabled
        self.pixelSize = pixelSize
        self.gatewayOrigin = gatewayOrigin
    }
}

public struct DirectChannelWatermarkInfo: Codable, Sendable, Equatable {
    public var queueId: Int
    public var queueName: String?
    public var payloadBits: Int?
    public var slots: Int?
    public var repeats: Int?
    public var holes: Int?
    public var approvalId: String?
    public var artifactName: String?
    public var traceSha256: String?

    public init(
        queueId: Int,
        queueName: String? = nil,
        payloadBits: Int? = nil,
        slots: Int? = nil,
        repeats: Int? = nil,
        holes: Int? = nil,
        approvalId: String? = nil,
        artifactName: String? = nil,
        traceSha256: String? = nil
    ) {
        self.queueId = queueId
        self.queueName = queueName
        self.payloadBits = payloadBits
        self.slots = slots
        self.repeats = repeats
        self.holes = holes
        self.approvalId = approvalId
        self.artifactName = artifactName
        self.traceSha256 = traceSha256
    }
}

public struct DirectChannelRenditionRegistration: Codable, Sendable, Equatable {
    public var id: String
    public var width: Int
    public var height: Int
    public var bandwidth: Int
    public var codecs: String
    public var frameRate: Int
    public var initName: String
    public var segmentNames: [String]
    public var segmentDurationMs: Int

    public init(
        id: String,
        width: Int,
        height: Int,
        bandwidth: Int,
        codecs: String,
        frameRate: Int,
        initName: String = "init.mp4",
        segmentNames: [String],
        segmentDurationMs: Int
    ) {
        self.id = id
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.codecs = codecs
        self.frameRate = frameRate
        self.initName = initName
        self.segmentNames = segmentNames
        self.segmentDurationMs = segmentDurationMs
    }
}

public struct DirectChannelVideoRegistration: Codable, Sendable, Equatable {
    public var videoID: String
    public var channelID: String
    public var title: String
    public var description: String
    public var durationMs: Int
    public var hasAudio: Bool
    public var renditions: [DirectChannelRenditionRegistration]
    public var watermark: DirectChannelWatermarkInfo?
    public var manifestSha256: String?
    public var publishedAtMs: Int?

    public init(
        videoID: String,
        channelID: String,
        title: String,
        description: String = "",
        durationMs: Int,
        hasAudio: Bool,
        renditions: [DirectChannelRenditionRegistration],
        watermark: DirectChannelWatermarkInfo? = nil,
        manifestSha256: String? = nil,
        publishedAtMs: Int? = nil
    ) {
        self.videoID = videoID
        self.channelID = channelID
        self.title = title
        self.description = description
        self.durationMs = durationMs
        self.hasAudio = hasAudio
        self.renditions = renditions
        self.watermark = watermark
        self.manifestSha256 = manifestSha256
        self.publishedAtMs = publishedAtMs
    }
}

public struct DirectChannelInviteSummary: Codable, Sendable, Equatable {
    public var inviteId: String
    public var label: String
    public var singleUse: Bool
    public var createdAtMs: Int
    public var expiresAtMs: Int?
    public var revokedAtMs: Int?
    public var useCount: Int
    public var active: Bool

    public init(
        inviteId: String, label: String, singleUse: Bool,
        createdAtMs: Int, expiresAtMs: Int?, revokedAtMs: Int?,
        useCount: Int, active: Bool
    ) {
        self.inviteId = inviteId
        self.label = label
        self.singleUse = singleUse
        self.createdAtMs = createdAtMs
        self.expiresAtMs = expiresAtMs
        self.revokedAtMs = revokedAtMs
        self.useCount = useCount
        self.active = active
    }
}

public struct DirectChannelVideoSummary: Codable, Sendable, Equatable {
    public var videoId: String
    public var channelId: String
    public var title: String
    public var description: String
    public var durationMs: Int
    public var publishedAtMs: Int
    public var renditionCount: Int
    public var segmentCount: Int
    public var hasAudio: Bool
    public var watermark: DirectChannelWatermarkInfo?
    public var manifestSha256: String?

    public init(
        videoId: String, channelId: String, title: String, description: String,
        durationMs: Int, publishedAtMs: Int, renditionCount: Int, segmentCount: Int,
        hasAudio: Bool, watermark: DirectChannelWatermarkInfo?, manifestSha256: String?
    ) {
        self.videoId = videoId
        self.channelId = channelId
        self.title = title
        self.description = description
        self.durationMs = durationMs
        self.publishedAtMs = publishedAtMs
        self.renditionCount = renditionCount
        self.segmentCount = segmentCount
        self.hasAudio = hasAudio
        self.watermark = watermark
        self.manifestSha256 = manifestSha256
    }
}

public struct DirectChannelIdentitySummary: Codable, Sendable, Equatable {
    public var serviceId: String
    public var displayName: String
    public var publicKey: String
    public var fingerprint: String
    public var trustBadge: String
    public var capabilities: [String]
    public var signature: String

    public init(
        serviceId: String, displayName: String, publicKey: String,
        fingerprint: String, trustBadge: String, capabilities: [String],
        signature: String
    ) {
        self.serviceId = serviceId
        self.displayName = displayName
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        self.trustBadge = trustBadge
        self.capabilities = capabilities
        self.signature = signature
    }
}

public struct DirectChannelPendingApproval: Codable, Sendable, Equatable {
    public var approvalId: String
    public var title: String
    public var detail: String
    public var status: String
    public var video: String?
    public var sourceName: String?

    public init(
        approvalId: String, title: String, detail: String, status: String,
        video: String?, sourceName: String?
    ) {
        self.approvalId = approvalId
        self.title = title
        self.detail = detail
        self.status = status
        self.video = video
        self.sourceName = sourceName
    }
}

public struct DirectChannelControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var serviceId: String?
    public var fingerprint: String?
    public var displayName: String?
    public var enabled: Bool?
    public var mode: VideoChannelDeliveryMode?
    public var directActive: Bool?
    public var suiteBridgeActive: Bool?
    public var bindHost: String?
    public var bindPort: Int?
    public var gatewayOrigin: String?
    public var link: String?
    public var token: String?
    public var inviteId: String?
    public var expiresAt: String?
    public var singleUse: Bool?
    public var videoId: String?
    public var approvalId: String?
    public var approvalStatus: String?
    public var status: String?
    public var videos: [DirectChannelVideoSummary]?
    public var invites: [DirectChannelInviteSummary]?
    public var pendingApprovals: [DirectChannelPendingApproval]?
    public var pendingCount: Int?
    public var identity: DirectChannelIdentitySummary?
    public var watermark: DirectChannelWatermarkInfo?
    public var manifestDigest: String?
    public var suiteBridgeTokenCount: Int?
    public var qrPngBase64: String?

    public init(
        ok: Bool,
        verb: String,
        detail: String,
        serviceId: String? = nil,
        fingerprint: String? = nil,
        displayName: String? = nil,
        enabled: Bool? = nil,
        mode: VideoChannelDeliveryMode? = nil,
        directActive: Bool? = nil,
        suiteBridgeActive: Bool? = nil,
        bindHost: String? = nil,
        bindPort: Int? = nil,
        gatewayOrigin: String? = nil,
        link: String? = nil,
        token: String? = nil,
        inviteId: String? = nil,
        expiresAt: String? = nil,
        singleUse: Bool? = nil,
        videoId: String? = nil,
        approvalId: String? = nil,
        approvalStatus: String? = nil,
        status: String? = nil,
        videos: [DirectChannelVideoSummary]? = nil,
        invites: [DirectChannelInviteSummary]? = nil,
        pendingApprovals: [DirectChannelPendingApproval]? = nil,
        pendingCount: Int? = nil,
        identity: DirectChannelIdentitySummary? = nil,
        watermark: DirectChannelWatermarkInfo? = nil,
        manifestDigest: String? = nil,
        suiteBridgeTokenCount: Int? = nil,
        qrPngBase64: String? = nil
    ) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.serviceId = serviceId
        self.fingerprint = fingerprint
        self.displayName = displayName
        self.enabled = enabled
        self.mode = mode
        self.directActive = directActive
        self.suiteBridgeActive = suiteBridgeActive
        self.bindHost = bindHost
        self.bindPort = bindPort
        self.gatewayOrigin = gatewayOrigin
        self.link = link
        self.token = token
        self.inviteId = inviteId
        self.expiresAt = expiresAt
        self.singleUse = singleUse
        self.videoId = videoId
        self.approvalId = approvalId
        self.approvalStatus = approvalStatus
        self.status = status
        self.videos = videos
        self.invites = invites
        self.pendingApprovals = pendingApprovals
        self.pendingCount = pendingCount
        self.identity = identity
        self.watermark = watermark
        self.manifestDigest = manifestDigest
        self.suiteBridgeTokenCount = suiteBridgeTokenCount
        self.qrPngBase64 = qrPngBase64
    }
}

// MARK: - Direct HTTP reply

/// One complete reply from the direct channel HTTP surface. The server writes
/// these verbatim; the service builds them without touching a socket so every
/// endpoint is testable offline.
public struct DirectHTTPReply: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func json(
        _ status: Int,
        _ object: [String: Any],
        headers: [String: String] = [:]
    ) -> DirectHTTPReply {
        var merged = headers
        merged["Content-Type"] = "application/json; charset=utf-8"
        merged["X-Content-Type-Options"] = "nosniff"
        merged["Cache-Control"] = "private, no-store"
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{}".utf8)
        return DirectHTTPReply(status: status, headers: merged, body: data)
    }

    public static func error(
        _ status: Int,
        _ code: String,
        detail: String = "",
        headers: [String: String] = [:]
    ) -> DirectHTTPReply {
        var object: [String: Any] = ["ok": false, "error": code]
        if !detail.isEmpty { object["detail"] = detail }
        return json(status, object, headers: headers)
    }
}

// MARK: - Wire helpers

public enum DirectChannelWire {
    /// RFC 3986 unreserved characters — the only bytes emitted unescaped in a
    /// query value. Every other byte is `%XX` upper-case hex.
    public static func percentEncode(_ text: String) -> String {
        var out = ""
        for byte in text.utf8 {
            let scalar = Character(UnicodeScalar(byte))
            if (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x2E
                || byte == 0x5F || byte == 0x7E {
                out.append(scalar)
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    public static func percentDecode(_ text: String) -> String? {
        if !text.contains("%") { return text }
        var bytes: [UInt8] = []
        let scalars = Array(text.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "%" {
                guard index + 2 < scalars.count,
                      let high = hexValue(scalars[index + 1]),
                      let low = hexValue(scalars[index + 2]) else { return nil }
                bytes.append((high << 4) | low)
                index += 3
            } else {
                bytes.append(contentsOf: Array(String(scalar).utf8))
                index += 1
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func hexValue(_ scalar: UnicodeScalar) -> UInt8? {
        switch scalar.value {
        case 0x30...0x39: return UInt8(scalar.value - 0x30)
        case 0x41...0x46: return UInt8(scalar.value - 0x41 + 10)
        case 0x61...0x66: return UInt8(scalar.value - 0x61 + 10)
        default: return nil
        }
    }

    /// Normalises a gateway origin for a join link or a card URL. Accepts
    /// `http(s)://host[:port][/path]` with no credentials, query, fragment or
    /// whitespace; trims trailing slashes. Private-LAN `http://` is accepted
    /// exactly as both mobile clients' policy permits.
    public static func normalizeOrigin(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty, text.count <= 512,
              !text.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            return nil
        }
        return text
    }

    /// Replaces control characters so a title/description can never alter the
    /// canonical JSON bytes a signature covers.
    public static func cleanText(_ raw: String?, limit: Int) -> String {
        guard let raw else { return "" }
        let scalars = raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
        let trimmed = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count <= limit ? trimmed : String(trimmed.prefix(limit))
    }

    public static func iso(_ ms: Int) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1_000).ppxISO8601
    }
}

// MARK: - LAN address discovery

/// One non-loopback IPv4 interface, ordered by preference so the LAN address a
/// phone on the same Wi-Fi can reach (`en0` first) wins over VPN or Apple
/// peer-to-peer interfaces.
public struct DirectChannelNetworkAddress: Sendable, Equatable {
    public let interface: String
    public let address: String

    public init(interface: String, address: String) {
        self.interface = interface
        self.address = address
    }
}

public enum DirectChannelNetwork {
    public static func ipv4Addresses() -> [DirectChannelNetworkAddress] {
        #if canImport(Darwin)
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var rows: [DirectChannelNetworkAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  current.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  current.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let interface = String(cString: current.pointee.ifa_name)
            if isVirtualInterface(interface) { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard getnameinfo(addr, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let address = String(cString: host)
            if address.isEmpty || address == "0.0.0.0" || address.hasPrefix("127.")
                || address.hasPrefix("169.254.") { continue }
            rows.append(DirectChannelNetworkAddress(interface: interface, address: address))
        }
        return rows.sorted { preference($0.interface) < preference($1.interface) }
        #else
        return []
        #endif
    }

    public static func preferredIPv4() -> String? {
        ipv4Addresses().first?.address
    }

    public static func gatewayOrigin(port: UInt16, host: String? = nil) -> String {
        let resolved = host.flatMap { $0.isEmpty ? nil : $0 } ?? preferredIPv4() ?? "127.0.0.1"
        return "http://\(resolved):\(port)"
    }

    private static func isVirtualInterface(_ name: String) -> Bool {
        let prefixes = ["lo", "utun", "awdl", "llw", "bridge", "anpi", "ap", "gif", "stf", "p2p", "XHC", "vnic"]
        return prefixes.contains { name.hasPrefix($0) }
    }

    private static func preference(_ name: String) -> Int {
        if name == "en0" { return 0 }
        if name == "en1" { return 1 }
        if name.hasPrefix("en") { return 2 }
        return 3
    }
}
