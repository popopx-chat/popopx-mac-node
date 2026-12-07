//
//  TenBusinessEngines+CreatorPaywallHub.swift
//  PopopxMacNode — Engine 10 · creator_paywall_hub, split verbatim out of TenBusinessEngines.swift
//  under P1-01 stage 2. Actor state and shared plumbing stay on the type in
//  TenBusinessEngines.swift; this file carries only this engine's methods.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// Engine 10's own failure vocabulary, classified once so failure sites report
/// a machine-readable `errorCategory` next to the display message. A rejected
/// signature and a replayed nonce are security violations; an expired ticket
/// is deliberately not — it is a renewal problem.
enum CreatorPaywallHubError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case noTicketPublicKey
    case malformedSignature
    case signatureRejected
    case ticketExpired
    case replayRefused
    case noMembers
    case memberNotAdmitted
    case budgetExhausted

    var category: NodeErrorCategory {
        switch self {
        case .noTicketPublicKey, .malformedSignature, .ticketExpired, .noMembers:
            return .userInput
        case .signatureRejected, .replayRefused:
            return .securityViolation
        case .memberNotAdmitted:
            return .permission
        case .budgetExhausted:
            return .resourceExhausted
        }
    }

    var description: String {
        switch self {
        case .noTicketPublicKey: return "creator_paywall_hub: no usable ticket public key"
        case .malformedSignature: return "creator_paywall_hub: malformed signature"
        case .signatureRejected: return "creator_paywall_hub: signature rejected"
        case .ticketExpired: return "creator_paywall_hub: ticket expired"
        case .replayRefused: return "creator_paywall_hub: replay refused"
        case .noMembers: return "creator_paywall_hub: no members to deliver to"
        case .memberNotAdmitted: return "creator_paywall_hub: member not admitted"
        case .budgetExhausted: return "creator_paywall_hub: budget exhausted"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 10 · creator_paywall_hub

    /// Verifies an Ed25519 ticket issued by the creator's own signing service,
    /// then admits the member.
    func paywallVerify(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let member = ENGPayload.string(payload, "member", default: ENGPayload.string(payload, "queue", default: ENGPayload.string(payload, "subscriber")))
        guard !member.isEmpty else { return ENGPayload.missing("member", engine: .creatorPaywallHub, commandID: commandID) }
        let signatureText = ENGPayload.string(payload, "ticket", default: ENGPayload.string(payload, "signature"))
        guard !signatureText.isEmpty else { return ENGPayload.missing("ticket", engine: .creatorPaywallHub, commandID: commandID) }
        guard let publicKey = Self.signingKey(from: document.paywall.ticketPublicKey) else {
            return CommandResult(
                commandID: commandID,
                engine: .creatorPaywallHub,
                ok: false,
                headline: "未配置公钥 · no usable ticket public key.",
                body: "`PaywallConfig.ticketPublicKey` is empty or is not 32 bytes of hex/base64. Until it is set this engine cannot tell a paid ticket from a forged one, so it refuses every ticket instead of admitting anyone.",
                metrics: [
                    "keyConfigured": .bool(false),
                    "errorCategory": .string(CreatorPaywallHubError.noTicketPublicKey.category.rawValue)
                ]
            )
        }
        guard let signature = Self.signatureBytes(signatureText), signature.count == 64 else {
            return CommandResult(
                commandID: commandID,
                engine: .creatorPaywallHub,
                ok: false,
                headline: "票据格式错误 · malformed signature.",
                body: "An Ed25519 signature is 64 bytes, hex or base64url. Nothing was decoded from what arrived.",
                metrics: [
                    "signatureValid": .bool(false),
                    "errorCategory": .string(CreatorPaywallHubError.malformedSignature.category.rawValue)
                ]
            )
        }
        let channel = ENGPayload.string(payload, "channel", default: document.paywall.channelName)
        let tier = ENGPayload.string(payload, "tier", default: "member")
        let expiresAt = ENGPayload.string(payload, "expiresAt")
        let nonce = ENGPayload.string(payload, "nonce", default: ENGPayload.string(payload, "id", default: "static"))
        let message = Self.ticketMessage(member: member, channel: channel, tier: tier, expiresAt: expiresAt, nonce: nonce)
        guard publicKey.isValidSignature(signature, for: Data(message.utf8)) else {
            await emit(
                .engine,
                "paywall: rejected a ticket for \(TextKit.fingerprint(member, length: 10)) — signature did not verify",
                level: .warning,
                payload: ["member": .string(TextKit.fingerprint(member, length: 12)), "verified": .bool(false)]
            )
            return CommandResult(
                commandID: commandID,
                engine: .creatorPaywallHub,
                ok: false,
                headline: "验票失败 · signature rejected.",
                body: "The Ed25519 signature does not match `\(message)`. Either it was signed with a different key, one field differs from what was actually signed, or it is forged. Nothing was released.",
                metrics: [
                    "signatureValid": .bool(false),
                    "errorCategory": .string(CreatorPaywallHubError.signatureRejected.category.rawValue)
                ]
            )
        }
        if !expiresAt.isEmpty, let expires = Date.ppxFromISO8601(expiresAt), expires < Date() {
            return CommandResult(
                commandID: commandID,
                engine: .creatorPaywallHub,
                ok: false,
                headline: "票已过期 · ticket expired.",
                body: "Expired at \(expires.ppxISO8601). The signature was valid, so this is a renewal problem rather than a security one.",
                metrics: [
                    "signatureValid": .bool(true),
                    "expired": .bool(true),
                    "errorCategory": .string(CreatorPaywallHubError.ticketExpired.category.rawValue)
                ]
            )
        }
        var entries = readPaywallLedger()
        let replayKey = "nonce:" + TextKit.fingerprint(nonce, length: 24)
        if entries.contains(where: { $0.id == replayKey }) {
            return CommandResult(
                commandID: commandID,
                engine: .creatorPaywallHub,
                ok: false,
                headline: "重复票据 · replay refused.",
                body: "This ticket's nonce has already been redeemed on this node. Ed25519 verification is stateless, so replay is blocked here by the ledger rather than by the cryptography.",
                metrics: [
                    "signatureValid": .bool(true),
                    "replay": .bool(true),
                    "errorCategory": .string(CreatorPaywallHubError.replayRefused.category.rawValue)
                ]
            )
        }
        entries.append(PaywallEntry(
            id: replayKey,
            kind: "admit",
            member: member,
            amount: 0,
            packet: tier,
            note: "verified ticket for channel \(channel.isEmpty ? "(default)" : channel)",
            at: Date()
        ))
        writePaywallLedger(entries)
        var alreadyAdmitted = false
        await settings.mutate { document in
            if document.paywall.verifiedMembers.contains(member) {
                alreadyAdmitted = true
            } else {
                document.paywall.verifiedMembers.append(member)
            }
        }
        let memberCount = document.paywall.verifiedMembers.count + (alreadyAdmitted ? 0 : 1)
        return CommandResult(
            commandID: commandID,
            engine: .creatorPaywallHub,
            ok: true,
            headline: alreadyAdmitted ? "老会员已复核 · member re-admitted" : "会员已放行 · member admitted",
            body: "Ed25519 verified for tier “\(tier)”\(expiresAt.isEmpty ? "" : ", valid until \(expiresAt)").\n频道 Channel: \(channel.isEmpty ? "(unset)" : channel)\n本节点已验会员 verified members on this node: \(memberCount).\nNames are kept in the settings document because a trace has to be readable by a human without a database; only fingerprints leave this machine in event payloads.",
            metrics: [
                "signatureValid": .bool(true),
                "memberFingerprint": .string(TextKit.fingerprint(member, length: 12)),
                "tier": .string(tier),
                "verifiedMembers": .int(memberCount),
                "replay": .bool(false),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// Per-member fingerprinted distribution, reusing engine 2's GOP slicer.
    func paywallDeliver(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let inputText = ENGPayload.path(payload)
        guard !inputText.isEmpty else { return ENGPayload.missing("input", engine: .creatorPaywallHub, commandID: commandID) }
        var members = ENGPayload.strings(payload, "members")
        if members.isEmpty { members = ENGPayload.strings(payload, "member").isEmpty ? document.paywall.verifiedMembers : ENGPayload.strings(payload, "member") }
        guard !members.isEmpty else {
            return CommandResult(
                commandID: commandID,
                engine: .creatorPaywallHub,
                ok: false,
                headline: "没有会员 · no members to deliver to.",
                body: "Pass `members`, or admit tickets first. The member list is the access control here: the node does not fingerprint copies for names that were never verified.",
                metrics: [
                    "verifiedMembers": .int(document.paywall.verifiedMembers.count),
                    "errorCategory": .string(CreatorPaywallHubError.noMembers.category.rawValue)
                ]
            )
        }
        // Deliberately no gate reservation in this function: every `warroomEmbed`
        // below takes and returns its own heavy slot, and taking one here would
        // deadlock against the single-render slot the memory guard exists to keep.
        var artifacts: [String] = []
        var failures: [String] = []
        let batch = Array(members.prefix(5))
        for member in batch {
            let queueID: Int
            if let existing = document.warroom.queueRegistry[member] {
                queueID = existing
            } else if let assigned = await warroomRegisterIfNeeded(member) {
                queueID = assigned
            } else {
                failures.append("\(member): no free id in the \(document.warroom.payloadBits)-bit codebook")
                continue
            }
            let embedded = await warroomEmbed(payload: .object([
                "input": .string(inputText),
                "queue": .string(member),
                "id": .int(queueID)
            ]), commandID: commandID)
            if embedded.ok {
                artifacts.append(contentsOf: embedded.artifacts)
            } else {
                failures.append("\(member): \(TextKit.truncate(embedded.headline, to: 90))")
            }
        }
        let dropAt = Date()
        await settings.mutate { document in
            document.paywall.lastDropAt = dropAt
        }
        var entries = readPaywallLedger()
        entries.append(PaywallEntry(
            id: "drop:" + TextKit.fingerprint("\(inputText)|\(batch.joined(separator: ","))|\(dropAt.timeIntervalSince1970)", length: 20),
            kind: "drop",
            member: batch.joined(separator: ","),
            amount: artifacts.count,
            packet: ENGPayload.string(payload, "release", default: "ad-hoc"),
            note: "\(artifacts.count) fingerprinted copy(ies)",
            at: dropAt
        ))
        writePaywallLedger(entries)
        return CommandResult(
            commandID: commandID,
            engine: .creatorPaywallHub,
            ok: !artifacts.isEmpty,
            headline: "分发完成 · \(artifacts.count) fingerprinted copy(ies) for \(batch.count) member(s)",
            body: (artifacts.isEmpty ? "No copy was produced." : artifacts.joined(separator: "\n"))
                + (failures.isEmpty ? "" : "\n\n失败 Failures:\n" + failures.joined(separator: "\n"))
                + "\n\n每个副本嵌入该会员编号的 GOP 时序水印（引擎 2 的切片器），日后在别处发现泄露片段即可用 `warroom.trace` 反查编号。"
                + "\nHonest limit: the mark lives in keyframe timing, so a transcode plus aggressive frame dropping weakens it and a full re-encode can destroy it. This is traceability, not prevention — nothing here stops a copy, it identifies who made it."
                + (members.count > batch.count ? "\n\nBatch capped at 5 members: \(members.count - batch.count) still queued (each copy is a separate ffmpeg render)." : ""),
            artifacts: artifacts,
            metrics: [
                "requested": .int(members.count),
                "served": .int(batch.count),
                "copies": .int(artifacts.count),
                "failures": .int(failures.count),
                "payloadBits": .int(document.warroom.payloadBits),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// Red-packet redemption: deterministic amounts, idempotent per member+packet.
    func paywallClaim(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let member = ENGPayload.string(payload, "member", default: ENGPayload.string(payload, "queue"))
        let packet = ENGPayload.string(payload, "packet", default: ENGPayload.string(payload, "packetID"))
        guard !member.isEmpty, !packet.isEmpty else {
            return ENGPayload.missing(member.isEmpty ? "member" : "packet", engine: .creatorPaywallHub, commandID: commandID)
        }
        guard document.paywall.verifiedMembers.contains(member) || ENGPayload.bool(payload, "allowUnverified", default: false) else {
            return CommandResult(
                commandID: commandID,
                engine: .creatorPaywallHub,
                ok: false,
                headline: "未验票 · member not admitted.",
                body: "“\(member)” has no verified ticket on this node, so the packet is held. Run `verify` first, or pass `allowUnverified` deliberately if you are testing.",
                metrics: [
                    "verifiedMembers": .int(document.paywall.verifiedMembers.count),
                    "errorCategory": .string(CreatorPaywallHubError.memberNotAdmitted.category.rawValue)
                ]
            )
        }
        var entries = readPaywallLedger()
        let key = "claim:" + TextKit.fingerprint("\(packet)|\(member)", length: 24)
        if let existing = entries.first(where: { $0.id == key }) {
            return CommandResult(
                commandID: commandID,
                engine: .creatorPaywallHub,
                ok: true,
                headline: "已领取（幂等） · already claimed: \(existing.amount) pts",
                body: "The same packet/member pair was redeemed at \(existing.at.ppxISO8601). The original amount is returned, so a retry after a dropped message cannot double-pay.",
                metrics: ["amount": .int(existing.amount), "idempotentReplay": .bool(true)]
            )
        }
        let spent = entries.filter { $0.kind == "claim" }.reduce(0) { $0 + $1.amount }
        let remaining = max(0, document.paywall.redPacketBudgetPoints - spent)
        guard remaining > 0 else {
            return CommandResult(
                commandID: commandID,
                engine: .creatorPaywallHub,
                ok: false,
                headline: "红包已发完 · budget exhausted.",
                body: "\(spent) of \(document.paywall.redPacketBudgetPoints) points distributed. Raise the budget or open another packet.",
                metrics: [
                    "spent": .int(spent),
                    "budget": .int(document.paywall.redPacketBudgetPoints),
                    "errorCategory": .string(CreatorPaywallHubError.budgetExhausted.category.rawValue)
                ]
            )
        }
        // Deterministic split: the amount is a pure function of (packet, member), so
        // the creator's service can predict and audit every payout without the node
        // holding RNG state that could diverge, replay, or be bribed.
        let digest = Digest.sha256Bytes(Data("popopx-redpacket|\(packet)|\(member)".utf8))
        var cursor: UInt64 = 0
        for byte in digest.prefix(8) { cursor = (cursor << 8) | UInt64(byte) }
        let ceiling = max(1, min(ENGPayload.int(payload, "maxPerClaim", default: 200), remaining))
        let amount = min(remaining, 1 + Int(cursor % UInt64(ceiling)))
        entries.append(PaywallEntry(
            id: key,
            kind: "claim",
            member: member,
            amount: amount,
            packet: packet,
            note: "deterministic split of a \(ceiling)-point cap",
            at: Date()
        ))
        writePaywallLedger(entries)
        return CommandResult(
            commandID: commandID,
            engine: .creatorPaywallHub,
            ok: true,
            headline: "红包已入账 · \(amount) pts to \(member)",
            body: "Packet \(packet): \(amount) points, leaving \(max(0, remaining - amount)) of \(document.paywall.redPacketBudgetPoints) in the budget.\nThe amount comes from SHA-256(\\\"popopx-redpacket|packet|member\\\") modulo the cap, so the same pair always yields the same figure and a replay cannot inflate it; the ledger row makes a second claim a no-op.",
            metrics: [
                "amount": .int(amount),
                "remainingBudget": .int(max(0, remaining - amount)),
                "claims": .int(entries.filter { $0.kind == "claim" }.count),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// Membership, budget and drop history in one card.
    func paywallStatus(commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let entries = readPaywallLedger()
        let claims = entries.filter { $0.kind == "claim" }
        let drops = entries.filter { $0.kind == "drop" }
        let admits = entries.filter { $0.kind == "admit" }
        let spent = claims.reduce(0) { $0 + $1.amount }
        let recent = entries.suffix(8).reversed().map { entry in
            "· \(entry.at.ppxISO8601) \(entry.kind) \(TextKit.truncate(entry.member, to: 22)) \(entry.amount) pts"
        }.joined(separator: "\n")
        return CommandResult(
            commandID: commandID,
            engine: .creatorPaywallHub,
            ok: true,
            headline: "付费枢纽 · \(document.paywall.verifiedMembers.count) members, \(spent)/\(document.paywall.redPacketBudgetPoints) pts used",
            body: """
            频道 Channel: \(document.paywall.channelName.isEmpty ? "(unset)" : document.paywall.channelName)
            验票密钥 Ticket key: \(document.paywall.ticketPublicKey.isEmpty ? "未配置 — 所有验票都会被拒绝 (unset, so every ticket is refused)" : "configured (\(document.paywall.ticketPublicKey.count) chars)")
            会员 Members: \(document.paywall.verifiedMembers.prefix(20).joined(separator: ", "))\(document.paywall.verifiedMembers.count > 20 ? " …" : "")
            台账 Ledger: \(admits.count) admissions, \(drops.count) drops, \(claims.count) red-packet claims
            预算 Budget: \(spent) spent, \(max(0, document.paywall.redPacketBudgetPoints - spent)) remaining
            上次分发 Last drop: \(document.paywall.lastDropAt?.ppxISO8601 ?? "never")
            水印容量 Watermark capacity: \(document.warroom.payloadBits) bits → \(1 << document.warroom.payloadBits) distinguishable copies

            最近 Recent:
            \(recent.isEmpty ? "—" : recent)
            """,
            metrics: [
                "verifiedMembers": .int(document.paywall.verifiedMembers.count),
                "admissions": .int(admits.count),
                "drops": .int(drops.count),
                "claims": .int(claims.count),
                "spentPoints": .int(spent),
                "budgetPoints": .int(document.paywall.redPacketBudgetPoints),
                "ticketKeyConfigured": .bool(!document.paywall.ticketPublicKey.isEmpty),
                "payloadBits": .int(document.warroom.payloadBits),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// Registers a member in engine 2's queue table if there is id space left, so
    /// the hub can fingerprint without a separate manual `assign` round-trip.
    func warroomRegisterIfNeeded(_ member: String) async -> Int? {
        let document = await settings.current()
        let capacity = 1 << document.warroom.payloadBits
        let used = Set(document.warroom.queueRegistry.values)
        var candidate = 0
        while used.contains(candidate), candidate < capacity - 1 { candidate += 1 }
        guard candidate < capacity, !used.contains(candidate) else { return nil }
        let assigned = candidate
        await settings.mutate { document in
            document.warroom.queueRegistry[member] = assigned
        }
        return assigned
    }

    /// The canonical ticket message. Both ends must build it identically, so the
    /// field order and the separator are part of the wire format, not an
    /// implementation detail.
    static func ticketMessage(member: String, channel: String, tier: String, expiresAt: String, nonce: String) -> String {
        "ppx-ticket-v1|\(member)|\(channel)|\(tier)|\(expiresAt)|\(nonce)"
    }

    /// Accepts an Ed25519 public key as hex or base64/base64url.
    static func signingKey(from text: String) -> Curve25519.Signing.PublicKey? {
        guard let raw = signatureBytes(text), raw.count == 32 else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
    }

    /// Hex or base64url byte decoding, shared by the key and the signature.
    static func signatureBytes(_ text: String) -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if (trimmed.count == 64 || trimmed.count == 128), trimmed.allSatisfy({ $0.isHexDigit }) {
            var bytes: [UInt8] = []
            var index = trimmed.startIndex
            while index < trimmed.endIndex {
                let next = trimmed.index(index, offsetBy: 2, limitedBy: trimmed.endIndex) ?? trimmed.endIndex
                guard let byte = UInt8(trimmed[index..<next], radix: 16) else { return nil }
                bytes.append(byte)
                index = next
            }
            return Data(bytes)
        }
        return TextKit.base64URLDecode(trimmed)
    }

    func readPaywallLedger() -> [PaywallEntry] {
        ENGFiles.readJSON([PaywallEntry].self, at: paywallLedgerURL) ?? []
    }

    func writePaywallLedger(_ entries: [PaywallEntry]) {
        _ = ENGFiles.writeJSON(Array(entries.suffix(2_000)), to: paywallLedgerURL)
    }

    /// One ledger row: an admission, a fingerprinted drop, or a red-packet claim.
    struct PaywallEntry: Codable, Sendable {
        var id: String
        var kind: String
        var member: String
        var amount: Int
        var packet: String
        var note: String
        var at: Date
    }
}
