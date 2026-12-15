//
//  ChannelService.swift
//  PopopxMacNode — POPOPX Channels: the one actor the console talks to.
//
//  Everything here is local-first. A publication is transcoded, sealed with a
//  per-video content key, hashed into a Merkle root, signed with the channel's
//  Ed25519 key and only then renamed into place; the ledger row is written
//  after the bytes exist. Subscribers hold their own keys: the node never sees
//  a follower's private key and only ships content keys inside envelopes the
//  follower can open alone. No error raised here carries a filesystem path.
//

import Foundation
import CryptoKit

public actor ChannelService {
    private let store: ChannelStore
    private let transcoder: ChannelTranscoder
    private let sink: (any ChannelUpdateSink)?
    private let nodeID: String
    private let verifyWorkspace: URL
    private let now: @Sendable () -> Date
    /// Where a store API key lives. Nil in builds that never bind a store; the
    /// BTCPay verbs then refuse instead of inventing a credential store.
    private let secrets: (any HubSecretStoring)?
    /// The hardened HTTP seam the Greenfield client rides. Nil disables every
    /// BTCPay verb for the same reason.
    private let transport: (any ExternalIMTransport)?
    /// The POPOPX public BTCPay server, used when the owner does not name one.
    private let btcpayServer: String
    /// Bounded ciphertext relay cache for verified relay segments; nil in
    /// builds that never assemble a relay.
    private let relayCache: ChannelRelayCache?
    /// Optional native direct video channel: when present, every successful
    /// publication also stages plaintext HLS files and registers the video in
    /// the direct channel catalogue. Nil leaves the classic pipeline untouched.
    private let directChannel: DirectVideoChannelService?

    public init(
        root: URL = AppPaths.channels,
        ledgerURL: URL = AppPaths.channelLedgerFile,
        keyDirectory: URL = AppPaths.channelKeyDirectory,
        contentKeyDirectory: URL = AppPaths.channelContentKeyDirectory,
        segmentSeconds: Double = 4,
        sink: (any ChannelUpdateSink)? = nil,
        nodeID: String = "local",
        verifyWorkspace: URL = AppPaths.sandboxes,
        secrets: (any HubSecretStoring)? = nil,
        transport: (any ExternalIMTransport)? = nil,
        btcpayServer: String = "https://bpay.popopx.im",
        relayCache: ChannelRelayCache? = nil,
        directChannel: DirectVideoChannelService? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = ChannelStore(
            root: root, ledgerURL: ledgerURL, keyDirectory: keyDirectory,
            contentKeyDirectory: contentKeyDirectory
        )
        self.transcoder = ChannelTranscoder(segmentSeconds: segmentSeconds)
        self.sink = sink
        self.nodeID = nodeID
        self.verifyWorkspace = verifyWorkspace
        self.secrets = secrets
        self.transport = transport
        self.btcpayServer = btcpayServer
        self.relayCache = relayCache
        self.directChannel = directChannel
        self.now = now
    }

    // MARK: - Snapshot

    public func snapshot() async -> ChannelOwnerSnapshot {
        let state = await store.current()
        let warning = await store.warning
        let readOnly = await store.readOnly
        let at = now()
        let channelCards = state.channels.map { channel in
            ChannelChannelCard(
                id: channel.id, title: channel.title, description: channel.description,
                access: channel.access, publicKey: channel.publicKey,
                fingerprint: channel.fingerprint,
                payoutKind: channel.payout?.kind.rawValue,
                payoutAddress: channel.payout?.address,
                receiptIssuerCount: channel.receiptIssuers.count,
                videoCount: state.videos.filter { $0.channel == channel.id }.count,
                subscriberCount: state.subscribers.filter { $0.channel == channel.id }.count,
                openTaskCount: state.tasks.filter { $0.channel == channel.id && $0.status == "open" }.count,
                computeTipping: channel.computeTipping ?? false,
                allowPublicDirect: channel.allowPublicDirect ?? false,
                watchedFolderName: channel.watchedFolder?.displayName,
                createdAt: channel.createdAt
            )
        }
        let videoCards = state.videos.sorted { $0.createdAt > $1.createdAt }.map { video in
            ChannelVideoCard(
                id: video.id, channel: video.channel, title: video.title,
                access: video.access, durationMs: video.durationMs,
                createdAt: video.createdAt, segmentCount: video.segmentCount,
                totalBytes: video.totalBytes, merkleRoot: video.merkleRoot,
                manifestSha256: video.manifestSha256, coverSha256: video.coverSha256,
                sourceName: video.sourceName
            )
        }
        let subscriberCards = state.subscribers.sorted { $0.joinedAt > $1.joinedAt }.map { subscriber in
            ChannelSubscriberCard(
                channel: subscriber.channel, fingerprint: subscriber.fingerprint,
                publicKey: subscriber.publicKey,
                displayName: subscriber.displayName, status: subscriber.status,
                paidUntil: subscriber.paidUntil,
                joinedAt: subscriber.joinedAt, lastSeenAt: subscriber.lastSeenAt
            )
        }
        let earningsCards = state.earnings.reversed().prefix(200).map { row in
            ChannelEarningsCard(
                channel: row.channel, kind: row.kind, sku: row.sku, sats: row.sats,
                quantity: row.quantity, txFingerprint: row.txFingerprint,
                subjectFingerprint: row.subjectFingerprint, at: row.at, note: row.note
            )
        }
        let taskCards = state.tasks.sorted { $0.issuedAt > $1.issuedAt }.prefix(100).map { task in
            ChannelTaskCard(
                task: task.task, channel: task.channel, kind: task.kind.rawValue,
                video: task.video, status: task.status, reward: task.reward,
                rewardDays: task.rewardDays, deadline: task.deadline,
                workerFingerprint: task.worker.map { MeshCrypto.fingerprint(publicKeyBase64URL: $0) },
                outputSha256: task.outputSha256, issuedAt: task.issuedAt,
                rejection: task.rejection
            )
        }
        let mirrorCards = state.mirrors.map { mirror in
            let seen = state.announcements
                .filter { $0.mirror == mirror.node && (Date.ppxFromISO8601($0.expiresAt) ?? .distantPast) > at }
                .map(\.issuedAt).max()
            return ChannelMirrorCard(
                node: mirror.node, displayName: mirror.displayName,
                fingerprint: MeshCrypto.fingerprint(publicKeyBase64URL: mirror.publicKey),
                addedAt: mirror.addedAt,
                announcements: state.announcements.filter { $0.mirror == mirror.node }.count,
                lastSeenAt: seen
            )
        }
        let btcpayCards = state.btcpayBindings.map { binding in
            ChannelBTCPayCard(
                binding: binding,
                invoices: Array(state.btcpayInvoices
                    .filter { $0.channel == binding.channel }
                    .suffix(50)
                    .reversed())
            )
        }
        let totals = ChannelSnapshotTotals(
            channels: state.channels.count,
            videos: state.videos.count,
            bytes: state.videos.reduce(0) { $0 + $1.totalBytes },
            subscribers: state.subscribers.count,
            openTasks: state.tasks.filter { $0.status == "open" }.count,
            sats: state.earnings.reduce(0) { $0 + $1.sats },
            tips: state.earnings.filter { $0.kind == "tip" }.count
        )
        return ChannelOwnerSnapshot(
            available: true,
            warning: warning ?? (readOnly ? "the channels ledger is read-only; writes are blocked" : nil),
            channels: channelCards, videos: videoCards, subscribers: subscriberCards,
            earnings: earningsCards, tasks: taskCards, mirrors: mirrorCards,
            btcpay: btcpayCards,
            eligibility: ChannelComputeEligibility(), totals: totals
        )
    }

    // MARK: - Control surface

    public func control(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        switch request.verb {
        case "create_channel":
            return try await createChannel(request)
        case "set_access":
            return try await setAccess(request)
        case "set_payout":
            return try await setPayout(request)
        case "set_receipt_issuer":
            return try await setReceiptIssuer(request)
        case "link":
            return try await makeChannelLink(request)
        case "subscribe":
            return try await follow(request)
        case "approve_subscriber":
            return try await approveSubscriber(request)
        case "revoke_subscriber":
            return try await revokeSubscriber(request)
        case "renew_token":
            return try await renewToken(request)
        case "publish":
            guard let channelID = request.channel, let inboxName = request.name else {
                throw ChannelFailure.invalid("publish needs channel and name (an inbox file)")
            }
            return try await publish(
                channelID: channelID, inboxName: inboxName,
                requestedVideo: request.video, requestedTitle: request.title,
                accessOverride: request.access, renditionOverride: nil,
                coverAt: request.coverAt
            )
        case "publish_inbox":
            guard let channelID = request.channel else {
                throw ChannelFailure.invalid("publish_inbox needs channel")
            }
            return try await publishInbox(channelID: channelID)
        case "ingest_chunk":
            return try await ingestChunk(request)
        case "set_watched_folder":
            return try await setWatchedFolder(request)
        case "scan_watched_folder":
            return try await scanWatchedFolderVerb(request)
        case "clear_watched_folder":
            return try await clearWatchedFolder(request)
        case "set_direct_connect":
            return try await setDirectConnect(request)
        case "trust_mirror":
            return try await trustMirror(request)
        case "announce_mirror":
            return try await ingestMirrorAnnouncement(request)
        case "publish_task":
            return try await publishTask(request)
        case "set_compute_tipping":
            return try await setComputeTipping(request)
        default:
            throw ChannelFailure.invalid("unknown channel verb: \(request.verb)")
        }
    }

    private func setComputeTipping(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let enabled = request.enabled else {
            throw ChannelFailure.invalid("set_compute_tipping needs channel and enabled")
        }
        let at = now()
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        try await store.update { state in
            guard let index = state.channels.firstIndex(where: { $0.id == channelID }) else {
                throw ChannelFailure.notFound("no channel named \(channelID)")
            }
            state.channels[index].computeTipping = enabled
            state.channels[index].updatedAt = at.ppxISO8601
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID,
                action: "set_compute_tipping", outcome: enabled ? "on" : "off"
            ))
        }
        return ChannelControlReport(
            ok: true, verb: request.verb,
            detail: enabled
                ? "compute tipping is on; fans may relay, transcode or subtitle for viewing time"
                : "compute tipping is off; no new compute tasks will be published",
            channel: channelID, status: enabled ? "on" : "off"
        )
    }

    private func createChannel(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        let id = (request.channel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard ChannelSlug.isValid(id) else {
            throw ChannelFailure.invalid("a channel id is 3–40 lowercase letters, digits or dashes")
        }
        let title = Self.cleanText(request.title, limit: 120) ?? id
        let description = Self.cleanText(request.detail, limit: 600) ?? ""
        let access = try Self.accessValue(request.access)
        let at = now()
        let key = try await store.signingKey(id)
        let publicKey = MeshCrypto.base64URL(key.publicKey.rawRepresentation)
        let fingerprint = MeshCrypto.fingerprint(publicKeyBase64URL: publicKey)
        let state = await store.current()
        guard state.channels.count < ChannelLimits.maximumChannels else {
            throw ChannelFailure.tooLarge("this node already hosts the maximum number of channels")
        }
        guard !state.channels.contains(where: { $0.id == id }) else {
            throw ChannelFailure.conflict("a channel with that id already exists")
        }
        try await store.ensureChannelLayout(id)
        try await store.update { state in
            guard !state.channels.contains(where: { $0.id == id }) else {
                throw ChannelFailure.conflict("a channel with that id already exists")
            }
            state.channels.append(ChannelRecord(
                id: id, title: title, description: description, access: access,
                publicKey: publicKey, fingerprint: fingerprint,
                createdAt: at.ppxISO8601, updatedAt: at.ppxISO8601
            ))
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: id, action: "create_channel", outcome: "ok",
                subjectFingerprint: fingerprint
            ))
        }
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: "channel created; its signing key never leaves the vault",
                                    channel: id, subject: fingerprint)
    }

    private func setAccess(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel else {
            throw ChannelFailure.invalid("set_access needs channel")
        }
        let access = try Self.accessValue(request.access)
        let at = now()
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        try await store.update { state in
            guard let index = state.channels.firstIndex(where: { $0.id == channelID }) else {
                throw ChannelFailure.notFound("no channel named \(channelID)")
            }
            state.channels[index].access = access
            state.channels[index].updatedAt = at.ppxISO8601
            state.audit.append(ChannelAuditRow(at: at.ppxISO8601, channel: channelID,
                                               action: "set_access", outcome: access))
        }
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: "default access is now \(access)",
                                    channel: channelID, status: access)
    }

    private func setPayout(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let kindText = request.kind,
              let kind = ChannelPayoutKind(rawValue: kindText.lowercased()),
              let address = Self.cleanText(request.address, limit: 200) else {
            throw ChannelFailure.invalid("set_payout needs channel, kind and address")
        }
        if let reason = ChannelCrypto.validatePayout(kind: kind, address: address) {
            throw ChannelFailure.invalid(reason)
        }
        let label = Self.cleanText(request.label, limit: 80) ?? ""
        let at = now()
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        let key = try await store.signingKey(channelID)
        guard MeshCrypto.base64URL(key.publicKey.rawRepresentation) == channel.publicKey else {
            throw ChannelFailure.refused("the channel key file no longer matches the ledger")
        }
        let body = ChannelCrypto.payoutSigningBody(
            channel: channelID, kind: kind.rawValue, address: address,
            label: label, updatedAt: at.ppxISO8601
        )
        let signature = try MeshCrypto.sign(body: body, key: key)
        let payout = ChannelPayoutRecord(kind: kind, address: address, label: label,
                                         updatedAt: at.ppxISO8601, signature: signature)
        try await store.update { state in
            guard let index = state.channels.firstIndex(where: { $0.id == channelID }) else {
                throw ChannelFailure.notFound("no channel named \(channelID)")
            }
            state.channels[index].payout = payout
            state.channels[index].updatedAt = at.ppxISO8601
            state.audit.append(ChannelAuditRow(at: at.ppxISO8601, channel: channelID,
                                               action: "set_payout", outcome: kind.rawValue))
        }
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: "payout signed into every future manifest; the node never pays",
                                    channel: channelID, status: kind.rawValue)
    }

    private func setReceiptIssuer(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let issuer = request.issuer else {
            throw ChannelFailure.invalid("set_receipt_issuer needs channel and issuer")
        }
        guard let data = MeshCrypto.base64URLDecode(issuer), data.count == 65,
              (try? P256.Signing.PublicKey(x963Representation: data)) != nil else {
            throw ChannelFailure.invalid("a receipt issuer key is an uncompressed P-256 public key")
        }
        let remove = (request.detail ?? "").lowercased() == "remove"
        let at = now()
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        try await store.update { state in
            guard let index = state.channels.firstIndex(where: { $0.id == channelID }) else {
                throw ChannelFailure.notFound("no channel named \(channelID)")
            }
            if remove {
                state.channels[index].receiptIssuers.removeAll { $0 == issuer }
            } else if !state.channels[index].receiptIssuers.contains(issuer) {
                guard state.channels[index].receiptIssuers.count < 8 else {
                    throw ChannelFailure.tooLarge("at most eight receipt issuer keys per channel")
                }
                state.channels[index].receiptIssuers.append(issuer)
            }
            state.channels[index].updatedAt = at.ppxISO8601
            state.audit.append(ChannelAuditRow(at: at.ppxISO8601, channel: channelID,
                                               action: remove ? "remove_receipt_issuer" : "add_receipt_issuer",
                                               outcome: "ok"))
        }
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: remove ? "issuer key removed" : "issuer key pinned",
                                    channel: channelID)
    }

    private func makeChannelLink(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel else {
            throw ChannelFailure.invalid("link needs channel")
        }
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        let key = try await store.signingKey(channelID)
        guard MeshCrypto.base64URL(key.publicKey.rawRepresentation) == channel.publicKey else {
            throw ChannelFailure.refused("the channel key file no longer matches the ledger")
        }
        let at = now()
        let payload = ChannelLinkPayload(
            channel: channelID, node: nodeID, publicKey: channel.publicKey,
            nonce: MeshCrypto.randomToken(12),
            expiresAt: at.addingTimeInterval(7 * 24 * 60 * 60).ppxISO8601,
            access: channel.access
        )
        let link = try ChannelCrypto.makeLink(payload: payload, signingKey: key)
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: "subscription link minted; it expires in seven days",
                                    channel: channelID, link: link, status: channel.access)
    }

    private func follow(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let link = request.link,
              let displayName = Self.cleanText(request.displayName, limit: 80),
              let signingKeyText = request.signingKey, let sealingKeyText = request.sealingKey,
              let nonce = request.nonce, let issuedAt = request.issuedAt,
              let signature = request.signature else {
            throw ChannelFailure.invalid("subscribe needs channel, link and the follower's signed request")
        }
        let at = now()
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        guard let payload = ChannelCrypto.verifyLink(link) else {
            throw ChannelFailure.refused("the subscription link signature does not verify")
        }
        guard payload.channel == channelID, payload.publicKey == channel.publicKey else {
            throw ChannelFailure.refused("the link is for a different channel or key")
        }
        guard let expires = Date.ppxFromISO8601(payload.expiresAt), expires > at else {
            throw ChannelFailure.refused("the subscription link has expired")
        }
        guard let issued = Date.ppxFromISO8601(issuedAt),
              abs(issued.timeIntervalSince(at)) <= 600 else {
            throw ChannelFailure.refused("the follow request is outside the ten-minute window")
        }
        guard nonce.count >= 8, nonce.count <= 200 else {
            throw ChannelFailure.invalid("the follow nonce is malformed")
        }
        guard let signingData = MeshCrypto.base64URLDecode(signingKeyText), signingData.count == 32,
              (try? Curve25519.Signing.PublicKey(rawRepresentation: signingData)) != nil else {
            throw ChannelFailure.invalid("the follower signing key is not an Ed25519 public key")
        }
        guard let sealingData = MeshCrypto.base64URLDecode(sealingKeyText), sealingData.count == 32,
              (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: sealingData)) != nil else {
            throw ChannelFailure.invalid("the follower sealing key is not an X25519 public key")
        }
        let followRequest = ChannelFollowRequest(
            link: link, displayName: displayName, signingKey: signingKeyText,
            sealingKey: sealingKeyText, nonce: nonce, issuedAt: issuedAt, signature: signature
        )
        guard ChannelCrypto.verify(body: ChannelCrypto.followSigningBody(followRequest),
                                   signature: signature, publicKey: signingKeyText) else {
            throw ChannelFailure.refused("the follow request signature does not verify")
        }
        let fingerprint = MeshCrypto.fingerprint(publicKeyBase64URL: signingKeyText)
        var status = "active"
        var existing = false
        try await store.update { state in
            if let index = state.subscribers.firstIndex(where: {
                $0.channel == channelID && $0.publicKey == signingKeyText
            }) {
                guard state.subscribers[index].status != "revoked" else {
                    throw ChannelFailure.refused("this follower was revoked by the owner")
                }
                existing = true
                status = state.subscribers[index].status
                state.subscribers[index].displayName = displayName
                state.subscribers[index].sealingKey = sealingKeyText
                state.subscribers[index].lastSeenAt = at.ppxISO8601
            } else {
                let count = state.subscribers.filter { $0.channel == channelID }.count
                guard count < ChannelLimits.maximumSubscribersPerChannel else {
                    throw ChannelFailure.tooLarge("this channel already holds the maximum number of subscribers")
                }
                status = channel.access == ChannelAccess.members.rawValue ? "pending" : "active"
                state.subscribers.append(ChannelSubscriberRecord(
                    channel: channelID, publicKey: signingKeyText, sealingKey: sealingKeyText,
                    fingerprint: fingerprint, displayName: displayName, status: status,
                    joinedAt: at.ppxISO8601, lastSeenAt: at.ppxISO8601
                ))
            }
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID,
                action: existing ? "resubscribe" : "subscribe", outcome: status,
                subjectFingerprint: fingerprint
            ))
        }
        guard let subscriber = (await store.current()).subscribers.first(where: {
            $0.channel == channelID && $0.publicKey == signingKeyText
        }) else {
            throw ChannelFailure.failed("the subscriber record could not be read back")
        }
        var token: String?
        var envelopes: [ChannelKeyEnvelope] = []
        if subscriber.status == "active" {
            let minted = try await mintToken(channel: channelID, subscriber: subscriber, at: at)
            token = minted
            envelopes = await sealedEnvelopes(for: channelID, subscriber: subscriber, at: at)
        }
        return ChannelControlReport(
            ok: true, verb: request.verb,
            detail: status == "active"
                ? "subscribed; the access token lasts 24 hours"
                : "subscription request recorded; the owner must approve it",
            channel: channelID, token: token, status: status, subject: fingerprint,
            issued: envelopes.count
        )
    }

    private func approveSubscriber(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let publicKey = request.publicKey else {
            throw ChannelFailure.invalid("approve_subscriber needs channel and publicKey")
        }
        let at = now()
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        guard let subscriber = state.subscribers.first(where: {
            $0.channel == channelID && $0.publicKey == publicKey
        }) else {
            throw ChannelFailure.notFound("no such subscriber")
        }
        guard subscriber.status != "revoked" else {
            throw ChannelFailure.refused("a revoked subscriber must follow again")
        }
        var memberUntil: String?
        try await store.update { state in
            guard let index = state.subscribers.firstIndex(where: {
                $0.channel == channelID && $0.publicKey == publicKey
            }) else { throw ChannelFailure.notFound("no such subscriber") }
            state.subscribers[index].status = "active"
            if channel.access == ChannelAccess.members.rawValue {
                let until = at.addingTimeInterval(ChannelLimits.membershipDaySeconds)
                state.subscribers[index].paidUntil = until.ppxISO8601
                memberUntil = until.ppxISO8601
            }
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID, action: "approve_subscriber",
                outcome: "active", subjectFingerprint: subscriber.fingerprint
            ))
        }
        guard let updated = (await store.current()).subscribers.first(where: {
            $0.channel == channelID && $0.publicKey == publicKey
        }) else {
            throw ChannelFailure.failed("the subscriber record could not be read back")
        }
        let token = try await mintToken(channel: channelID, subscriber: updated, at: at)
        let envelopes = await sealedEnvelopes(for: channelID, subscriber: updated, at: at)
        return ChannelControlReport(
            ok: true, verb: request.verb,
            detail: memberUntil == nil
                ? "subscriber approved"
                : "subscriber approved with a complimentary 30-day membership",
            channel: channelID, token: token, status: "active",
            subject: subscriber.fingerprint, issued: envelopes.count
        )
    }

    private func revokeSubscriber(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let publicKey = request.publicKey else {
            throw ChannelFailure.invalid("revoke_subscriber needs channel and publicKey")
        }
        let at = now()
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        guard let subscriber = state.subscribers.first(where: {
            $0.channel == channelID && $0.publicKey == publicKey
        }) else {
            throw ChannelFailure.notFound("no such subscriber")
        }
        try await store.update { state in
            guard let index = state.subscribers.firstIndex(where: {
                $0.channel == channelID && $0.publicKey == publicKey
            }) else { throw ChannelFailure.notFound("no such subscriber") }
            state.subscribers[index].status = "revoked"
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID, action: "revoke_subscriber",
                outcome: "revoked", subjectFingerprint: subscriber.fingerprint
            ))
        }
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: "access tokens for this follower stop working immediately",
                                    channel: channelID, status: "revoked",
                                    subject: subscriber.fingerprint)
    }

    private func renewToken(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let publicKey = request.publicKey else {
            throw ChannelFailure.invalid("renew_token needs channel and publicKey")
        }
        let at = now()
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        guard let subscriber = state.subscribers.first(where: {
            $0.channel == channelID && $0.publicKey == publicKey
        }) else {
            throw ChannelFailure.notFound("no such subscriber")
        }
        guard subscriber.status == "active" else {
            throw ChannelFailure.refused("only an active subscriber gets a token")
        }
        let token = try await mintToken(channel: channelID, subscriber: subscriber, at: at)
        let envelopes = await sealedEnvelopes(for: channelID, subscriber: subscriber, at: at)
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: "access token renewed",
                                    channel: channelID, token: token,
                                    status: subscriber.status,
                                    subject: subscriber.fingerprint,
                                    issued: envelopes.count)
    }

    // MARK: - Publication

    private func publishInbox(channelID: String) async throws -> ChannelControlReport {
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        let files = await store.inboxFiles(channel: channelID)
        guard !files.isEmpty else {
            return ChannelControlReport(ok: true, verb: "publish_inbox",
                                        detail: "the inbox holds no publishable video",
                                        channel: channelID, issued: 0)
        }
        var published = 0
        var firstFailure: String?
        for url in files {
            do {
                _ = try await publish(
                    channelID: channelID, inboxName: url.lastPathComponent,
                    requestedVideo: nil, requestedTitle: nil,
                    accessOverride: nil, renditionOverride: nil
                )
                published += 1
            } catch {
                if firstFailure == nil { firstFailure = Self.describe(error) }
            }
        }
        if published == 0, let firstFailure {
            throw ChannelFailure.failed("no inbox video could be published: \(firstFailure)")
        }
        return ChannelControlReport(
            ok: true, verb: "publish_inbox",
            detail: "published \(published) of \(files.count)"
                + (firstFailure.map { "; first failure: \($0)" } ?? ""),
            channel: channelID, issued: published
        )
    }

    private func publish(
        channelID: String,
        inboxName: String,
        requestedVideo: String?,
        requestedTitle: String?,
        accessOverride: String?,
        renditionOverride: ChannelRenditionPlan?,
        coverAt: Double? = nil
    ) async throws -> ChannelControlReport {
        let sourceURL = try await store.inboxFile(channel: channelID, name: inboxName)
        return try await publishSource(
            channelID: channelID, sourceURL: sourceURL, displayName: inboxName,
            requestedVideo: requestedVideo, requestedTitle: requestedTitle,
            accessOverride: accessOverride, renditionOverride: renditionOverride,
            coverAt: coverAt, deleteSource: true, decideStrategy: false,
            reportVerb: "publish"
        )
    }

    /// Publishes a local video file straight into a channel. Used by the
    /// direct-channel operator flow (ordinary programmes and owner-approved
    /// zero_trust_warroom watermarked copies). When the service carries a
    /// `DirectVideoChannelService`, the transcoded HLS files are staged and
    /// registered in the direct catalogue in the same step.
    public func publishExternalSource(
        sourceURL: URL,
        channelID: String,
        requestedVideo: String? = nil,
        title: String? = nil,
        description: String = "",
        deleteSource: Bool = false,
        watermark: DirectChannelWatermarkInfo? = nil
    ) async throws -> ChannelControlReport {
        let url = sourceURL.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw ChannelFailure.invalid("the external source file does not exist")
        }
        return try await publishSource(
            channelID: channelID, sourceURL: url, displayName: url.lastPathComponent,
            requestedVideo: requestedVideo, requestedTitle: title,
            accessOverride: nil, renditionOverride: nil,
            coverAt: nil, deleteSource: deleteSource, decideStrategy: true,
            reportVerb: "publish_external",
            description: description, watermark: watermark
        )
    }

    /// The one publication pipeline: transcode (or fast-remux for external
    /// sources that already conform), 720 px cover, per-video content key
    /// sealing, Merkle root, Ed25519-signed manifest and the signed update
    /// frame. `displayName` is the single base name recorded in the ledger and
    /// manifest — never a path. `deleteSource` is true only for inbox and
    /// staged uploads; watched-folder sources are read in place.
    private func publishSource(
        channelID: String,
        sourceURL: URL,
        displayName: String,
        requestedVideo: String?,
        requestedTitle: String?,
        accessOverride: String?,
        renditionOverride: ChannelRenditionPlan?,
        coverAt: Double?,
        deleteSource: Bool,
        decideStrategy: Bool,
        reportVerb: String,
        description: String = "",
        watermark: DirectChannelWatermarkInfo? = nil
    ) async throws -> ChannelControlReport {
        let at = now()
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        guard state.videos.filter({ $0.channel == channelID }).count
            < ChannelLimits.maximumVideosPerChannel else {
            throw ChannelFailure.tooLarge("this channel already holds the maximum number of videos")
        }
        let access = try Self.accessValue(accessOverride ?? channel.access)
        let stem = (displayName as NSString).deletingPathExtension
        let title = Self.cleanText(requestedTitle, limit: 160)
            ?? Self.cleanText(stem, limit: 160) ?? "Untitled"
        let videoID = try Self.videoID(requestedVideo, title: title)
        let directDescription = DirectChannelWire.cleanText(description, limit: 4_000)

        let channelDirectory = await store.channelDirectory(channelID)
        let videosDirectory = channelDirectory.appendingPathComponent("videos", isDirectory: true)
        try FileManager.default.createDirectory(
            at: videosDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let partial = videosDirectory.appendingPathComponent(
            ".partial-\(videoID)-\(MeshCrypto.randomToken(6))", isDirectory: true
        )
        let final = await store.videoDirectory(channel: channelID, video: videoID)
        guard !FileManager.default.fileExists(atPath: final.path) else {
            throw ChannelFailure.conflict("a video with that id already exists")
        }
        try FileManager.default.createDirectory(
            at: partial, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var directStaging: DirectStagingContext?
        if let directChannel {
            do {
                let directory = try await directChannel.beginStaging(videoID: videoID)
                directStaging = DirectStagingContext(
                    service: directChannel, directory: directory,
                    videoID: videoID, channelID: channelID, title: title,
                    description: directDescription, watermark: watermark
                )
            } catch {
                try? FileManager.default.removeItem(at: partial)
                throw error
            }
        }

        var moved = false
        let prepared: (PreparedPublish, ChannelIngestStrategy)
        do {
            prepared = try await transcode(
                source: sourceURL, into: partial, channel: channel,
                channelID: channelID, videoID: videoID, title: title, access: access,
                at: at, override: renditionOverride, coverAt: coverAt,
                decideStrategy: decideStrategy, directStaging: directStaging
            )
            try await commit(
                output: prepared.0, channel: channel, channelID: channelID, videoID: videoID,
                title: title, access: access, sourceName: displayName, at: at,
                partial: partial, final: final, moved: &moved
            )
        } catch {
            if moved {
                try? FileManager.default.removeItem(at: final)
            }
            try? FileManager.default.removeItem(at: partial)
            if let directStaging {
                await directStaging.service.discardStaging(directStaging.directory)
            }
            throw error
        }

        guard let video = (await store.current()).videos.first(where: {
            $0.channel == channelID && $0.id == videoID
        }) else {
            try? FileManager.default.removeItem(at: final)
            if let directStaging {
                await directStaging.service.discardStaging(directStaging.directory)
            }
            throw ChannelFailure.failed("the video row could not be read back")
        }
        if let directStaging {
            let registration = DirectChannelVideoRegistration(
                videoID: videoID,
                channelID: channelID,
                title: title,
                description: directDescription,
                durationMs: prepared.0.durationMs,
                hasAudio: prepared.0.hasAudio,
                renditions: prepared.0.directRenditions,
                watermark: directStaging.watermark,
                manifestSha256: video.manifestSha256,
                publishedAtMs: Int(at.timeIntervalSince1970 * 1_000)
            )
            do {
                _ = try await directStaging.service.commitStaging(
                    registration: registration,
                    stagingDirectory: directStaging.directory
                )
            } catch {
                await rollbackPublication(
                    channelID: channelID, videoID: videoID, final: final, at: at
                )
                await directStaging.service.discardStaging(directStaging.directory)
                throw error
            }
        }
        if deleteSource {
            try? FileManager.default.removeItem(at: sourceURL)
        }
        let signingKey = try await store.signingKey(channelID)
        var frame = ChannelUpdateFrame(
            channel: channelID, video: videoID, title: title,
            durationMs: video.durationMs, access: access,
            coverSha256: video.coverSha256, manifestSha256: video.manifestSha256,
            publishedAt: at.ppxISO8601, publisherKey: channel.publicKey, signature: ""
        )
        frame.signature = try MeshCrypto.sign(
            body: ChannelCrypto.updateSigningBody(frame), key: signingKey
        )
        if let sink {
            Task { await sink.deliverChannelUpdate(frame, channel: channel) }
        }
        return ChannelControlReport(
            ok: true, verb: reportVerb,
            detail: "published \(video.segmentCount) sealed segments via \(prepared.1.rawValue); the manifest is signed",
            channel: channelID, video: videoID,
            status: "published",
            manifestDigest: video.manifestSha256, merkleRoot: video.merkleRoot
        )
    }

    // MARK: - External multi-format ingest

    private struct ChannelIngestMeta: Codable, Sendable {
        var name: String
        var total: Int
        var title: String?
        var coverAt: Double?
    }

    /// Chunked external upload over the existing control route: each chunk is
    /// base64 in `uploadData`, appended at its exact `uploadOffset`; the final
    /// chunk renames the staged file to its real name and runs the same
    /// publication pipeline, choosing fast remux vs mobile transcode from the
    /// probed container/codecs.
    private func ingestChunk(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let name = request.name,
              let uploadId = request.uploadId,
              let offset = request.uploadOffset, let total = request.uploadTotal,
              let encoded = request.uploadData else {
            throw ChannelFailure.invalid(
                "ingest_chunk needs channel, name, uploadId, uploadOffset, uploadTotal and uploadData")
        }
        guard uploadId.range(of: "^[A-Za-z0-9_-]{8,64}$", options: .regularExpression) != nil else {
            throw ChannelFailure.invalid("uploadId must be 8–64 alphanumerics, underscore or hyphen")
        }
        let displayName: String
        do {
            displayName = try ChannelSourcePath.displayName(name)
        } catch let failure as ChannelMediaError {
            switch failure {
            case let .unreadable(detail): throw ChannelFailure.invalid(detail)
            case let .refused(detail): throw ChannelFailure.refused(detail)
            case let .writer(detail): throw ChannelFailure.failed(detail)
            }
        }
        guard total > 0, total <= ChannelLimits.maximumIngestBytes else {
            throw ChannelFailure.tooLarge("uploadTotal is outside the ingest size cap")
        }
        guard offset >= 0, offset < total else {
            throw ChannelFailure.invalid("uploadOffset is outside the declared total")
        }
        guard let data = Data(base64Encoded: encoded), !data.isEmpty else {
            throw ChannelFailure.invalid("uploadData must carry non-empty base64 bytes")
        }
        guard data.count <= ChannelLimits.maximumIngestChunkBytes else {
            throw ChannelFailure.tooLarge("a chunk exceeds the per-request ingest cap")
        }
        guard offset + data.count <= total else {
            throw ChannelFailure.invalid("the chunk extends past uploadTotal")
        }
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)

        let directory: URL
        do {
            directory = try await store.ensureIngestDirectory(channelID)
        } catch let failure as ChannelFailure {
            throw failure
        } catch {
            throw ChannelFailure.failed("the ingest staging directory is unavailable")
        }
        let partURL = await store.ingestPartURL(channel: channelID, uploadId: uploadId)
        let metaURL = await store.ingestMetaURL(channel: channelID, uploadId: uploadId)

        if offset == 0 {
            let meta = ChannelIngestMeta(
                name: displayName, total: total,
                title: Self.cleanText(request.title, limit: 160),
                coverAt: request.coverAt
            )
            do {
                try data.write(to: partURL, options: [.atomic])
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: partURL.path
                )
                try NodeJSON.encoder().encode(meta).write(to: metaURL, options: [.atomic])
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: metaURL.path
                )
            } catch {
                try? FileManager.default.removeItem(at: partURL)
                try? FileManager.default.removeItem(at: metaURL)
                throw ChannelFailure.failed("the first chunk could not be staged")
            }
        } else {
            let meta: ChannelIngestMeta
            do {
                let raw = try Data(contentsOf: metaURL)
                guard let decoded = NodeJSON.decode(ChannelIngestMeta.self, from: raw) else {
                    throw ChannelFailure.invalid("no staged upload matches that uploadId")
                }
                meta = decoded
            } catch let failure as ChannelFailure {
                throw failure
            } catch {
                throw ChannelFailure.invalid("no staged upload matches that uploadId")
            }
            guard meta.total == total, meta.name == displayName else {
                throw ChannelFailure.refused("the chunk does not match the staged upload")
            }
            guard let staged = try? Data(contentsOf: partURL), staged.count == offset else {
                throw ChannelFailure.refused("the chunk offset does not match the staged bytes")
            }
            do {
                let handle = try FileHandle(forWritingTo: partURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                throw ChannelFailure.failed("the chunk could not be appended to the staged upload")
            }
        }
        let stagedSize = ChannelSourcePath.size(of: partURL)
        guard stagedSize == Int64(offset + data.count) else {
            throw ChannelFailure.failed("the staged upload size is inconsistent")
        }
        if offset + data.count < total {
            return ChannelControlReport(
                ok: true, verb: "ingest_chunk",
                detail: "staged \(offset + data.count) of \(total) bytes",
                channel: channelID, status: "staging"
            )
        }
        // Final chunk: move the staged file to a real name carrying the
        // validated extension, then run the publication pipeline.
        let meta: ChannelIngestMeta
        do {
            let raw = try Data(contentsOf: metaURL)
            guard let decoded = NodeJSON.decode(ChannelIngestMeta.self, from: raw) else {
                throw ChannelFailure.failed("the staged upload metadata is unreadable")
            }
            meta = decoded
        } catch let failure as ChannelFailure {
            throw failure
        } catch {
            throw ChannelFailure.failed("the staged upload metadata is unreadable")
        }
        guard meta.total == total, meta.name == displayName, stagedSize == Int64(total) else {
            throw ChannelFailure.failed("the staged upload is incomplete")
        }
        let finalSource = directory.appendingPathComponent("upload-\(uploadId)-\(displayName)")
        do {
            try? FileManager.default.removeItem(at: finalSource)
            try FileManager.default.moveItem(at: partURL, to: finalSource)
        } catch {
            throw ChannelFailure.failed("the staged upload could not be finalised")
        }
        do {
            let report = try await publishSource(
                channelID: channelID, sourceURL: finalSource, displayName: displayName,
                requestedVideo: request.video, requestedTitle: meta.title,
                accessOverride: request.access, renditionOverride: nil,
                coverAt: meta.coverAt, deleteSource: true, decideStrategy: true,
                reportVerb: "ingest_chunk"
            )
            try? FileManager.default.removeItem(at: metaURL)
            return report
        } catch {
            try? FileManager.default.removeItem(at: finalSource)
            try? FileManager.default.removeItem(at: metaURL)
            throw error
        }
    }

    /// Explicit switch for cross-network public direct mirror endpoints. Off
    /// by default: coordination lists only same-LAN and relay endpoints.
    private func setDirectConnect(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let enabled = request.enabled else {
            throw ChannelFailure.invalid("set_direct_connect needs channel and enabled")
        }
        let at = now()
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        try await store.update { state in
            guard let index = state.channels.firstIndex(where: { $0.id == channelID }) else {
                throw ChannelFailure.notFound("no channel named \(channelID)")
            }
            state.channels[index].allowPublicDirect = enabled
            state.channels[index].updatedAt = at.ppxISO8601
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID,
                action: "set_direct_connect", outcome: enabled ? "on" : "off"
            ))
        }
        return ChannelControlReport(
            ok: true, verb: request.verb,
            detail: enabled
                ? "public direct acceleration is on; public direct mirror endpoints are listed after LAN and relay"
                : "relay-first masking is on; only same-LAN and relay mirror endpoints are listed",
            channel: channelID, status: enabled ? "on" : "off"
        )
    }

    // MARK: - Watched folder (zero-copy external import)

    private func setWatchedFolder(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let rawPath = request.path else {
            throw ChannelFailure.invalid("set_watched_folder needs channel and path")
        }
        guard !rawPath.isEmpty, rawPath.count <= 1024, !rawPath.contains("\0") else {
            throw ChannelFailure.invalid("the watched folder path is invalid")
        }
        let at = now()
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        guard rawPath.hasPrefix("/") else {
            throw ChannelFailure.invalid("the watched folder must be an absolute path")
        }
        let selected = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: selected.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw ChannelFailure.notFound("the selected watched folder is not a directory")
        }
        let displayName = Self.cleanText(selected.lastPathComponent, limit: 120)
            ?? Self.cleanText(channelID, limit: 120) ?? "folder"
        let bookmark: String
        do {
            bookmark = try ChannelWatchedBookmark.make(for: selected)
        } catch let failure as ChannelMediaError {
            switch failure {
            case let .refused(detail): throw ChannelFailure.refused(detail)
            case let .unreadable(detail): throw ChannelFailure.invalid(detail)
            case let .writer(detail): throw ChannelFailure.failed(detail)
            }
        }
        let previousImported = channel.watchedFolder?.imported ?? []
        try await store.update { state in
            guard let index = state.channels.firstIndex(where: { $0.id == channelID }) else {
                throw ChannelFailure.notFound("no channel named \(channelID)")
            }
            state.channels[index].watchedFolder = ChannelWatchedFolder(
                displayName: displayName, bookmark: bookmark,
                addedAt: at.ppxISO8601, lastScanAt: nil, imported: previousImported
            )
            state.channels[index].updatedAt = at.ppxISO8601
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID,
                action: "set_watched_folder", outcome: "ok"
            ))
        }
        return ChannelControlReport(
            ok: true, verb: request.verb,
            detail: "watched folder '\(displayName)' linked; files are read in place and signed on scan",
            channel: channelID, status: "linked"
        )
    }

    private func clearWatchedFolder(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel else {
            throw ChannelFailure.invalid("clear_watched_folder needs channel")
        }
        let at = now()
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        try await store.update { state in
            guard let index = state.channels.firstIndex(where: { $0.id == channelID }) else {
                throw ChannelFailure.notFound("no channel named \(channelID)")
            }
            state.channels[index].watchedFolder = nil
            state.channels[index].updatedAt = at.ppxISO8601
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID,
                action: "clear_watched_folder", outcome: "ok"
            ))
        }
        return ChannelControlReport(
            ok: true, verb: request.verb,
            detail: "watched folder unlinked; already published videos stay available",
            channel: channelID, status: "unlinked"
        )
    }

    private func scanWatchedFolderVerb(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel else {
            throw ChannelFailure.invalid("scan_watched_folder needs channel")
        }
        let outcome = try await scanWatchedFolder(channelID: channelID)
        return ChannelControlReport(
            ok: true, verb: request.verb, detail: outcome.detail,
            channel: channelID, status: "scanned", issued: outcome.issued
        )
    }

    private struct WatchedScanOutcome {
        var issued: Int
        var detail: String
    }

    private func scanWatchedFolder(channelID: String) async throws -> WatchedScanOutcome {
        let at = now()
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        guard let folder = channel.watchedFolder else {
            throw ChannelFailure.invalid("no watched folder is linked to that channel")
        }
        let resolved: (url: URL, stale: Bool)
        do {
            resolved = try ChannelWatchedBookmark.resolve(folder.bookmark)
        } catch let failure as ChannelMediaError {
            switch failure {
            case let .refused(detail): throw ChannelFailure.refused(detail)
            case let .unreadable(detail): throw ChannelFailure.invalid(detail)
            case let .writer(detail): throw ChannelFailure.failed(detail)
            }
        }
        let scoped = resolved.url.startAccessingSecurityScopedResource()
        defer { if scoped { resolved.url.stopAccessingSecurityScopedResource() } }
        let root = resolved.url.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw ChannelFailure.notFound("the watched folder is no longer available")
        }
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            throw ChannelFailure.failed("the watched folder cannot be listed")
        }
        var imported = folder.imported
        var importedNow = 0
        var firstFailure: String?
        for entry in entries {
            let ext = entry.pathExtension.lowercased()
            guard ChannelExternalIngest.allowedExtensions.contains(ext) else { continue }
            let name = entry.lastPathComponent
            guard !imported.contains(where: { $0.name == name }) else { continue }
            let validated: URL
            do {
                validated = try ChannelSourcePath.validate(entry, containedIn: root)
            } catch let failure as ChannelMediaError {
                if firstFailure == nil { firstFailure = "skipped \(name): \(failure.description)" }
                continue
            }
            do {
                let report = try await publishSource(
                    channelID: channelID, sourceURL: validated, displayName: name,
                    requestedVideo: nil, requestedTitle: nil,
                    accessOverride: nil, renditionOverride: nil,
                    coverAt: 0, deleteSource: false, decideStrategy: true,
                    reportVerb: "scan_watched_folder"
                )
                guard let videoID = report.video else { continue }
                imported.append(ChannelWatchedFile(
                    name: name, size: ChannelSourcePath.size(of: validated),
                    modifiedAtMs: ChannelSourcePath.modifiedAtMs(validated),
                    video: videoID, importedAt: now().ppxISO8601
                ))
                if imported.count > ChannelLimits.watchedFolderImportedRows {
                    imported.removeFirst(imported.count - ChannelLimits.watchedFolderImportedRows)
                }
                importedNow += 1
                let snapshotRows = imported
                try await store.update { state in
                    guard let index = state.channels.firstIndex(where: { $0.id == channelID }) else { return }
                    state.channels[index].watchedFolder?.imported = snapshotRows
                    state.channels[index].watchedFolder?.lastScanAt = now().ppxISO8601
                    state.channels[index].updatedAt = now().ppxISO8601
                }
            } catch {
                if firstFailure == nil {
                    let reason: String
                    if let failure = error as? ChannelFailure {
                        reason = failure.description
                    } else {
                        reason = Self.describe(error)
                    }
                    firstFailure = "\(name): \(reason)"
                }
            }
        }
        let snapshotRows = imported
        try await store.update { state in
            guard let index = state.channels.firstIndex(where: { $0.id == channelID }) else { return }
            state.channels[index].watchedFolder?.imported = snapshotRows
            state.channels[index].watchedFolder?.lastScanAt = now().ppxISO8601
            state.channels[index].updatedAt = now().ppxISO8601
            state.audit.append(ChannelAuditRow(
                at: now().ppxISO8601, channel: channelID,
                action: "scan_watched_folder", outcome: "imported \(importedNow)"
            ))
        }
        _ = at
        if importedNow == 0, let firstFailure {
            throw ChannelFailure.failed("no watched-folder video could be published: \(firstFailure)")
        }
        let detail: String
        if importedNow == 0 {
            detail = "no new files in the watched folder"
        } else {
            detail = "imported \(importedNow) file(s) from the watched folder in place"
                + (firstFailure.map { "; first failure: \($0)" } ?? "")
        }
        return WatchedScanOutcome(issued: importedNow, detail: detail)
    }

    /// Poller entry point: scans every channel with a linked watched folder.
    /// Errors stay per-channel and never block other channels.
    public func scanWatchedFolders() async -> Int {
        let state = await store.current()
        var total = 0
        for channel in state.channels where channel.watchedFolder != nil {
            if let outcome = try? await scanWatchedFolder(channelID: channel.id) {
                total += outcome.issued
            }
        }
        return total
    }

    private struct PreparedPublish {
        var renditionRows: [ChannelRendition]
        var merkleRoot: String
        var coverRef: ChannelFileRef
        var coverBytes: Int
        var playlistBytes: Int
        var segmentCount: Int
        var segmentBytes: Int
        var durationMs: Int
        var strategy: ChannelIngestStrategy
        var directRenditions: [DirectChannelRenditionRegistration] = []
        var hasAudio: Bool = false
    }

    private struct DirectStagingContext {
        let service: DirectVideoChannelService
        let directory: URL
        let videoID: String
        let channelID: String
        let title: String
        let description: String
        let watermark: DirectChannelWatermarkInfo?
    }

    private func transcode(
        source: URL, into partial: URL, channel: ChannelRecord,
        channelID: String, videoID: String, title: String, access: String,
        at: Date, override: ChannelRenditionPlan?,
        coverAt: Double? = nil, decideStrategy: Bool = false,
        directStaging: DirectStagingContext? = nil
    ) async throws -> (PreparedPublish, ChannelIngestStrategy) {
        var strategy = ChannelIngestStrategy.transcode
        if decideStrategy, override == nil {
            do {
                let probe = try await ChannelExternalIngest.probe(url: source)
                strategy = ChannelExternalIngest.decide(probe: probe)
            } catch let failure as ChannelMediaError {
                switch failure {
                case let .unreadable(detail): throw ChannelFailure.invalid(detail)
                case let .refused(detail): throw ChannelFailure.refused(detail)
                case let .writer(detail): throw ChannelFailure.failed(detail)
                }
            } catch {
                throw ChannelFailure.failed("the source could not be probed (\(Self.describe(error)))")
            }
        }
        let output: ChannelTranscodeOutput
        do {
            if strategy == .fastRemux {
                output = try await transcoder.remux(sourceURL: source, into: partial)
            } else {
                output = try await transcoder.transcode(
                    sourceURL: source, into: partial, renditionOverride: override
                )
            }
        } catch let failure as ChannelMediaError {
            switch failure {
            case let .unreadable(detail): throw ChannelFailure.invalid(detail)
            case let .refused(detail): throw ChannelFailure.refused(detail)
            case let .writer(detail): throw ChannelFailure.failed(detail)
            }
        } catch {
            throw ChannelFailure.failed("the transcode step failed (\(Self.describe(error)))")
        }
        guard !output.renditions.isEmpty else {
            throw ChannelFailure.failed("the transcode produced no renditions")
        }
        let coverData: Data
        do {
            guard let data = try await ChannelTranscoder.coverJPEG(
                sourceURL: source,
                maximumLongEdge: CGFloat(ChannelMobileEncode.coverLongEdge),
                atSecond: coverAt
            ) else {
                throw ChannelFailure.failed("a cover frame could not be rendered")
            }
            coverData = data
        }
        try coverData.write(to: partial.appendingPathComponent("cover.jpg"), options: [.atomic])
        if let directStaging {
            try Self.copyPlainFile(
                from: partial.appendingPathComponent("cover.jpg"),
                to: directStaging.directory.appendingPathComponent("cover.jpg"),
                label: "cover"
            )
        }
        let coverRef = ChannelFileRef(
            name: "cover.jpg", sha256: Digest.sha256Hex(coverData), bytes: coverData.count
        )
        let contentKey = try await store.contentKey(channel: channelID, video: videoID)
        var renditionRows: [ChannelRendition] = []
        var leaves: [String] = []
        var segmentCount = 0
        var segmentBytes = 0
        var playlistBytes = 0
        var directRenditions: [DirectChannelRenditionRegistration] = []
        for rendition in output.renditions {
            let plan = rendition.plan
            let playlistData: Data
            do {
                playlistData = try Data(contentsOf: rendition.playlistURL)
            } catch {
                throw ChannelFailure.failed("a playlist could not be read back")
            }
            if let directStaging {
                let planStaging = directStaging.directory.appendingPathComponent(
                    plan.id, isDirectory: true
                )
                do {
                    try FileManager.default.createDirectory(
                        at: planStaging, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700]
                    )
                } catch {
                    throw ChannelFailure.failed("direct channel staging could not be created")
                }
                try Self.copyPlainData(
                    playlistData,
                    to: planStaging.appendingPathComponent("media.m3u8"),
                    label: "playlist"
                )
                try Self.copyPlainFile(
                    from: rendition.initURL,
                    to: planStaging.appendingPathComponent("init.mp4"),
                    label: "init segment"
                )
                for segment in rendition.segments {
                    try Self.copyPlainFile(
                        from: segment.url,
                        to: planStaging.appendingPathComponent(segment.name),
                        label: "segment"
                    )
                }
                directRenditions.append(DirectChannelRenditionRegistration(
                    id: plan.id, width: plan.width, height: plan.height,
                    bandwidth: plan.bandwidth, codecs: plan.codecs,
                    frameRate: plan.frameRate, initName: "init.mp4",
                    segmentNames: rendition.segments.map(\.name),
                    segmentDurationMs: rendition.segments.first?.durationMs ?? 0
                ))
            }
            let initRef = try sealFile(
                at: rendition.initURL, name: "\(plan.id)/init.mp4", contentKey: contentKey
            )
            var renditionLeaves: [String] = [initRef.sha256]
            var segmentRows: [ChannelSegmentRef] = []
            for segment in rendition.segments {
                let ref = try sealFile(
                    at: segment.url, name: "\(plan.id)/\(segment.name)", contentKey: contentKey
                )
                segmentRows.append(ChannelSegmentRef(
                    name: ref.name, sha256: ref.sha256, bytes: ref.bytes,
                    durationMs: segment.durationMs
                ))
                renditionLeaves.append(ref.sha256)
                segmentBytes += ref.bytes
            }
            guard segmentRows.count <= ChannelLimits.maximumSegmentsPerVideo else {
                throw ChannelFailure.tooLarge("a rendition produced too many segments")
            }
            leaves.append(contentsOf: renditionLeaves)
            segmentCount += segmentRows.count
            playlistBytes += playlistData.count
            renditionRows.append(ChannelRendition(
                id: plan.id, width: plan.width, height: plan.height,
                bandwidth: plan.bandwidth, codecs: plan.codecs,
                playlist: "\(plan.id)/media.m3u8",
                playlistSha256: Digest.sha256Hex(playlistData),
                init: ChannelFileRef(name: initRef.name, sha256: initRef.sha256,
                                     bytes: initRef.bytes),
                segments: segmentRows
            ))
        }
        let prepared = PreparedPublish(
            renditionRows: renditionRows,
            merkleRoot: ChannelCrypto.merkleRoot(leaves: leaves),
            coverRef: coverRef, coverBytes: coverData.count,
            playlistBytes: playlistBytes, segmentCount: segmentCount,
            segmentBytes: segmentBytes, durationMs: output.durationMs,
            strategy: strategy, directRenditions: directRenditions,
            hasAudio: output.hasAudio
        )
        return (prepared, strategy)
    }

    private static func copyPlainData(_ data: Data, to destination: URL, label: String) throws {
        do {
            try data.write(to: destination, options: [.atomic])
        } catch {
            throw ChannelFailure.failed("direct channel staging could not copy the \(label)")
        }
    }

    private static func copyPlainFile(from source: URL, to destination: URL, label: String) throws {
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            throw ChannelFailure.failed("direct channel staging could not copy the \(label)")
        }
    }

    private func rollbackPublication(channelID: String, videoID: String, final: URL, at: Date) async {
        try? await store.update { state in
            state.videos.removeAll { $0.channel == channelID && $0.id == videoID }
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID, action: "publish",
                outcome: "rolled_back", subjectFingerprint: ""
            ))
        }
        try? FileManager.default.removeItem(at: final)
    }

    private func commit(
        output: PreparedPublish, channel: ChannelRecord, channelID: String,
        videoID: String, title: String, access: String, sourceName: String,
        at: Date, partial: URL, final: URL, moved: inout Bool
    ) async throws {
        let signingKey = try await store.signingKey(channelID)
        guard MeshCrypto.base64URL(signingKey.publicKey.rawRepresentation) == channel.publicKey else {
            throw ChannelFailure.refused("the channel key file no longer matches the ledger")
        }
        let contentKeyID = ChannelCrypto.contentKeyID(
            try await store.contentKey(channel: channelID, video: videoID)
        )
        var manifest = ChannelManifest(
            channel: channelID, video: videoID, title: title,
            createdAt: at.ppxISO8601, durationMs: output.durationMs,
            access: access, contentKeyId: contentKeyID, publisherKey: channel.publicKey,
            cover: output.coverRef, renditions: output.renditionRows,
            merkleRoot: output.merkleRoot, payout: channel.payout, signature: ""
        )
        manifest.signature = try MeshCrypto.sign(
            body: ChannelCrypto.manifestSigningBody(manifest), key: signingKey
        )
        let manifestData: Data
        do {
            manifestData = try NodeJSON.encoder().encode(manifest)
        } catch {
            throw ChannelFailure.failed("the manifest could not be encoded")
        }
        let manifestSha = Digest.sha256Hex(manifestData)
        do {
            try manifestData.write(to: partial.appendingPathComponent("manifest.json"),
                                   options: [.atomic])
        } catch {
            throw ChannelFailure.failed("the manifest could not be written")
        }
        let initBytes = output.renditionRows.reduce(0) { total, rendition in
            total + rendition.`init`.bytes
        }
        let totalBytes = output.segmentBytes + output.coverBytes
            + output.playlistBytes + initBytes
        let record = ChannelVideoRecord(
            id: videoID, channel: channelID, title: title, access: access,
            durationMs: output.durationMs, createdAt: at.ppxISO8601,
            manifestSha256: manifestSha, merkleRoot: output.merkleRoot,
            contentKeyId: contentKeyID, coverSha256: output.coverRef.sha256,
            segmentCount: output.segmentCount, totalBytes: totalBytes,
            sourceName: sourceName
        )
        do {
            try await store.update { state in
                guard !state.videos.contains(where: {
                    $0.channel == channelID && $0.id == videoID
                }) else {
                    throw ChannelFailure.conflict("a video with that id already exists")
                }
                guard state.videos.filter({ $0.channel == channelID }).count
                    < ChannelLimits.maximumVideosPerChannel else {
                    throw ChannelFailure.tooLarge("this channel already holds the maximum number of videos")
                }
                guard !FileManager.default.fileExists(atPath: final.path) else {
                    throw ChannelFailure.conflict("a video with that id already exists")
                }
                do {
                    try FileManager.default.moveItem(at: partial, to: final)
                } catch {
                    throw ChannelFailure.failed("the video directory could not be finalised")
                }
                moved = true
                state.videos.append(record)
                state.audit.append(ChannelAuditRow(
                    at: at.ppxISO8601, channel: channelID, action: "publish",
                    outcome: "ok", subjectFingerprint: channel.fingerprint
                ))
            }
        } catch {
            if moved {
                try? FileManager.default.moveItem(at: final, to: partial)
                moved = false
            }
            throw error
        }
    }

    private func sealFile(at url: URL, name: String, contentKey: Data) throws -> ChannelFileRef {
        let plain: Data
        do {
            plain = try Data(contentsOf: url)
        } catch {
            throw ChannelFailure.failed("a transcode output file could not be read")
        }
        let sealed = try ChannelCrypto.sealSegment(plain, contentKey: contentKey)
        do {
            try sealed.write(to: url, options: [.atomic])
        } catch {
            throw ChannelFailure.failed("a sealed segment could not be written")
        }
        return ChannelFileRef(name: name, sha256: Digest.sha256Hex(sealed), bytes: sealed.count)
    }

    // MARK: - Follower plane

    public func feed(channel channelID: String) async throws -> [ChannelUpdateFrame] {
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        let key = try await store.signingKey(channelID)
        guard MeshCrypto.base64URL(key.publicKey.rawRepresentation) == channel.publicKey else {
            throw ChannelFailure.refused("the channel key file no longer matches the ledger")
        }
        let videos = state.videos.filter { $0.channel == channelID }
            .sorted { $0.createdAt < $1.createdAt }
        return try videos.map { video in
            var frame = ChannelUpdateFrame(
                channel: channelID, video: video.id, title: video.title,
                durationMs: video.durationMs, access: video.access,
                coverSha256: video.coverSha256, manifestSha256: video.manifestSha256,
                publishedAt: video.createdAt, publisherKey: channel.publicKey, signature: ""
            )
            frame.signature = try MeshCrypto.sign(
                body: ChannelCrypto.updateSigningBody(frame), key: key
            )
            return frame
        }
    }

    public func coordination(channel channelID: String, video videoID: String) async throws -> ChannelCoordination {
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        guard state.videos.contains(where: { $0.channel == channelID && $0.id == videoID }) else {
            throw ChannelFailure.notFound("no such video")
        }
        let videoDirectory = await store.videoDirectory(channel: channelID, video: videoID)
        guard let data = try? Data(contentsOf: videoDirectory.appendingPathComponent("manifest.json")),
              let manifest = NodeJSON.decode(ChannelManifest.self, from: data) else {
            throw ChannelFailure.notFound("the video manifest is unavailable")
        }
        let at = now()
        let allowDirect = channel.allowPublicDirect ?? false
        var entries: [ChannelMirrorEntry] = []
        var seen = Set<String>()
        for announcement in state.announcements where
            announcement.channel == channelID && announcement.video == videoID {
            guard let expires = Date.ppxFromISO8601(announcement.expiresAt), expires > at,
                  seen.insert(announcement.mirror).inserted,
                  let picked = ChannelEndpointPolicy.selectEndpoint(
                      from: announcement.endpoints, allowPublicDirect: allowDirect
                  ) else { continue }
            entries.append(ChannelMirrorEntry(
                mirror: announcement.mirror, scope: "video",
                endpoint: picked.endpoint,
                segmentsDigest: announcement.segmentsDigest, lastSeen: announcement.issuedAt,
                transport: picked.transport
            ))
        }
        func rank(_ endpoint: String) -> Int {
            switch ChannelEndpointPolicy.classify(endpoint) {
            case .cabinLAN: return 0
            case .relay: return 1
            case .publicDirect: return 2
            case .refused: return 3
            }
        }
        entries.sort { left, right in
            let leftRank = rank(left.endpoint)
            let rightRank = rank(right.endpoint)
            if leftRank != rightRank { return leftRank < rightRank }
            return left.lastSeen > right.lastSeen
        }
        return ChannelCoordination(manifest: manifest, mirrors: entries,
                                   servedAt: at.ppxISO8601)
    }

    /// `popopx.channel.mirror.assist.v1`: mirror entries for one video, only
    /// for an active follower of the same channel presenting a valid access
    /// token. Other channels and every other subscriber record stay invisible.
    public func mirrorAssist(
        channel channelID: String, video videoID: String, token: String
    ) async throws -> ChannelMirrorAssist {
        let at = now()
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        guard !token.isEmpty,
              let accessKey = try? await store.accessKey(),
              let claims = ChannelCrypto.verifyAccessToken(token, accessKey: accessKey, now: at),
              claims.channel == channelID,
              let subscriber = state.subscribers.first(where: {
                  $0.channel == channelID
                      && $0.fingerprint == claims.subscriberFingerprint
                      && $0.publicKey == claims.subscriberKey
              }),
              subscriber.status == "active" else {
            throw ChannelFailure.refused(
                "mirror assistance is limited to active followers of this channel")
        }
        guard state.videos.contains(where: { $0.channel == channelID && $0.id == videoID }) else {
            throw ChannelFailure.notFound("no such video")
        }
        let coordination = try await coordination(channel: channelID, video: videoID)
        return ChannelMirrorAssist(
            channel: channelID, video: videoID, mirrors: coordination.mirrors,
            servedAt: coordination.servedAt
        )
    }

    public func segment(
        channel channelID: String,
        video videoID: String,
        name: String,
        rangeHeader: String?,
        token: String?
    ) async throws -> ChannelSegmentAsset {
        let at = now()
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        guard let video = state.videos.first(where: {
            $0.channel == channelID && $0.id == videoID
        }) else {
            throw ChannelFailure.notFound("no such video")
        }
        let videoDirectory = await store.videoDirectory(channel: channelID, video: videoID)
        guard let manifestData = try? Data(contentsOf: videoDirectory.appendingPathComponent("manifest.json")),
              let manifest = NodeJSON.decode(ChannelManifest.self, from: manifestData) else {
            throw ChannelFailure.notFound("the video manifest is unavailable")
        }
        let playlists = Set(manifest.renditions.map(\.playlist))
        let initials = Set(manifest.renditions.map { $0.`init`.name })
        let segments = Set(manifest.renditions.flatMap { $0.segments.map(\.name) })
        let isPlaylist = playlists.contains(name)
        guard isPlaylist || initials.contains(name) || segments.contains(name) else {
            throw ChannelFailure.notFound("the signed manifest does not list that file")
        }
        if !isPlaylist {
            guard let token, !token.isEmpty else {
                throw ChannelFailure.refused("a subscription token is required for media")
            }
            guard let accessKey = try? await store.accessKey(),
                  let claims = ChannelCrypto.verifyAccessToken(token, accessKey: accessKey, now: at),
                  claims.channel == channelID,
                  let subscriber = state.subscribers.first(where: {
                      $0.channel == channelID
                          && $0.fingerprint == claims.subscriberFingerprint
                          && $0.publicKey == claims.subscriberKey
                  }),
                  subscriber.status == "active" else {
                throw ChannelFailure.refused("the subscription token is not valid for this channel")
            }
            guard Self.mayAccess(video, subscriber: subscriber, at: at) else {
                throw ChannelFailure.refused("this video requires a current membership")
            }
        }
        let url: URL
        do {
            url = try await store.mediaFile(channel: channelID, video: videoID, name: name)
        } catch let failure as ChannelFailure {
            throw failure
        } catch {
            throw ChannelFailure.notFound("no media file with that name")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ChannelFailure.notFound("the media file is unavailable")
        }
        let contentType = isPlaylist ? "application/vnd.apple.mpegurl" : "video/mp4"
        if let rangeHeader, !rangeHeader.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let range = ChannelByteRange(header: rangeHeader, totalBytes: data.count) else {
                throw ChannelFailure.range("the Range header does not fit this file")
            }
            let slice = range.clampedSlice(of: data)
            guard !slice.data.isEmpty else {
                throw ChannelFailure.range("the Range header selects no bytes")
            }
            return ChannelSegmentAsset(
                data: slice.data, contentType: contentType, totalBytes: data.count,
                rangeLower: slice.lower, rangeUpper: slice.upper
            )
        }
        return ChannelSegmentAsset(data: data, contentType: contentType, totalBytes: data.count)
    }

    public func cover(channel channelID: String, video videoID: String) async throws -> ChannelSegmentAsset {
        let state = await store.current()
        _ = try Self.channel(channelID, in: state)
        guard let video = state.videos.first(where: {
            $0.channel == channelID && $0.id == videoID
        }) else {
            throw ChannelFailure.notFound("no such video")
        }
        let url = await store.videoDirectory(channel: channelID, video: videoID)
            .appendingPathComponent("cover.jpg")
        guard let data = try? Data(contentsOf: url) else {
            throw ChannelFailure.notFound("this video has no cover")
        }
        guard Digest.sha256Hex(data) == video.coverSha256 else {
            throw ChannelFailure.failed("the cover bytes do not match the ledger")
        }
        return ChannelSegmentAsset(data: data, contentType: "image/jpeg", totalBytes: data.count)
    }

    public func linkQR(link: String, pixelSize: Int = 512) async -> QRAsset? {
        guard let payload = ChannelCrypto.verifyLink(link) else { return nil }
        guard payload.publicKey.count <= 100 else { return nil }
        return OnboardingQRCode.render(uri: link, pixelSize: min(max(pixelSize, 128), 1024))
    }

    // MARK: - Receipts

    public func redeemReceipt(
        _ text: String,
        channel channelID: String,
        subscriberKey: String
    ) async throws -> ChannelReceiptOutcome {
        let at = now()
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        guard let subscriber = state.subscribers.first(where: {
            $0.channel == channelID && $0.publicKey == subscriberKey
        }) else {
            throw ChannelFailure.notFound("the receipt must name a subscriber of this channel")
        }
        guard subscriber.status != "revoked" else {
            throw ChannelFailure.refused("this subscriber was revoked")
        }
        let receipt = try ChannelCrypto.parseReceipt(text)
        guard receipt.channelID == channel.id else {
            throw ChannelFailure.refused("the receipt names a different channel")
        }
        guard let sku = ChannelReceiptSKU(rawValue: receipt.sku) else {
            throw ChannelFailure.invalid("the receipt SKU is not a channel subscription or a tip")
        }
        if let videoID = receipt.videoID {
            guard state.videos.contains(where: { $0.channel == channelID && $0.id == videoID }) else {
                throw ChannelFailure.notFound("the receipt names an unpublished video")
            }
        }
        _ = try ChannelCrypto.verifyReceiptSignature(
            receipt, pinnedIssuers: channel.receiptIssuers, now: at
        )
        guard !state.receipts.contains(where: {
            $0.nonce == receipt.nonce || $0.txId == receipt.txId
        }) else {
            throw ChannelFailure.refused("this receipt was already redeemed")
        }
        let signingKey = try await store.signingKey(channelID)
        guard MeshCrypto.base64URL(signingKey.publicKey.rawRepresentation) == channel.publicKey else {
            throw ChannelFailure.refused("the channel key file no longer matches the ledger")
        }
        var memberUntil: String?
        var issuedBadge: ChannelBadge?
        var earningKind = "membership"
        try await store.update { state in
            guard !state.receipts.contains(where: {
                $0.nonce == receipt.nonce || $0.txId == receipt.txId
            }) else {
                throw ChannelFailure.refused("this receipt was already redeemed")
            }
            guard let index = state.subscribers.firstIndex(where: {
                $0.channel == channelID && $0.publicKey == subscriberKey
            }) else { throw ChannelFailure.notFound("the subscriber vanished") }
            switch sku {
            case .subscription:
                // The receipt's expiry is what the issuer signed; stacking
                // never shortens an existing membership.
                let until = Date(timeIntervalSince1970: TimeInterval(receipt.expiresAtMs) / 1000)
                let current = state.subscribers[index].paidUntil
                    .flatMap(Date.ppxFromISO8601) ?? at
                let final = max(until, current)
                state.subscribers[index].paidUntil = final.ppxISO8601
                state.subscribers[index].status = "active"
                memberUntil = final.ppxISO8601
                earningKind = "membership"
            case .tip:
                earningKind = "tip"
            }
            state.receipts.append(ChannelReceiptRecord(
                channel: channelID, nonce: receipt.nonce, txId: receipt.txId,
                sku: receipt.sku, quantity: receipt.quantity,
                video: receipt.videoID, expiresAtMs: receipt.expiresAtMs,
                subjectFingerprint: subscriber.fingerprint, at: at.ppxISO8601
            ))
            state.earnings.append(ChannelEarningsRow(
                channel: channelID, kind: earningKind, sku: receipt.sku, sats: 0,
                quantity: receipt.quantity,
                txFingerprint: String(Digest.sha256Hex(receipt.txId).prefix(16)),
                subjectFingerprint: subscriber.fingerprint, at: at.ppxISO8601,
                note: earningKind == "tip"
                    ? "self-custody tip · btcpay v2"
                    : "receipt redemption · btcpay v2"
            ))
            let badge = try self.makeBadge(
                channel: channel, key: signingKey,
                kind: earningKind == "tip" ? "tip" : "member",
                subjectKey: subscriberKey, video: nil, at: at
            )
            issuedBadge = badge
            state.badges.append(badge)
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID, action: "redeem_receipt",
                outcome: earningKind, subjectFingerprint: subscriber.fingerprint
            ))
        }
        guard let updated = (await store.current()).subscribers.first(where: {
            $0.channel == channelID && $0.publicKey == subscriberKey
        }) else {
            throw ChannelFailure.failed("the subscriber record could not be read back")
        }
        // The access token is stateless: an already-issued token picks up the
        // extended term on the next check, so redemption hands out envelopes only.
        let envelopes = await sealedEnvelopes(for: channelID, subscriber: updated, at: at)
        if case .subscription = sku {
            await deliverKeyGrant(
                channelID: channelID, subscriberKey: subscriberKey,
                source: "receipt", reference: receipt.nonce, at: at
            )
        }
        return ChannelReceiptOutcome(
            ok: true, channel: channelID, kind: earningKind, sats: 0,
            memberUntil: memberUntil ?? updated.paidUntil, badge: issuedBadge,
            envelopes: envelopes,
            detail: "receipt verified against a pinned issuer; the node never held the funds"
        )
    }

    // MARK: - Compute tasks

    private func publishTask(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let videoID = request.video,
              let kindText = request.kind, let kind = ChannelTaskKind(rawValue: kindText),
              let reward = Self.cleanText(request.reward, limit: 60) else {
            throw ChannelFailure.invalid("publish_task needs channel, video, kind and reward")
        }
        let at = now()
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        guard channel.computeTipping == true else {
            throw ChannelFailure.refused(
                "compute tipping is switched off for this channel; turn it on before publishing tasks")
        }
        guard let video = state.videos.first(where: {
            $0.channel == channelID && $0.id == videoID
        }) else {
            throw ChannelFailure.notFound("no such video")
        }
        let videoDirectory = await store.videoDirectory(channel: channelID, video: video.id)
        guard let manifestData = try? Data(contentsOf: videoDirectory.appendingPathComponent("manifest.json")),
              let manifest = NodeJSON.decode(ChannelManifest.self, from: manifestData) else {
            throw ChannelFailure.notFound("the video manifest is unavailable")
        }
        var segmentName: String?
        var expectedSha: String?
        var expectedBytes: Int?
        var spec: ChannelRenditionSpec?
        switch kind {
        case .relaySegment:
            guard let raw = request.segment else {
                throw ChannelFailure.invalid("a relay task needs a segment name")
            }
            guard let found = manifest.renditions.flatMap(\.segments).first(where: {
                $0.name == raw || $0.name.hasSuffix("/" + raw)
            }) else {
                throw ChannelFailure.notFound("the manifest has no segment with that name")
            }
            segmentName = found.name
            expectedSha = found.sha256
            expectedBytes = found.bytes
        case .transcodeRendition:
            guard let width = request.width, let height = request.height,
                  let bandwidth = request.bandwidth,
                  width >= 16, height >= 16, width <= 4096, height <= 4096,
                  width % 2 == 0, height % 2 == 0,
                  bandwidth >= 100_000, bandwidth <= 20_000_000,
                  request.segment == nil else {
                throw ChannelFailure.invalid(
                    "a transcode task needs even width/height (16–4096) and a bandwidth"
                )
            }
            spec = ChannelRenditionSpec(
                id: "t\(height)p", width: width, height: height, bandwidth: bandwidth
            )
        case .subtitle:
            break
        }
        let rewardDays: Int
        if let raw = request.rewardDays {
            guard (0...365).contains(raw) else {
                throw ChannelFailure.invalid("rewardDays must be 0–365")
            }
            rewardDays = raw
        } else {
            rewardDays = 0
        }
        let deadline: String
        if let raw = request.deadline {
            guard let parsed = Date.ppxFromISO8601(raw), parsed > at else {
                throw ChannelFailure.invalid("the deadline must be a future ISO-8601 timestamp")
            }
            deadline = parsed.ppxISO8601
        } else {
            deadline = at.addingTimeInterval(48 * 60 * 60).ppxISO8601
        }
        let signingKey = try await store.signingKey(channelID)
        guard MeshCrypto.base64URL(signingKey.publicKey.rawRepresentation) == channel.publicKey else {
            throw ChannelFailure.refused("the channel key file no longer matches the ledger")
        }
        let taskID = "task-" + MeshCrypto.randomToken(6)
        var task = ChannelComputeTask(
            task: taskID, channel: channelID, kind: kind, video: videoID,
            segment: segmentName, rendition: spec,
            expectedSha256: expectedSha, expectedBytes: expectedBytes,
            reward: reward, rewardDays: rewardDays, deadline: deadline,
            issuedAt: at.ppxISO8601, coordinatorKey: channel.publicKey, signature: ""
        )
        task.signature = try MeshCrypto.sign(
            body: ChannelCrypto.taskSigningBody(task), key: signingKey
        )
        try await store.update { state in
            guard state.tasks.filter({ $0.channel == channelID && $0.status == "open" }).count < 256 else {
                throw ChannelFailure.tooLarge("this channel already has 256 open tasks")
            }
            state.tasks.append(task)
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID, action: "publish_task",
                outcome: kind.rawValue, subjectFingerprint: channel.fingerprint
            ))
        }
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: "compute task published and signed",
                                    channel: channelID, video: videoID,
                                    status: taskID)
    }

    public func submitProof(_ proof: ChannelProofRequest) async throws -> ChannelProofOutcome {
        let allowedSchemas = ["popopx.channel.proof.v1", "popopx.tips.compute.v1"]
        guard allowedSchemas.contains(proof.schema) else {
            throw ChannelFailure.invalid(
                "a proof must carry schema popopx.channel.proof.v1 or popopx.tips.compute.v1")
        }
        let at = now()
        let state = await store.current()
        guard let task = state.tasks.first(where: { $0.task == proof.task }) else {
            throw ChannelFailure.notFound("no such task")
        }
        guard task.channel == proof.channel else {
            throw ChannelFailure.refused("the proof is for a different channel")
        }
        guard let channel = state.channels.first(where: { $0.id == task.channel }) else {
            throw ChannelFailure.notFound("the task's channel no longer exists")
        }
        guard task.status == "open" else {
            throw ChannelFailure.conflict("the task is no longer open")
        }
        guard let deadline = Date.ppxFromISO8601(task.deadline), deadline > at else {
            throw ChannelFailure.refused("the task deadline has passed")
        }
        guard let subscriber = state.subscribers.first(where: {
            $0.channel == task.channel && $0.publicKey == proof.worker
        }), subscriber.status == "active" else {
            throw ChannelFailure.refused("the worker is not an active subscriber")
        }
        guard ChannelCrypto.verify(
            body: ChannelCrypto.proofSigningBody(proof),
            signature: proof.signature, publicKey: proof.worker
        ) else {
            throw ChannelFailure.refused("the proof signature does not verify")
        }
        guard let payload = proof.outputBase64.flatMap({ MeshCrypto.base64URLDecode($0) }) else {
            throw ChannelFailure.invalid("a compute proof must carry its output")
        }
        guard payload.count <= ChannelLimits.maximumTaskOutputBytes else {
            throw ChannelFailure.tooLarge("the proof output exceeds the task cap")
        }
        guard payload.count == proof.outputBytes else {
            throw ChannelFailure.refused("the claimed output size does not match the bytes")
        }
        guard Digest.sha256Hex(payload) == proof.outputSha256.lowercased() else {
            throw ChannelFailure.refused("the claimed output digest does not match the bytes")
        }
        var problem: String?
        switch task.kind {
        case .relaySegment:
            guard let expected = task.expectedSha256, let expectedBytes = task.expectedBytes else {
                problem = "the task has no expected segment digest"
                break
            }
            if Digest.matches(proof.outputSha256.lowercased(), expected.lowercased()) == false {
                problem = "the relayed bytes are not the promised ciphertext segment"
            } else if proof.outputBytes != expectedBytes {
                problem = "the relayed segment has the wrong length"
            }
        case .transcodeRendition:
            guard let spec = task.rendition,
                  let video = state.videos.first(where: {
                      $0.channel == task.channel && $0.id == task.video
                  }) else {
                throw ChannelFailure.notFound("the task's video no longer exists")
            }
            try? FileManager.default.createDirectory(
                at: verifyWorkspace, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            problem = await ChannelMediaVerifier.renditionProblem(
                data: payload, spec: spec,
                expectedDurationMs: video.durationMs, workspace: verifyWorkspace
            )
        case .subtitle:
            guard let video = state.videos.first(where: {
                $0.channel == task.channel && $0.id == task.video
            }) else {
                throw ChannelFailure.notFound("the task's video no longer exists")
            }
            problem = ChannelCrypto.subtitleProblem(payload, durationMs: video.durationMs)
        }
        let signingKey = try await store.signingKey(task.channel)
        guard MeshCrypto.base64URL(signingKey.publicKey.rawRepresentation) == channel.publicKey else {
            throw ChannelFailure.refused("the channel key file no longer matches the ledger")
        }
        if let problem {
            try await store.update { state in
                guard let index = state.tasks.firstIndex(where: { $0.task == task.task }) else {
                    throw ChannelFailure.notFound("no such task")
                }
                state.tasks[index].status = "rejected"
                state.tasks[index].worker = proof.worker
                state.tasks[index].submittedAt = at.ppxISO8601
                state.tasks[index].outputSha256 = proof.outputSha256
                state.tasks[index].outputBytes = proof.outputBytes
                state.tasks[index].rejection = problem
                state.audit.append(ChannelAuditRow(
                    at: at.ppxISO8601, channel: task.channel, action: "verify_task",
                    outcome: "rejected", subjectFingerprint: subscriber.fingerprint
                ))
            }
            return ChannelProofOutcome(ok: false, task: task.task, status: "rejected",
                                       detail: problem)
        }
        var issuedBadge: ChannelBadge?
        try await store.update { state in
            guard let index = state.tasks.firstIndex(where: { $0.task == task.task }) else {
                throw ChannelFailure.notFound("no such task")
            }
            state.tasks[index].status = "verified"
            state.tasks[index].worker = proof.worker
            state.tasks[index].claimedAt = state.tasks[index].claimedAt ?? at.ppxISO8601
            state.tasks[index].submittedAt = at.ppxISO8601
            state.tasks[index].verifiedAt = at.ppxISO8601
            state.tasks[index].outputSha256 = proof.outputSha256
            state.tasks[index].outputBytes = proof.outputBytes
            if task.rewardDays > 0,
               let subscriberIndex = state.subscribers.firstIndex(where: {
                   $0.channel == task.channel && $0.publicKey == proof.worker
               }) {
                let start = max(at, state.subscribers[subscriberIndex].paidUntil
                    .flatMap(Date.ppxFromISO8601) ?? at)
                state.subscribers[subscriberIndex].paidUntil = start
                    .addingTimeInterval(Double(task.rewardDays) * 24 * 60 * 60)
                    .ppxISO8601
            }
            let badge = try self.makeBadge(
                channel: channel, key: signingKey, kind: "compute",
                subjectKey: proof.worker, video: task.video, at: at
            )
            issuedBadge = badge
            state.badges.append(badge)
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: task.channel, action: "verify_task",
                outcome: "verified", subjectFingerprint: subscriber.fingerprint
            ))
        }
        if task.kind == .relaySegment, let relayCache {
            try? await relayCache.store(key: Digest.sha256Hex(payload), data: payload)
        }
        if task.rewardDays > 0 {
            await deliverKeyGrant(
                channelID: task.channel, subscriberKey: proof.worker,
                source: "compute", reference: task.task, at: at
            )
        }
        return ChannelProofOutcome(
            ok: true, task: task.task, status: "verified", badge: issuedBadge,
            rewardDays: task.rewardDays,
            detail: "proof verified; a thanks badge was signed and viewing time credited"
        )
    }

    // MARK: - Mirrors

    private func trustMirror(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let publicKey = request.publicKey,
              let data = MeshCrypto.base64URLDecode(publicKey), data.count == 32,
              (try? Curve25519.Signing.PublicKey(rawRepresentation: data)) != nil else {
            throw ChannelFailure.invalid("a mirror key is an Ed25519 public key")
        }
        let fingerprint = MeshCrypto.fingerprint(publicKeyBase64URL: publicKey)
        let displayName = Self.cleanText(request.displayName, limit: 60) ?? fingerprint
        let at = now()
        try await store.update { state in
            guard !state.mirrors.contains(where: { $0.publicKey == publicKey }) else { return }
            guard state.mirrors.count < 32 else {
                throw ChannelFailure.tooLarge("at most 32 trusted mirrors")
            }
            state.mirrors.append(ChannelMirrorRecord(
                node: fingerprint, publicKey: publicKey, displayName: displayName,
                addedAt: at.ppxISO8601
            ))
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: "", action: "trust_mirror",
                outcome: "ok", subjectFingerprint: fingerprint
            ))
        }
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: "mirror key pinned; announcements must verify against it",
                                    subject: fingerprint)
    }

    private func ingestMirrorAnnouncement(_ request: ChannelControlRequest) async throws -> ChannelControlReport {
        guard let channelID = request.channel, let videoID = request.video,
              let publicKey = request.publicKey, let endpoints = request.endpoints,
              let segmentsDigest = request.segmentsDigest,
              let expiresAt = request.expiresAt, let issuedAt = request.issuedAt,
              let signature = request.signature else {
            throw ChannelFailure.invalid("announce_mirror needs channel, video, publicKey, endpoints, digests and signature")
        }
        guard (1...8).contains(endpoints.count),
              endpoints.allSatisfy(Self.validEndpoint) else {
            throw ChannelFailure.invalid("a mirror announcement lists 1–8 http(s) endpoints")
        }
        for endpoint in endpoints {
            if let host = ChannelEndpointPolicy.host(of: endpoint),
               ChannelEndpointPolicy.isPublicLiteralIP(host: host) {
                throw ChannelFailure.refused(
                    "a mirror announcement must not publish a public literal IP address")
            }
        }
        let at = now()
        let announcement = ChannelMirrorAnnouncement(
            mirror: MeshCrypto.fingerprint(publicKeyBase64URL: publicKey),
            channel: channelID, video: videoID, segmentsDigest: segmentsDigest,
            endpointsDigest: Digest.sha256Hex(Data(endpoints.joined(separator: ",").utf8)),
            endpoints: endpoints, issuedAt: issuedAt, expiresAt: expiresAt,
            publicKey: publicKey, signature: signature
        )
        guard let expires = Date.ppxFromISO8601(expiresAt), let issued = Date.ppxFromISO8601(issuedAt),
              expires > at, expires <= at.addingTimeInterval(24 * 60 * 60),
              abs(issued.timeIntervalSince(at)) <= ChannelLimits.announcementLifetimeSeconds else {
            throw ChannelFailure.refused("the announcement is outside its freshness window")
        }
        guard ChannelCrypto.verify(
            body: ChannelCrypto.mirrorSigningBody(announcement),
            signature: signature, publicKey: publicKey
        ) else {
            throw ChannelFailure.refused("the mirror announcement signature does not verify")
        }
        let state = await store.current()
        let channel = try Self.channel(channelID, in: state)
        guard state.mirrors.contains(where: { $0.publicKey == publicKey })
                || channel.publicKey == publicKey else {
            throw ChannelFailure.refused("the mirror key is not pinned for this node")
        }
        guard state.videos.contains(where: { $0.channel == channelID && $0.id == videoID }) else {
            throw ChannelFailure.notFound("no such video")
        }
        let videoDirectory = await store.videoDirectory(channel: channelID, video: videoID)
        guard let manifestData = try? Data(contentsOf: videoDirectory.appendingPathComponent("manifest.json")),
              let manifest = NodeJSON.decode(ChannelManifest.self, from: manifestData) else {
            throw ChannelFailure.notFound("the video manifest is unavailable")
        }
        guard Digest.matches(segmentsDigest.lowercased(), manifest.merkleRoot.lowercased()) else {
            throw ChannelFailure.refused("the announcement claims a different segment set")
        }
        try await store.update { state in
            state.announcements.removeAll {
                $0.mirror == announcement.mirror && $0.video == videoID
                    && $0.channel == channelID
            }
            state.announcements.append(announcement)
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: channelID, action: "announce_mirror",
                outcome: "ok", subjectFingerprint: announcement.mirror
            ))
        }
        return ChannelControlReport(ok: true, verb: request.verb,
                                    detail: "mirror announcement verified and recorded",
                                    channel: channelID, video: videoID,
                                    subject: announcement.mirror)
    }

    // MARK: - BTCPay (zero-server payouts)

    /// One owner action from the console's 收款设置 panel. The API key never
    /// appears in a report, an audit row or an error; only its Keychain
    /// reference (a name, not a secret) is stored in the ledger.
    public func btcpay(_ request: ChannelBTCPayRequest) async throws -> ChannelBTCPayOutcome {
        switch request.action {
        case "bind":
            return try await bindBTCPay(request)
        case "replace_wallet":
            return try await replaceBTCPayWallet(request)
        case "unbind":
            return try await unbindBTCPay(request)
        case "preview":
            return try await previewBTCPayAddresses(request)
        case "invoices":
            return try await syncBTCPayInvoices(channel: request.channel, action: request.action)
        case "test_invoice":
            return try await createTestInvoice(request)
        default:
            throw ChannelFailure.invalid(
                "unknown BTCPay action: \(request.action) (bind, replace_wallet, unbind, preview, invoices, test_invoice)")
        }
    }

    /// Polls the bound store and fulfils whatever settled since last time.
    /// Returns the merged invoice rows; safe to call on a timer.
    public func syncInvoices(channel channelID: String) async throws -> ChannelBTCPayOutcome {
        try await syncBTCPayInvoices(channel: channelID, action: "sync")
    }

    /// A money receipt arriving over a POPOPX E2E session. The subscriber's
    /// Ed25519 signature proves the frame came from the follower; the receipt
    /// inside is then verified exactly like a console-submitted one.
    public func redeemTipsFrame(_ frame: ChannelTipsReceiptFrame) async throws -> ChannelReceiptOutcome {
        guard frame.schema == "popopx.tips.receipt.v1" else {
            throw ChannelFailure.invalid("the tips frame schema is not popopx.tips.receipt.v1")
        }
        let at = now()
        let state = await store.current()
        _ = try Self.channel(frame.channel, in: state)
        guard state.subscribers.contains(where: {
            $0.channel == frame.channel && $0.publicKey == frame.subscriber
        }) else {
            throw ChannelFailure.notFound("the tips frame must name a subscriber of this channel")
        }
        guard let sentAt = Date.ppxFromISO8601(frame.at),
              abs(sentAt.timeIntervalSince(at)) <= ChannelLimits.announcementLifetimeSeconds else {
            throw ChannelFailure.refused("the tips frame is outside its freshness window")
        }
        guard ChannelCrypto.verify(
            body: ChannelCrypto.tipsReceiptSigningBody(frame),
            signature: frame.signature, publicKey: frame.subscriber
        ) else {
            throw ChannelFailure.refused("the tips frame signature does not verify")
        }
        return try await redeemReceipt(
            frame.receipt, channel: frame.channel, subscriberKey: frame.subscriber)
    }

    private func bindBTCPay(_ request: ChannelBTCPayRequest) async throws -> ChannelBTCPayOutcome {
        let client = try greenfieldClient()
        guard let secrets else {
            throw ChannelFailure.unavailable(
                "this build has no Keychain seam, so it cannot hold a store API key")
        }
        guard let raw = request.derivationScheme else {
            throw ChannelFailure.invalid("bind needs the wallet's watch-only zpub/xpub")
        }
        let wallet = try ChannelCrypto.validateWalletScheme(raw)
        let server = try ChannelCrypto.normalisedBTCPayServer(request.server ?? btcpayServer)
        let state = await store.current()
        _ = try Self.channel(request.channel, in: state)
        guard !state.btcpayBindings.contains(where: { $0.channel == request.channel }) else {
            throw ChannelFailure.conflict(
                "this channel is already bound to a store; use replace_wallet to swap the wallet")
        }
        let provisioned = try await client.provision(
            server: server, storeName: "POPOPX \(request.channel)", walletScheme: raw
        )
        let reference = HubSecrets.reference("channels", request.channel, "btcpay-key")
        guard HubSecrets.isSafeReference(reference),
              secrets.store(provisioned.apiKey, for: reference) else {
            throw ChannelFailure.failed(
                "the store was created but its API key could not be stored; binding aborted")
        }
        let at = now()
        let binding = ChannelBTCPayBinding(
            channel: request.channel, server: server,
            storeID: provisioned.storeID, storeName: provisioned.storeName,
            walletKind: wallet.kind, walletFingerprint: wallet.fingerprint,
            apiKeyReference: reference, secretsPersistent: secrets.isPersistent,
            addedAt: at.ppxISO8601, updatedAt: at.ppxISO8601
        )
        try await store.update { state in
            guard !state.btcpayBindings.contains(where: { $0.channel == request.channel }) else {
                throw ChannelFailure.conflict(
                    "this channel is already bound to a store; use replace_wallet to swap the wallet")
            }
            state.btcpayBindings.append(binding)
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: request.channel,
                action: "btcpay_bind", outcome: wallet.kind
            ))
        }
        return ChannelBTCPayOutcome(
            ok: true, action: request.action,
            detail: secrets.isPersistent
                ? "isolated store created; the watch-only wallet is bound and the API key lives in the Keychain"
                : "isolated store created; the API key lives in memory only — it leaves with this run",
            binding: ChannelBTCPayCard(binding: binding, invoices: [])
        )
    }

    private func replaceBTCPayWallet(_ request: ChannelBTCPayRequest) async throws -> ChannelBTCPayOutcome {
        let client = try greenfieldClient()
        guard let raw = request.derivationScheme else {
            throw ChannelFailure.invalid("replace_wallet needs the new watch-only zpub/xpub")
        }
        let wallet = try ChannelCrypto.validateWalletScheme(raw)
        let state = await store.current()
        guard let binding = state.btcpayBindings.first(where: { $0.channel == request.channel }) else {
            throw ChannelFailure.notFound("this channel has no BTCPay binding to update")
        }
        let apiKey = try self.apiKey(for: binding)
        try await client.replaceWallet(
            server: binding.server, storeID: binding.storeID,
            apiKey: apiKey, walletScheme: raw
        )
        let at = now()
        try await store.update { state in
            guard let index = state.btcpayBindings.firstIndex(where: {
                $0.channel == request.channel
            }) else { throw ChannelFailure.notFound("this channel has no BTCPay binding to update") }
            state.btcpayBindings[index].walletKind = wallet.kind
            state.btcpayBindings[index].walletFingerprint = wallet.fingerprint
            state.btcpayBindings[index].updatedAt = at.ppxISO8601
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: request.channel,
                action: "btcpay_replace_wallet", outcome: wallet.kind
            ))
        }
        let updated = await store.current().btcpayBindings.first { $0.channel == request.channel }
        return ChannelBTCPayOutcome(
            ok: true, action: request.action,
            detail: "the store now derives from the new watch-only wallet; past invoices stay in the ledger",
            binding: updated.map {
                ChannelBTCPayCard(
                    binding: $0,
                    invoices: Array(state.btcpayInvoices.filter { row in row.channel == request.channel }
                        .suffix(50).reversed()))
            }
        )
    }

    private func unbindBTCPay(_ request: ChannelBTCPayRequest) async throws -> ChannelBTCPayOutcome {
        let state = await store.current()
        guard let binding = state.btcpayBindings.first(where: { $0.channel == request.channel }) else {
            throw ChannelFailure.notFound("this channel has no BTCPay binding")
        }
        if let secrets, HubSecrets.isSafeReference(binding.apiKeyReference) {
            secrets.delete(reference: binding.apiKeyReference)
        }
        let at = now()
        try await store.update { state in
            state.btcpayBindings.removeAll { $0.channel == request.channel }
            state.btcpayInvoices.removeAll { $0.channel == request.channel }
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: request.channel,
                action: "btcpay_unbind", outcome: "ok"
            ))
        }
        return ChannelBTCPayOutcome(
            ok: true, action: request.action,
            detail: "binding removed; the API key is gone from the Keychain and the store itself is untouched"
        )
    }

    private func previewBTCPayAddresses(_ request: ChannelBTCPayRequest) async throws -> ChannelBTCPayOutcome {
        let client = try greenfieldClient()
        let state = await store.current()
        guard let binding = state.btcpayBindings.first(where: { $0.channel == request.channel }) else {
            throw ChannelFailure.notFound("this channel has no BTCPay binding")
        }
        let apiKey = try self.apiKey(for: binding)
        var previews: [ChannelBTCPayAddressPreview] = []
        for _ in 0..<ChannelLimits.btcpayAddressPreviewCount {
            let address = try await client.previewAddress(
                server: binding.server, storeID: binding.storeID, apiKey: apiKey)
            previews.append(ChannelBTCPayAddressPreview(
                address: address,
                qrPNGBase64: OnboardingQRCode.render(uri: "bitcoin:\(address)")?
                    .png.base64EncodedString()
            ))
        }
        return ChannelBTCPayOutcome(
            ok: true, action: request.action,
            detail: "the next \(previews.count) addresses this store will hand out; compare address 1 with the wallet's first receive address",
            binding: nil, addresses: previews
        )
    }

    private func createTestInvoice(_ request: ChannelBTCPayRequest) async throws -> ChannelBTCPayOutcome {
        let client = try greenfieldClient()
        let sats = request.amountSats ?? ChannelLimits.btcpayDefaultTestInvoiceSats
        guard (1...10_000_000).contains(sats) else {
            throw ChannelFailure.invalid("a test invoice is 1–10 000 000 sats")
        }
        let state = await store.current()
        guard let binding = state.btcpayBindings.first(where: { $0.channel == request.channel }) else {
            throw ChannelFailure.notFound("this channel has no BTCPay binding")
        }
        let apiKey = try self.apiKey(for: binding)
        let invoice = try await client.createInvoice(
            server: binding.server, storeID: binding.storeID, apiKey: apiKey,
            amountSats: sats, metadata: [
                "ppxChannel": request.channel,
                "ppxSku": ChannelReceiptSKU.tipRawValue,
                "ppxQuantity": "1",
                "ppxTest": "1"
            ]
        )
        let at = now()
        let row = Self.invoiceRow(invoice, channel: request.channel)
        try await store.update { state in
            state.btcpayInvoices.append(ChannelBTCPayInvoiceRow(
                channel: row.channel, invoiceID: row.invoiceID, status: row.status,
                amountSats: row.amountSats, currency: row.currency, kind: "test",
                sku: row.sku, quantity: row.quantity,
                subscriberFingerprint: nil, checkoutLink: row.checkoutLink,
                createdTime: row.createdTime, settledTime: row.settledTime,
                processedAt: nil,
                note: "dry-run test invoice; settlement is never fulfilled"
            ))
            state.audit.append(ChannelAuditRow(
                at: at.ppxISO8601, channel: request.channel,
                action: "btcpay_test_invoice", outcome: "\(sats) sats"
            ))
        }
        return ChannelBTCPayOutcome(
            ok: true, action: request.action,
            detail: "scan and pay \(sats) sats to close the loop; a test settlement is recorded but never unlocks anything",
            binding: nil,
            invoice: ChannelBTCPayInvoicePreview(
                invoiceID: invoice.id, checkoutLink: invoice.checkoutLink ?? "",
                qrPNGBase64: invoice.checkoutLink.flatMap {
                    OnboardingQRCode.render(uri: $0)?.png.base64EncodedString()
                }
            )
        )
    }

    private func syncBTCPayInvoices(
        channel channelID: String, action: String
    ) async throws -> ChannelBTCPayOutcome {
        let client = try greenfieldClient()
        let state = await store.current()
        guard let binding = state.btcpayBindings.first(where: { $0.channel == channelID }) else {
            throw ChannelFailure.notFound("this channel has no BTCPay binding")
        }
        guard let channel = state.channels.first(where: { $0.id == channelID }) else {
            throw ChannelFailure.notFound("no channel named \(channelID)")
        }
        let apiKey = try self.apiKey(for: binding)
        let invoices = try await client.listInvoices(
            server: binding.server, storeID: binding.storeID, apiKey: apiKey, take: 50)
        let at = now()
        let signingKey = try await store.signingKey(channelID)
        guard MeshCrypto.base64URL(signingKey.publicKey.rawRepresentation) == channel.publicKey else {
            throw ChannelFailure.refused("the channel key file no longer matches the ledger")
        }
        var grants: [(subscriber: String, reference: String)] = []
        var failures = 0
        try await store.update { state in
            for invoice in invoices {
                let fresh = Self.invoiceRow(invoice, channel: channelID)
                if let index = state.btcpayInvoices.firstIndex(where: {
                    $0.channel == channelID && $0.invoiceID == invoice.id
                }) {
                    var row = state.btcpayInvoices[index]
                    row.status = fresh.status
                    row.amountSats = fresh.amountSats
                    row.settledTime = fresh.settledTime ?? row.settledTime
                    row.checkoutLink = fresh.checkoutLink ?? row.checkoutLink
                    state.btcpayInvoices[index] = row
                } else {
                    state.btcpayInvoices.append(fresh)
                }
                guard invoice.status.lowercased() == "settled" else { continue }
                guard let index = state.btcpayInvoices.firstIndex(where: {
                    $0.channel == channelID && $0.invoiceID == invoice.id
                }) else { continue }
                guard state.btcpayInvoices[index].processedAt == nil else { continue }
                let metadata = invoice.metadata
                if metadata["ppxTest"] == "1" {
                    state.btcpayInvoices[index].processedAt = at.ppxISO8601
                    state.btcpayInvoices[index].note = "test invoice settled; fulfillment skipped"
                    continue
                }
                guard let sku = ChannelReceiptSKU(rawValue: metadata["ppxSku"] ?? "") else {
                    state.btcpayInvoices[index].processedAt = at.ppxISO8601
                    state.btcpayInvoices[index].note = "settled with an unknown SKU; nothing granted"
                    failures += 1
                    continue
                }
                let subscriberKey = metadata["ppxSubscriber"] ?? ""
                guard let subscriberIndex = state.subscribers.firstIndex(where: {
                    $0.channel == channelID && $0.publicKey == subscriberKey
                }) else {
                    state.btcpayInvoices[index].processedAt = at.ppxISO8601
                    state.btcpayInvoices[index].note =
                        "settled but the invoice names no subscriber of this channel; nothing granted"
                    failures += 1
                    continue
                }
                guard state.subscribers[subscriberIndex].status != "revoked" else {
                    state.btcpayInvoices[index].processedAt = at.ppxISO8601
                    state.btcpayInvoices[index].note = "settled for a revoked subscriber; nothing granted"
                    failures += 1
                    continue
                }
                let subscriber = state.subscribers[subscriberIndex]
                let txFingerprint = String(Digest.sha256Hex(invoice.id).prefix(16))
                switch sku {
                case .subscription(let plan):
                    let quantity = max(1, metadata["ppxQuantity"].flatMap(Int.init) ?? 1)
                    let base = invoice.settledTime.flatMap(Date.ppxFromISO8601) ?? at
                    let current = state.subscribers[subscriberIndex].paidUntil
                        .flatMap(Date.ppxFromISO8601) ?? base
                    let until = max(current, base.addingTimeInterval(
                        Double(plan.days * quantity) * 24 * 60 * 60))
                    state.subscribers[subscriberIndex].paidUntil = until.ppxISO8601
                    state.subscribers[subscriberIndex].status = "active"
                    state.earnings.append(ChannelEarningsRow(
                        channel: channelID, kind: "membership", sku: sku.rawValue,
                        sats: invoice.amountSats, quantity: quantity,
                        txFingerprint: txFingerprint,
                        subjectFingerprint: subscriber.fingerprint, at: at.ppxISO8601,
                        note: "btcpay invoice settlement · watch-only store"
                    ))
                    let badge = try self.makeBadge(
                        channel: channel, key: signingKey, kind: "member",
                        subjectKey: subscriberKey, video: nil, at: at
                    )
                    state.badges.append(badge)
                    grants.append((subscriberKey, invoice.id))
                case .tip:
                    state.earnings.append(ChannelEarningsRow(
                        channel: channelID, kind: "tip", sku: sku.rawValue,
                        sats: invoice.amountSats, quantity: 1,
                        txFingerprint: txFingerprint,
                        subjectFingerprint: subscriber.fingerprint, at: at.ppxISO8601,
                        note: "btcpay invoice tip · watch-only store"
                    ))
                    let badge = try self.makeBadge(
                        channel: channel, key: signingKey, kind: "tip",
                        subjectKey: subscriberKey, video: nil, at: at
                    )
                    state.badges.append(badge)
                }
                state.btcpayInvoices[index].processedAt = at.ppxISO8601
                state.btcpayInvoices[index].note = "settled and credited locally; the node never held the funds"
                state.audit.append(ChannelAuditRow(
                    at: at.ppxISO8601, channel: channelID,
                    action: "invoice_settled", outcome: sku.rawValue,
                    subjectFingerprint: subscriber.fingerprint
                ))
            }
            if let bindingIndex = state.btcpayBindings.firstIndex(where: {
                $0.channel == channelID
            }) {
                state.btcpayBindings[bindingIndex].lastSyncedAt = at.ppxISO8601
                state.btcpayBindings[bindingIndex].lastSyncDetail = failures == 0
                    ? "\(invoices.count) invoices read"
                    : "\(invoices.count) invoices read, \(failures) settled but not granted"
            }
        }
        for grant in grants {
            await deliverKeyGrant(
                channelID: channelID, subscriberKey: grant.subscriber,
                source: "invoice", reference: grant.reference, at: at
            )
        }
        let updated = await store.current()
        let rows = Array(updated.btcpayInvoices
            .filter { $0.channel == channelID }.suffix(50).reversed())
        let card = updated.btcpayBindings.first { $0.channel == channelID }.map {
            ChannelBTCPayCard(binding: $0, invoices: rows)
        }
        return ChannelBTCPayOutcome(
            ok: true, action: action,
            detail: grants.isEmpty
                ? "no new settled membership invoices"
                : "\(grants.count) settled invoice(s): credited locally and the content keys were queued to their followers",
            binding: card, invoices: rows, autoUnlocked: grants.count
        )
    }

    private func greenfieldClient() throws -> ChannelGreenfieldClient {
        guard let transport else {
            throw ChannelFailure.unavailable(
                "this build has no network seam, so it cannot talk to BTCPay")
        }
        return ChannelGreenfieldClient(transport: transport)
    }

    private func apiKey(for binding: ChannelBTCPayBinding) throws -> String {
        guard let secrets else {
            throw ChannelFailure.unavailable(
                "this build has no Keychain seam, so the store API key cannot be read")
        }
        guard HubSecrets.isSafeReference(binding.apiKeyReference),
              let key = secrets.secret(for: binding.apiKeyReference), !key.isEmpty else {
            throw ChannelFailure.unavailable(
                "the BTCPay API key is not in the Keychain; re-bind the store")
        }
        return key
    }

    /// Signs a key grant with the channel key and hands it to the sink. Never
    /// throws: fulfilment already happened in the ledger, and a carrier that is
    /// down is retried by the next tip or poll.
    private func deliverKeyGrant(
        channelID: String, subscriberKey: String,
        source: String, reference: String, at: Date
    ) async {
        guard let sink else { return }
        let state = await store.current()
        guard let channel = state.channels.first(where: { $0.id == channelID }),
              let subscriber = state.subscribers.first(where: {
                  $0.channel == channelID && $0.publicKey == subscriberKey
              }) else { return }
        let envelopes = await sealedEnvelopes(for: channelID, subscriber: subscriber, at: at)
        guard !envelopes.isEmpty else { return }
        guard let key = try? await store.signingKey(channelID),
              MeshCrypto.base64URL(key.publicKey.rawRepresentation) == channel.publicKey else {
            return
        }
        var grant = ChannelKeyGrant(
            channel: channelID, subscriber: subscriberKey,
            memberUntil: subscriber.paidUntil ?? at.ppxISO8601,
            envelopes: envelopes, source: source, reference: reference,
            issuedAt: at.ppxISO8601, publisherKey: channel.publicKey, signature: ""
        )
        guard let signature = try? MeshCrypto.sign(
            body: ChannelCrypto.keyGrantSigningBody(grant), key: key
        ) else { return }
        grant.signature = signature
        await sink.deliverChannelKeyGrant(grant)
    }

    static func invoiceRow(
        _ invoice: ChannelGreenfieldInvoice, channel: String
    ) -> ChannelBTCPayInvoiceRow {
        let metadata = invoice.metadata
        let sku = metadata["ppxSku"] ?? ""
        let kind: String
        if metadata["ppxTest"] == "1" {
            kind = "test"
        } else if let sku = ChannelReceiptSKU(rawValue: sku) {
            switch sku {
            case .subscription: kind = "membership"
            case .tip: kind = "tip"
            }
        } else {
            kind = "unknown"
        }
        let subscriberFingerprint = (metadata["ppxSubscriber"]?.isEmpty == false)
            ? MeshCrypto.fingerprint(publicKeyBase64URL: metadata["ppxSubscriber"] ?? "")
            : nil
        return ChannelBTCPayInvoiceRow(
            channel: channel, invoiceID: invoice.id, status: invoice.status,
            amountSats: invoice.amountSats, currency: invoice.currency,
            kind: kind, sku: sku,
            quantity: max(1, metadata["ppxQuantity"].flatMap(Int.init) ?? 1),
            subscriberFingerprint: subscriberFingerprint,
            checkoutLink: invoice.checkoutLink,
            createdTime: invoice.createdTime, settledTime: invoice.settledTime,
            processedAt: nil, note: ""
        )
    }

    // MARK: - Helpers

    private func mintToken(
        channel channelID: String,
        subscriber: ChannelSubscriberRecord,
        at: Date
    ) async throws -> String {
        let accessKey = try await store.accessKey()
        return ChannelCrypto.mintAccessToken(
            accessKey: accessKey, channel: channelID, subscriber: subscriber, now: at
        ).token
    }

    private func sealedEnvelopes(
        for channelID: String,
        subscriber: ChannelSubscriberRecord,
        at: Date
    ) async -> [ChannelKeyEnvelope] {
        let state = await store.current()
        var result: [ChannelKeyEnvelope] = []
        for video in state.videos where video.channel == channelID {
            guard Self.mayAccess(video, subscriber: subscriber, at: at) else { continue }
            guard let key = await store.contentKeyIfPresent(channel: channelID, video: video.id) else {
                continue
            }
            if let envelope = try? ChannelCrypto.sealContentKey(
                key, channel: channelID, video: video.id,
                subscriberSealingKeyBase64URL: subscriber.sealingKey
            ) {
                result.append(envelope)
            }
        }
        return result
    }

    private func makeBadge(
        channel: ChannelRecord,
        key: Curve25519.Signing.PrivateKey,
        kind: String,
        subjectKey: String,
        video: String?,
        at: Date
    ) throws -> ChannelBadge {
        var badge = ChannelBadge(
            channel: channel.id, kind: kind, subject: subjectKey,
            subjectFingerprint: MeshCrypto.fingerprint(publicKeyBase64URL: subjectKey),
            video: video, issuedAt: at.ppxISO8601, nonce: MeshCrypto.randomToken(12),
            signature: ""
        )
        badge.signature = try MeshCrypto.sign(
            body: ChannelCrypto.badgeSigningBody(badge), key: key
        )
        return badge
    }

    private static func channel(_ id: String, in state: ChannelLedgerState) throws -> ChannelRecord {
        guard let channel = state.channels.first(where: { $0.id == id }) else {
            throw ChannelFailure.notFound("no channel named \(id)")
        }
        return channel
    }

    private static func mayAccess(
        _ video: ChannelVideoRecord,
        subscriber: ChannelSubscriberRecord,
        at: Date
    ) -> Bool {
        guard subscriber.status == "active" else { return false }
        if video.access == ChannelAccess.free.rawValue { return true }
        return subscriber.isMember(at: at)
    }

    private static func accessValue(_ raw: String?) throws -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ChannelAccess.free.rawValue
        }
        guard let access = ChannelAccess(rawValue: raw.lowercased()) else {
            throw ChannelFailure.invalid("access must be free or members")
        }
        return access.rawValue
    }

    private static func cleanText(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }

    private static func videoID(_ requested: String?, title: String) throws -> String {
        let candidate = (requested ?? title).trimmingCharacters(in: .whitespacesAndNewlines)
        if ChannelSlug.isValid(candidate) { return candidate }
        var slug = ""
        for character in candidate.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                slug.append(character)
            } else if character == "-" || character == " " || character == "_" {
                slug.append("-")
            }
        }
        while slug.contains("--") {
            slug = slug.replacingOccurrences(of: "--", with: "-")
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.count > 40 { slug = String(slug.prefix(40)) }
        guard ChannelSlug.isValid(slug) else {
            throw ChannelFailure.invalid("the video id must be a lowercase slug of 3–40 characters")
        }
        return slug
    }

    private static func validEndpoint(_ raw: String) -> Bool {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            return false
        }
        return true
    }

    private static func isLocalEndpoint(_ raw: String) -> Bool {
        guard let host = URLComponents(string: raw)?.host?.lowercased() else { return false }
        if host == "localhost" || host.hasSuffix(".local") || host == "::1" { return true }
        if host.hasPrefix("10.") || host.hasPrefix("127.")
            || host.hasPrefix("192.168.") || host.hasPrefix("169.254.") {
            return true
        }
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }

    /// NSError domain + code only: an AVFoundation message can embed a file
    /// URL, and no channel error may carry a path.
    private static func describe(_ error: Error) -> String {
        if let failure = error as? ChannelFailure { return failure.description }
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }
}
