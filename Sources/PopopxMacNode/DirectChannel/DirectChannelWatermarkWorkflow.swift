//
//  DirectChannelWatermarkWorkflow.swift
//  PopopxMacNode — one-time, owner-approved zero-trust warroom watermarking for
//  videos that are about to be published into the direct video channel.
//
//  The workflow never embeds on its own: it mints a pending approval bound to
//  the exact zero_trust_warroom.embed payload, waits for the owner to approve
//  that request, consumes the approval once, runs the embed, and only then
//  publishes the resulting file into the channel (and from there into the
//  direct channel catalogue). A denial, expiry or unapproved publish leaves
//  both the warroom and the catalogue untouched.
//

import Foundation
import CryptoKit

public typealias DirectChannelEmbedRunner =
    @Sendable (_ payload: [String: JSONValue]) async -> CommandResult

public typealias DirectChannelPublishRunner =
    @Sendable (
        _ sourceURL: URL,
        _ channelID: String,
        _ title: String,
        _ description: String,
        _ requestedVideo: String?,
        _ watermark: DirectChannelWatermarkInfo
    ) async throws -> ChannelControlReport

public actor DirectChannelWatermarkWorkflow {
    private struct Context {
        let approvalID: String
        let receipt: String
        let binding: CoordinatorApprovalBinding
        let payload: [String: JSONValue]
        let sourcePath: String
        let sourceName: String
        let queueID: Int
        let queueName: String?
        let channelID: String
        let title: String
        let detail: String
        let description: String
        let requestedVideoID: String?
        var videoID: String?
    }

    private let gate: OneShotApprovalGate
    private let direct: DirectVideoChannelService
    private let outputDirectory: URL
    private let clock: @Sendable () -> Date
    private let embed: DirectChannelEmbedRunner
    private let publish: DirectChannelPublishRunner
    private var contexts: [String: Context] = [:]
    private var order: [String] = []

    public init(
        gate: OneShotApprovalGate,
        direct: DirectVideoChannelService,
        outputDirectory: URL = AppPaths.output,
        clock: @escaping @Sendable () -> Date = { Date() },
        embed: @escaping DirectChannelEmbedRunner,
        publish: @escaping DirectChannelPublishRunner
    ) {
        self.gate = gate
        self.direct = direct
        self.outputDirectory = outputDirectory
        self.clock = clock
        self.embed = embed
        self.publish = publish
    }

    // MARK: Request / decide

    public func requestEmbed(
        inputPath: String,
        queueID: Int,
        queueName: String? = nil,
        channelID: String,
        title: String,
        description: String = "",
        requestedVideoID: String? = nil
    ) async throws -> DirectChannelControlReport {
        let rawPath = inputPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPath.isEmpty else {
            throw ChannelFailure.invalid("watermark_request needs a source file path")
        }
        let expanded = (rawPath as NSString).expandingTildeInPath
        let sourceURL = URL(fileURLWithPath: expanded).standardizedFileURL
        guard Self.isRegularFile(sourceURL) else {
            throw ChannelFailure.invalid("watermark source file does not exist or is not a regular file")
        }
        guard queueID >= 0 else {
            throw ChannelFailure.invalid("queue id must be a non-negative integer")
        }
        let cleanChannel = DirectChannelWire.cleanText(channelID, limit: 64)
        let channel = cleanChannel.isEmpty ? "direct" : cleanChannel
        let sourceName = sourceURL.lastPathComponent
        let cleanTitle = DirectChannelWire.cleanText(title, limit: 160)
        let resolvedTitle = cleanTitle.isEmpty ? "Untitled" : cleanTitle
        let cleanDescription = DirectChannelWire.cleanText(description, limit: 4_000)
        let cleanQueueName = queueName.map { DirectChannelWire.cleanText($0, limit: 64) } ?? ""
        let requestedVideo = requestedVideoID.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.range(of: "^[A-Za-z0-9_-]{1,48}$", options: .regularExpression) != nil else {
                return nil
            }
            return trimmed
        }
        if let requestedVideoID, !requestedVideoID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           requestedVideo == nil {
            throw ChannelFailure.invalid("requested video id must match [A-Za-z0-9_-]{1,48}")
        }

        let payload: [String: JSONValue] = [
            "input": .string(sourceURL.path),
            "id": .int(queueID)
        ]
        let binding = NodeExecutionCoordinator.approvalBinding(
            engine: EngineKind.zeroTrustWarroom.rawValue,
            action: "embed",
            payload: payload
        )
        let moment = clock()
        let approvalTitle = "视频水印审批 · \(sourceName)"
        let approvalDetail = DirectChannelWire.cleanText(
            "zero_trust_warroom.embed queueID \(queueID)\(cleanQueueName.isEmpty ? "" : " (\(cleanQueueName))") · source \(sourceName) · 批准后仅执行一次",
            limit: 600
        )
        let ticket: OneShotApprovalTicket
        do {
            ticket = try await gate.request(
                kind: binding.kind,
                target: binding.target,
                digest: binding.digest,
                title: approvalTitle,
                detail: approvalDetail,
                now: moment
            )
        } catch {
            throw Self.mapGateFailure(error, fallback: "approval request refused")
        }
        let context = Context(
            approvalID: ticket.id,
            receipt: ticket.receipt,
            binding: binding,
            payload: payload,
            sourcePath: sourceURL.path,
            sourceName: sourceName,
            queueID: queueID,
            queueName: cleanQueueName.isEmpty ? nil : cleanQueueName,
            channelID: channel,
            title: resolvedTitle,
            detail: approvalDetail,
            description: cleanDescription,
            requestedVideoID: requestedVideo,
            videoID: nil
        )
        contexts[ticket.id] = context
        order.append(ticket.id)
        trimContexts()
        return DirectChannelControlReport(
            ok: true,
            verb: "watermark_request",
            detail: approvalDetail,
            serviceId: (await direct.status()).serviceId,
            videoId: requestedVideo,
            approvalId: ticket.id,
            approvalStatus: OneShotApprovalState.pendingUserApproval.rawValue,
            pendingCount: await pendingCount()
        )
    }

    public func approve(approvalId: String) async throws -> DirectChannelControlReport {
        guard let context = contexts[approvalId] else {
            throw ChannelFailure.notFound("no such watermark approval")
        }
        let state: OneShotApprovalState
        do {
            state = try await gate.decide(
                id: approvalId, verb: "approve", receipt: context.receipt, now: clock()
            )
        } catch {
            throw Self.mapGateFailure(error, fallback: "approval decision failed")
        }
        return DirectChannelControlReport(
            ok: true,
            verb: "watermark_approve",
            detail: "approved; run watermark_publish to execute the single-use embed",
            serviceId: (await direct.status()).serviceId,
            videoId: context.videoID ?? context.requestedVideoID,
            approvalId: approvalId,
            approvalStatus: state.rawValue,
            pendingCount: await pendingCount()
        )
    }

    public func reject(approvalId: String) async throws -> DirectChannelControlReport {
        guard let context = contexts[approvalId] else {
            throw ChannelFailure.notFound("no such watermark approval")
        }
        let state: OneShotApprovalState
        do {
            state = try await gate.decide(
                id: approvalId, verb: "reject", receipt: context.receipt, now: clock()
            )
        } catch {
            throw Self.mapGateFailure(error, fallback: "approval decision failed")
        }
        return DirectChannelControlReport(
            ok: true,
            verb: "watermark_reject",
            detail: "rejected; nothing was embedded or published",
            serviceId: (await direct.status()).serviceId,
            videoId: context.videoID ?? context.requestedVideoID,
            approvalId: approvalId,
            approvalStatus: state.rawValue,
            pendingCount: await pendingCount()
        )
    }

    // MARK: Authorize + embed + publish

    public func publishApproved(approvalId: String) async throws -> DirectChannelControlReport {
        guard let context = contexts[approvalId] else {
            throw ChannelFailure.notFound("no such watermark approval")
        }
        do {
            _ = try await gate.authorize(
                id: approvalId,
                receipt: context.receipt,
                kind: context.binding.kind,
                target: context.binding.target,
                digest: context.binding.digest,
                now: clock()
            )
        } catch {
            throw Self.mapGateFailure(error, fallback: "approval authorization refused")
        }

        let result = await embed(context.payload)
        guard result.ok else {
            throw ChannelFailure.failed(
                "zero_trust_warroom embed failed: \(Self.clip(result.headline.isEmpty ? result.body : result.headline, 240))"
            )
        }
        let outputURL = resolveOutput(result: result, context: context)
        guard let outputURL else {
            throw ChannelFailure.failed("the watermarked output file was not found in the output directory")
        }
        let traceURL = resolveTrace(result: result, outputURL: outputURL)
        let traceSha: String? = traceURL.flatMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return Digest.sha256Hex(data)
        }
        let metrics = JSONValue.object(result.metrics)
        func metric(_ key: String) -> Int? {
            let value = ENGPayload.int(metrics, key, default: -1)
            return value >= 0 ? value : nil
        }
        let watermark = DirectChannelWatermarkInfo(
            queueId: metric("id") ?? context.queueID,
            queueName: context.queueName,
            payloadBits: metric("payloadBits"),
            slots: metric("slots"),
            repeats: metric("repeats"),
            holes: metric("holes"),
            approvalId: approvalId,
            artifactName: outputURL.lastPathComponent,
            traceSha256: traceSha
        )
        let report: ChannelControlReport
        do {
            report = try await publish(
                outputURL,
                context.channelID,
                context.title,
                context.description,
                context.requestedVideoID,
                watermark
            )
        } catch let failure as ChannelFailure {
            throw failure
        } catch {
            throw ChannelFailure.failed("watermarked video publication failed: \(Self.clip(String(describing: error), 240))")
        }
        contexts[approvalId]?.videoID = report.video ?? context.requestedVideoID
        let directStatus = await direct.status()
        return DirectChannelControlReport(
            ok: report.ok,
            verb: "watermark_publish",
            detail: report.detail,
            serviceId: directStatus.serviceId,
            fingerprint: directStatus.fingerprint,
            displayName: directStatus.displayName,
            videoId: report.video ?? context.requestedVideoID,
            approvalId: approvalId,
            approvalStatus: OneShotApprovalState.consumed.rawValue,
            pendingCount: await pendingCount(),
            watermark: watermark,
            manifestDigest: report.manifestDigest
        )
    }

    // MARK: Inspection

    public func pendingApprovals() async -> [DirectChannelPendingApproval] {
        let moment = clock()
        var rows: [DirectChannelPendingApproval] = []
        for approvalID in order.reversed() {
            guard let context = contexts[approvalID] else { continue }
            let state = await gate.state(id: approvalID, now: moment)
            rows.append(DirectChannelPendingApproval(
                approvalId: approvalID,
                title: context.title,
                detail: context.detail,
                status: state?.rawValue ?? "unknown",
                video: context.videoID ?? context.requestedVideoID,
                sourceName: context.sourceName
            ))
        }
        return rows
    }

    public func pendingCount() async -> Int {
        let moment = clock()
        var count = 0
        for approvalID in Array(contexts.keys) {
            if await gate.state(id: approvalID, now: moment) == .pendingUserApproval {
                count += 1
            }
        }
        return count
    }

    // MARK: Helpers

    private func trimContexts() {
        while order.count > 64 {
            let oldest = order.removeFirst()
            contexts.removeValue(forKey: oldest)
        }
    }

    private func resolveOutput(result: CommandResult, context: Context) -> URL? {
        for artifact in result.artifacts {
            let url = resolveArtifact(artifact)
            if url.pathExtension.lowercased() == "mp4", Self.isRegularFile(url) {
                return url
            }
        }
        let stem = (context.sourceName as NSString).deletingPathExtension
        let fingerprint = ENGGopWatermark.fingerprint(queue: "", queueID: context.queueID)
        let expected = outputDirectory
            .appendingPathComponent("\(stem)-\(fingerprint).mp4")
            .standardizedFileURL
        if Self.isInside(expected, outputDirectory), Self.isRegularFile(expected) {
            return expected
        }
        return nil
    }

    private func resolveTrace(result: CommandResult, outputURL: URL) -> URL? {
        for artifact in result.artifacts {
            let url = resolveArtifact(artifact)
            if url.lastPathComponent.hasSuffix(".trace.json"), Self.isInside(url, outputDirectory),
               Self.isRegularFile(url) {
                return url
            }
        }
        let sibling = outputURL.deletingPathExtension().appendingPathExtension("trace.json")
        if Self.isInside(sibling, outputDirectory), Self.isRegularFile(sibling) {
            return sibling
        }
        return nil
    }

    private func resolveArtifact(_ raw: String) -> URL {
        let expanded = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    private static func isInside(_ url: URL, _ directory: URL) -> Bool {
        let directoryPath = directory.standardizedFileURL.path
        let target = url.standardizedFileURL.path
        return target == directoryPath || target.hasPrefix(directoryPath + "/")
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit))
    }

    private static func mapGateFailure(_ error: Error, fallback: String) -> ChannelFailure {
        guard let gateError = error as? OneShotApprovalError else {
            return .failed("\(fallback): \(clip(String(describing: error), 160))")
        }
        switch gateError {
        case let .invalidRequest(field):
            return .invalid("\(fallback): invalid \(field)")
        case .queueFull:
            return .tooLarge("\(fallback): too many pending approvals")
        case .unknownRequest:
            return .notFound("\(fallback): approval request does not exist")
        case .notPending:
            return .conflict("\(fallback): approval request is no longer pending")
        case .notApproved:
            return .refused("\(fallback): the approval has not been granted")
        case .denied:
            return .refused("\(fallback): the owner denied the approval")
        case .expired:
            return .refused("\(fallback): the approval expired")
        case .receiptInvalid:
            return .refused("\(fallback): approval receipt invalid")
        case let .bindingMismatch(field):
            return .refused("\(fallback): approval binding mismatch (\(field))")
        case .alreadyUsed:
            return .conflict("\(fallback): the approval was already used once")
        }
    }
}
