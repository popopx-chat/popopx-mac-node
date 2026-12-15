//
//  DirectVideoChannelService.swift
//  PopopxMacNode — native direct video channel.
//
//  The node itself acts as a self-hosted "service suite" for the mobile
//  business clients: it signs its identity, redeems `bct_` invites into
//  pairwise sessions, serves Ed25519-signed `popopx.business.card.v1` video
//  cards, mints short-lived player tickets and streams the HLS artifacts
//  produced by `ChannelTranscoder`. Nothing here touches the suite-bridge
//  lane or any credential outside the direct-channel ledger.
//

import Foundation
import CryptoKit

// MARK: - Ledger records

struct DirectChannelInviteRecord: Codable, Sendable {
    var id: String
    var tokenHash: String
    var label: String
    var singleUse: Bool
    var scopes: [String]
    var createdAtMs: Int
    var expiresAtMs: Int?
    var revokedAtMs: Int?
    var useCount: Int
}

struct DirectChannelPairRecord: Codable, Sendable {
    var id: String
    var inviteId: String
    var nonceHash: String
    var scopes: [String]
    var createdAtMs: Int
    var revokedAtMs: Int?
}

struct DirectChannelSessionRecord: Codable, Sendable {
    var id: String
    var pairId: String
    var tokenHash: String
    var scopes: [String]
    var createdAtMs: Int
    var expiresAtMs: Int
    var revokedAtMs: Int?
}

struct DirectChannelVideoRecord: Codable, Sendable {
    var videoID: String
    var channelID: String
    var title: String
    var description: String
    var durationMs: Int
    var hasAudio: Bool
    var renditions: [DirectChannelRenditionRegistration]
    var watermark: DirectChannelWatermarkInfo?
    var manifestSha256: String?
    var publishedAtMs: Int
}

struct DirectChannelAuditRecord: Codable, Sendable {
    var atMs: Int
    var action: String
    var outcome: String
    var subject: String?
}

struct DirectChannelLedgerState: Codable, Sendable {
    var serviceId: String?
    var displayName: String?
    var fingerprint: String?
    var invites: [DirectChannelInviteRecord]
    var pairs: [DirectChannelPairRecord]
    var sessions: [DirectChannelSessionRecord]
    var videos: [DirectChannelVideoRecord]
    var audit: [DirectChannelAuditRecord]

    init() {
        self.serviceId = nil
        self.displayName = nil
        self.fingerprint = nil
        self.invites = []
        self.pairs = []
        self.sessions = []
        self.videos = []
        self.audit = []
    }
}

// MARK: - Service

/// The native direct video channel. Every endpoint is a pure function of the
/// request plus the service state, so the whole client-facing contract is
/// testable without opening a socket; `DirectVideoChannelServer` only moves
/// bytes between TCP and `handle(...)`.
public actor DirectVideoChannelService {
    public static let trustBadge = "self_hosted"
    public static let capabilities = ["video_channel"]
    public static let cardSchema = "popopx.business.card.v1"
    public static let defaultDisplayName = "POPOPX 直连视频号"
    public static let maximumInvites = 256
    public static let maximumSessions = 1_024
    public static let maximumVideos = 512

    private let rootDirectory: URL
    private let ledger: AgentJSONLedger<DirectChannelLedgerState>
    private let keyDirectory: URL
    private let mediaDirectory: URL
    private let stagingDirectory: URL
    private let configuredServiceId: String?
    private let configuredDisplayName: String?
    private let clock: @Sendable () -> Date
    private let ticketTTLSeconds: Int
    private let sessionTTLSeconds: Int

    private var loaded = false
    private var ledgerReadOnly = false
    private var state = DirectChannelLedgerState()
    private var privateKey: Curve25519.Signing.PrivateKey?
    private var ticketKey = Data()
    private var publicKeyBase64URL = ""
    private var fingerprintHex = ""
    private var enabled: Bool
    private var defaultGatewayOrigin: String?

    public init(
        root: URL = AppPaths.directChannel,
        ledgerURL: URL? = nil,
        keyDirectory: URL? = nil,
        mediaDirectory: URL? = nil,
        stagingDirectory: URL? = nil,
        serviceId: String? = nil,
        displayName: String? = nil,
        enabled: Bool = true,
        ticketTTLSeconds: Int = 300,
        sessionTTLSeconds: Int = 30 * 24 * 60 * 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.rootDirectory = root
        self.ledger = AgentJSONLedger(
            url: ledgerURL ?? root.appendingPathComponent("index.json"),
            schemaVersion: 1,
            makeEmpty: { DirectChannelLedgerState() }
        )
        self.keyDirectory = keyDirectory ?? root.appendingPathComponent("keys", isDirectory: true)
        self.mediaDirectory = mediaDirectory ?? root.appendingPathComponent("media", isDirectory: true)
        self.stagingDirectory = stagingDirectory ?? root.appendingPathComponent("staging", isDirectory: true)
        self.configuredServiceId = serviceId
        self.configuredDisplayName = displayName
        self.enabled = enabled
        self.ticketTTLSeconds = max(15, min(ticketTTLSeconds, 3_600))
        self.sessionTTLSeconds = max(60, min(sessionTTLSeconds, 90 * 24 * 60 * 60))
        self.clock = now
    }

    // MARK: Runtime switches

    public var isEnabled: Bool { enabled }

    public func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
    }

    public func setDefaultGatewayOrigin(_ origin: String?) {
        defaultGatewayOrigin = DirectChannelWire.normalizeOrigin(origin)
    }

    public func defaultOrigin() -> String? { defaultGatewayOrigin }

    public func status() -> DirectChannelControlReport {
        do {
            try ensureLoaded()
            let identity = try identitySummaryThrowing()
            return DirectChannelControlReport(
                ok: true,
                verb: "status",
                detail: "",
                serviceId: state.serviceId,
                fingerprint: fingerprintHex,
                displayName: state.displayName,
                enabled: enabled,
                gatewayOrigin: defaultGatewayOrigin,
                status: enabled ? "active" : "disabled",
                videos: videoSummaries(),
                invites: inviteSummaries(),
                identity: identity
            )
        } catch {
            return DirectChannelControlReport(
                ok: false,
                verb: "status",
                detail: "direct channel unavailable",
                enabled: enabled
            )
        }
    }

    public func identity() throws -> DirectChannelIdentitySummary {
        try ensureLoaded()
        return try identitySummaryThrowing()
    }

    public func setDisplayName(_ name: String) throws -> DirectChannelControlReport {
        try ensureLoaded()
        try requireWritable()
        let cleaned = DirectChannelWire.cleanText(name, limit: 160)
        guard !cleaned.isEmpty else { throw ChannelFailure.invalid("display name must not be empty") }
        let backup = state
        state.displayName = cleaned
        do { try persist() } catch {
            state = backup
            throw error
        }
        return try loadedReport(verb: "set_display_name")
    }

    // MARK: Invites and links

    public func createInvite(
        singleUse: Bool = false,
        ttlSeconds: Int? = nil,
        label: String = "",
        labelText: String? = nil,
        gatewayOrigin: String? = nil,
        scopes: [String] = ["video_channel"]
    ) throws -> DirectChannelControlReport {
        try ensureLoaded()
        try requireWritable()
        var resolvedGateway = defaultGatewayOrigin
        if let gatewayOrigin {
            guard let normalized = DirectChannelWire.normalizeOrigin(gatewayOrigin) else {
                throw ChannelFailure.invalid("gateway origin must be http(s)://host[:port] with no query or credentials")
            }
            resolvedGateway = normalized
            defaultGatewayOrigin = normalized
        }
        let now = nowMs()
        let cleanedLabel = DirectChannelWire.cleanText(labelText ?? label, limit: 80)
        let token = "bct_" + MeshCrypto.base64URL(MeshCrypto.randomBytes(24))
        let inviteID = "inv_" + MeshCrypto.randomToken(8)
        var expiresAtMs: Int?
        if let ttlSeconds {
            let bounded = min(max(ttlSeconds, 30), 30 * 24 * 60 * 60)
            expiresAtMs = now + bounded * 1_000
        }
        let cleanedScopes = normalizeScopes(scopes)
        let record = DirectChannelInviteRecord(
            id: inviteID,
            tokenHash: Digest.sha256Hex(token),
            label: cleanedLabel,
            singleUse: singleUse,
            scopes: cleanedScopes,
            createdAtMs: now,
            expiresAtMs: expiresAtMs,
            revokedAtMs: nil,
            useCount: 0
        )
        let backup = state
        state.invites.append(record)
        trimInvites()
        appendAudit(action: "invite_create", outcome: "ok", subject: inviteID)
        do {
            try persist()
        } catch {
            state = backup
            throw error
        }
        guard let serviceId = state.serviceId else {
            throw ChannelFailure.failed("direct channel identity is not initialised")
        }
        let link = resolvedGateway.map { linkString(serviceId: serviceId, token: token, gateway: $0) }
        return DirectChannelControlReport(
            ok: true,
            verb: "invite_create",
            detail: "",
            serviceId: serviceId,
            fingerprint: fingerprintHex,
            displayName: state.displayName,
            enabled: enabled,
            gatewayOrigin: resolvedGateway,
            link: link,
            token: token,
            inviteId: inviteID,
            expiresAt: expiresAtMs.map { DirectChannelWire.iso($0) },
            singleUse: singleUse,
            status: "active"
        )
    }

    public func revokeInvite(id: String) throws -> DirectChannelControlReport {
        try ensureLoaded()
        try requireWritable()
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = state.invites.firstIndex(where: { $0.id == trimmed }) else {
            throw ChannelFailure.notFound("direct channel invite not found")
        }
        let now = nowMs()
        let backup = state
        if state.invites[index].revokedAtMs == nil {
            state.invites[index].revokedAtMs = now
        }
        let pairIDs = Set(state.pairs.filter { $0.inviteId == trimmed }.map(\.id))
        for pairIndex in state.pairs.indices where state.pairs[pairIndex].inviteId == trimmed {
            if state.pairs[pairIndex].revokedAtMs == nil {
                state.pairs[pairIndex].revokedAtMs = now
            }
        }
        for sessionIndex in state.sessions.indices where pairIDs.contains(state.sessions[sessionIndex].pairId) {
            if state.sessions[sessionIndex].revokedAtMs == nil {
                state.sessions[sessionIndex].revokedAtMs = now
            }
        }
        appendAudit(action: "invite_revoke", outcome: "ok", subject: trimmed)
        do {
            try persist()
        } catch {
            state = backup
            throw error
        }
        return try loadedReport(verb: "invite_revoke", detail: "", inviteId: trimmed, status: "revoked")
    }

    public func listInvites() throws -> DirectChannelControlReport {
        try ensureLoaded()
        return DirectChannelControlReport(
            ok: true,
            verb: "invites",
            detail: "",
            serviceId: state.serviceId,
            fingerprint: fingerprintHex,
            displayName: state.displayName,
            enabled: enabled,
            gatewayOrigin: defaultGatewayOrigin,
            invites: inviteSummaries()
        )
    }

    public func revokeAllSessions() throws -> DirectChannelControlReport {
        try ensureLoaded()
        try requireWritable()
        let now = nowMs()
        let backup = state
        for index in state.pairs.indices where state.pairs[index].revokedAtMs == nil {
            state.pairs[index].revokedAtMs = now
        }
        for index in state.sessions.indices where state.sessions[index].revokedAtMs == nil {
            state.sessions[index].revokedAtMs = now
        }
        appendAudit(action: "revoke_sessions", outcome: "ok", subject: nil)
        do {
            try persist()
        } catch {
            state = backup
            throw error
        }
        return try loadedReport(verb: "revoke_sessions", detail: "", status: "revoked")
    }

    public func activeSessionCount() throws -> Int {
        try ensureLoaded()
        let now = nowMs()
        let revokedPairs = Set(state.pairs.filter { $0.revokedAtMs != nil }.map(\.id))
        return state.sessions.filter { session in
            session.revokedAtMs == nil && session.expiresAtMs > now && !revokedPairs.contains(session.pairId)
        }.count
    }

    public func connectionURI(token: String, gatewayOrigin: String? = nil) -> String? {
        do {
            try ensureLoaded()
        } catch {
            return nil
        }
        guard let serviceId = state.serviceId else { return nil }
        let gateway = DirectChannelWire.normalizeOrigin(gatewayOrigin) ?? defaultGatewayOrigin
        guard let gateway else { return nil }
        return linkString(serviceId: serviceId, token: token, gateway: gateway)
    }

    /// Renders a QR PNG for a connection URI with the node's own CoreImage
    /// renderer — no network, no third-party service.
    public static func renderQR(link: String, pixelSize: Int = OnboardingQRCode.defaultPixelSize) -> QRAsset? {
        OnboardingQRCode.render(uri: link, pixelSize: pixelSize)
    }

    // MARK: Videos and staging

    public func listVideos() throws -> DirectChannelControlReport {
        try ensureLoaded()
        return DirectChannelControlReport(
            ok: true,
            verb: "videos",
            detail: "",
            serviceId: state.serviceId,
            fingerprint: fingerprintHex,
            displayName: state.displayName,
            enabled: enabled,
            gatewayOrigin: defaultGatewayOrigin,
            videos: videoSummaries()
        )
    }

    public func beginStaging(videoID: String) throws -> URL {
        try ensureLoaded()
        guard Self.validVideoID(videoID) else {
            throw ChannelFailure.invalid("video id must match [A-Za-z0-9_-]{1,48}")
        }
        if state.videos.contains(where: { $0.videoID == videoID }) {
            throw ChannelFailure.conflict("a direct video with this id already exists")
        }
        try ensureDirectory(stagingDirectory, mode: 0o700)
        let folder = stagingDirectory.appendingPathComponent(
            "\(videoID)-\(MeshCrypto.randomToken(6))", isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ChannelFailure.failed("cannot create direct channel staging directory")
        }
        return folder
    }

    public func discardStaging(_ directory: URL) {
        let target = directory.standardizedFileURL.path
        let root = stagingDirectory.standardizedFileURL.path
        guard target.hasPrefix(root + "/"), target != root else { return }
        try? FileManager.default.removeItem(atPath: target)
    }

    public func commitStaging(
        registration: DirectChannelVideoRegistration,
        stagingDirectory: URL
    ) throws -> DirectChannelVideoSummary {
        try ensureLoaded()
        try requireWritable()
        let videoID = registration.videoID
        guard Self.validVideoID(videoID) else {
            throw ChannelFailure.invalid("video id must match [A-Za-z0-9_-]{1,48}")
        }
        guard state.videos.count < Self.maximumVideos else {
            throw ChannelFailure.tooLarge("direct channel video limit reached")
        }
        if state.videos.contains(where: { $0.videoID == videoID }) {
            throw ChannelFailure.conflict("a direct video with this id already exists")
        }
        let stagingRoot = self.stagingDirectory.standardizedFileURL.path
        let stagedPath = stagingDirectory.standardizedFileURL.path
        guard stagedPath.hasPrefix(stagingRoot + "/"),
              stagedPath != stagingRoot,
              let stagedValues = try? stagingDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              stagedValues.isDirectory == true,
              stagedValues.isSymbolicLink != true else {
            throw ChannelFailure.invalid("staging directory is not inside the direct-channel staging root")
        }

        let cleanTitle = DirectChannelWire.cleanText(registration.title, limit: 200)
        let title = cleanTitle.isEmpty ? "视频 \(videoID)" : cleanTitle
        let description = DirectChannelWire.cleanText(registration.description, limit: 4_000)
        let cleanChannel = DirectChannelWire.cleanText(registration.channelID, limit: 64)
        let channelID = cleanChannel.isEmpty ? "direct" : cleanChannel
        let renditions = registration.renditions
        guard !renditions.isEmpty else {
            throw ChannelFailure.invalid("a direct video needs at least one rendition")
        }
        var seenRenditionIDs = Set<String>()
        var totalSegments = 0
        for rendition in renditions {
            guard Self.safeFileComponent(rendition.id), seenRenditionIDs.insert(rendition.id).inserted else {
                throw ChannelFailure.invalid("invalid or duplicate rendition id: \(rendition.id)")
            }
            guard Self.safeFileComponent(rendition.initName), rendition.initName != "media.m3u8", rendition.initName != "cover.jpg" else {
                throw ChannelFailure.invalid("invalid init segment name")
            }
            let planDir = stagingDirectory.appendingPathComponent(rendition.id, isDirectory: true)
            guard Self.isRegularFile(planDir.appendingPathComponent("media.m3u8")),
                  Self.isRegularFile(planDir.appendingPathComponent(rendition.initName)) else {
                throw ChannelFailure.invalid("staging is missing playlist or init segment for rendition \(rendition.id)")
            }
            var seenSegments = Set<String>()
            for name in rendition.segmentNames {
                guard Self.safeFileComponent(name), name != "init.mp4", name != "media.m3u8",
                      seenSegments.insert(name).inserted else {
                    throw ChannelFailure.invalid("invalid or duplicate segment name in rendition \(rendition.id)")
                }
                guard Self.isRegularFile(planDir.appendingPathComponent(name)) else {
                    throw ChannelFailure.invalid("staging is missing segment \(name)")
                }
            }
            totalSegments += rendition.segmentNames.count
            guard totalSegments <= ChannelLimits.maximumSegmentsPerVideo else {
                throw ChannelFailure.tooLarge("rendition segment count exceeds the channel limit")
            }
        }
        guard Self.isRegularFile(stagingDirectory.appendingPathComponent("cover.jpg")) else {
            throw ChannelFailure.invalid("staging is missing cover.jpg")
        }

        try ensureDirectory(mediaDirectory, mode: 0o700)
        let finalDirectory = mediaDirectory.appendingPathComponent(videoID, isDirectory: true)
        if FileManager.default.fileExists(atPath: finalDirectory.path) {
            throw ChannelFailure.conflict("media directory already exists for \(videoID)")
        }
        let now = registration.publishedAtMs ?? nowMs()
        let record = DirectChannelVideoRecord(
            videoID: videoID,
            channelID: channelID,
            title: title,
            description: description,
            durationMs: max(0, registration.durationMs),
            hasAudio: registration.hasAudio,
            renditions: renditions,
            watermark: registration.watermark,
            manifestSha256: registration.manifestSha256,
            publishedAtMs: now
        )
        let backup = state
        do {
            try FileManager.default.moveItem(at: stagingDirectory, to: finalDirectory)
        } catch {
            throw ChannelFailure.failed("cannot install staged direct media")
        }
        state.videos.append(record)
        appendAudit(action: "video_publish", outcome: "ok", subject: videoID)
        do {
            try persist()
        } catch {
            state = backup
            try? FileManager.default.removeItem(at: finalDirectory)
            throw error
        }
        return summary(for: record)
    }

    public func removeVideo(videoID: String) throws -> DirectChannelControlReport {
        try ensureLoaded()
        try requireWritable()
        guard let index = state.videos.firstIndex(where: { $0.videoID == videoID }) else {
            throw ChannelFailure.notFound("direct video not found")
        }
        let backup = state
        state.videos.remove(at: index)
        appendAudit(action: "video_remove", outcome: "ok", subject: videoID)
        do {
            try persist()
        } catch {
            state = backup
            throw error
        }
        let directory = mediaDirectory.appendingPathComponent(videoID, isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        return try loadedReport(verb: "video_remove", detail: "", videoId: videoID, status: "removed")
    }

    // MARK: Control report helper

    private func loadedReport(
        verb: String,
        detail: String = "",
        inviteId: String? = nil,
        videoId: String? = nil,
        status: String? = nil
    ) throws -> DirectChannelControlReport {
        DirectChannelControlReport(
            ok: true,
            verb: verb,
            detail: detail,
            serviceId: state.serviceId,
            fingerprint: fingerprintHex,
            displayName: state.displayName,
            enabled: enabled,
            gatewayOrigin: defaultGatewayOrigin,
            inviteId: inviteId,
            videoId: videoId,
            status: status,
            videos: verb == "videos" ? videoSummaries() : nil,
            invites: verb == "invites" ? inviteSummaries() : nil
        )
    }

    // MARK: HTTP surface

    public func handle(
        method: String,
        target: String,
        headers: [String: String] = [:],
        body: Data = Data()
    ) -> DirectHTTPReply {
        guard let parsedTarget = Self.parseTarget(target) else {
            return .error(400, "invalid_request", detail: "malformed request target")
        }
        do {
            try ensureLoaded()
        } catch {
            return .error(500, "direct_channel_unavailable", detail: "direct channel storage unavailable")
        }
        guard enabled else {
            return .error(503, "direct_channel_disabled", detail: "direct video channel is switched off")
        }
        let httpMethod = method.uppercased()
        let lower = normalizedHeaders(headers)
        let origin = requestOrigin(headers: lower) ?? "http://127.0.0.1"
        let segments = parsedTarget.segments
        let query = parsedTarget.query

        if segments.count == 5, segments[0] == "api", segments[1] == "v1", segments[2] == "suite",
           segments[3] == "identity", segments[4] == "services" {
            return .error(404, "service_not_found", detail: "missing service id")
        }
        if segments.count == 6, segments[0] == "api", segments[1] == "v1", segments[2] == "suite",
           segments[3] == "identity", segments[4] == "services" {
            return handleIdentity(method: httpMethod, serviceID: segments[5])
        }
        if segments.count == 5, segments[0] == "api", segments[1] == "v1", segments[2] == "business",
           segments[3] == "connect", segments[4] == "redeem" {
            return handleRedeem(method: httpMethod, body: body)
        }
        if segments.count == 5, segments[0] == "api", segments[1] == "v1", segments[2] == "business",
           segments[3] == "connect", segments[4] == "disconnect" {
            return handleDisconnect(method: httpMethod, headers: lower)
        }
        if segments.count == 4, segments[0] == "api", segments[1] == "v1", segments[2] == "business",
           segments[3] == "catalog" {
            return handleCatalog(method: httpMethod, headers: lower, origin: origin)
        }
        if segments.count == 4, segments[0] == "api", segments[1] == "v1", segments[2] == "business",
           segments[3] == "mine" {
            return handleMine(method: httpMethod, headers: lower, origin: origin)
        }
        if segments.count == 5, segments[0] == "api", segments[1] == "v1", segments[2] == "business",
           segments[3] == "videos" {
            return handleWatchVideo(method: httpMethod, videoID: segments[4], headers: lower, origin: origin)
        }
        if segments.count == 3, segments[0] == "h5", segments[1] == "video" {
            return handleH5(method: httpMethod, videoID: segments[2], query: query)
        }
        if segments.count >= 3, segments[0] == "media", segments[1] == "hls" {
            return handleHLS(method: httpMethod, videoID: segments[2], rest: Array(segments.dropFirst(3)),
                             query: query, rangeHeader: lower["range"])
        }
        if segments.count == 3, segments[0] == "media", segments[1] == "cover" {
            return handleCover(method: httpMethod, fileName: segments[2], query: query, rangeHeader: lower["range"])
        }
        return .error(404, "not_found", detail: "unknown direct channel route")
    }

    // MARK: Identity / redeem / catalog / mine / watch

    private func handleIdentity(method: String, serviceID: String) -> DirectHTTPReply {
        guard method == "GET" || method == "HEAD" else {
            return .error(405, "method_not_allowed", headers: ["Allow": "GET, HEAD"])
        }
        guard serviceID == state.serviceId else {
            return .error(404, "service_not_found", detail: "this node hosts a different service id")
        }
        do {
            let service = try signedServiceObject()
            return .json(200, ["ok": true, "service": service])
        } catch {
            return .error(500, "signing_failed", detail: "identity signature failed")
        }
    }

    private func handleRedeem(method: String, body: Data) -> DirectHTTPReply {
        guard method == "POST" else {
            return .error(405, "method_not_allowed", headers: ["Allow": "POST"])
        }
        guard !body.isEmpty, body.count <= 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return .error(400, "invalid_request", detail: "expected a JSON object body")
        }
        guard let token = object["token"] as? String, !token.isEmpty, token.count <= 128 else {
            return .error(400, "invalid_request", detail: "token is required")
        }
        guard let nonce = object["client_nonce"] as? String, Self.validNonce(nonce) else {
            return .error(400, "invalid_request", detail: "client_nonce must match [A-Za-z0-9_.:-]{8,128}")
        }
        let now = nowMs()
        let tokenHash = Digest.sha256Hex(token)
        guard let inviteIndex = state.invites.firstIndex(where: { $0.tokenHash == tokenHash }) else {
            return .error(401, "connection_token_invalid", detail: "unknown connection token")
        }
        let invite = state.invites[inviteIndex]
        if invite.revokedAtMs != nil {
            return .error(401, "connection_token_invalid", detail: "connection token was revoked")
        }
        if let expiresAtMs = invite.expiresAtMs, expiresAtMs <= now {
            return .error(410, "connection_token_expired", detail: "connection token expired")
        }
        let nonceHash = Digest.sha256Hex(nonce)
        let existingPairIndex = state.pairs.firstIndex {
            $0.inviteId == invite.id && $0.nonceHash == nonceHash
        }
        if let pairIndex = existingPairIndex, state.pairs[pairIndex].revokedAtMs != nil {
            return .error(401, "connection_revoked", detail: "this pairing was revoked")
        }
        if invite.singleUse && invite.useCount > 0 && existingPairIndex == nil {
            return .error(410, "connection_token_used", detail: "single-use token was already redeemed")
        }
        let pairIndex: Int
        let backup = state
        if let existingPairIndex {
            pairIndex = existingPairIndex
        } else {
            let pairID = "pw_" + MeshCrypto.base64URL(MeshCrypto.randomBytes(18))
            let scopes = invite.scopes.isEmpty ? ["video_channel"] : invite.scopes
            let pair = DirectChannelPairRecord(
                id: pairID,
                inviteId: invite.id,
                nonceHash: nonceHash,
                scopes: scopes,
                createdAtMs: now,
                revokedAtMs: nil
            )
            state.pairs.append(pair)
            pairIndex = state.pairs.count - 1
            state.invites[inviteIndex].useCount += 1
        }
        let pair = state.pairs[pairIndex]
        let sessionID = "ses_" + MeshCrypto.randomToken(9)
        let sessionToken = "bcs_" + MeshCrypto.randomToken(32)
        let session = DirectChannelSessionRecord(
            id: sessionID,
            pairId: pair.id,
            tokenHash: Digest.sha256Hex(sessionToken),
            scopes: pair.scopes,
            createdAtMs: now,
            expiresAtMs: now + sessionTTLSeconds * 1_000,
            revokedAtMs: nil
        )
        state.sessions.append(session)
        trimSessions()
        appendAudit(action: "redeem", outcome: "ok", subject: invite.id)
        do {
            try persist()
        } catch {
            state = backup
            return .error(500, "direct_channel_storage_failed", detail: "cannot persist the direct session")
        }

        guard let serviceId = state.serviceId, let displayName = state.displayName else {
            return .error(500, "direct_channel_unavailable")
        }
        let card: [String: Any]
        do {
            card = try buildIdentityCard(issuedAtMs: now)
        } catch {
            return .error(500, "signing_failed", detail: "merchant card signature failed")
        }
        let merchant: [String: Any] = [
            "service_id": serviceId,
            "display_name": displayName,
            "service_public_key": publicKeyBase64URL,
            "fingerprint": fingerprintHex,
            "trust_badge": Self.trustBadge,
            "capabilities": Self.capabilities
        ]
        let response: [String: Any] = [
            "ok": true,
            "pairwise_connection_id": pair.id,
            "session_token": sessionToken,
            "consent": ["scopes": session.scopes],
            "merchant": merchant,
            "card": card
        ]
        return .json(200, response)
    }

    private struct AuthContext {
        let pairID: String
        let sessionID: String
        let scopes: [String]
        let pairCreatedAtMs: Int
    }

    private enum AuthOutcome {
        case ok(AuthContext)
        case failure(DirectHTTPReply)
    }

    private func authorize(_ headers: [String: String]) -> AuthOutcome {
        let pairwise = headers["x-business-pairwise"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sessionToken = headers["x-business-session"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let merchant = headers["x-business-merchant"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !pairwise.isEmpty, !sessionToken.isEmpty, !merchant.isEmpty else {
            return .failure(.error(401, "business_session_required", detail: "missing business session headers"))
        }
        guard merchant == state.serviceId, pairwise.count <= 128, sessionToken.count <= 512 else {
            return .failure(.error(401, "business_session_invalid", detail: "session headers do not match this service"))
        }
        let now = nowMs()
        guard let pair = state.pairs.first(where: { $0.id == pairwise }),
              pair.revokedAtMs == nil else {
            return .failure(.error(401, "business_session_invalid", detail: "pairing is unknown or revoked"))
        }
        let hash = Digest.sha256Hex(sessionToken)
        guard let session = state.sessions.first(where: {
            $0.tokenHash == hash && $0.pairId == pair.id
        }), session.revokedAtMs == nil, session.expiresAtMs > now else {
            return .failure(.error(401, "business_session_invalid", detail: "session is unknown, expired or revoked"))
        }
        return .ok(AuthContext(
            pairID: pair.id,
            sessionID: session.id,
            scopes: session.scopes,
            pairCreatedAtMs: pair.createdAtMs
        ))
    }

    private func handleCatalog(method: String, headers: [String: String], origin: String) -> DirectHTTPReply {
        guard method == "GET" || method == "HEAD" else {
            return .error(405, "method_not_allowed", headers: ["Allow": "GET, HEAD"])
        }
        switch authorize(headers) {
        case let .failure(reply):
            return reply
        case let .ok(auth):
            do {
                let cards = try videoCards(auth: auth, origin: origin, nowMs: nowMs())
                return .json(200, ["ok": true, "cards": [], "video_cards": cards])
            } catch {
                return .error(500, "signing_failed", detail: "video card signature failed")
            }
        }
    }

    private func handleMine(method: String, headers: [String: String], origin: String) -> DirectHTTPReply {
        guard method == "GET" || method == "HEAD" else {
            return .error(405, "method_not_allowed", headers: ["Allow": "GET, HEAD"])
        }
        switch authorize(headers) {
        case let .failure(reply):
            return reply
        case let .ok(auth):
            let now = nowMs()
            do {
                let cards = try videoCards(auth: auth, origin: origin, nowMs: now)
                var videos: [[String: Any]] = []
                for record in state.videos {
                    let ticket = try mintTicket(videoID: record.videoID, pairID: auth.pairID, sessionID: auth.sessionID)
                    videos.append(videoSummaryObject(record, origin: origin, ticket: ticket))
                }
                guard let serviceId = state.serviceId, let displayName = state.displayName else {
                    return .error(500, "direct_channel_unavailable")
                }
                let channel: [String: Any] = [
                    "merchant_id": serviceId,
                    "service_id": serviceId,
                    "display_name": displayName,
                    "videos": videos,
                    "video_cards": cards,
                    "catalog": ["cards": [], "video_cards": cards]
                ]
                let connection: [String: Any] = [
                    "pairwise_connection_id": auth.pairID,
                    "service_id": serviceId,
                    "status": "active",
                    "created_at_ms": auth.pairCreatedAtMs
                ]
                let response: [String: Any] = [
                    "ok": true,
                    "pairwise_connection_id": auth.pairID,
                    "service_id": serviceId,
                    "scopes": auth.scopes,
                    "connections": [connection],
                    "entitlements": [],
                    "subscriptions": [],
                    "orders": [],
                    "workflows": [],
                    "tickets": [],
                    "ai_tasks": [],
                    "video_channels": [channel],
                    "videos": videos,
                    "video_cards": cards,
                    "catalog": []
                ]
                return .json(200, response)
            } catch {
                return .error(500, "signing_failed", detail: "video card signature failed")
            }
        }
    }

    private func handleWatchVideo(
        method: String,
        videoID: String,
        headers: [String: String],
        origin: String
    ) -> DirectHTTPReply {
        guard method == "GET" || method == "HEAD" else {
            return .error(405, "method_not_allowed", headers: ["Allow": "GET, HEAD"])
        }
        switch authorize(headers) {
        case let .failure(reply):
            return reply
        case let .ok(auth):
            guard let record = state.videos.first(where: { $0.videoID == videoID }) else {
                return .error(404, "video_not_found", detail: "no such direct video")
            }
            do {
                let now = nowMs()
                let ticket = try mintTicket(videoID: videoID, pairID: auth.pairID, sessionID: auth.sessionID)
                let playerURL = "\(origin)/h5/video/\(videoID)?ticket=\(ticket)"
                let coverURL = "\(origin)/media/cover/\(videoID).jpg?ticket=\(ticket)"
                let card = try buildVideoCard(record: record, ticket: ticket, origin: origin, issuedAtMs: now)
                let response: [String: Any] = [
                    "ok": true,
                    "video_id": videoID,
                    "player_url": playerURL,
                    "cover_url": coverURL,
                    "card": card,
                    "message": "player ticket issued"
                ]
                return .json(200, response)
            } catch {
                return .error(500, "signing_failed", detail: "player ticket or card failed")
            }
        }
    }

    private func handleDisconnect(method: String, headers: [String: String]) -> DirectHTTPReply {
        guard method == "POST" else {
            return .error(405, "method_not_allowed", headers: ["Allow": "POST"])
        }
        let pairwise = headers["x-business-pairwise"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sessionToken = headers["x-business-session"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let merchant = headers["x-business-merchant"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !pairwise.isEmpty, !sessionToken.isEmpty, !merchant.isEmpty else {
            return .error(401, "business_session_required", detail: "missing business session headers")
        }
        guard merchant == state.serviceId, pairwise.count <= 128, sessionToken.count <= 512 else {
            return .error(401, "business_session_invalid", detail: "session headers do not match this service")
        }
        let hash = Digest.sha256Hex(sessionToken)
        guard let pairIndex = state.pairs.firstIndex(where: { $0.id == pairwise }),
              state.sessions.contains(where: { $0.pairId == pairwise && $0.tokenHash == hash }) else {
            return .error(401, "business_session_invalid", detail: "session is unknown")
        }
        let now = nowMs()
        let revokedAtMs = state.pairs[pairIndex].revokedAtMs ?? now
        let backup = state
        if state.pairs[pairIndex].revokedAtMs == nil {
            state.pairs[pairIndex].revokedAtMs = now
        }
        for sessionIndex in state.sessions.indices where state.sessions[sessionIndex].pairId == pairwise {
            if state.sessions[sessionIndex].revokedAtMs == nil {
                state.sessions[sessionIndex].revokedAtMs = now
            }
        }
        appendAudit(action: "disconnect", outcome: "revoked", subject: pairwise)
        do {
            try persist()
        } catch {
            state = backup
            return .error(500, "direct_channel_storage_failed", detail: "cannot persist the revocation")
        }
        let response: [String: Any] = [
            "ok": true,
            "status": "revoked",
            "pairwise_connection_id": pairwise,
            "revoked_at": DirectChannelWire.iso(revokedAtMs),
            "revoked_at_ms": revokedAtMs
        ]
        return .json(200, response)
    }

    // MARK: H5 player and media

    private func handleH5(method: String, videoID: String, query: [String: String]) -> DirectHTTPReply {
        guard method == "GET" || method == "HEAD" else {
            return .error(405, "method_not_allowed", headers: ["Allow": "GET, HEAD"])
        }
        let now = nowMs()
        switch verifyTicket(query["ticket"], expectedVideoID: videoID, nowMs: now) {
        case let .failure(reply):
            return reply
        case .success:
            guard let record = state.videos.first(where: { $0.videoID == videoID }) else {
                return .error(404, "video_not_found", detail: "no such direct video")
            }
            let ticket = query["ticket"] ?? ""
            let html = playerHTML(record: record, ticket: ticket)
            let headers: [String: String] = [
                "Content-Type": "text/html; charset=utf-8",
                "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; media-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'",
                "Referrer-Policy": "no-referrer",
                "X-Content-Type-Options": "nosniff",
                "Cache-Control": "private, no-store"
            ]
            return DirectHTTPReply(status: 200, headers: headers, body: Data(html.utf8))
        }
    }

    private func playerHTML(record: DirectChannelVideoRecord, ticket: String) -> String {
        let titleRaw = DirectChannelWire.cleanText(record.title, limit: 200)
        let title = Self.htmlEscape(titleRaw.isEmpty ? "视频 \(record.videoID)" : titleRaw)
        let description = Self.htmlEscape(DirectChannelWire.cleanText(record.description, limit: 4_000))
        let videoID = Self.htmlEscape(record.videoID)
        let escapedTicket = Self.htmlEscape(ticket)
        let descriptionBlock = description.isEmpty ? "" : "\n<p>\(description)</p>"
        let csp = "default-src 'none'; style-src 'unsafe-inline'; media-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'"
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <title>\(title)</title>
        <style>
        :root { color-scheme: dark light; }
        html, body { margin: 0; padding: 0; background: #0b0d12; color: #f5f7ff; font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif; }
        main { max-width: 860px; margin: 0 auto; padding: 16px; }
        video { display: block; width: 100%; height: auto; border-radius: 18px; background: #000; }
        h1 { font-size: 20px; font-weight: 650; margin: 14px 4px 6px; }
        p { margin: 0 4px 12px; color: #a8b0c4; font-size: 14px; line-height: 1.5; white-space: pre-wrap; }
        .badge { display: inline-block; margin-top: 10px; padding: 4px 10px; border-radius: 999px; background: rgba(255,255,255,0.08); font-size: 12px; color: #9fb4ff; }
        </style>
        </head>
        <body>
        <main>
        <video playsinline controls src="/media/hls/\(videoID)/playlist.m3u8?ticket=\(escapedTicket)" poster="/media/cover/\(videoID).jpg?ticket=\(escapedTicket)" preload="metadata" webkit-playsinline></video>
        <h1>\(title)</h1>\(descriptionBlock)
        <span class="badge">POPOPX 本机直连视频号 · 原生 HLS</span>
        </main>
        </body>
        </html>
        """
    }

    private func handleHLS(
        method: String,
        videoID: String,
        rest: [String],
        query: [String: String],
        rangeHeader: String?
    ) -> DirectHTTPReply {
        guard method == "GET" || method == "HEAD" else {
            return .error(405, "method_not_allowed", headers: ["Allow": "GET, HEAD"])
        }
        let now = nowMs()
        let ticket = query["ticket"] ?? ""
        switch verifyTicket(query["ticket"], expectedVideoID: videoID, nowMs: now) {
        case let .failure(reply):
            return reply
        case .success:
            break
        }
        guard let record = state.videos.first(where: { $0.videoID == videoID }) else {
            return .error(404, "video_not_found", detail: "no such direct video")
        }
        let videoRoot = mediaDirectory.appendingPathComponent(videoID, isDirectory: true)

        if rest == ["playlist.m3u8"] {
            guard !record.renditions.isEmpty else {
                return .error(404, "media_not_found", detail: "video has no renditions")
            }
            var master = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
            for rendition in record.renditions {
                var line = "#EXT-X-STREAM-INF:BANDWIDTH=\(rendition.bandwidth),RESOLUTION=\(rendition.width)x\(rendition.height),CODECS=\"\(rendition.codecs)\""
                if rendition.frameRate > 0 {
                    line += String(format: ",FRAME-RATE=%.3f", Double(rendition.frameRate))
                }
                master += line + "\n\(rendition.id)/media.m3u8?ticket=\(ticket)\n"
            }
            return respondData(
                Data(master.utf8),
                contentType: "application/vnd.apple.mpegurl",
                rangeHeader: rangeHeader
            )
        }

        guard rest.count == 2 else {
            return .error(404, "media_not_found", detail: "unknown media path")
        }
        let renditionID = rest[0]
        let leaf = rest[1]
        guard let rendition = record.renditions.first(where: { $0.id == renditionID }) else {
            return .error(404, "media_not_found", detail: "unknown rendition")
        }
        let allowedLeaves = Set(["media.m3u8", rendition.initName] + rendition.segmentNames)
        guard allowedLeaves.contains(leaf) else {
            return .error(404, "media_not_found", detail: "unknown media file")
        }
        let planDirectory = videoRoot.appendingPathComponent(renditionID, isDirectory: true)
        if leaf == "media.m3u8" {
            guard let raw = try? String(contentsOf: planDirectory.appendingPathComponent("media.m3u8"), encoding: .utf8) else {
                return .error(404, "media_not_found", detail: "playlist is missing")
            }
            let rewritten = rewriteMediaPlaylist(raw, allowedNames: allowedLeaves, ticket: ticket)
            return respondData(
                Data(rewritten.utf8),
                contentType: "application/vnd.apple.mpegurl",
                rangeHeader: rangeHeader
            )
        }
        let fileURL = planDirectory.appendingPathComponent(leaf)
        guard Self.isRegularFile(fileURL), let data = try? Data(contentsOf: fileURL) else {
            return .error(404, "media_not_found", detail: "media file is missing")
        }
        let contentType = leaf == rendition.initName ? "video/mp4" : "video/iso.segment"
        return respondData(data, contentType: contentType, rangeHeader: rangeHeader)
    }

    private func handleCover(
        method: String,
        fileName: String,
        query: [String: String],
        rangeHeader: String?
    ) -> DirectHTTPReply {
        guard method == "GET" || method == "HEAD" else {
            return .error(405, "method_not_allowed", headers: ["Allow": "GET, HEAD"])
        }
        guard fileName.hasSuffix(".jpg") else {
            return .error(404, "media_not_found", detail: "cover must be a .jpg")
        }
        let videoID = String(fileName.dropLast(4))
        let now = nowMs()
        switch verifyTicket(query["ticket"], expectedVideoID: videoID, nowMs: now) {
        case let .failure(reply):
            return reply
        case .success:
            break
        }
        guard let record = state.videos.first(where: { $0.videoID == videoID }) else {
            return .error(404, "media_not_found", detail: "no such direct video")
        }
        _ = record
        let coverURL = mediaDirectory.appendingPathComponent(videoID, isDirectory: true)
            .appendingPathComponent("cover.jpg")
        guard Self.isRegularFile(coverURL), let data = try? Data(contentsOf: coverURL) else {
            return .error(404, "media_not_found", detail: "cover image is missing")
        }
        return respondData(data, contentType: "image/jpeg", rangeHeader: rangeHeader)
    }

    private func rewriteMediaPlaylist(_ raw: String, allowedNames: Set<String>, ticket: String) -> String {
        let lines = raw.components(separatedBy: "\n")
        var output: [String] = []
        output.reserveCapacity(lines.count)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#EXT-X-MAP:"), let uriRange = line.range(of: "URI=\"") {
                let afterStart = uriRange.upperBound
                if let close = line[afterStart...].firstIndex(of: "\"") {
                    let name = String(line[afterStart..<close])
                    if allowedNames.contains(name) {
                        let replacement = "\(name)?ticket=\(ticket)"
                        let rewritten = String(line[..<uriRange.upperBound]) + replacement + String(line[close...])
                        output.append(rewritten)
                        continue
                    }
                }
                output.append(line)
            } else if !trimmed.isEmpty, !trimmed.hasPrefix("#"), allowedNames.contains(trimmed) {
                output.append("\(trimmed)?ticket=\(ticket)")
            } else {
                output.append(line)
            }
        }
        return output.joined(separator: "\n")
    }

    private struct RangeResolution {
        let data: Data
        let status: Int
        let contentRange: String?
        let total: Int
    }

    private func respondData(_ data: Data, contentType: String, rangeHeader: String?) -> DirectHTTPReply {
        let total = data.count
        var headers: [String: String] = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Cache-Control": "private, no-store",
            "X-Content-Type-Options": "nosniff"
        ]
        guard let rangeHeader, !rangeHeader.isEmpty else {
            headers["Content-Length"] = "\(total)"
            return DirectHTTPReply(status: 200, headers: headers, body: data)
        }
        switch Self.parseRange(rangeHeader, total: total) {
        case .failure:
            return .error(
                416,
                "range_not_satisfiable",
                detail: "requested byte range cannot be satisfied",
                headers: [
                    "Content-Range": "bytes */\(total)",
                    "Accept-Ranges": "bytes",
                    "X-Content-Type-Options": "nosniff"
                ]
            )
        case let .success(range):
            let slice = data.subdata(in: range)
            headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)"
            headers["Content-Length"] = "\(slice.count)"
            return DirectHTTPReply(status: 206, headers: headers, body: slice)
        }
    }

    private enum RangeParseOutcome {
        case success(Range<Int>)
        case failure
    }

    private static func parseRange(_ raw: String, total: Int) -> RangeParseOutcome {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("bytes="), total > 0 else { return .failure }
        let spec = String(trimmed.dropFirst("bytes=".count)).trimmingCharacters(in: .whitespaces)
        guard !spec.isEmpty, !spec.contains(",") else { return .failure }
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .failure }
        let startText = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endText = String(parts[1]).trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = Int(endText), suffix > 0 else { return .failure }
            let start = max(0, total - suffix)
            guard start < total else { return .failure }
            return .success(start..<total)
        }
        guard let start = Int(startText), start >= 0, start < total else { return .failure }
        let end: Int
        if endText.isEmpty {
            end = total - 1
        } else {
            guard let requested = Int(endText), requested >= start else { return .failure }
            end = min(requested, total - 1)
        }
        guard start <= end else { return .failure }
        return .success(start..<(end + 1))
    }

    // MARK: Ticket minting and verification

    private struct TicketClaims {
        let videoID: String
        let pairID: String
        let sessionID: String
        let expiresAtMs: Int
    }

    private enum TicketVerifyOutcome {
        case success(TicketClaims)
        case failure(DirectHTTPReply)
    }

    private func mintTicket(videoID: String, pairID: String, sessionID: String) throws -> String {
        let expiresAtMs = nowMs() + ticketTTLSeconds * 1_000
        let payload: [String: Any] = [
            "v": 1,
            "vid": videoID,
            "pw": pairID,
            "sid": sessionID,
            "exp": expiresAtMs
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        let payloadB64 = MeshCrypto.base64URL(data)
        let signingInput = "vht1." + payloadB64
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(signingInput.utf8),
            using: SymmetricKey(data: ticketKey)
        )
        return signingInput + "." + MeshCrypto.base64URL(Data(mac))
    }

    private func verifyTicket(
        _ rawTicket: String?,
        expectedVideoID: String,
        nowMs: Int
    ) -> TicketVerifyOutcome {
        guard let rawTicket, !rawTicket.isEmpty, rawTicket.count <= 2_048 else {
            return .failure(.error(403, "player_ticket_invalid", detail: "missing player ticket"))
        }
        let parts = rawTicket.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "vht1" else {
            return .failure(.error(403, "player_ticket_invalid", detail: "ticket format is invalid"))
        }
        let payloadB64 = String(parts[1])
        let providedSignature = String(parts[2])
        let signingInput = "vht1." + payloadB64
        let expectedMac = HMAC<SHA256>.authenticationCode(
            for: Data(signingInput.utf8),
            using: SymmetricKey(data: ticketKey)
        )
        let expectedSignature = MeshCrypto.base64URL(Data(expectedMac))
        guard Digest.matches(expectedSignature, providedSignature) else {
            return .failure(.error(403, "player_ticket_invalid", detail: "ticket signature is invalid"))
        }
        guard let payloadData = MeshCrypto.base64URLDecode(payloadB64),
              let object = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let version = object["v"] as? Int, version == 1,
              let videoID = object["vid"] as? String,
              let pairID = object["pw"] as? String,
              let sessionID = object["sid"] as? String,
              let expiresAtMs = object["exp"] as? Int else {
            return .failure(.error(403, "player_ticket_invalid", detail: "ticket payload is invalid"))
        }
        guard expiresAtMs > nowMs else {
            return .failure(.error(403, "player_ticket_expired", detail: "player ticket expired"))
        }
        guard videoID == expectedVideoID else {
            return .failure(.error(403, "player_ticket_scope_mismatch", detail: "ticket is for a different video"))
        }
        guard let pair = state.pairs.first(where: { $0.id == pairID }),
              pair.revokedAtMs == nil,
              let session = state.sessions.first(where: { $0.id == sessionID }),
              session.pairId == pairID,
              session.revokedAtMs == nil,
              session.expiresAtMs > nowMs else {
            return .failure(.error(403, "player_ticket_invalid", detail: "ticket session is not active"))
        }
        return .success(TicketClaims(
            videoID: videoID, pairID: pairID, sessionID: sessionID, expiresAtMs: expiresAtMs
        ))
    }

    // MARK: Cards and identity signing

    private func signCanonical(_ object: [String: Any]) throws -> String {
        guard let key = privateKey else {
            throw ChannelFailure.failed("direct channel signing key is unavailable")
        }
        guard JSONSerialization.isValidJSONObject(object) else {
            throw ChannelFailure.failed("direct channel card is not valid JSON")
        }
        let canonical = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        let signature = try key.signature(for: canonical)
        return MeshCrypto.base64URL(signature)
    }

    private func signedServiceObject() throws -> [String: Any] {
        guard let serviceId = state.serviceId, let displayName = state.displayName else {
            throw ChannelFailure.failed("direct channel identity is not initialised")
        }
        let unsigned: [String: Any] = [
            "service_id": serviceId,
            "service_name": displayName,
            "public_key": publicKeyBase64URL,
            "fingerprint": fingerprintHex,
            "trust_badge": Self.trustBadge,
            "trust_level": Self.trustBadge,
            "lifecycle_state": "active",
            "capabilities": Self.capabilities
        ]
        let signature = try signCanonical(unsigned)
        var signed = unsigned
        signed["signature"] = signature
        return signed
    }

    private func identitySummaryThrowing() throws -> DirectChannelIdentitySummary {
        let signed = try signedServiceObject()
        guard let serviceId = state.serviceId, let displayName = state.displayName,
              let signature = signed["signature"] as? String else {
            throw ChannelFailure.failed("direct channel identity is not initialised")
        }
        return DirectChannelIdentitySummary(
            serviceId: serviceId,
            displayName: displayName,
            publicKey: publicKeyBase64URL,
            fingerprint: fingerprintHex,
            trustBadge: Self.trustBadge,
            capabilities: Self.capabilities,
            signature: signature
        )
    }

    private func signedCard(
        cardType: String,
        cardID: String,
        issuedAtMs: Int,
        fields: [String: Any],
        actions: [[String: Any]]
    ) throws -> [String: Any] {
        guard let serviceId = state.serviceId, let displayName = state.displayName else {
            throw ChannelFailure.failed("direct channel identity is not initialised")
        }
        let merchant: [String: Any] = [
            "service_id": serviceId,
            "display_name": displayName,
            "fingerprint": fingerprintHex
        ]
        let cardIDClean = String(cardID.prefix(64))
        var card: [String: Any] = [
            "schema": Self.cardSchema,
            "card_type": cardType,
            "card_id": cardIDClean.isEmpty ? "card" : cardIDClean,
            "issued_at_ms": issuedAtMs,
            "merchant": merchant,
            "fields": fields,
            "actions": actions
        ]
        card["signature"] = try signCanonical(card)
        return card
    }

    private func buildIdentityCard(issuedAtMs: Int) throws -> [String: Any] {
        guard let serviceId = state.serviceId, let displayName = state.displayName else {
            throw ChannelFailure.failed("direct channel identity is not initialised")
        }
        let fields: [String: Any] = [
            "description": "\(displayName) — 本机直接发布的视频号 / self-hosted direct video channel",
            "industry": "video",
            "certification_status": "self_hosted",
            "availability": "available",
            "welcome_message": "订阅本机视频号，直接播放本机发布的 HLS 节目。",
            "capabilities": ["video_channel"]
        ]
        let actions: [[String: Any]] = [[
            "action_id": "browse_catalog",
            "label": "浏览视频",
            "endpoint": "/api/v1/business/catalog",
            "requires_confirmation": false
        ]]
        return try signedCard(
            cardType: "merchant_profile",
            cardID: "identity-\(serviceId)",
            issuedAtMs: issuedAtMs,
            fields: fields,
            actions: actions
        )
    }

    private func videoCards(auth: AuthContext, origin: String, nowMs: Int) throws -> [[String: Any]] {
        var cards: [[String: Any]] = []
        cards.reserveCapacity(state.videos.count)
        for record in state.videos {
            let ticket = try mintTicket(videoID: record.videoID, pairID: auth.pairID, sessionID: auth.sessionID)
            cards.append(try buildVideoCard(record: record, ticket: ticket, origin: origin, issuedAtMs: nowMs))
        }
        return cards
    }

    private func buildVideoCard(
        record: DirectChannelVideoRecord,
        ticket: String,
        origin: String,
        issuedAtMs: Int
    ) throws -> [String: Any] {
        let titleRaw = DirectChannelWire.cleanText(record.title, limit: 200)
        let title = titleRaw.isEmpty ? "视频 \(record.videoID)" : titleRaw
        let description = DirectChannelWire.cleanText(record.description, limit: 4_000)
        let coverURL = "\(origin)/media/cover/\(record.videoID).jpg?ticket=\(ticket)"
        let playerURL = "\(origin)/h5/video/\(record.videoID)?ticket=\(ticket)"
        var fields: [String: Any] = [
            "video_id": record.videoID,
            "title": title,
            "description": description,
            "cover_url": coverURL,
            "duration_ms": record.durationMs,
            "requires_entitlement": false,
            "required_item_id": "",
            "locked": false,
            "media_access_ref": "direct-hls:\(record.videoID)",
            "player_url": playerURL
        ]
        if let watermark = record.watermark {
            fields["watermark"] = watermarkObject(watermark)
        }
        let actions: [[String: Any]] = [[
            "action_id": "watch_video",
            "label": "立即观看",
            "endpoint": "/api/v1/business/videos/\(record.videoID)",
            "requires_confirmation": false
        ]]
        return try signedCard(
            cardType: "video_content",
            cardID: "video-\(record.videoID)",
            issuedAtMs: issuedAtMs,
            fields: fields,
            actions: actions
        )
    }

    private func watermarkObject(_ watermark: DirectChannelWatermarkInfo) -> [String: Any] {
        var object: [String: Any] = ["queue_id": watermark.queueId]
        if let queueName = watermark.queueName, !queueName.isEmpty {
            object["queue_name"] = DirectChannelWire.cleanText(queueName, limit: 120)
        }
        if let payloadBits = watermark.payloadBits { object["payload_bits"] = payloadBits }
        if let slots = watermark.slots { object["slots"] = slots }
        if let repeats = watermark.repeats { object["repeats"] = repeats }
        if let holes = watermark.holes { object["holes"] = holes }
        if let approvalId = watermark.approvalId, !approvalId.isEmpty {
            object["approval_id"] = DirectChannelWire.cleanText(approvalId, limit: 80)
        }
        if let artifactName = watermark.artifactName, !artifactName.isEmpty {
            object["artifact_name"] = DirectChannelWire.cleanText(artifactName, limit: 160)
        }
        if let traceSha256 = watermark.traceSha256, !traceSha256.isEmpty {
            object["trace_sha256"] = DirectChannelWire.cleanText(traceSha256, limit: 64)
        }
        return object
    }

    private func videoSummaryObject(_ record: DirectChannelVideoRecord, origin: String, ticket: String) -> [String: Any] {
        var object: [String: Any] = [
            "video_id": record.videoID,
            "channel_id": record.channelID,
            "title": record.title,
            "description": record.description,
            "duration_ms": record.durationMs,
            "published_at_ms": record.publishedAtMs,
            "has_audio": record.hasAudio,
            "locked": false,
            "cover_url": "\(origin)/media/cover/\(record.videoID).jpg?ticket=\(ticket)",
            "player_url": "\(origin)/h5/video/\(record.videoID)?ticket=\(ticket)"
        ]
        if let watermark = record.watermark {
            object["watermark"] = watermarkObject(watermark)
        }
        return object
    }

    // MARK: Ledger / identity initialisation

    private func ensureLoaded() throws {
        guard !loaded else { return }
        let keyFiles = ChannelKeyFiles(directory: keyDirectory)
        let identitySeed = try keyFiles.loadOrCreate(name: "identity.key")
        let ticketSeed = try keyFiles.loadOrCreate(name: "ticket.key")
        let key: Curve25519.Signing.PrivateKey
        do {
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: identitySeed)
        } catch {
            throw ChannelFailure.failed("direct channel identity key is invalid")
        }
        let loadedLedger = ledger.load()
        ledgerReadOnly = loadedLedger.readOnly
        state = loadedLedger.state
        privateKey = key
        ticketKey = ticketSeed
        publicKeyBase64URL = MeshCrypto.base64URL(key.publicKey.rawRepresentation)
        fingerprintHex = Digest.sha256Hex(key.publicKey.rawRepresentation)

        if let stored = state.fingerprint, stored != fingerprintHex {
            throw ChannelFailure.failed("direct channel identity key does not match the ledger fingerprint")
        }
        var changed = false
        if state.fingerprint == nil {
            state.fingerprint = fingerprintHex
            changed = true
        }
        if state.serviceId == nil {
            let candidate = configuredServiceId.flatMap { Self.validServiceID($0) ? $0 : nil }
                ?? ("direct-" + String(fingerprintHex.prefix(12)))
            state.serviceId = candidate
            changed = true
        }
        if state.displayName == nil {
            let requested = DirectChannelWire.cleanText(configuredDisplayName, limit: 160)
            state.displayName = requested.isEmpty ? Self.defaultDisplayName : requested
            changed = true
        }
        loaded = true
        if changed && !ledgerReadOnly {
            do {
                try ledger.save(state)
            } catch {
                loaded = false
                throw ChannelFailure.failed("cannot persist the direct channel ledger")
            }
        }
    }

    private func requireWritable() throws {
        if ledgerReadOnly {
            throw ChannelFailure.failed("direct channel ledger is read-only")
        }
    }

    private func persist() throws {
        if ledgerReadOnly {
            throw ChannelFailure.failed("direct channel ledger is read-only")
        }
        do {
            try ledger.save(state)
        } catch {
            throw ChannelFailure.failed("direct channel ledger save failed")
        }
    }

    private func appendAudit(action: String, outcome: String, subject: String?) {
        state.audit.append(DirectChannelAuditRecord(
            atMs: nowMs(),
            action: action,
            outcome: outcome,
            subject: subject
        ))
        if state.audit.count > 256 {
            state.audit.removeFirst(state.audit.count - 256)
        }
    }

    private func trimInvites() {
        while state.invites.count > Self.maximumInvites {
            if let index = state.invites.firstIndex(where: { $0.revokedAtMs != nil || ($0.expiresAtMs ?? Int.max) <= nowMs() }) {
                state.invites.remove(at: index)
            } else {
                state.invites.removeFirst()
            }
        }
    }

    private func trimSessions() {
        while state.sessions.count > Self.maximumSessions {
            state.sessions.removeFirst()
        }
    }

    private func videoSummaries() -> [DirectChannelVideoSummary] {
        state.videos.map { summary(for: $0) }
    }

    private func summary(for record: DirectChannelVideoRecord) -> DirectChannelVideoSummary {
        DirectChannelVideoSummary(
            videoId: record.videoID,
            channelId: record.channelID,
            title: record.title,
            description: record.description,
            durationMs: record.durationMs,
            publishedAtMs: record.publishedAtMs,
            renditionCount: record.renditions.count,
            segmentCount: record.renditions.reduce(0) { $0 + $1.segmentNames.count },
            hasAudio: record.hasAudio,
            watermark: record.watermark,
            manifestSha256: record.manifestSha256
        )
    }

    private func inviteSummaries() -> [DirectChannelInviteSummary] {
        let now = nowMs()
        return state.invites.map { invite in
            let active = invite.revokedAtMs == nil
                && (invite.expiresAtMs == nil || invite.expiresAtMs! > now)
                && (!invite.singleUse || invite.useCount == 0)
            return DirectChannelInviteSummary(
                inviteId: invite.id,
                label: invite.label,
                singleUse: invite.singleUse,
                createdAtMs: invite.createdAtMs,
                expiresAtMs: invite.expiresAtMs,
                revokedAtMs: invite.revokedAtMs,
                useCount: invite.useCount,
                active: active
            )
        }
    }

    // MARK: Small helpers

    private func nowMs() -> Int {
        Int(clock().timeIntervalSince1970 * 1_000)
    }

    private func normalizedHeaders(_ headers: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        out.reserveCapacity(headers.count)
        for (name, value) in headers {
            out[name.lowercased()] = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return out
    }

    private func requestOrigin(headers: [String: String]) -> String? {
        if let configured = DirectChannelWire.normalizeOrigin(defaultGatewayOrigin) {
            return configured
        }
        if let host = headers["host"], !host.isEmpty,
           let derived = DirectChannelWire.normalizeOrigin("http://\(host)") {
            return derived
        }
        return nil
    }

    private func linkString(serviceId: String, token: String, gateway: String) -> String {
        let encodedService = DirectChannelWire.percentEncode(serviceId)
        return "popopx://service/\(encodedService)?fp=\(fingerprintHex)&channel=\(DirectChannelWire.percentEncode(token))&gateway=\(DirectChannelWire.percentEncode(gateway))"
    }

    private func normalizeScopes(_ scopes: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in scopes {
            let cleaned = DirectChannelWire.cleanText(raw, limit: 64)
            guard !cleaned.isEmpty,
                  cleaned.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }),
                  seen.insert(cleaned).inserted else { continue }
            result.append(cleaned)
            if result.count >= 12 { break }
        }
        return result.isEmpty ? ["video_channel"] : result
    }

    private func ensureDirectory(_ url: URL, mode: mode_t) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw ChannelFailure.failed("direct channel path is not a directory")
            }
        } else {
            do {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int(mode))]
                )
            } catch {
                throw ChannelFailure.failed("cannot create direct channel directory")
            }
        }
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int(mode))], ofItemAtPath: url.path)
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var status = stat()
        let present = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &status) == 0
        }
        return present && (status.st_mode & S_IFMT) == S_IFREG
    }

    private static func validServiceID(_ value: String) -> Bool {
        guard value.count >= 1, value.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39)
                || scalar == "-" || scalar == "_" || scalar == "."
        }
    }

    private static func validVideoID(_ value: String) -> Bool {
        guard value.count >= 1, value.count <= 48 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39)
                || scalar == "-" || scalar == "_"
        }
    }

    private static func safeFileComponent(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 80, value != ".", value != ".." else { return false }
        guard !value.contains("/"), !value.contains("\\"), !value.contains("\0") else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39)
                || scalar == "-" || scalar == "_" || scalar == "."
        }
    }

    private static func validNonce(_ value: String) -> Bool {
        guard value.count >= 8, value.count <= 128 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39)
                || scalar == "_" || scalar == "." || scalar == ":" || scalar == "-"
        }
    }

    private static func htmlEscape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private struct ParsedTarget {
        let segments: [String]
        let query: [String: String]
    }

    private static func parseTarget(_ target: String) -> ParsedTarget? {
        guard !target.isEmpty, target.count <= 4_096 else { return nil }
        guard !target.contains("://"), !target.contains("#"), !target.contains("\\") else { return nil }
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0])
        guard rawPath.hasPrefix("/"), !rawPath.contains("//") else { return nil }
        let remainder = String(rawPath.dropFirst())
        var segments: [String] = []
        if !remainder.isEmpty {
            for raw in remainder.split(separator: "/", omittingEmptySubsequences: false) {
                guard !raw.isEmpty,
                      let decoded = DirectChannelWire.percentDecode(String(raw)),
                      !decoded.isEmpty,
                      !decoded.contains("/"),
                      !decoded.contains("\\"),
                      !decoded.contains("\0"),
                      decoded != ".", decoded != ".." else {
                    return nil
                }
                segments.append(decoded)
            }
        }
        var query: [String: String] = [:]
        if parts.count == 2 {
            let rawQuery = String(parts[1])
            if !rawQuery.isEmpty {
                for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: false) {
                    guard !pair.isEmpty else { return nil }
                    let pieces = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    guard let rawName = pieces.first,
                          let name = DirectChannelWire.percentDecode(String(rawName)),
                          !name.isEmpty else { return nil }
                    let rawValue = pieces.count > 1 ? String(pieces[1]) : ""
                    guard let value = DirectChannelWire.percentDecode(rawValue) else { return nil }
                    guard query[name] == nil else { return nil }
                    query[name] = value
                }
            }
        }
        return ParsedTarget(segments: segments, query: query)
    }
}
