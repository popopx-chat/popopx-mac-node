//
//  ScheduleNegotiationEngine.swift
//  PopopxMacNode — the local half of a two-party meeting negotiation.
//
//  The state machine is the protocol's: `propose_slots` → `counter_slots` →
//  `consensus_reached` → `confirmed` / `declined`. This node only ever names
//  windows it has re-checked against its own calendars, and it only ever writes
//  after the owner's HMAC receipt has been authorized and consumed:
//
//      propose/counter ─→ consensus ─→ OneShotApprovalGate(kind schedule.negotiate)
//                                          │ approve                │ reject
//                                          ▼                        ▼
//                                  authorise (consumes)          ownerDeclined
//                                          │
//                                          ▼
//                                    calendar write  (exactly once)
//
//  A consensus is re-verified every time it is adopted — a peer that names a
//  slot this node never offered gets a counter, not a write. A consumed
//  approval cannot be replayed: the gate answers `.alreadyUsed` on the second
//  `authorize`, and the engine marks the session terminal after one write.
//
//  Sessions are memory-only. A restart drops every negotiation whose write did
//  not happen, which matches the gate's "a reboot must not leave a live
//  authorization behind".
//

import Foundation

// MARK: - State

public enum ScheduleNegotiationState: String, Codable, Sendable, CaseIterable {
    case negotiating
    case awaitingOwnerApproval = "awaiting_owner_approval"
    case confirmed
    case declined
    case ownerDeclined = "owner_declined"
    case expired
    case writeFailed = "write_failed"

    public var isTerminal: Bool {
        switch self {
        case .negotiating, .awaitingOwnerApproval: return false
        case .confirmed, .declined, .ownerDeclined, .expired, .writeFailed: return true
        }
    }
}

/// The session as the console may see it. The approval *receipt* is deliberately
/// absent: it travels to the owner's phone on the card and comes back in the
/// decision, and a poll payload is not a place to park a capability.
public struct ScheduleNegotiationSession: Sendable, Equatable {
    public var id: String
    public var state: ScheduleNegotiationState
    public var round: Int
    public var timezone: String
    public var peerSlots: [ScheduleSlot]
    public var ourSlots: [ScheduleSlot]
    public var agreed: ScheduleSlot?
    public var approvalID: String?
    public var meetingUID: String
    public var summary: String
    public var peerConfirmed: Bool
    public var source: String
    public var detail: String
    public var createdAt: Date
    public var updatedAt: Date
}

public struct ScheduleNegotiationOutcome: Sendable, Equatable {
    public var ok: Bool
    public var negotiationID: String
    public var state: ScheduleNegotiationState?
    public var detail: String
    public var reply: ScheduleNegotiationFrame?
    public var approval: ScheduleApprovalCard?
    public var confirmation: ScheduleConfirmationCard?

    public init(
        ok: Bool,
        negotiationID: String = "",
        state: ScheduleNegotiationState? = nil,
        detail: String,
        reply: ScheduleNegotiationFrame? = nil,
        approval: ScheduleApprovalCard? = nil,
        confirmation: ScheduleConfirmationCard? = nil
    ) {
        self.ok = ok
        self.negotiationID = negotiationID
        self.state = state
        self.detail = detail
        self.reply = reply
        self.approval = approval
        self.confirmation = confirmation
    }
}

// MARK: - Engine

public actor ScheduleNegotiationEngine {
    /// One gate per node with this kind: switching negotiation off cancels by
    /// prefix, and no other capability can mint a receipt that authorizes it.
    public static let approvalKind = "schedule.negotiate"
    public static let meetingSummary = "POPOPX 协商会议 / POPOPX negotiated meeting"

    private struct Session {
        var id: String
        var state: ScheduleNegotiationState
        var round: Int
        var timezone: String
        var peerSlots: [ScheduleSlot]
        var ourSlots: [ScheduleSlot]
        var agreed: ScheduleSlot?
        var approvalID: String?
        var approvalReceipt: String?
        var meetingUID: String
        var summary: String
        var peerConfirmed: Bool
        var source: String
        var detail: String
        var createdAt: Date
        var updatedAt: Date
        var terminalAt: Date?

        var view: ScheduleNegotiationSession {
            ScheduleNegotiationSession(
                id: id,
                state: state,
                round: round,
                timezone: timezone,
                peerSlots: peerSlots,
                ourSlots: ourSlots,
                agreed: agreed,
                approvalID: approvalID,
                meetingUID: meetingUID,
                summary: summary,
                peerConfirmed: peerConfirmed,
                source: source,
                detail: detail,
                createdAt: createdAt,
                updatedAt: updatedAt
            )
        }
    }

    private var config: ScheduleNegotiationConfig
    private var preferences: ScheduleNegotiationPreferences
    private let availability: any ScheduleAvailabilityProviding
    private let writer: any ScheduleCalendarWriting
    private let clock: AssistantClock
    private let gate: OneShotApprovalGate
    private var sessions: [String: Session] = [:]

    public init(
        config: ScheduleNegotiationConfig,
        preferences: ScheduleNegotiationPreferences,
        availability: any ScheduleAvailabilityProviding,
        writer: any ScheduleCalendarWriting,
        signer: OneShotApprovalSigner,
        clock: AssistantClock = SystemAssistantClock()
    ) {
        let normalised = config.normalised
        self.config = normalised
        self.preferences = preferences
        self.availability = availability
        self.writer = writer
        self.clock = clock
        // The gate's lifetime is fixed at construction; `update` cannot widen it.
        self.gate = OneShotApprovalGate(
            signer: signer,
            clock: clock,
            lifetime: normalised.approvalLifetime
        )
    }

    // MARK: Configuration

    /// Switching negotiation off cancels every pending approval and closes every
    /// open session, so a card minted a minute ago cannot outlive the switch.
    public func update(config: ScheduleNegotiationConfig, preferences: ScheduleNegotiationPreferences) async {
        self.config = config.normalised
        self.preferences = preferences
        guard !self.config.enabled else { return }
        let now = clock.now
        _ = await gate.cancelPending(kindPrefix: Self.approvalKind, now: now)
        for (id, session) in sessions where !session.state.isTerminal {
            var closed = session
            closed.state = .declined
            closed.detail = "日程协商已关闭 / schedule negotiation was switched off"
            closed.updatedAt = now
            closed.terminalAt = now
            sessions[id] = closed
        }
    }

    // MARK: Reading

    public func session(id: String) async -> ScheduleNegotiationSession? {
        let now = clock.now
        guard var session = sessions[id] else { return nil }
        if session.state == .awaitingOwnerApproval, let approvalID = session.approvalID {
            let gateState = await gate.state(id: approvalID, now: now)
            if gateState == .expired {
                session.state = .expired
                session.detail = "审批已过期 / the approval expired"
                session.updatedAt = now
                session.terminalAt = now
                sessions[id] = session
            }
        }
        return session.view
    }

    public func allSessions() -> [ScheduleNegotiationSession] {
        sessions.values.map(\.view).sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: Receiving frames

    /// Parses and processes one forwarded frame. A malformed payload is an
    /// outcome, not a crash: the phone's session is a long-lived channel.
    public func receive(json: String, source: String = "phone") async -> ScheduleNegotiationOutcome {
        do {
            let frame = try ScheduleNegotiationFrame.decode(json: json)
            return await receive(frame: frame, source: source)
        } catch {
            return ScheduleNegotiationOutcome(
                ok: false,
                detail: (error as? ScheduleNegotiationError)?.description ?? String(describing: error)
            )
        }
    }

    public func receive(frame: ScheduleNegotiationFrame, source: String = "phone") async -> ScheduleNegotiationOutcome {
        let now = clock.now
        await prune(now: now)
        guard config.enabled else {
            return ScheduleNegotiationOutcome(
                ok: false,
                negotiationID: frame.sessionID,
                detail: ScheduleNegotiationError.disabled.description
            )
        }
        if let refusal = validationFailure(for: frame, now: now) {
            return ScheduleNegotiationOutcome(
                ok: false,
                negotiationID: frame.sessionID,
                state: sessions[frame.sessionID]?.state,
                detail: ScheduleNegotiationError.invalidFrame(refusal).description
            )
        }
        switch frame.type {
        case .proposeSlots, .counterSlots:
            return await negotiate(frame, source: source, now: now)
        case .consensusReached:
            return await peerConsensus(frame, source: source, now: now)
        case .confirmed:
            return peerConfirmation(frame, source: source, now: now)
        case .declined:
            return await peerDecline(frame, source: source, now: now)
        }
    }

    // MARK: Negotiating

    private func negotiate(
        _ frame: ScheduleNegotiationFrame,
        source: String,
        now: Date
    ) async -> ScheduleNegotiationOutcome {
        var session: Session
        if var existing = sessions[frame.sessionID] {
            switch existing.state {
            case .confirmed:
                return outcome(
                    ok: false, id: existing.id, state: .confirmed,
                    detail: "协商已确认，不能重新开价 / the negotiation is already confirmed"
                )
            case .ownerDeclined, .expired:
                return outcome(
                    ok: false, id: existing.id, state: existing.state,
                    detail: "协商已结束 / the negotiation is closed"
                )
            case .declined, .writeFailed:
                guard frame.type == .proposeSlots else {
                    return outcome(
                        ok: false, id: existing.id, state: existing.state,
                        detail: "协商已结束，需以 propose_slots 重新开启 / the negotiation is closed; reopen it with propose_slots"
                    )
                }
                existing.round = 0
                existing.agreed = nil
                existing.approvalID = nil
                existing.approvalReceipt = nil
                existing.peerConfirmed = false
                existing.terminalAt = nil
                existing.state = .negotiating
            case .negotiating, .awaitingOwnerApproval:
                break
            }
            session = existing
        } else {
            guard frame.type == .proposeSlots else {
                return outcome(
                    ok: false, id: frame.sessionID,
                    detail: "未知协商，只有 propose_slots 可以开启新会话 / unknown negotiation; only propose_slots can open one"
                )
            }
            guard makeRoom(now: now) else {
                return outcome(ok: false, id: frame.sessionID, detail: ScheduleNegotiationError.queueFull.description)
            }
            session = Session(
                id: frame.sessionID,
                state: .negotiating,
                round: frame.round,
                timezone: frame.timezone,
                peerSlots: [],
                ourSlots: [],
                agreed: nil,
                approvalID: nil,
                approvalReceipt: nil,
                meetingUID: Self.meetingUID(),
                summary: Self.meetingSummary,
                peerConfirmed: false,
                source: source,
                detail: "",
                createdAt: now,
                updatedAt: now,
                terminalAt: nil
            )
        }

        // A stale counter cannot un-agree a slot this node already holds.
        if frame.type == .counterSlots, frame.round < session.round {
            return outcome(
                ok: false, id: session.id, state: session.state,
                detail: ScheduleNegotiationError.staleRound.description
            )
        }
        // A new offer invalidates an approval minted for the previous consensus.
        if session.state == .awaitingOwnerApproval, let approvalID = session.approvalID {
            _ = await gate.cancel(id: approvalID, now: now)
            session.approvalID = nil
            session.approvalReceipt = nil
        }

        session.state = .negotiating
        session.round = max(session.round, frame.round)
        session.timezone = frame.timezone
        session.source = source
        session.peerSlots = Self.deduplicated(frame.slots)
        session.updatedAt = now

        guard let window = Self.negotiationWindow(
            peerSlots: session.peerSlots,
            now: now,
            horizonDays: config.horizonDays,
            lookaheadDays: config.counterLookaheadDays
        ) else {
            return await decline(&session, reason: "window", detail: "时间窗超出上限 / the proposed window is out of range", now: now)
        }
        let minutes = meetingMinutes
        let free = await availability.freeSlots(
            window: window,
            durationMinutes: minutes,
            preferences: preferences
        )
        guard free.ok else {
            return await decline(
                &session,
                reason: "no_availability",
                detail: free.refusal ?? "无法计算空闲时段 / availability is unavailable",
                now: now
            )
        }

        let offers = SchedulePrivacyWall.offers(
            from: free.slots,
            meetingMinutes: minutes,
            maximum: config.maximumSlotsPerFrame
        )
        session.ourSlots = offers

        let common = SchedulePrivacyWall.common(
            peer: session.peerSlots,
            mine: free.slots,
            minimumMinutes: minutes
        )
        if let agreed = common.first {
            return await reachConsensus(&session, agreed: agreed, now: now)
        }

        guard !offers.isEmpty else {
            return await decline(
                &session,
                reason: "no_availability",
                detail: "该时间窗内没有可用的空闲时段 / no free window was found inside the proposal",
                now: now
            )
        }
        guard session.round < config.maximumRounds else {
            return await decline(
                &session,
                reason: "round_limit",
                detail: "已到最大轮次仍未收敛 / no consensus after \(config.maximumRounds) rounds",
                now: now
            )
        }

        session.round += 1
        session.detail = "已反提议 \(offers.count) 个时段 / counter-offered \(offers.count) slot(s)"
        session.updatedAt = now
        sessions[session.id] = session
        let reply = ScheduleNegotiationFrame(
            type: .counterSlots,
            sessionID: session.id,
            round: session.round,
            timezone: preferences.timezoneIdentifier,
            slots: offers
        )
        return outcome(ok: true, id: session.id, state: .negotiating, detail: session.detail, reply: reply)
    }

    /// A peer's `consensus_reached` is re-verified against this node's own
    /// calendars before it is adopted: the peer names the slot, the calendars
    /// decide whether the owner is actually free at that instant.
    private func peerConsensus(
        _ frame: ScheduleNegotiationFrame,
        source: String,
        now: Date
    ) async -> ScheduleNegotiationOutcome {
        guard var session = sessions[frame.sessionID] else {
            return outcome(ok: false, id: frame.sessionID, detail: ScheduleNegotiationError.unknownNegotiation.description)
        }
        switch session.state {
        case .confirmed:
            return outcome(ok: true, id: session.id, state: .confirmed, detail: "协商已确认 / the negotiation is already confirmed")
        case .ownerDeclined, .declined, .expired, .writeFailed:
            return outcome(ok: false, id: session.id, state: session.state, detail: "协商已结束 / the negotiation is closed")
        case .negotiating, .awaitingOwnerApproval:
            break
        }
        guard let peerSlot = frame.slots.first else {
            return outcome(ok: false, id: session.id, state: session.state, detail: ScheduleNegotiationError.invalidFrame("consensus").description)
        }
        if session.state == .awaitingOwnerApproval, session.agreed == peerSlot {
            return outcome(
                ok: true, id: session.id, state: .awaitingOwnerApproval,
                detail: "该时段已在等待主人批准 / that slot is already awaiting the owner's approval"
            )
        }
        if session.state == .awaitingOwnerApproval, let approvalID = session.approvalID {
            _ = await gate.cancel(id: approvalID, now: now)
            session.approvalID = nil
            session.approvalReceipt = nil
        }
        session.round = max(session.round, frame.round)
        session.timezone = frame.timezone
        session.peerSlots = [peerSlot]
        session.source = source
        session.updatedAt = now

        guard let window = Self.negotiationWindow(
            peerSlots: [peerSlot],
            now: now,
            horizonDays: config.horizonDays,
            lookaheadDays: config.counterLookaheadDays
        ) else {
            return await decline(&session, reason: "window", detail: "时间窗超出上限 / the named window is out of range", now: now)
        }
        let minutes = meetingMinutes
        let free = await availability.freeSlots(
            window: window,
            durationMinutes: minutes,
            preferences: preferences
        )
        guard free.ok else {
            return await decline(
                &session,
                reason: "no_availability",
                detail: free.refusal ?? "无法计算空闲时段 / availability is unavailable",
                now: now
            )
        }
        if SchedulePrivacyWall.contained(peerSlot, in: free.slots, minimumMinutes: minutes) {
            return await reachConsensus(&session, agreed: peerSlot, now: now)
        }
        // The named slot is not free: counter with what the same window offers.
        let offers = SchedulePrivacyWall.offers(
            from: free.slots,
            meetingMinutes: minutes,
            maximum: config.maximumSlotsPerFrame
        )
        session.ourSlots = offers
        guard !offers.isEmpty else {
            return await decline(
                &session,
                reason: "no_availability",
                detail: "该时段主人没有空 / the owner is not free at the named slot",
                now: now
            )
        }
        guard session.round < config.maximumRounds else {
            return await decline(
                &session,
                reason: "round_limit",
                detail: "已到最大轮次仍未收敛 / no consensus after \(config.maximumRounds) rounds",
                now: now
            )
        }
        session.state = .negotiating
        session.round += 1
        session.detail = "对方提议的时段不可用，已反提议 / the named slot is busy; counter-offered"
        session.updatedAt = now
        sessions[session.id] = session
        let reply = ScheduleNegotiationFrame(
            type: .counterSlots,
            sessionID: session.id,
            round: session.round,
            timezone: preferences.timezoneIdentifier,
            slots: offers
        )
        return outcome(ok: true, id: session.id, state: .negotiating, detail: session.detail, reply: reply)
    }

    private func peerConfirmation(
        _ frame: ScheduleNegotiationFrame,
        source: String,
        now: Date
    ) -> ScheduleNegotiationOutcome {
        guard var session = sessions[frame.sessionID] else {
            return outcome(ok: false, id: frame.sessionID, detail: ScheduleNegotiationError.unknownNegotiation.description)
        }
        switch session.state {
        case .confirmed:
            return outcome(ok: true, id: session.id, state: .confirmed, detail: "协商已确认 / the negotiation is confirmed")
        case .awaitingOwnerApproval, .negotiating:
            session.peerConfirmed = true
            session.source = source
            session.updatedAt = now
            session.detail = session.state == .awaitingOwnerApproval
                ? "对方已确认时段，等待主人批准 / the peer confirmed; awaiting the owner's approval"
                : "对方确认了一个尚未达成共识的时段 / the peer confirmed before consensus"
            sessions[session.id] = session
            return outcome(ok: true, id: session.id, state: session.state, detail: session.detail)
        case .ownerDeclined, .declined, .expired, .writeFailed:
            return outcome(ok: false, id: session.id, state: session.state, detail: "协商已结束 / the negotiation is closed")
        }
    }

    private func peerDecline(
        _ frame: ScheduleNegotiationFrame,
        source: String,
        now: Date
    ) async -> ScheduleNegotiationOutcome {
        guard var session = sessions[frame.sessionID] else {
            return outcome(ok: false, id: frame.sessionID, detail: ScheduleNegotiationError.unknownNegotiation.description)
        }
        guard !session.state.isTerminal else {
            return outcome(ok: false, id: session.id, state: session.state, detail: "协商已结束 / the negotiation is closed")
        }
        if session.state == .awaitingOwnerApproval, let approvalID = session.approvalID {
            _ = await gate.cancel(id: approvalID, now: now)
        }
        session.approvalID = nil
        session.approvalReceipt = nil
        session.state = .declined
        session.source = source
        session.detail = "对方拒绝 / the peer declined"
        session.updatedAt = now
        session.terminalAt = now
        sessions[session.id] = session
        return outcome(ok: true, id: session.id, state: .declined, detail: session.detail)
    }

    private func reachConsensus(
        _ session: inout Session,
        agreed: ScheduleSlot,
        now: Date
    ) async -> ScheduleNegotiationOutcome {
        session.agreed = agreed
        session.state = .awaitingOwnerApproval
        session.updatedAt = now
        let reply = ScheduleNegotiationFrame(
            type: .consensusReached,
            sessionID: session.id,
            round: session.round,
            timezone: session.timezone,
            slots: [agreed]
        )
        let digest = Self.approvalDigest(sessionID: session.id, slot: agreed, timezone: session.timezone)
        do {
            let ticket = try await gate.request(
                kind: Self.approvalKind,
                target: session.id,
                digest: digest,
                title: "写入协商日程 / write the negotiated meeting",
                detail: Self.display(agreed, zone: Self.zone(session.timezone)),
                now: now
            )
            session.approvalID = ticket.id
            session.approvalReceipt = ticket.receipt
            session.detail = "已达成共识，等待主人批准 / consensus reached; awaiting the owner's approval"
            sessions[session.id] = session
            return outcome(
                ok: true,
                id: session.id,
                state: .awaitingOwnerApproval,
                detail: session.detail,
                reply: reply,
                approval: approvalCard(session: session, ticket: ticket)
            )
        } catch {
            session.state = .writeFailed
            session.detail = "审批卡生成失败 / approval card refused: \(Self.describe(error))"
            session.updatedAt = now
            session.terminalAt = now
            sessions[session.id] = session
            return outcome(ok: false, id: session.id, state: .writeFailed, detail: session.detail, reply: reply)
        }
    }

    private func decline(
        _ session: inout Session,
        reason: String,
        detail: String,
        now: Date
    ) async -> ScheduleNegotiationOutcome {
        if session.state == .awaitingOwnerApproval, let approvalID = session.approvalID {
            _ = await gate.cancel(id: approvalID, now: now)
            session.approvalID = nil
            session.approvalReceipt = nil
        }
        session.state = .declined
        session.detail = detail
        session.updatedAt = now
        session.terminalAt = now
        sessions[session.id] = session
        let reply = ScheduleNegotiationFrame(
            type: .declined,
            sessionID: session.id,
            round: session.round,
            timezone: session.timezone,
            reason: reason
        )
        return outcome(ok: false, id: session.id, state: .declined, detail: detail, reply: reply)
    }

    private func approvalCard(session: Session, ticket: OneShotApprovalTicket) -> ScheduleApprovalCard {
        let slot = session.agreed ?? ScheduleSlot(start: ticket.card.createdAt, end: ticket.card.createdAt)
        return ScheduleApprovalCard(
            negotiationID: session.id,
            approvalID: ticket.id,
            receipt: ticket.receipt,
            timezone: session.timezone,
            slot: slot,
            meetingMinutes: slot.minutes,
            title: ticket.card.title,
            detail: ticket.card.detail,
            createdAt: ticket.card.createdAt,
            expiresAt: ticket.card.expiresAt,
            approveCommand: ScheduleNegotiationCommand.approveCommand(negotiationID: session.id, receipt: ticket.receipt),
            rejectCommand: ScheduleNegotiationCommand.rejectCommand(negotiationID: session.id, receipt: ticket.receipt)
        )
    }

    // MARK: Owner decision

    /// The owner's click, arriving on the paired session with the receipt the
    /// card carried. Approval consumes the receipt and writes once; rejection
    /// never reaches the writer. Both are single-use.
    @discardableResult
    public func decide(
        negotiationID: String,
        verb: String,
        receipt: String
    ) async throws -> ScheduleNegotiationOutcome {
        let now = clock.now
        await prune(now: now)
        guard var session = sessions[negotiationID] else {
            throw ScheduleNegotiationError.unknownNegotiation
        }
        let clean = verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard clean == "approve" || clean == "reject" else {
            throw ScheduleNegotiationError.invalidRequest("verb")
        }
        guard session.state == .awaitingOwnerApproval,
              let approvalID = session.approvalID,
              let agreed = session.agreed else {
            if session.state == .confirmed { throw ScheduleNegotiationError.sessionClosed }
            throw ScheduleNegotiationError.noConsensus
        }

        do {
            _ = try await gate.decide(id: approvalID, verb: clean, receipt: receipt, now: now)
        } catch {
            markExpiredIfNeeded(&session, error: error, now: now)
            throw error
        }

        if clean == "reject" {
            session.state = .ownerDeclined
            session.detail = "主人已拒绝写入 / the owner declined the write"
            session.updatedAt = now
            session.terminalAt = now
            sessions[negotiationID] = session
            return outcome(ok: true, id: session.id, state: .ownerDeclined, detail: session.detail)
        }

        // Consume the approval before the write: a replayed receipt must find
        // `.alreadyUsed` even if the write itself failed halfway.
        do {
            _ = try await gate.authorize(
                id: approvalID,
                receipt: receipt,
                kind: Self.approvalKind,
                target: session.id,
                digest: Self.approvalDigest(sessionID: session.id, slot: agreed, timezone: session.timezone),
                now: now
            )
        } catch {
            markExpiredIfNeeded(&session, error: error, now: now)
            throw error
        }

        let meeting = ScheduleMeeting(
            negotiationID: session.id,
            uid: session.meetingUID,
            start: agreed.start,
            end: agreed.end,
            timeZoneIdentifier: session.timezone,
            summary: session.summary,
            note: "POPOPX 双人协商 · \(session.id)"
        )
        let writeOutcome = await writer.write(meeting)
        switch writeOutcome {
        case .written(let identifier):
            session.state = .confirmed
            session.detail = "已写入日历 / written to the calendar"
            session.updatedAt = now
            session.terminalAt = now
            sessions[negotiationID] = session
            let confirmation = ScheduleConfirmationCard(
                negotiationID: session.id,
                uid: session.meetingUID,
                timezone: session.timezone,
                slot: agreed,
                meetingMinutes: agreed.minutes,
                status: "written",
                title: "协商日程已写入 / the negotiated meeting is on the calendar",
                detail: "\(Self.display(agreed, zone: Self.zone(session.timezone))) · \(identifier)",
                createdAt: now
            )
            let reply = ScheduleNegotiationFrame(
                type: .confirmed,
                sessionID: session.id,
                round: session.round,
                timezone: session.timezone,
                slots: [agreed]
            )
            return outcome(
                ok: true,
                id: session.id,
                state: .confirmed,
                detail: session.detail,
                reply: reply,
                confirmation: confirmation
            )
        case .refused(let reason):
            session.state = .writeFailed
            session.detail = "授权已消费，写入被拒 / the approval was consumed and the write was refused: \(reason)"
            session.updatedAt = now
            session.terminalAt = now
            sessions[negotiationID] = session
            let confirmation = ScheduleConfirmationCard(
                negotiationID: session.id,
                uid: session.meetingUID,
                timezone: session.timezone,
                slot: agreed,
                meetingMinutes: agreed.minutes,
                status: "refused",
                title: "日历写入被拒 / the calendar refused the write",
                detail: reason,
                createdAt: now
            )
            return outcome(
                ok: false,
                id: session.id,
                state: .writeFailed,
                detail: session.detail,
                confirmation: confirmation
            )
        }
    }

    private func markExpiredIfNeeded(_ session: inout Session, error: Error, now: Date) {
        guard let refusal = error as? OneShotApprovalError, refusal == .expired else { return }
        session.state = .expired
        session.detail = "审批已过期 / the approval expired"
        session.updatedAt = now
        session.terminalAt = now
        sessions[session.id] = session
    }

    // MARK: Helpers

    private var meetingMinutes: Int {
        min(
            max(preferences.meetingMinutes, config.minimumMeetingMinutes),
            config.maximumMeetingMinutes
        )
    }

    private func outcome(
        ok: Bool,
        id: String,
        state: ScheduleNegotiationState? = nil,
        detail: String,
        reply: ScheduleNegotiationFrame? = nil,
        approval: ScheduleApprovalCard? = nil,
        confirmation: ScheduleConfirmationCard? = nil
    ) -> ScheduleNegotiationOutcome {
        ScheduleNegotiationOutcome(
            ok: ok,
            negotiationID: id,
            state: state,
            detail: detail,
            reply: reply,
            approval: approval,
            confirmation: confirmation
        )
    }

    private func makeRoom(now: Date) -> Bool {
        guard sessions.count >= config.maximumSessions else { return true }
        guard let oldest = sessions.values.filter(\.state.isTerminal).min(by: { $0.updatedAt < $1.updatedAt }) else {
            return false
        }
        sessions.removeValue(forKey: oldest.id)
        return true
    }

    private func prune(now: Date) async {
        let retention = TimeInterval(config.retentionHours * 3_600)
        for (id, session) in sessions {
            var current = session
            if current.state == .awaitingOwnerApproval, let approvalID = current.approvalID {
                let gateState = await gate.state(id: approvalID, now: now)
                if gateState == .expired {
                    current.state = .expired
                    current.detail = "审批已过期 / the approval expired"
                    current.updatedAt = now
                    current.terminalAt = now
                    sessions[id] = current
                }
            }
            if current.state.isTerminal,
               now.timeIntervalSince(current.terminalAt ?? current.updatedAt) > retention {
                sessions.removeValue(forKey: id)
            }
        }
    }

    private func validationFailure(for frame: ScheduleNegotiationFrame, now: Date) -> String? {
        guard frame.schema == ScheduleNegotiationFrame.schema else { return "schema" }
        guard Self.validSessionID(frame.sessionID) else { return "session_id" }
        guard (0...(config.maximumRounds + 1)).contains(frame.round) else { return "round" }
        guard !frame.timezone.isEmpty, frame.timezone.count <= 64,
              TimeZone(identifier: frame.timezone) != nil else { return "timezone" }
        switch frame.type {
        case .proposeSlots, .counterSlots:
            guard !frame.slots.isEmpty, frame.slots.count <= config.maximumSlotsPerFrame else {
                return "slots"
            }
        case .consensusReached:
            guard frame.slots.count == 1 else {
                return "consensus_reached must name exactly one slot"
            }
        case .confirmed, .declined:
            return nil
        }
        let horizon = now.addingTimeInterval(Double(config.horizonDays) * 86_400)
        for slot in frame.slots {
            guard slot.minutes >= config.minimumMeetingMinutes,
                  slot.minutes <= config.maximumMeetingMinutes else {
                return "slot duration outside \(config.minimumMeetingMinutes)…\(config.maximumMeetingMinutes) minutes"
            }
            guard slot.end > now else { return "slot in the past" }
            guard slot.start <= horizon else { return "slot beyond the \(config.horizonDays)-day horizon" }
        }
        return nil
    }

    // MARK: Statics

    public static func approvalDigest(sessionID: String, slot: ScheduleSlot, timezone: String) -> String {
        Digest.sha256Hex(
            "\(ScheduleNegotiationFrame.schema)|\(sessionID)|\(PrivacyStamp.iso(slot.start))|\(PrivacyStamp.iso(slot.end))|\(timezone)"
        )
    }

    private static func validSessionID(_ id: String) -> Bool {
        guard (6...64).contains(id.count) else { return false }
        return id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    private static func meetingUID() -> String {
        "ppx-neg-" + TextKit.randomToken(bytes: 12)
    }

    private static func deduplicated(_ slots: [ScheduleSlot]) -> [ScheduleSlot] {
        var seen = Set<ScheduleSlot>()
        return slots.sorted { $0.start < $1.start }.filter { seen.insert($0).inserted }
    }

    /// The search window a counter-offer may use: from the peer's earliest slot
    /// (or now, whichever is later) through the lookahead after its latest one,
    /// clamped to the horizon. The peer's own window bounds the *start* so the
    /// node does not propose yesterday; the lookahead is what lets it answer a
    /// fully-busy window with real alternatives instead of giving up.
    private static func negotiationWindow(
        peerSlots: [ScheduleSlot],
        now: Date,
        horizonDays: Int,
        lookaheadDays: Int
    ) -> DateInterval? {
        guard let peerStart = peerSlots.map(\.start).min(),
              let peerEnd = peerSlots.map(\.end).max() else { return nil }
        let start = max(now, peerStart.addingTimeInterval(-60))
        let horizon = now.addingTimeInterval(Double(horizonDays) * 86_400)
        let end = min(horizon, peerEnd.addingTimeInterval(Double(lookaheadDays) * 86_400 + 60))
        guard end > start, end.timeIntervalSince(start) <= Double(horizonDays) * 86_400 else { return nil }
        return DateInterval(start: start, end: end)
    }

    private static func zone(_ identifier: String) -> TimeZone {
        TimeZone(identifier: identifier) ?? .autoupdatingCurrent
    }

    private static func display(_ slot: ScheduleSlot, zone: TimeZone) -> String {
        "\(PrivacyStamp.display(slot.start, timeZone: zone))–\(PrivacyStamp.display(slot.end, timeZone: zone)) \(zone.identifier)"
    }

    private static func describe(_ error: Error) -> String {
        String(describing: error)
    }
}
