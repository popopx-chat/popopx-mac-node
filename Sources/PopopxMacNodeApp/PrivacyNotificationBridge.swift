//
//  PrivacyNotificationBridge.swift
//  POPOPX Mac Node — the Notification Center half of the human-in-the-loop gate.
//
//  Lives in the host target rather than in `PopopxMacNode` on purpose:
//  `UNUserNotificationCenter.current()` traps in a test host with no bundle
//  identifier, and the ledger's unit tests must be able to count proposals without
//  a user granting anything. The module therefore ships `SilentProposalNotifier`,
//  and this file is the real one the composition root hands it.
//
//  For the optional Delistd connector this is also the phone channel: an outbound
//  erasure request is a write that leaves the Mac, and the owner approves it on the
//  phone. The card pushed there is the same `::POPOPX_ECO::` marker the privacy
//  bridges already use, with both command lines, minted from the *same* signer the
//  ledger will check — so a receipt can never name a call the node would not honour.
//

import Foundation
import PopopxMacNode
import UserNotifications

/// Reminds the owner that a write is waiting for them.
///
/// Three channels, deliberately:
///
/// * the console event stream, which always works and is what the Privacy Bridges
///   panel renders its pending list from — including for a proposal that arrived
///   from a phone, when nobody has the panel open;
/// * Notification Center, which is best effort: an ad-hoc signed build can be
///   refused authorization, and a refused `requestAuthorization` must never turn
///   into a proposal that nobody hears about;
/// * the paired phone, for Delistd's outbound calls only — the one write whose whole
///   point is that it must leave this Mac, so approval has to be able to leave too.
actor PrivacyCenterNotifier: ProposalNotifier {
    private let hub: ConsoleEventHub
    private var authorizationAttempted = false
    private let signer: PrivacyApprovalSigner?
    private let deliver: (@Sendable (CommandResult) async -> Bool)?

    init(
        hub: ConsoleEventHub,
        signer: PrivacyApprovalSigner? = nil,
        deliver: (@Sendable (CommandResult) async -> Bool)? = nil
    ) {
        self.hub = hub
        self.signer = signer
        self.deliver = deliver
    }

    func announce(_ proposal: PrivacyProposal) async {
        await hub.publish(
            .privacy,
            "待批准 · \(proposal.title) / awaiting approval",
            level: .notice,
            payload: [
                "proposalId": .string(proposal.id),
                "domain": .string(proposal.domain.rawValue),
                "action": .string(proposal.action.rawValue),
                "minutesLeft": .int(max(1, proposal.secondsLeft() / 60))
            ]
        )
        await deliverToNotificationCenter(proposal)
        await deliverDelistdCard(proposal)
    }

    // MARK: - Delistd phone card

    /// Push the approval card for a Delistd outbound call. Anything that is not an
    /// outbound tool of this connector — a read, or another server's proposal — never
    /// reaches the phone from here.
    private func deliverDelistdCard(_ proposal: PrivacyProposal) async {
        guard proposal.domain == .mcp,
              let call = proposal.hubCall,
              call.serverID == DelistdPolicy.connectorID,
              DelistdPolicy.isOutbound(call.target),
              let signer, let deliver else { return }
        let approveReceipt = signer.receipt(id: proposal.id, verb: "approve")
        let rejectReceipt = signer.receipt(id: proposal.id, verb: "reject")
        let card = PrivacyCard(
            kind: proposal.domain.rawValue,
            action: proposal.action.rawValue,
            proposalId: proposal.id,
            title: proposal.title,
            window: call.destination,
            expires: PrivacyStamp.iso(proposal.expiresAt),
            receipt: approveReceipt,
            state: proposal.state.rawValue,
            approveCommand: PrivacyToolRoute.commandLine(
                namespace: PrivacyToolNamespace.mcp, action: PrivacyToolAction.approve,
                id: proposal.id, receipt: approveReceipt
            ),
            rejectCommand: PrivacyToolRoute.commandLine(
                namespace: PrivacyToolNamespace.mcp, action: PrivacyToolAction.reject,
                id: proposal.id, receipt: rejectReceipt
            )
        )
        // Broker / legal basis / delivery method, in the words the caller supplied.
        // Every one of these arguments passed the gate's PII wall before this card
        // existed, so none of them can be the owner's name or number.
        let broker = call.arguments["broker"]?.stringValue
            ?? call.arguments["broker_id"]?.stringValue ?? "—"
        let basis = (call.arguments["basis"]?.stringValue ?? "—").uppercased()
        let method = call.arguments["method"]?.stringValue ?? "—"
        let body = """
        目标经纪商 / broker: \(broker)
        法规依据 / legal basis: \(basis)
        发送方式 / send method: \(method)
        工具 / tool: \(call.target) → \(call.destination)
        本次批准只放行这一条外发；15 分钟内未批准即失效。没有自动群发。
        One approval releases this one call; unapproved proposals expire after 15 minutes. There is no silent batch send.

        \(card.text)
        """
        let result = CommandResult(
            engine: .shadowCos,
            ok: true,
            deterministic: true,
            headline: "待批准 · 公开数据擦除 / Delistd approval needed",
            body: body,
            metrics: [
                "proposalId": .string(proposal.id),
                "serverID": .string(call.serverID),
                "tool": .string(call.target)
            ],
            cardLabel: "公开数据擦除 / Delistd"
        )
        _ = await deliver(result)
    }

    // MARK: - Notification Center

    private func deliverToNotificationCenter(_ proposal: PrivacyProposal) async {
        // Measured, not theoretical: launched as the bare `.build/release` executable,
        // `UNUserNotificationCenter.current()` raises the Objective-C exception
        // `bundleProxyForCurrentProcess is nil`, which `try?` cannot see, so the proposal
        // that was only meant to be announced took the whole node down. The packer always
        // ships a bundle, so this declines the second channel for an unpackaged run and the
        // console event above still carries the proposal.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        if !authorizationAttempted {
            authorizationAttempted = true
            // Denied or unsupported, the console event above still carries the
            // proposal, so the answer here is allowed to be no.
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        let content = UNMutableNotificationContent()
        content.title = "POPOPX 需要你的确认 / POPOPX needs your confirmation"
        content.body = "\(proposal.title)\n\(proposal.detail)\n"
            + "15 分钟内未批准即失效 / unapproved proposals expire after 15 minutes"
        content.sound = .default
        content.categoryIdentifier = "ppx-privacy-proposal"
        content.userInfo = ["proposalId": proposal.id, "domain": proposal.domain.rawValue]
        let request = UNNotificationRequest(
            identifier: proposal.id,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        try? await center.add(request)
    }
}
