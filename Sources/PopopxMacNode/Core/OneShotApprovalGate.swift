//
//  OneShotApprovalGate.swift
//  PopopxMacNode — a receipt-signed, single-use 「批准」 for work the node will not
//  do on its own.
//
//  `AssistantApprovalGate` already guards mail sends and home repairs, but its
//  kinds are the assistant's. Sensor captures and out-of-scope resource access are
//  node-level acts that happen outside the assistant, so they get the same
//  contract under their own domain string:
//
//      receipt = HMAC-SHA256(key, "oneshot.v1|id|kind|target|digest|expires")
//
//  The private key lives in `vault/` with 0600 permissions. A receipt is bound to
//  **what** will be captured or reached (`kind`), the **object** (`target`), a
//  content digest and an expiry, so editing the request after the card was shown
//  invalidates it. `authorize` consumes the approval: a second call is refused,
//  which is the difference between "one capture" and "camera on until revoked".
//
//  Pending requests are memory-only. A restart drops every unexecuted approval,
//  which is the intended consequence of "a reboot must not leave a live
//  authorization lying around".
//

import Foundation
import CryptoKit

public enum OneShotApprovalState: String, Codable, Sendable, Equatable {
    case pendingUserApproval = "pending_user_approval"
    case approved
    case denied
    case consumed
    case expired
}

public struct OneShotApprovalBinding: Codable, Sendable, Equatable {
    public var kind: String
    public var target: String
    public var digest: String
    public var expiresAt: Date

    public init(kind: String, target: String, digest: String, expiresAt: Date) {
        self.kind = kind
        self.target = target
        self.digest = digest
        self.expiresAt = expiresAt
    }
}

public struct OneShotApprovalCard: Codable, Sendable, Equatable {
    public var id: String
    public var kind: String
    public var title: String
    public var detail: String
    public var target: String
    public var digest: String
    public var state: OneShotApprovalState
    public var createdAt: Date
    public var expiresAt: Date
    public var secondsLeft: Int
    public var canApprove: Bool

    public init(
        id: String,
        kind: String,
        title: String,
        detail: String,
        target: String,
        digest: String,
        state: OneShotApprovalState,
        createdAt: Date,
        expiresAt: Date,
        secondsLeft: Int,
        canApprove: Bool
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.target = target
        self.digest = digest
        self.state = state
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.secondsLeft = secondsLeft
        self.canApprove = canApprove
    }
}

/// What the phone card carries. The receipt is minted inside the node and handed
/// to the approver together with the binding it authorizes.
public struct OneShotApprovalTicket: Codable, Sendable, Equatable {
    public var id: String
    public var receipt: String
    public var binding: OneShotApprovalBinding
    public var card: OneShotApprovalCard

    public init(id: String, receipt: String, binding: OneShotApprovalBinding, card: OneShotApprovalCard) {
        self.id = id
        self.receipt = receipt
        self.binding = binding
        self.card = card
    }
}

/// Returned only by `authorize`, after the receipt, the state, the binding and the
/// expiry have all been checked and the approval has been consumed.
public struct OneShotAuthorization: Sendable, Equatable {
    public let id: String
    public let kind: String
    public let target: String
    public let digest: String
    public let authorizedAt: Date

    init(id: String, kind: String, target: String, digest: String, authorizedAt: Date) {
        self.id = id
        self.kind = kind
        self.target = target
        self.digest = digest
        self.authorizedAt = authorizedAt
    }
}

public enum OneShotApprovalError: Error, Equatable, CustomStringConvertible {
    case invalidRequest(String)
    case queueFull
    case unknownRequest
    case notPending
    case notApproved
    case denied
    case expired
    case receiptInvalid
    case bindingMismatch(String)
    case alreadyUsed

    public var description: String {
        switch self {
        case let .invalidRequest(field): return "请求字段不合法 / invalid request: \(field)"
        case .queueFull: return "待审批队列已满 / too many pending approvals"
        case .unknownRequest: return "审批请求不存在 / no such approval request"
        case .notPending: return "审批请求已处理 / the request is no longer pending"
        case .notApproved: return "尚未获批 / the request has not been approved"
        case .denied: return "已被主人拒绝 / the owner denied this request"
        case .expired: return "审批已过期 / the approval has expired"
        case .receiptInvalid: return "审批回执无效 / the approval receipt is invalid"
        case let .bindingMismatch(field): return "内容与审批不一致 / content changed after approval: \(field)"
        case .alreadyUsed: return "该授权只能使用一次 / the authorization was already used"
        }
    }
}

// MARK: - Signer

public struct OneShotApprovalSigner: Sendable {
    public static let receiptLength = 32
    public let key: Data

    public init(key: Data) {
        self.key = key
    }

    public static func loadOrCreate(at url: URL) -> OneShotApprovalSigner {
        let data = (try? Data(contentsOf: url)) ?? Data()
        if data.count >= 16 { return OneShotApprovalSigner(key: data) }
        let fresh = OneShotApprovalSigner(key: PrivacyApprovalSigner.randomKey())
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? fresh.key.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return fresh
    }

    public func receipt(id: String, binding: OneShotApprovalBinding) -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message(id: id, binding: binding).utf8),
            using: SymmetricKey(data: key)
        )
        return String(TextKit.base64URL(Data(mac)).prefix(Self.receiptLength))
    }

    public func validate(_ candidate: String, id: String, binding: OneShotApprovalBinding) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return Digest.matches(trimmed, receipt(id: id, binding: binding))
    }

    private func message(id: String, binding: OneShotApprovalBinding) -> String {
        "oneshot.v1|\(id)|\(binding.kind)|\(binding.target)|\(binding.digest)|\(Int(binding.expiresAt.timeIntervalSince1970))"
    }
}

// MARK: - Gate

public actor OneShotApprovalGate {
    public static let defaultLifetime: TimeInterval = 600
    public static let maximumPending = 32
    private static let terminalRetention = 64

    private struct Entry {
        var id: String
        var binding: OneShotApprovalBinding
        var title: String
        var detail: String
        var receipt: String
        var state: OneShotApprovalState
        var createdAt: Date
        var resolvedAt: Date?
    }

    private let signer: OneShotApprovalSigner
    private let clock: AssistantClock
    private let lifetime: TimeInterval
    /// The ticket, not the card: the owner's approval must come back with the
    /// receipt this node minted, so the push that asks for it has to carry one.
    private let notify: (@Sendable (OneShotApprovalTicket) async -> Void)?
    private var entries: [String: Entry] = [:]
    private var order: [String] = []

    public init(
        signer: OneShotApprovalSigner,
        clock: AssistantClock = SystemAssistantClock(),
        lifetime: TimeInterval = OneShotApprovalGate.defaultLifetime,
        notify: (@Sendable (OneShotApprovalTicket) async -> Void)? = nil
    ) {
        self.signer = signer
        self.clock = clock
        self.lifetime = min(max(lifetime, 30), 3_600)
        self.notify = notify
    }

    /// Mints one pending approval. The caller is responsible for `digest`; the
    /// consumer recomputes it and the gate refuses a changed value.
    public func request(
        kind: String,
        target: String,
        digest: String,
        title: String,
        detail: String = "",
        now: Date? = nil
    ) async throws -> OneShotApprovalTicket {
        let moment = now ?? clock.now
        let cleanKind = kind.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDigest = digest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanKind.isEmpty, cleanKind.count <= 80 else { throw OneShotApprovalError.invalidRequest("kind") }
        guard !cleanTarget.isEmpty, cleanTarget.count <= 320 else { throw OneShotApprovalError.invalidRequest("target") }
        guard cleanDigest.count >= 32, cleanDigest.count <= 128 else { throw OneShotApprovalError.invalidRequest("digest") }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { throw OneShotApprovalError.invalidRequest("title") }
        expirePending(now: moment)
        guard pendingCount(now: moment) < Self.maximumPending else { throw OneShotApprovalError.queueFull }

        let id = UUID().uuidString
        let binding = OneShotApprovalBinding(
            kind: cleanKind,
            target: cleanTarget,
            digest: cleanDigest,
            expiresAt: moment.addingTimeInterval(lifetime)
        )
        let receipt = signer.receipt(id: id, binding: binding)
        let entry = Entry(
            id: id,
            binding: binding,
            title: String(cleanTitle.prefix(120)),
            detail: String(detail.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600)),
            receipt: receipt,
            state: .pendingUserApproval,
            createdAt: moment,
            resolvedAt: nil
        )
        entries[id] = entry
        order.append(id)
        trimTerminal()
        let card = card(entry, now: moment)
        let ticket = OneShotApprovalTicket(id: id, receipt: receipt, binding: binding, card: card)
        if let notify { Task { await notify(ticket) } }
        return ticket
    }

    /// The console's own click, for one specific id. The capability never appears
    /// in a poll payload.
    public func receipt(id: String, now: Date? = nil) -> String? {
        let moment = now ?? clock.now
        expirePending(now: moment)
        guard let entry = entries[id], entry.state == .pendingUserApproval, moment < entry.binding.expiresAt else {
            return nil
        }
        return entry.receipt
    }

    public func ticket(id: String, now: Date? = nil) -> OneShotApprovalTicket? {
        let moment = now ?? clock.now
        expirePending(now: moment)
        guard let entry = entries[id], entry.state == .pendingUserApproval else { return nil }
        return OneShotApprovalTicket(
            id: entry.id,
            receipt: entry.receipt,
            binding: entry.binding,
            card: card(entry, now: moment)
        )
    }

    @discardableResult
    public func decide(id: String, verb: String, receipt: String, now: Date? = nil) async throws -> OneShotApprovalState {
        let moment = now ?? clock.now
        expirePending(now: moment)
        guard let entry = entries[id] else { throw OneShotApprovalError.unknownRequest }
        guard entry.state == .pendingUserApproval else { throw OneShotApprovalError.notPending }
        guard moment < entry.binding.expiresAt else {
            expire(id: id, now: moment)
            throw OneShotApprovalError.expired
        }
        guard signer.validate(receipt, id: id, binding: entry.binding) else {
            throw OneShotApprovalError.receiptInvalid
        }
        let clean = verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard clean == "approve" || clean == "reject" else {
            throw OneShotApprovalError.invalidRequest("verb")
        }
        var updated = entry
        updated.state = clean == "approve" ? .approved : .denied
        updated.resolvedAt = moment
        entries[id] = updated
        return updated.state
    }

    /// The execution-layer check. Refuses a pending, denied, expired, re-used or
    /// re-bound request and consumes the approval on success.
    @discardableResult
    public func authorize(
        id: String,
        receipt: String,
        kind: String,
        target: String,
        digest: String,
        now: Date? = nil
    ) async throws -> OneShotAuthorization {
        let moment = now ?? clock.now
        guard let entry = entries[id] else { throw OneShotApprovalError.unknownRequest }
        switch entry.state {
        case .consumed: throw OneShotApprovalError.alreadyUsed
        case .pendingUserApproval: throw OneShotApprovalError.notApproved
        case .denied: throw OneShotApprovalError.denied
        case .expired: throw OneShotApprovalError.expired
        case .approved: break
        }
        guard moment < entry.binding.expiresAt else {
            expireApproved(id: id, now: moment)
            throw OneShotApprovalError.expired
        }
        guard signer.validate(receipt, id: id, binding: entry.binding) else {
            throw OneShotApprovalError.receiptInvalid
        }
        let cleanKind = kind.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDigest = digest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if entry.binding.kind != cleanKind { throw OneShotApprovalError.bindingMismatch("kind") }
        if entry.binding.target != cleanTarget { throw OneShotApprovalError.bindingMismatch("target") }
        if entry.binding.digest != cleanDigest { throw OneShotApprovalError.bindingMismatch("digest") }
        var updated = entry
        updated.state = .consumed
        updated.resolvedAt = moment
        entries[id] = updated
        return OneShotAuthorization(
            id: id,
            kind: cleanKind,
            target: cleanTarget,
            digest: cleanDigest,
            authorizedAt: moment
        )
    }

    public func pending(now: Date? = nil) -> [OneShotApprovalCard] {
        let moment = now ?? clock.now
        expirePending(now: moment)
        return order.reversed().compactMap { id in
            guard let entry = entries[id], entry.state == .pendingUserApproval else { return nil }
            return card(entry, now: moment)
        }
    }

    public func card(id: String, now: Date? = nil) -> OneShotApprovalCard? {
        guard let entry = entries[id] else { return nil }
        return card(entry, now: now ?? clock.now)
    }

    public func state(id: String, now: Date? = nil) -> OneShotApprovalState? {
        expirePending(now: now ?? clock.now)
        return entries[id]?.state
    }

    /// Revokes one pending request by id. The caller knows which ids belong to the
    /// capability it is switching off; the gate stays free of that bookkeeping.
    @discardableResult
    public func cancel(id: String, now: Date? = nil) -> Bool {
        guard var entry = entries[id], entry.state == .pendingUserApproval else { return false }
        entry.state = .denied
        entry.resolvedAt = now ?? clock.now
        entries[id] = entry
        trimTerminal()
        return true
    }

    /// Revokes every pending request whose kind matches `prefix` — one capability
    /// switched off must not leave an earlier card able to authorize a capture.
    @discardableResult
    public func cancelPending(kindPrefix: String, now: Date? = nil) -> Int {
        let moment = now ?? clock.now
        var cancelled = 0
        for (id, entry) in entries
        where entry.state == .pendingUserApproval && entry.binding.kind.hasPrefix(kindPrefix) {
            var updated = entry
            updated.state = .denied
            updated.resolvedAt = moment
            entries[id] = updated
            cancelled += 1
        }
        trimTerminal()
        return cancelled
    }

    @discardableResult
    public func cancelAll(now: Date? = nil) -> Int {
        cancelPending(kindPrefix: "", now: now)
    }

    public var pendingLimit: Int { Self.maximumPending }

    // MARK: Internals

    private func pendingCount(now: Date) -> Int {
        entries.values.filter { $0.state == .pendingUserApproval && now < $0.binding.expiresAt }.count
    }

    private func expirePending(now: Date) {
        for (id, entry) in entries where entry.state == .pendingUserApproval && now >= entry.binding.expiresAt {
            expire(id: id, now: now)
        }
    }

    private func expire(id: String, now: Date) {
        guard var entry = entries[id], entry.state == .pendingUserApproval else { return }
        entry.state = .expired
        entry.resolvedAt = now
        entries[id] = entry
    }

    private func expireApproved(id: String, now: Date) {
        guard var entry = entries[id], entry.state == .approved else { return }
        entry.state = .expired
        entry.resolvedAt = now
        entries[id] = entry
    }

    private func card(_ entry: Entry, now: Date) -> OneShotApprovalCard {
        let left = max(0, Int(entry.binding.expiresAt.timeIntervalSince(now).rounded(.up)))
        return OneShotApprovalCard(
            id: entry.id,
            kind: entry.binding.kind,
            title: entry.title,
            detail: entry.detail,
            target: entry.binding.target,
            digest: entry.binding.digest,
            state: entry.state,
            createdAt: entry.createdAt,
            expiresAt: entry.binding.expiresAt,
            secondsLeft: left,
            canApprove: entry.state == .pendingUserApproval && left > 0
        )
    }

    private func trimTerminal() {
        let terminal = order.filter {
            guard let entry = entries[$0] else { return true }
            return entry.state != .pendingUserApproval && entry.state != .approved
        }
        let excess = max(0, terminal.count - Self.terminalRetention)
        guard excess > 0 else { return }
        let doomed = Set(terminal.prefix(excess))
        for id in doomed { entries.removeValue(forKey: id) }
        order.removeAll { doomed.contains($0) }
    }
}
