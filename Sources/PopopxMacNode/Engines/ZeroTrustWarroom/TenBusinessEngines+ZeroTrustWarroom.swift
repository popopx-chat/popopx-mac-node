//
//  TenBusinessEngines+ZeroTrustWarroom.swift
//  PopopxMacNode — Engine 2 · zero_trust_warroom, split verbatim out of TenBusinessEngines.swift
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

/// Engine 2's own failure vocabulary, classified once so failure sites report
/// a machine-readable `errorCategory` next to the display message.
enum ZeroTrustWarroomError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case queueIdTooWide
    case ffmpegMissing
    case queueNotRegistered
    case inputNotFoundOrRefused
    case durationUnreadable
    case noKeyframeSchedule
    case gopTooSparse
    case slicingFailed
    case concatListWriteFailed
    case concatFailed
    case leakedFileNotFound
    case samplesInsufficient

    var category: NodeErrorCategory {
        switch self {
        case .queueIdTooWide, .queueNotRegistered, .inputNotFoundOrRefused,
             .noKeyframeSchedule, .gopTooSparse, .leakedFileNotFound, .samplesInsufficient:
            return .userInput
        case .ffmpegMissing, .durationUnreadable, .slicingFailed, .concatFailed:
            return .externalDependency
        case .concatListWriteFailed:
            return .retryable
        }
    }

    var description: String {
        switch self {
        case .queueIdTooWide: return "zero_trust_warroom: queue id does not fit the payload width"
        case .ffmpegMissing: return "zero_trust_warroom: ffmpeg/ffprobe not installed"
        case .queueNotRegistered: return "zero_trust_warroom: queue is not registered"
        case .inputNotFoundOrRefused: return "zero_trust_warroom: input not found or refused"
        case .durationUnreadable: return "zero_trust_warroom: could not read the duration"
        case .noKeyframeSchedule: return "zero_trust_warroom: no keyframe schedule in the source"
        case .gopTooSparse: return "zero_trust_warroom: the source has too few keyframes"
        case .slicingFailed: return "zero_trust_warroom: stream copy failed"
        case .concatListWriteFailed: return "zero_trust_warroom: could not write the concat list"
        case .concatFailed: return "zero_trust_warroom: concat failed"
        case .leakedFileNotFound: return "zero_trust_warroom: leaked file not found"
        case .samplesInsufficient: return "zero_trust_warroom: not enough keyframes to decode"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 2 · zero_trust_warroom

    /// Registers a distribution queue name against a stable binary id. The
    /// registry is the only thing that maps id → name, and it lives in the
    /// settings document so a trace can be read by a human without a database.
    func warroomAssign(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let queue = ENGPayload.string(payload, "queue", default: ENGPayload.string(payload, "name"))
        guard !queue.isEmpty else { return missingField("queue", .zeroTrustWarroom, commandID: commandID) }
        let requested = ENGPayload.int(payload, "id", default: -1)
        let width = document.warroom.payloadBits
        let capacity = 1 << width

        var assigned = requested
        if assigned < 0 {
            let used = Set(document.warroom.queueRegistry.values)
            assigned = 0
            while used.contains(assigned), assigned < capacity - 1 { assigned += 1 }
        }
        guard assigned >= 0, assigned < capacity else {
            return CommandResult(
                commandID: commandID,
                engine: .zeroTrustWarroom,
                ok: false,
                headline: "队列编号超出位宽 · queue id does not fit \(width) bits.",
                body: "payloadBits=\(width) holds ids 0…\(capacity - 1). Raise `payloadBits` in the console or retire a queue.",
                metrics: [
                    "requestedID": .int(requested),
                    "capacity": .int(capacity),
                    "errorCategory": .string(ZeroTrustWarroomError.queueIdTooWide.category.rawValue)
                ]
            )
        }

        let updated = await settings.mutate { draft in
            draft.warroom.queueRegistry[queue] = assigned
        }
        await emit(
            .engine,
            "warroom queue “\(queue)” → id \(assigned) (bits \(width))",
            level: .notice,
            payload: ["queue": .string(queue), "id": .int(assigned), "registrySize": .int(updated.warroom.queueRegistry.count)]
        )
        return CommandResult(
            commandID: commandID,
            engine: .zeroTrustWarroom,
            ok: true,
            headline: "分发队列已登记 · queue registered",
            body: "“\(queue)” = \(assigned) = \(Self.binaryString(assigned, width)). "
                + "Every copy handed to this queue will carry that value as its GOP schedule.",
            metrics: [
                "queue": .string(queue),
                "id": .int(assigned),
                "payloadBits": .int(width),
                "slots": .int(updated.warroom.segmentsPerVideo),
                "repeats": .int(ENGGopWatermark.repeats(slots: updated.warroom.segmentsPerVideo, payloadBits: width)),
                "registrySize": .int(updated.warroom.queueRegistry.count)
            ]
        )
    }

    func warroomRegistry(commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let rows = document.warroom.queueRegistry.sorted { $0.value < $1.value }
            .map { "\(TextKit.truncate($0.key, to: 28)) → \($0.value) (\(Self.binaryString($0.value, document.warroom.payloadBits)))" }
        let width = document.warroom.payloadBits
        let repeats = ENGGopWatermark.repeats(slots: document.warroom.segmentsPerVideo, payloadBits: width)
        return CommandResult(
            commandID: commandID,
            engine: .zeroTrustWarroom,
            ok: true,
            headline: "\(rows.count) 个分发队列 · \(rows.count) registered queues",
            body: rows.isEmpty ? "No queues yet — use `assign` first." : rows.joined(separator: "\n"),
            metrics: [
                "queues": .int(rows.count),
                "payloadBits": .int(width),
                "slots": .int(document.warroom.segmentsPerVideo),
                "repeats": .int(repeats),
                "minHammingDistance": .int(ENGGopWatermark.minimumDistance(payloadBits: width, repeats: repeats)),
                "lastTraceHit": .string(document.warroom.lastTraceHit ?? "—")
            ]
        )
    }

    /// Embeds the queue id as a GOP schedule. Pixel-free: every slice is a
    /// stream copy and the assembled file is a lossless concat, so the only
    /// thing that changes is *where the keyframes land*.
    func warroomEmbed(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let capability = await ffmpeg()
        guard capability.isUsable, let ffmpeg = capability.ffmpeg, let ffprobe = capability.ffprobe else {
            return CommandResult(
                commandID: commandID,
                engine: .zeroTrustWarroom,
                ok: false,
                headline: "需要 ffmpeg · ffmpeg/ffprobe not installed.",
                body: "Install the toolchain from wizard step 1 (`brew install ffmpeg`). The watermark lives in the GOP schedule, so no encoder means no embed.",
                metrics: [
                    "ffmpeg": .bool(capability.ffmpeg != nil),
                    "ffprobe": .bool(capability.ffprobe != nil),
                    "errorCategory": .string(ZeroTrustWarroomError.ffmpegMissing.category.rawValue)
                ]
            )
        }
        let inputText = ENGPayload.path(payload)
        guard !inputText.isEmpty else { return missingField("input", .zeroTrustWarroom, commandID: commandID) }
        guard let input = resolveInput(inputText), input.isFileURL else {
            return CommandResult.failure(
                .zeroTrustWarroom,
                "Input not found or refused: \(AppPaths.anonymise(inputText))",
                commandID: commandID,
                category: ZeroTrustWarroomError.inputNotFoundOrRefused.category
            )
        }
        let queue = ENGPayload.string(payload, "queue")
        let queueID: Int
        if !queue.isEmpty {
            guard let registered = document.warroom.queueRegistry[queue] else {
                return CommandResult(
                    commandID: commandID,
                    engine: .zeroTrustWarroom,
                    ok: false,
                    headline: "队列未登记 · queue “\(queue)” is not registered.",
                    body: "Run `assign` first — an unregistered name has no binary id and would produce an untraceable copy.",
                    metrics: [
                        "registrySize": .int(document.warroom.queueRegistry.count),
                        "errorCategory": .string(ZeroTrustWarroomError.queueNotRegistered.category.rawValue)
                    ]
                )
            }
            queueID = registered
        } else {
            let requested = ENGPayload.int(payload, "id", default: -1)
            guard requested >= 0 else { return missingField("queue", .zeroTrustWarroom, commandID: commandID) }
            queueID = requested
        }

        let plan = await modelPlan()
        let gateGB = requirementGB(for: .heavy, plan: plan)
        guard let slot = await gate.reserve(weight: .heavy, memoryGB: gateGB) else {
            return await memoryRefusal(.zeroTrustWarroom, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        guard let duration = await ENGFFmpeg.duration(ffprobe: ffprobe, input: input), duration > 1 else {
            return CommandResult.failure(
                .zeroTrustWarroom,
                "Could not read the duration of \(input.lastPathComponent).",
                commandID: commandID,
                category: ZeroTrustWarroomError.durationUnreadable.category
            )
        }
        let (keyframes, probeError) = await ENGFFmpeg.keyframeTimes(ffprobe: ffprobe, input: input)
        guard !keyframes.isEmpty else {
            return CommandResult(
                commandID: commandID,
                engine: .zeroTrustWarroom,
                ok: false,
                headline: "未找到关键帧 · no keyframe schedule in the source.",
                body: probeError.isEmpty
                    ? "ffprobe reported no `K` packets — the stream is all-intra or the video track is unreadable, so there is no GOP schedule to choose from."
                    : probeError,
                metrics: [
                    "duration": .double(duration),
                    "errorCategory": .string(ZeroTrustWarroomError.noKeyframeSchedule.category.rawValue)
                ]
            )
        }

        let layout = ENGGopWatermark.plan(
            queue: queue,
            queueID: queueID,
            duration: duration,
            keyframes: keyframes,
            payloadBits: document.warroom.payloadBits,
            slots: document.warroom.segmentsPerVideo
        )
        guard layout.holes.count < layout.slots / 2 else {
            return CommandResult(
                commandID: commandID,
                engine: .zeroTrustWarroom,
                ok: false,
                headline: "GOP 太稀疏 · the source has too few keyframes.",
                body: "Only \(layout.slots - layout.holes.count)/\(layout.slots) slots could be resolved to a distinct early/late keyframe. "
                    + "Re-encode the master with a shorter keyframe interval (e.g. `-g 48`) or raise `segmentsPerVideo` — a copy with half the slots lost is not traceable.",
                metrics: [
                    "slots": .int(layout.slots),
                    "holes": .int(layout.holes.count),
                    "medianGap": .double(layout.medianGap),
                    "keyframes": .int(keyframes.count),
                    "errorCategory": .string(ZeroTrustWarroomError.gopTooSparse.category.rawValue)
                ]
            )
        }

        let work = prepared(AppPaths.quarantine.appendingPathComponent("warroom-\(ENGFiles.stamp())", isDirectory: true))
        let fingerprint = ENGGopWatermark.fingerprint(queue: queue, queueID: queueID)
        let stem = input.deletingPathExtension().lastPathComponent
        let output = AppPaths.output.appendingPathComponent("\(stem)-\(fingerprint).mp4")
        defer { try? AppPaths.fileManager.removeItem(at: work) }

        var slices: [URL] = []
        let boundaries = layout.boundaries
        for index in boundaries.indices {
            let start = boundaries[index]
            let end = index + 1 < boundaries.count ? boundaries[index + 1] : duration
            guard end > start else { continue }
            let slice = work.appendingPathComponent(String(format: "slice-%03d.mp4", index))
            let cut = await ENGFFmpeg.copySlice(
                ffmpeg: ffmpeg,
                input: input,
                start: start,
                end: end,
                output: slice,
                timeout: 180
            )
            guard cut.succeeded, ENGFiles.size(slice) > 0 else {
                return CommandResult(
                    commandID: commandID,
                    engine: .zeroTrustWarroom,
                    ok: false,
                    headline: "切片失败 · stream copy failed at slot \(index).",
                    body: "ffmpeg: \(cut.combinedOutput.prefix(400))\n\nThis usually means the source has an open-GP B-frame structure that cannot be cut at that keyframe. Use a normal re-encode pass instead of the pixel-free path, or pick a master with closed GOPs.",
                    metrics: [
                        "slot": .int(index),
                        "start": .double(start),
                        "exitCode": .int(Int(cut.exitCode)),
                        "errorCategory": .string(ZeroTrustWarroomError.slicingFailed.category.rawValue)
                    ]
                )
            }
            slices.append(slice)
        }

        let listFile = work.appendingPathComponent("concat.txt")
        let listText = slices
            .map { "file '\($0.path.replacingOccurrences(of: "'", with: "'\\''"))'" }
            .joined(separator: "\n")
        guard ENGFiles.write(listText, to: listFile) else {
            return CommandResult.failure(
                .zeroTrustWarroom,
                "Could not write the concat list.",
                commandID: commandID,
                category: ZeroTrustWarroomError.concatListWriteFailed.category
            )
        }
        let merged = await ENGFFmpeg.concat(ffmpeg: ffmpeg, listFile: listFile, output: output, timeout: 240)
        guard merged.succeeded, ENGFiles.size(output) > 0 else {
            return CommandResult(
                commandID: commandID,
                engine: .zeroTrustWarroom,
                ok: false,
                headline: "合成失败 · concat failed.",
                body: String(merged.combinedOutput.prefix(600)),
                metrics: [
                    "slices": .int(slices.count),
                    "errorCategory": .string(ZeroTrustWarroomError.concatFailed.category.rawValue)
                ]
            )
        }

        // The manifest is what lets a later trace be *verified* rather than only
        // decoded: keep the intended bit word next to the copy so an operator
        // can prove the embed succeeded before a leak ever happens.
        let manifest: [String: JSONValue] = [
            "queue": .string(queue),
            "queueID": .int(queueID),
            "payloadBits": .int(layout.payloadBits),
            "slots": .int(layout.slots),
            "repeats": .int(layout.repeats),
            "slotBits": .array(layout.slotBits.map { JSONValue.int($0 ? 1 : 0) }),
            "boundaries": .array(layout.boundaries.map { JSONValue.double($0) }),
            "holes": .array(layout.holes.map { JSONValue.int($0) }),
            "medianGap": .double(layout.medianGap),
            "duration": .double(duration),
            "source": .string(AppPaths.anonymise(url: input)),
            "output": .string(AppPaths.anonymise(url: output)),
            "outputBytes": .int(Int(ENGFiles.size(output))),
            "minHammingDistance": .int(ENGGopWatermark.minimumDistance(payloadBits: layout.payloadBits, repeats: layout.repeats)),
            "sealedAt": .string(Date().ppxISO8601)
        ]
        let manifestURL = AppPaths.output.appendingPathComponent("\(stem)-\(fingerprint).trace.json")
        _ = ENGFiles.writeJSON(manifest, to: manifestURL)

        let lossySlots = layout.holes.count
        return CommandResult(
            commandID: commandID,
            engine: .zeroTrustWarroom,
            ok: true,
            headline: "已注入 A/B 水印 · fingerprint embedded",
            body: "队列 Queue: \(queue.isEmpty ? "id \(queueID)" : queue) · id \(queueID) (\(Self.binaryString(queueID, layout.payloadBits)))\n"
                + "方案 Scheme: \(layout.slots) slots, \(layout.repeats) copy(ies) per bit, min Hamming distance \(ENGGopWatermark.minimumDistance(payloadBits: layout.payloadBits, repeats: layout.repeats)).\n"
                + "Losses: \(lossySlots) slot(s) could not be resolved to a distinct keyframe; a transcode by the leaker destroys the whole pattern, and cropping the head/tail drops the outermost slots. This is a *deterrent and attribution* mechanism, not an unbreakable mark.",
            artifacts: [AppPaths.anonymise(url: output), AppPaths.anonymise(url: manifestURL)],
            metrics: [
                "id": .int(queueID),
                "payloadBits": .int(layout.payloadBits),
                "slots": .int(layout.slots),
                "repeats": .int(layout.repeats),
                "holes": .int(layout.holes.count),
                "slices": .int(slices.count),
                "keyframes": .int(keyframes.count),
                "medianGap": .double(layout.medianGap),
                "duration": .double(duration),
                "outputBytes": .int(Int(ENGFiles.size(output))),
                "reEncoded": .bool(false),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// The 1-second extractor: one ffprobe pass over the packet table, a
    /// self-calibrated window grid, majority decoding, and a checksum word.
    func warroomTrace(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let capability = await ffmpeg()
        guard let ffprobe = capability.ffprobe else {
            return CommandResult.failure(
                .zeroTrustWarroom,
                "ffprobe is required to read the keyframe schedule (install ffmpeg in wizard step 1).",
                commandID: commandID,
                category: ZeroTrustWarroomError.ffmpegMissing.category
            )
        }
        let inputText = ENGPayload.path(payload)
        guard !inputText.isEmpty else { return missingField("input", .zeroTrustWarroom, commandID: commandID) }
        guard let input = resolveInput(inputText) else {
            return CommandResult.failure(
                .zeroTrustWarroom,
                "Leaked file not found: \(AppPaths.anonymise(inputText))",
                commandID: commandID,
                category: ZeroTrustWarroomError.leakedFileNotFound.category
            )
        }
        guard let duration = await ENGFFmpeg.duration(ffprobe: ffprobe, input: input), duration > 1 else {
            return CommandResult.failure(
                .zeroTrustWarroom,
                "Could not read the duration — is this a video?",
                commandID: commandID,
                category: ZeroTrustWarroomError.durationUnreadable.category
            )
        }
        let (keyframes, _) = await ENGFFmpeg.keyframeTimes(ffprobe: ffprobe, input: input, timeout: 10)
        guard keyframes.count >= 4 else {
            return CommandResult(
                commandID: commandID,
                engine: .zeroTrustWarroom,
                ok: false,
                headline: "样本不足 · not enough keyframes to decode.",
                body: "Found \(keyframes.count) keyframe(s). A transcode, a re-mux with a new GOP grid, or a very short clip makes the schedule unreadable.",
                metrics: [
                    "keyframes": .int(keyframes.count),
                    "duration": .double(duration),
                    "errorCategory": .string(ZeroTrustWarroomError.samplesInsufficient.category.rawValue)
                ]
            )
        }

        let decode = ENGGopWatermark.decode(
            keyframes: keyframes,
            duration: duration,
            payloadBits: document.warroom.payloadBits,
            slots: document.warroom.segmentsPerVideo
        )
        let width = document.warroom.payloadBits
        let repeats = ENGGopWatermark.repeats(slots: decode.slotBits.count, payloadBits: width)
        var recoveredBits: [Bool] = []
        var agreements: [Double] = []
        for bit in 0..<width {
            var copies: [Bool] = []
            var slot = bit * repeats
            while slot < bit * repeats + repeats, slot < decode.slotBits.count {
                if decode.resolved[slot] { copies.append(decode.slotBits[slot]) }
                slot += 1
            }
            let verdict = ENGGopWatermark.majority(copies)
            recoveredBits.append(verdict.bit)
            agreements.append(verdict.agreement)
        }
        let recovered = ENGGopWatermark.id(from: recoveredBits)

        // Checksum slots: the tail of the code word. Truncating a leak destroys
        // these first, so tampering shows up as a failed check rather than as a
        // confidently wrong queue.
        let checksumStart = width * repeats
        var checksumBits: [Bool] = []
        var slot = checksumStart
        while slot < decode.slotBits.count {
            checksumBits.append(decode.slotBits[slot])
            slot += 1
        }
        let expectedChecksum = ENGGopWatermark.bits(
            from: ENGGopWatermark.checksum(for: recovered, payloadBits: width),
            payloadBits: width
        )
        let checksumOK: Bool
        if checksumBits.isEmpty {
            checksumOK = false
        } else {
            checksumOK = zip(checksumBits, expectedChecksum).allSatisfy { $0 == $1 }
        }

        let resolvedFraction = decode.resolved.isEmpty
            ? 0.0
            : Double(decode.resolved.filter { $0 }.count) / Double(decode.resolved.count)
        let meanAgreement = agreements.isEmpty
            ? 0.0
            : agreements.reduce(0, +) / Double(agreements.count)
        let confidence = min(0.99, 0.45 * resolvedFraction + 0.35 * meanAgreement + (checksumOK ? 0.20 : 0.0))
        let queueName = document.warroom.queueRegistry.first { $0.value == recovered }?.key

        if let queueName {
            _ = await settings.mutate { draft in draft.warroom.lastTraceHit = queueName }
        }
        await emit(
            .engine,
            "warroom trace → id \(recovered) (\(queueName ?? "unregistered")) confidence \(String(format: "%.2f", confidence))",
            level: checksumOK ? .success : .warning,
            payload: [
                "id": .int(recovered),
                "queue": .string(queueName ?? "—"),
                "confidence": .double(confidence),
                "checksum": .bool(checksumOK)
            ]
        )

        let verdictText: String
        if let queueName {
            verdictText = checksumOK
                ? "泄露副本来自队列 “\(queueName)” (id \(recovered)) · leaked copy traces to “\(queueName)”."
                : "疑似队列 “\(queueName)” (id \(recovered))，但校验位不匹配：文件可能被裁剪或二次处理。 Suspected “\(queueName)”, checksum slots disagree — the file was likely trimmed or re-timed."
        } else {
            verdictText = "解出 id \(recovered)，但注册表中没有对应队列（登记名可能已删除，或水印被部分破坏）。"
        }

        return CommandResult(
            commandID: commandID,
            engine: .zeroTrustWarroom,
            ok: true,
            headline: "溯源完成 · leak traced",
            body: verdictText
                + "\n\n解码 Decoded: \(Self.binaryString(recovered, width))"
                + "\n槽位 Slots resolved: \(decode.resolved.filter { $0 }.count)/\(decode.slotBits.count)"
                + String(format: "\n平均一致率 Mean redundancy agreement: %.0f%%", meanAgreement * 100)
                + "\n校验位 Checksum: \(checksumOK ? "匹配 OK" : "不匹配 MISMATCH")"
                + "\n\nLimits: a re-encode by the leaker destroys this mark entirely; a single flipped slot in a 16-bit/1-copy codebook decodes to a different valid queue (min Hamming distance \(ENGGopWatermark.minimumDistance(payloadBits: width, repeats: repeats))). Raise `segmentsPerVideo` above `payloadBits` for majority correction at zero media cost.",
            metrics: [
                "id": .int(recovered),
                "queue": .string(queueName ?? "—"),
                "confidence": .double(confidence),
                "checksumOK": .bool(checksumOK),
                "slots": .int(decode.slotBits.count),
                "repeats": .int(repeats),
                "resolvedSlots": .int(decode.resolved.filter { $0 }.count),
                "keyframes": .int(keyframes.count),
                "medianGap": .double(decode.medianGap),
                "duration": .double(duration),
                "modelInvolved": .bool(false)
            ]
        )
    }

    static func binaryString(_ value: Int, _ width: Int) -> String {
        ENGGopWatermark.bits(from: value, payloadBits: width)
            .map { $0 ? "1" : "0" }
            .joined()
    }

}
