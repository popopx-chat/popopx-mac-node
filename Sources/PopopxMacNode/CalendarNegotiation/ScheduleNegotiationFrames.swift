//
//  ScheduleNegotiationFrames.swift
//  PopopxMacNode — the wire of `popopx.schedule.negotiate.v1`.
//
//  A frame carries a session id, a round counter, a timezone *label* and a list
//  of slots. There is deliberately no field for an event title, an attendee, a
//  location or a note: the privacy wall is not a filter applied on the way out,
//  it is the absence of anywhere to put the text. Decoding is closed over the
//  declared keys, so an unknown key a peer sends is dropped before any engine
//  sees it.
//
//  Both cards ride the `popopx.agent.task.v1` envelope the phone already
//  understands for assistant results: one asks the owner to approve the write,
//  the other reports the meeting that was written.
//

import Foundation

// MARK: - Slots

/// One candidate window. Two instants, nothing else — no title, no location, no
/// attendee list, because a slot is not an event.
public struct ScheduleSlot: Codable, Sendable, Equatable, Hashable {
    public var start: Date
    public var end: Date

    public init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }

    public var minutes: Int { max(0, Int(end.timeIntervalSince(start) / 60)) }

    private enum CodingKeys: String, CodingKey {
        case start
        case end
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let startText = try container.decode(String.self, forKey: .start)
        let endText = try container.decode(String.self, forKey: .end)
        guard let start = PrivacyStamp.parse(startText) else {
            throw DecodingError.dataCorruptedError(forKey: .start, in: container, debugDescription: "start must be ISO 8601")
        }
        guard let end = PrivacyStamp.parse(endText) else {
            throw DecodingError.dataCorruptedError(forKey: .end, in: container, debugDescription: "end must be ISO 8601")
        }
        guard end > start else {
            throw DecodingError.dataCorruptedError(forKey: .end, in: container, debugDescription: "end must be after start")
        }
        self.start = start
        self.end = end
    }

    /// Always the UTC form, whatever the peer sent: a frame leaving this node
    /// names instants in `Z` and carries the zone only as a separate label.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(PrivacyStamp.iso(start), forKey: .start)
        try container.encode(PrivacyStamp.iso(end), forKey: .end)
    }
}

// MARK: - Frames

public enum ScheduleNegotiationFrameKind: String, Codable, Sendable, CaseIterable {
    case proposeSlots = "propose_slots"
    case counterSlots = "counter_slots"
    case consensusReached = "consensus_reached"
    case confirmed
    case declined
}

/// One message of the state machine. `reason` is a fixed vocabulary the engine
/// writes (`round_limit`, `no_availability`, …) — never free text echoed from a
/// peer, because a peer's reason string is peer-authored content.
public struct ScheduleNegotiationFrame: Codable, Sendable, Equatable {
    public static let schema = "popopx.schedule.negotiate.v1"
    public static let maximumPayloadBytes = 64 * 1024

    public var schema: String
    public var type: ScheduleNegotiationFrameKind
    public var sessionID: String
    public var round: Int
    public var timezone: String
    public var slots: [ScheduleSlot]
    public var reason: String?

    public init(
        type: ScheduleNegotiationFrameKind,
        sessionID: String,
        round: Int,
        timezone: String,
        slots: [ScheduleSlot] = [],
        reason: String? = nil
    ) {
        self.schema = Self.schema
        self.type = type
        self.sessionID = sessionID
        self.round = round
        self.timezone = timezone
        self.slots = slots
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case type
        case sessionID = "session_id"
        case round
        case timezone
        case slots
        case reason
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try container.decodeIfPresent(String.self, forKey: .schema) ?? Self.schema
        self.type = try container.decode(ScheduleNegotiationFrameKind.self, forKey: .type)
        self.sessionID = try container.decode(String.self, forKey: .sessionID)
        self.round = try container.decodeIfPresent(Int.self, forKey: .round) ?? 0
        self.timezone = try container.decodeIfPresent(String.self, forKey: .timezone) ?? "UTC"
        self.slots = try container.decodeIfPresent([ScheduleSlot].self, forKey: .slots) ?? []
        self.reason = try container.decodeIfPresent(String.self, forKey: .reason)
    }

    /// Parses one forwarded frame. Size-capped before the decoder runs, and a
    /// wrong schema is refused instead of being treated as an absent field.
    public static func decode(json: String) throws -> ScheduleNegotiationFrame {
        let data = Data(json.utf8)
        guard data.count <= maximumPayloadBytes else {
            throw ScheduleNegotiationError.invalidFrame("frame exceeds 64 KB")
        }
        guard let frame = NodeJSON.decode(ScheduleNegotiationFrame.self, from: data) else {
            throw ScheduleNegotiationError.invalidFrame("not a valid negotiate frame")
        }
        guard frame.schema == Self.schema else {
            throw ScheduleNegotiationError.invalidFrame("schema")
        }
        return frame
    }

    public func encodedJSON() -> String? {
        NodeJSON.encodeLine(self).flatMap { String(data: $0, encoding: .utf8) }
    }
}

// MARK: - Cards

/// The owner's approval card. It carries the receipt this node minted and the
/// two command lines that return it, exactly like the governance cards — the
/// phone has no way to widen the approval into a standing grant.
public struct ScheduleApprovalCard: Codable, Sendable, Equatable {
    public static let schema = "popopx.agent.task.v1"
    public static let cardType = "schedule_approval"

    public var schema: String
    public var type: String
    public var negotiationID: String
    public var approvalID: String
    public var receipt: String
    public var timezone: String
    public var slot: ScheduleSlot
    public var meetingMinutes: Int
    public var title: String
    public var detail: String
    public var createdAt: Date
    public var expiresAt: Date
    public var approveCommand: String
    public var rejectCommand: String

    public init(
        negotiationID: String,
        approvalID: String,
        receipt: String,
        timezone: String,
        slot: ScheduleSlot,
        meetingMinutes: Int,
        title: String,
        detail: String,
        createdAt: Date,
        expiresAt: Date,
        approveCommand: String,
        rejectCommand: String
    ) {
        self.schema = Self.schema
        self.type = Self.cardType
        self.negotiationID = negotiationID
        self.approvalID = approvalID
        self.receipt = receipt
        self.timezone = timezone
        self.slot = slot
        self.meetingMinutes = meetingMinutes
        self.title = title
        self.detail = detail
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.approveCommand = approveCommand
        self.rejectCommand = rejectCommand
    }
}

/// The result card, written after the owner's approval and the calendar write.
/// `status` is `written` or `refused`, and `detail` explains a refusal without
/// quoting any calendar text — it is the writer's reason, not an event.
public struct ScheduleConfirmationCard: Codable, Sendable, Equatable {
    public static let schema = "popopx.agent.task.v1"
    public static let cardType = "schedule_confirmation"

    public var schema: String
    public var type: String
    public var negotiationID: String
    public var uid: String
    public var timezone: String
    public var slot: ScheduleSlot
    public var meetingMinutes: Int
    public var status: String
    public var title: String
    public var detail: String
    public var createdAt: Date

    public init(
        negotiationID: String,
        uid: String,
        timezone: String,
        slot: ScheduleSlot,
        meetingMinutes: Int,
        status: String,
        title: String,
        detail: String,
        createdAt: Date
    ) {
        self.schema = Self.schema
        self.type = Self.cardType
        self.negotiationID = negotiationID
        self.uid = uid
        self.timezone = timezone
        self.slot = slot
        self.meetingMinutes = meetingMinutes
        self.status = status
        self.title = title
        self.detail = detail
        self.createdAt = createdAt
    }
}

// MARK: - Commands

/// The `schedule` service the phone talks to. Kept beside the frames so the
/// grammar of the command lines and the grammar of the frames cannot drift.
public enum ScheduleNegotiationCommand {
    public static let serviceID = "schedule"
    public static let frameAction = "frame"
    public static let approveAction = "approve"
    public static let rejectAction = "reject"

    /// `{"id":"<negotiation id>","receipt":"…"}` — the id names the session, the
    /// receipt names the approval; neither alone can trigger a write.
    public static func payload(negotiationID: String, receipt: String) -> String {
        "{\"id\":\"\(negotiationID)\",\"receipt\":\"\(receipt)\"}"
    }

    public static func approveCommand(negotiationID: String, receipt: String) -> String {
        "\(serviceID)::\(approveAction)::" + payload(negotiationID: negotiationID, receipt: receipt)
    }

    public static func rejectCommand(negotiationID: String, receipt: String) -> String {
        "\(serviceID)::\(rejectAction)::" + payload(negotiationID: negotiationID, receipt: receipt)
    }
}

// MARK: - Errors

public enum ScheduleNegotiationError: Error, Equatable, CustomStringConvertible {
    case disabled
    case invalidFrame(String)
    case invalidRequest(String)
    case unknownNegotiation
    case noConsensus
    case sessionClosed
    case approvalMintFailed(String)
    case writeRefused(String)
    case staleRound
    case queueFull

    public var description: String {
        switch self {
        case .disabled: return "日程协商未启用 / schedule negotiation is off"
        case let .invalidFrame(field): return "协商帧不合法 / invalid negotiate frame: \(field)"
        case let .invalidRequest(field): return "请求字段不合法 / invalid request: \(field)"
        case .unknownNegotiation: return "协商会话不存在 / no such negotiation"
        case .noConsensus: return "尚未达成共识时段 / no agreed slot yet"
        case .sessionClosed: return "协商已结束 / the negotiation is closed"
        case let .approvalMintFailed(reason): return "审批卡生成失败 / approval card refused: \(reason)"
        case let .writeRefused(reason): return "日历写入被拒 / calendar write refused: \(reason)"
        case .staleRound: return "协商轮次已过期 / the round is stale"
        case .queueFull: return "协商会话过多 / too many active negotiations"
        }
    }
}
