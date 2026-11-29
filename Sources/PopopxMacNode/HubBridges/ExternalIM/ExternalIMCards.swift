//
//  ExternalIMCards.swift
//  PopopxMacNode — the two cards the bridge pushes over the paired session.
//
//  Both ride the `popopx.agent.task.v1` envelope the schedule and governance
//  cards already use, so the phone has one renderer for every approval.
//
//  * The approval card is the outbound send: it names the platform, the
//    conversation and the exact body, and carries the receipt this node minted.
//    Without that receipt the gate refuses; the card cannot be widened into a
//    standing grant.
//  * The inbound card carries the sanitized body already fenced as
//    `<untrusted_external_im>`, plus what the sanitizer removed. It never
//    carries the raw text: that is the whole point of the fence.
//

import Foundation

/// The owner's outbound approval card. One card, one send, one receipt.
public struct ExternalIMApprovalCard: Codable, Sendable, Equatable {
    public static let schema = "popopx.agent.task.v1"
    public static let cardType = "external_im_approval"

    public var schema: String
    public var type: String
    public var platform: String
    public var conversation: String
    public var body: String
    public var approvalID: String
    public var receipt: String
    public var digest: String
    public var title: String
    public var detail: String
    public var createdAt: Date
    public var expiresAt: Date
    public var approveCommand: String
    public var rejectCommand: String

    public init(
        platform: String,
        conversation: String,
        body: String,
        approvalID: String,
        receipt: String,
        digest: String,
        title: String,
        detail: String,
        createdAt: Date,
        expiresAt: Date,
        approveCommand: String,
        rejectCommand: String
    ) {
        self.schema = Self.schema
        self.type = Self.cardType
        self.platform = platform
        self.conversation = conversation
        self.body = body
        self.approvalID = approvalID
        self.receipt = receipt
        self.digest = digest
        self.title = title
        self.detail = detail
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.approveCommand = approveCommand
        self.rejectCommand = rejectCommand
    }
}

/// The inbound card. `body` is already `ToolOutputSanitizer` output: control
/// scalars and forged control frames are stripped, and the text is fenced as
/// `<untrusted_external_im source="…">`. The raw text never leaves the bridge.
public struct ExternalIMInboundCard: Codable, Sendable, Equatable {
    public static let schema = "popopx.agent.task.v1"
    public static let cardType = "external_im_inbound"

    public var schema: String
    public var type: String
    public var platform: String
    public var conversation: String
    public var sender: String
    public var messageID: String
    public var body: String
    public var removedCharacters: Int
    public var removedMarkers: Int
    public var receivedAt: Date

    public init(_ delivery: ExternalIMInboundDelivery) {
        self.schema = Self.schema
        self.type = Self.cardType
        self.platform = delivery.platform
        self.conversation = delivery.conversation
        self.sender = delivery.sender
        self.messageID = delivery.messageID
        self.body = delivery.wrapped
        self.removedCharacters = delivery.removedCharacters
        self.removedMarkers = delivery.removedMarkers
        self.receivedAt = delivery.receivedAt
    }
}
