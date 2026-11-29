//
//  ExternalIMBridge.swift
//  PopopxMacNode — the engine between three official IM APIs and the owner.
//
//  The two directions have different walls:
//
//  * **Inbound** is untrusted. Every body is stripped and fenced by
//    `ToolOutputSanitizer.sanitizeExternalIM`, then handed to the phone as a
//    card whose text is already marked `<untrusted_external_im source="…">`.
//    Nothing inbound executes.
//  * **Outbound** is a proposal. `proposeSend` mints a `OneShotApprovalGate`
//    receipt bound to platform × conversation × body digest; `approve` both
//    decides and sends, and `execute` re-checks every field before the
//    authorisation is consumed. A replayed receipt, an edited body or a changed
//    conversation is refused before any transport call.
//
//  While every platform is off there is no poll, no webhook parse and no send:
//  the adapters are constructed lazily inside the methods that need them, and
//  each method starts with the enabled check.
//

import Foundation

public struct ExternalIMInboundDelivery: Codable, Sendable, Equatable {
    public var platform: String
    public var conversation: String
    public var sender: String
    public var messageID: String
    public var text: String
    public var wrapped: String
    public var removedCharacters: Int
    public var removedMarkers: Int
    public var receivedAt: Date
}

public struct ExternalIMProposal: Codable, Sendable, Equatable {
    public var approvalID: String
    public var platform: String
    public var conversation: String
    public var text: String
    public var digest: String
    public var target: String
    public var title: String
    public var detail: String
    public var createdAt: Date
}

public enum ExternalIMSendOutcome: Sendable, Equatable {
    case pending(OneShotApprovalTicket, ExternalIMProposal)
    case sent(String)
    case rejected
    case refused(String)
}

public struct ExternalIMConnectionTest: Sendable, Equatable {
    public var ok: Bool
    public var platform: String
    public var identity: String
    public var detail: String
}

public enum ExternalIMWebhookOutcome: Sendable, Equatable {
    case challenge(String)
    case delivered(Int)
    case ignored(String)
    case refused(String)
}

/// The phone-side denial set, written by `NodeConsole` from the device registry
/// and read synchronously before a proposal is minted.
public final class ExternalIMDenialState: @unchecked Sendable {
    private let lock = NSLock()
    private var deniedStorage: Set<String> = []

    public init() {}

    public func updateDenied(_ ids: Set<String>) {
        lock.withLock { deniedStorage = ids }
    }

    public var snapshot: Set<String> {
        lock.withLock { deniedStorage }
    }

    public func refusesSend() -> Bool {
        lock.withLock { deniedStorage.contains(ExternalIMPolicy.sendCapability) }
    }
}

public actor ExternalIMBridge {
    private var config: ExternalIMConfig
    private let secrets: any HubSecretStoring
    private let transport: any ExternalIMTransport
    private let clock: AssistantClock
    private let gate: OneShotApprovalGate
    private let denials: ExternalIMDenialState
    private let onInbound: (@Sendable (ExternalIMInboundDelivery) async -> Void)?
    private let onDomains: (@Sendable ([String]) async -> Void)?

    private var pollOffsets: [String: Int] = [:]
    private var inboundCounts: [String: Int] = [:]
    private var lastErrors: [String: String] = [:]
    private var proposals: [String: ExternalIMProposal] = [:]

    public init(
        config: ExternalIMConfig = .disabled,
        secrets: any HubSecretStoring,
        signer: OneShotApprovalSigner,
        transport: any ExternalIMTransport = URLSessionExternalIMTransport(),
        clock: AssistantClock = SystemAssistantClock(),
        denials: ExternalIMDenialState = ExternalIMDenialState(),
        onInbound: (@Sendable (ExternalIMInboundDelivery) async -> Void)? = nil,
        onDomains: (@Sendable ([String]) async -> Void)? = nil
    ) {
        self.config = config.normalised
        self.secrets = secrets
        self.transport = transport
        self.clock = clock
        self.gate = OneShotApprovalGate(signer: signer, clock: clock)
        self.denials = denials
        self.onInbound = onInbound
        self.onDomains = onDomains
    }

    // MARK: Configuration

    @discardableResult
    public func apply(_ incoming: ExternalIMConfig) async -> ExternalIMConfig {
        let previous = config
        let normalised = incoming.normalised
        config = normalised
        for platform in ExternalIMPlatform.allCases where !normalised.config(for: platform).enabled {
            if previous.config(for: platform).enabled {
                _ = await cancelProposals(platform: platform)
            }
            pollOffsets[platform.rawValue] = nil
        }
        if let onDomains {
            await onDomains(normalised.enabledOfficialHosts)
        }
        return normalised
    }

    public var currentConfig: ExternalIMConfig { config }

    /// The hosts the current document asks the resource-policy centre to keep
    /// allow-listed. Empty while every platform is off.
    public var registeredHosts: [String] { config.enabledOfficialHosts }

    // MARK: Inbound

    /// Telegram is the only pull-based platform. Returns how many messages were
    /// delivered to the phone. Off, missing credential and transport failures all
    /// answer zero and leave a readable `lastError`.
    @discardableResult
    public func pollOnce() async -> Int {
        let platform = ExternalIMPlatform.telegram
        guard config.config(for: platform).enabled else { return 0 }
        guard let token = secret(.token, platform: platform) else {
            lastErrors[platform.rawValue] = ExternalIMAdapterError.missingSecret("token").description
            return 0
        }
        do {
            let poll = try await TelegramBotAdapter(transport: transport, clock: clock)
                .getUpdates(token: token, offset: pollOffsets[platform.rawValue] ?? 0)
            pollOffsets[platform.rawValue] = poll.nextOffset
            lastErrors[platform.rawValue] = nil
            return await ingest(poll.messages, platform: platform)
        } catch {
            lastErrors[platform.rawValue] = Self.describe(error)
            return 0
        }
    }

    /// Sanitises and fences each body, counts it, and hands it to the phone.
    /// Nothing here executes or answers on the platform.
    @discardableResult
    public func ingest(_ messages: [ExternalIMInboundMessage], platform: ExternalIMPlatform) async -> Int {
        guard config.config(for: platform).enabled else { return 0 }
        var delivered = 0
        for message in messages where message.platform == platform.rawValue {
            let sanitized = ToolOutputSanitizer.sanitizeExternalIM(message.text, platform: platform.rawValue)
            let delivery = ExternalIMInboundDelivery(
                platform: platform.rawValue,
                conversation: message.conversation,
                sender: message.sender,
                messageID: message.messageID,
                text: sanitized.text,
                wrapped: sanitized.wrapped,
                removedCharacters: sanitized.removedCharacters,
                removedMarkers: sanitized.removedMarkers,
                receivedAt: message.receivedAt
            )
            inboundCounts[platform.rawValue, default: 0] += 1
            delivered += 1
            if let onInbound { await onInbound(delivery) }
        }
        return delivered
    }

    public func handleWhatsAppVerification(mode: String?, token: String?, challenge: String?) async -> ExternalIMWebhookOutcome {
        let platform = ExternalIMPlatform.whatsapp
        guard config.config(for: platform).enabled else { return .ignored("whatsapp bridge is off") }
        guard let expected = secret(.verifyToken, platform: platform) else {
            return .refused(ExternalIMAdapterError.missingSecret("verifyToken").description)
        }
        guard let answer = WhatsAppCloudAdapter.verifyChallenge(
            mode: mode, token: token, challenge: challenge, expected: expected
        ) else { return .refused("verify token mismatch") }
        return .challenge(answer)
    }

    public func handleWhatsAppWebhook(body: Data, signature: String?) async -> ExternalIMWebhookOutcome {
        let platform = ExternalIMPlatform.whatsapp
        guard config.config(for: platform).enabled else { return .ignored("whatsapp bridge is off") }
        guard let appSecret = secret(.appSecret, platform: platform) else {
            return .refused(ExternalIMAdapterError.missingSecret("appSecret").description)
        }
        guard WhatsAppCloudAdapter.verifySignature(header: signature, body: body, appSecret: appSecret) else {
            return .refused("X-Hub-Signature-256 无效 / the signature is invalid")
        }
        do {
            let messages = try WhatsAppCloudAdapter(transport: transport, clock: clock).parseWebhook(body)
            let count = await ingest(messages, platform: platform)
            lastErrors[platform.rawValue] = nil
            return .delivered(count)
        } catch {
            lastErrors[platform.rawValue] = Self.describe(error)
            return .refused(Self.describe(error))
        }
    }

    public func handleWeComVerification(query: [String: String]) async -> ExternalIMWebhookOutcome {
        let platform = ExternalIMPlatform.wecom
        guard config.config(for: platform).enabled else { return .ignored("wecom bridge is off") }
        guard let corpID = nonEmpty(config.config(for: platform).accountID),
              let callbackToken = secret(.callbackToken, platform: platform),
              let aesKey = secret(.encodingAESKey, platform: platform) else {
            return .refused(ExternalIMAdapterError.missingSecret("callbackToken / encodingAESKey / corpID").description)
        }
        do {
            let echo = try WeComAdapter.verifiedEcho(
                query: query, corpID: corpID, callbackToken: callbackToken, encodingAESKey: aesKey
            )
            return .challenge(echo)
        } catch {
            return .refused(Self.describe(error))
        }
    }

    public func handleWeComCallback(body: String, query: [String: String]) async -> ExternalIMWebhookOutcome {
        let platform = ExternalIMPlatform.wecom
        guard config.config(for: platform).enabled else { return .ignored("wecom bridge is off") }
        guard let corpID = nonEmpty(config.config(for: platform).accountID),
              let callbackToken = secret(.callbackToken, platform: platform),
              let aesKey = secret(.encodingAESKey, platform: platform) else {
            return .refused(ExternalIMAdapterError.missingSecret("callbackToken / encodingAESKey / corpID").description)
        }
        do {
            let messages = try WeComAdapter(transport: transport, clock: clock).parseCallback(
                body: body, query: query, corpID: corpID,
                callbackToken: callbackToken, encodingAESKey: aesKey
            )
            let count = await ingest(messages, platform: platform)
            lastErrors[platform.rawValue] = nil
            return .delivered(count)
        } catch {
            lastErrors[platform.rawValue] = Self.describe(error)
            return .refused(Self.describe(error))
        }
    }

    // MARK: Outbound proposals

    public func proposeSend(
        platform: ExternalIMPlatform,
        conversation rawConversation: String,
        text rawText: String
    ) async -> ExternalIMSendOutcome {
        guard config.config(for: platform).enabled else {
            return .refused("该平台的桥接未启用 / the bridge for this platform is off")
        }
        guard denials.refusesSend() == false else {
            return .refused("能力「\(ExternalIMPolicy.sendCapability)」已在手机端撤销 / the send capability was revoked from the phone")
        }
        let missing = config.config(for: platform).missingFields(platform: platform)
        guard missing.isEmpty else {
            return .refused("缺少 \(missing.joined(separator: ", ")) / missing \(missing.joined(separator: ", "))")
        }
        guard let conversation = ExternalIMPolicy.normalisedConversation(rawConversation, platform: platform) else {
            return .refused(ExternalIMPolicyError.invalidConversation(rawConversation).description)
        }
        let text: String
        switch ExternalIMPolicy.normalisedText(rawText, platform: platform) {
        case .success(let value): text = value
        case .failure(let error): return .refused(error.description)
        }
        let digest = ExternalIMPolicy.digest(platform: platform, conversation: conversation, text: text)
        let target = ExternalIMPolicy.target(platform: platform, conversation: conversation)
        let title = "外部 IM 发送 · \(platform.displayName)"
        let detail = [
            "平台 / platform: \(platform.rawValue)",
            "会话 / conversation: \(conversation)",
            "正文 / body: \(text)"
        ].joined(separator: "\n")
        do {
            let ticket = try await gate.request(
                kind: ExternalIMPolicy.sendKind,
                target: target,
                digest: digest,
                title: title,
                detail: detail
            )
            let proposal = ExternalIMProposal(
                approvalID: ticket.id,
                platform: platform.rawValue,
                conversation: conversation,
                text: text,
                digest: digest,
                target: target,
                title: title,
                detail: detail,
                createdAt: clock.now
            )
            proposals[ticket.id] = proposal
            lastErrors[platform.rawValue] = nil
            return .pending(ticket, proposal)
        } catch {
            return .refused(Self.describe(error))
        }
    }

    /// The execution path a direct caller (a test, or a future local executor)
    /// must use: every field is re-derived and compared with the proposal before
    /// the gate consumes the approval. A changed body never reaches the network.
    public func execute(
        approvalID: String,
        receipt: String,
        platform: ExternalIMPlatform,
        conversation: String,
        text: String
    ) async -> ExternalIMSendOutcome {
        guard let proposal = proposals[approvalID] else {
            return .refused(OneShotApprovalError.unknownRequest.description)
        }
        guard proposal.platform == platform.rawValue, proposal.conversation == conversation else {
            return .refused(OneShotApprovalError.bindingMismatch("target").description)
        }
        let digest = ExternalIMPolicy.digest(platform: platform, conversation: conversation, text: text)
        guard Digest.matches(digest, proposal.digest) else {
            return .refused(OneShotApprovalError.bindingMismatch("digest").description)
        }
        do {
            _ = try await gate.authorize(
                id: approvalID,
                receipt: receipt,
                kind: ExternalIMPolicy.sendKind,
                target: proposal.target,
                digest: proposal.digest
            )
        } catch {
            return .refused(Self.describe(error))
        }
        return await deliver(proposal)
    }

    /// The phone's approve: decides the gate, then sends the exact body the
    /// owner saw. `editedText` exists so a caller that tries to widen the send
    /// gets a refusal instead of a quietly different message.
    public func approve(approvalID: String, receipt: String, editedText: String? = nil) async -> ExternalIMSendOutcome {
        guard let proposal = proposals[approvalID] else {
            return .refused(OneShotApprovalError.unknownRequest.description)
        }
        if let editedText, editedText != proposal.text {
            return .refused(OneShotApprovalError.bindingMismatch("digest").description)
        }
        do {
            _ = try await gate.decide(id: approvalID, verb: "approve", receipt: receipt)
        } catch {
            return .refused(Self.describe(error))
        }
        return await deliver(proposal)
    }

    public func reject(approvalID: String, receipt: String) async -> ExternalIMSendOutcome {
        do {
            _ = try await gate.decide(id: approvalID, verb: "reject", receipt: receipt)
            proposals[approvalID] = nil
            return .rejected
        } catch {
            return .refused(Self.describe(error))
        }
    }

    /// Switching one platform off voids its waiting cards in the same act, so a
    /// card minted before the click cannot authorize a send after it.
    @discardableResult
    public func revoke(platform: ExternalIMPlatform) async -> Int {
        var updated = config
        var platformConfig = updated.config(for: platform)
        platformConfig.enabled = false
        updated.setConfig(platformConfig, for: platform)
        let cancelled = await cancelProposals(platform: platform)
        config = updated.normalised
        pollOffsets[platform.rawValue] = nil
        if let onDomains { await onDomains(config.enabledOfficialHosts) }
        return cancelled
    }

    public func pendingProposals() async -> [ExternalIMProposal] {
        var alive: [ExternalIMProposal] = []
        for (id, proposal) in proposals {
            switch await gate.state(id: id) {
            case .pendingUserApproval, .approved:
                alive.append(proposal)
            default:
                proposals[id] = nil
            }
        }
        return alive.sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: Connectivity

    public func testConnection(platform: ExternalIMPlatform) async -> ExternalIMConnectionTest {
        do {
            let identity: String
            switch platform {
            case .telegram:
                guard let token = secret(.token, platform: platform) else {
                    throw ExternalIMAdapterError.missingSecret("token")
                }
                identity = try await TelegramBotAdapter(transport: transport, clock: clock).getMe(token: token)
            case .whatsapp:
                guard let token = secret(.token, platform: platform),
                      let phoneNumberID = nonEmpty(config.config(for: platform).accountID) else {
                    throw ExternalIMAdapterError.missingSecret("token / phoneNumberID")
                }
                identity = try await WhatsAppCloudAdapter(transport: transport, clock: clock)
                    .getPhoneNumber(token: token, phoneNumberID: phoneNumberID)
            case .wecom:
                guard let corpSecret = secret(.token, platform: platform),
                      let corpID = nonEmpty(config.config(for: platform).accountID) else {
                    throw ExternalIMAdapterError.missingSecret("token / corpID")
                }
                _ = try await WeComAdapter(transport: transport, clock: clock)
                    .accessToken(corpID: corpID, corpSecret: corpSecret)
                identity = corpID
            }
            lastErrors[platform.rawValue] = nil
            return ExternalIMConnectionTest(
                ok: true, platform: platform.rawValue, identity: identity,
                detail: "官方 API 可达 / the official API answered"
            )
        } catch {
            lastErrors[platform.rawValue] = Self.describe(error)
            return ExternalIMConnectionTest(
                ok: false, platform: platform.rawValue, identity: "",
                detail: Self.describe(error)
            )
        }
    }

    // MARK: Snapshot

    public func snapshot() async -> ExternalIMSnapshot {
        let alive = await pendingProposals()
        var platforms: [ExternalIMPlatformSnapshot] = []
        for platform in ExternalIMPlatform.allCases {
            let platformConfig = config.config(for: platform)
            let missing = platformConfig.missingFields(platform: platform)
            let missingInbound = platformConfig.missingInboundFields(platform: platform)
            platforms.append(ExternalIMPlatformSnapshot(
                platform: platform,
                enabled: platformConfig.enabled,
                configured: missing.isEmpty,
                inboundReady: missingInbound.isEmpty,
                missing: missing,
                missingInbound: missingInbound,
                tokenDisplay: display(platformConfig.tokenRef),
                appSecretDisplay: display(platformConfig.appSecretRef),
                verifyTokenDisplay: display(platformConfig.verifyTokenRef),
                callbackTokenDisplay: display(platformConfig.callbackTokenRef),
                encodingAESKeyDisplay: display(platformConfig.encodingAESKeyRef),
                accountID: platformConfig.accountID,
                agentID: platformConfig.agentID,
                defaultConversation: platformConfig.defaultConversation,
                pending: alive.filter { $0.platform == platform.rawValue }.count,
                inboundCount: inboundCounts[platform.rawValue] ?? 0,
                lastError: lastErrors[platform.rawValue] ?? ""
            ))
        }
        let enabled = platforms.filter(\.enabled).count
        return ExternalIMSnapshot(
            enabledCount: enabled,
            pendingCount: alive.count,
            inboundCount: inboundCounts.values.reduce(0, +),
            platforms: platforms,
            networkDomains: config.enabledOfficialHosts,
            detail: enabled == 0
                ? "全部关闭：零轮询、零 Webhook、零外发 / all off: no poll, no webhook, no egress"
                : "\(enabled) 个平台已开启；外发仍需逐次手机批准 / \(enabled) platform(s) on; every send still needs phone approval"
        )
    }

    // MARK: Internals

    private func deliver(_ proposal: ExternalIMProposal) async -> ExternalIMSendOutcome {
        guard let platform = ExternalIMPlatform(rawValue: proposal.platform) else {
            proposals[proposal.approvalID] = nil
            return .refused("unknown platform")
        }
        do {
            let messageID = try await send(proposal, platform: platform)
            proposals[proposal.approvalID] = nil
            lastErrors[platform.rawValue] = nil
            return .sent(messageID)
        } catch {
            proposals[proposal.approvalID] = nil
            lastErrors[platform.rawValue] = Self.describe(error)
            return .refused(Self.describe(error))
        }
    }

    private func send(_ proposal: ExternalIMProposal, platform: ExternalIMPlatform) async throws -> String {
        switch platform {
        case .telegram:
            guard let token = secret(.token, platform: platform) else {
                throw ExternalIMAdapterError.missingSecret("token")
            }
            return try await TelegramBotAdapter(transport: transport, clock: clock)
                .sendMessage(token: token, chatID: proposal.conversation, text: proposal.text)
        case .whatsapp:
            guard let token = secret(.token, platform: platform),
                  let phoneNumberID = nonEmpty(config.config(for: platform).accountID) else {
                throw ExternalIMAdapterError.missingSecret("token / phoneNumberID")
            }
            return try await WhatsAppCloudAdapter(transport: transport, clock: clock)
                .sendMessage(
                    token: token, phoneNumberID: phoneNumberID,
                    to: proposal.conversation, text: proposal.text
                )
        case .wecom:
            guard let corpSecret = secret(.token, platform: platform),
                  let corpID = nonEmpty(config.config(for: platform).accountID),
                  let agentID = nonEmpty(config.config(for: platform).agentID) else {
                throw ExternalIMAdapterError.missingSecret("token / corpID / agentID")
            }
            let adapter = WeComAdapter(transport: transport, clock: clock)
            let token = try await adapter.accessToken(corpID: corpID, corpSecret: corpSecret)
            return try await adapter.sendMessage(
                accessToken: token, agentID: agentID,
                to: proposal.conversation, text: proposal.text
            )
        }
    }

    private func cancelProposals(platform: ExternalIMPlatform) async -> Int {
        var cancelled = 0
        for (id, proposal) in proposals where proposal.platform == platform.rawValue {
            if await gate.cancel(id: id) { cancelled += 1 }
            proposals[id] = nil
        }
        return cancelled
    }

    private func secret(_ kind: ExternalIMSecretKind, platform: ExternalIMPlatform) -> String? {
        let reference = config.config(for: platform).ref(for: kind)
        guard HubSecrets.isSafeReference(reference),
              let value = secrets.secret(for: reference), !value.isEmpty else { return nil }
        return value
    }

    private func display(_ reference: String) -> String {
        guard !reference.isEmpty else { return "—" }
        return HubSecrets.display(reference, stored: secrets.secret(for: reference) != nil)
    }

    private func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? ExternalIMAdapterError { return error.description }
        if let error = error as? ExternalIMPolicyError { return error.description }
        if let error = error as? OneShotApprovalError { return error.description }
        if let error = error as? ExternalIMHTTPError { return error.description }
        return (error as NSError).localizedDescription
    }
}
