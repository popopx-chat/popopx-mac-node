//
//  TenBusinessEngines+SoloAutopilot.swift
//  PopopxMacNode — Engine 4 · solo_autopilot, split verbatim out of TenBusinessEngines.swift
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

/// Engine 4's own failure vocabulary, classified once so failure sites report
/// a machine-readable `errorCategory` next to the display message.
enum SoloAutopilotError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case scriptGenerationFailed
    case emptyScript
    case renderFailed
    case ffmpegMissing
    case normalisationFailed

    var category: NodeErrorCategory {
        switch self {
        case .scriptGenerationFailed, .emptyScript, .renderFailed, .ffmpegMissing, .normalisationFailed:
            return .externalDependency
        }
    }

    var description: String {
        switch self {
        case .scriptGenerationFailed: return "solo_autopilot: script generation failed"
        case .emptyScript: return "solo_autopilot: the local model returned an empty script"
        case .renderFailed: return "solo_autopilot: local video render failed"
        case .ffmpegMissing: return "solo_autopilot: ffmpeg disappeared mid-run"
        case .normalisationFailed: return "solo_autopilot: normalisation failed"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 4 · solo_autopilot

    /// Script → LTX-2.5 MLX render → 48 kHz normalisation.
    func soloPipeline(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let capability = await ffmpeg()
        let topic = ENGPayload.string(payload, "topic", default: ENGPayload.string(payload, "keyword", default: ENGPayload.string(payload, "brief")))
        guard !topic.isEmpty else { return ENGPayload.missing("topic", engine: .soloAutopilot, commandID: commandID) }
        let seconds = min(max(ENGPayload.int(payload, "seconds", default: 12), 4), 120)
        let model = ENGOllama.resolvedModel(settings: document, plan: plan)

        guard await ENGOllama.isReachable() else {
            return await modelRefusal(.soloAutopilot, model: model, commandID: commandID)
        }
        let script: String
        do {
            script = try await ENGOllama.generate(
                model: model,
                prompt: soloScriptPrompt(topic: topic, seconds: seconds, document: document, language: document.language),
                system: soloScriptSystem(document.language),
                temperature: 0.75,
                contextTokens: 2048,
                timeout: 150
            ).text
        } catch {
            return CommandResult(
                commandID: commandID,
                engine: .soloAutopilot,
                ok: false,
                headline: "脚本生成失败 · script failed.",
                body: String(describing: error),
                metrics: [
                    "model": .string(model),
                    "errorCategory": .string(SoloAutopilotError.scriptGenerationFailed.category.rawValue)
                ]
            )
        }
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return CommandResult.failure(
                .soloAutopilot,
                "The local model returned an empty script.",
                commandID: commandID,
                category: SoloAutopilotError.emptyScript.category
            )
        }

        // Heavy-video routing: below 48 GB the plan says do not load LTX here.
        let heavy = seconds > 20 || plan.tier == .flagship
        if plan.tier == .light && plan.routeHeavyVideoToMesh && heavy {
            return await routeToMesh(topic: topic, script: script, seconds: seconds, commandID: commandID)
        }

        let gateGB = requirementGB(for: .heavy, plan: plan)
        guard let slot = await gate.reserve(weight: .heavy, memoryGB: gateGB) else {
            return await memoryRefusal(.soloAutopilot, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        let raw = prepared(AppPaths.quarantine).appendingPathComponent("solo-raw-\(ENGFiles.stamp()).mp4")
        let render = await renderWithLTX(
            prompt: script,
            seconds: seconds,
            output: raw,
            plan: plan
        )
        guard render.succeeded else {
            return CommandResult(
                commandID: commandID,
                engine: .soloAutopilot,
                ok: false,
                headline: "LTX 渲染失败 · local video render failed.",
                body: render.detail
                    + "\n\nWorkspace probed: \(AppPaths.anonymise(url: AppPaths.ltxWorkspace))"
                    + "\nWeights hint from the plan: \(plan.ltxWeightsHint) · backend \(plan.videoBackend) · \(plan.videoPrecision)",
                artifacts: [AppPaths.anonymise(url: ENGFFmpeg.outputURL("solo-script-\(ENGFiles.stamp())", fileExtension: "md"))],
                metrics: [
                    "topic": .string(topic),
                    "seconds": .int(seconds),
                    "tier": .string(plan.tier.rawValue),
                    "scriptChars": .int(script.count),
                    "rendered": .bool(false),
                    "errorCategory": .string(SoloAutopilotError.renderFailed.category.rawValue)
                ]
            )
        }

        let narration = await studioNarrate(script: script, plan: plan)
        let final = ENGFFmpeg.outputURL("solo-\(TextKit.safeFileName(topic, fallback: "clip"))-\(ENGFiles.stamp())", fileExtension: "mp4")
        guard let ffmpeg = capability.ffmpeg else {
            return CommandResult.failure(
                .soloAutopilot,
                "ffmpeg disappeared mid-run; raw render kept at \(AppPaths.anonymise(url: raw)).",
                commandID: commandID,
                category: SoloAutopilotError.ffmpegMissing.category
            )
        }
        let normalised = await ENGFFmpeg.normalise(
            ffmpeg: ffmpeg,
            input: raw,
            output: final,
            audioTrack: narration,
            sampleRateHz: plan.audioSampleRateHz,
            width: 1920,
            timeout: 900
        )
        guard normalised.succeeded, ENGFiles.size(final) > 0 else {
            return CommandResult(
                commandID: commandID,
                engine: .soloAutopilot,
                ok: false,
                headline: "归一化失败 · normalisation failed.",
                body: String(normalised.combinedOutput.prefix(600)),
                artifacts: [AppPaths.anonymise(url: raw)],
                metrics: [
                    "rendered": .bool(true),
                    "normalised": .bool(false),
                    "errorCategory": .string(SoloAutopilotError.normalisationFailed.category.rawValue)
                ]
            )
        }
        try? AppPaths.fileManager.removeItem(at: raw)

        return CommandResult(
            commandID: commandID,
            engine: .soloAutopilot,
            ok: true,
            headline: "短片已渲染 · clip ready for the review channel",
            body: script
                + "\n\n——\n时长 Duration: \(seconds) s · 音频 Audio: \(plan.audioSampleRateHz) Hz \(narration == nil ? "(silent track)" : "(local TTS narration)")"
                + "\n渲染 Renderer: \(plan.videoRef) (\(plan.videoPrecision)) on \(plan.videoBackend)"
                + "\nEverything ran locally; the only network call was to \(ENGOllama.host).",
            artifacts: [AppPaths.anonymise(url: final)],
            metrics: [
                "seconds": .int(seconds),
                "scriptChars": .int(script.count),
                "model": .string(model),
                "sampleRateHz": .int(plan.audioSampleRateHz),
                "narrated": .bool(narration != nil),
                "outputBytes": .int(Int(ENGFiles.size(final))),
                "renderedLocally": .bool(true),
                "tier": .string(plan.tier.rawValue)
            ]
        )
    }

    /// Script-only path: cheap, no gate contention, used by the iOS "give me the
    /// copy first" button.
    func soloScript(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let model = ENGOllama.resolvedModel(settings: document, plan: plan)
        let topic = ENGPayload.string(payload, "topic", default: ENGPayload.string(payload, "keyword"))
        guard !topic.isEmpty else { return ENGPayload.missing("topic", engine: .soloAutopilot, commandID: commandID) }
        guard await ENGOllama.isReachable() else {
            return await modelRefusal(.soloAutopilot, model: model, commandID: commandID)
        }
        let seconds = min(max(ENGPayload.int(payload, "seconds", default: 20), 4), 120)
        let gateGB = requirementGB(for: .light, plan: plan)
        guard let slot = await gate.reserve(weight: .light, memoryGB: gateGB) else {
            return await memoryRefusal(.soloAutopilot, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        let reply: ENGOllama.Reply
        do {
            reply = try await ENGOllama.generate(
                model: model,
                prompt: soloScriptPrompt(topic: topic, seconds: seconds, document: document, language: document.language),
                system: soloScriptSystem(document.language),
                temperature: 0.8,
                contextTokens: 2048,
                timeout: 150
            )
        } catch {
            return CommandResult(
                commandID: commandID,
                engine: .soloAutopilot,
                ok: false,
                headline: "脚本生成失败 · script failed.",
                body: String(describing: error),
                metrics: [
                    "model": .string(model),
                    "errorCategory": .string(SoloAutopilotError.scriptGenerationFailed.category.rawValue)
                ]
            )
        }
        let url = ENGFFmpeg.outputURL("solo-script-\(ENGFiles.stamp())", fileExtension: "md")
        _ = ENGFiles.write("""
        # 一人公司脚本 · Solo script
        - 主题 Topic: \(topic)
        - 目标时长 Target: \(seconds) s
        - 模型 Model: \(reply.model)
        - 生成 Generated: \(Date().ppxISO8601)

        \(reply.text)
        """, to: url)
        return CommandResult(
            commandID: commandID,
            engine: .soloAutopilot,
            ok: true,
            headline: "脚本已生成 · script ready",
            body: reply.text,
            artifacts: [AppPaths.anonymise(url: url)],
            metrics: [
                "topic": .string(topic),
                "seconds": .int(seconds),
                "model": .string(reply.model),
                "generatedTokens": .int(reply.generatedTokens),
                "modelInvolved": .bool(true)
            ]
        )
    }

    /// Refuses local rendering and hands the job to the mesh instead, exactly as
    /// the engine's light admission band requires.
    func routeToMesh(topic: String, script: String, seconds: Int, commandID: String?) async -> CommandResult {
        let plan = await modelPlan()
        var payload: [String: JSONValue] = [
            "kind": .string("ltx-render"),
            "requestedBy": .string("solo_autopilot"),
            "prompt": .string(script),
            "seconds": .int(seconds),
            "rewardPoints": .int(0)
        ]
        payload["memoryCapGB"] = .int(max(8, requirementGB(for: .heavy, plan: plan)))
        payload["maxSeconds"] = .int(max(120, seconds * 40))
        let accepted = await meshAccept(payload: .object(payload), commandID: commandID)
        var routed = accepted
        routed.engine = .soloAutopilot
        routed.headline = "已路由到边缘算力 · routed to the edge mesh"
        routed.body = "本机处于引擎的轻度准入带（\(plan.tier.titleEn)），重视频渲染不在本机执行。\n"
            + "This node sits in the engine's light admission band (\(plan.tier.titleEn)), so the \(seconds) s render for “\(topic)” was queued for an edge-compute peer instead of being run locally.\n\n"
            + accepted.body
        routed.metrics["localRenderRefused"] = JSONValue.bool(true)
        routed.metrics["tier"] = JSONValue.string(plan.tier.rawValue)
        return routed
    }

    func soloScriptSystem(_ language: ConsoleLanguage) -> String {
        Self.systemTemplate(
            language,
            zh: "你是短视频编剧。输出：三行钩子开场、四段正文口播（每段不超过 25 字）、结尾一句行动号召，并在最后单独一行给出画面提示（用于文生视频模型，不超过 60 字）。不要输出任何云端上传建议。",
            en: "You are a short-video scriptwriter. Output a three-line hook, four spoken body lines (max 14 words each), one call to action, then a single final line with a visual prompt for the text-to-video model (max 40 words). Never suggest uploading to a cloud service."
        )
    }

    func soloScriptPrompt(
        topic: String,
        seconds: Int,
        document: NodeSettings,
        language: ConsoleLanguage
    ) -> String {
        """
        主题 Topic: \(topic)
        目标时长 Target duration: \(seconds) s (≈\(Int(Double(seconds) * 2.6)) words at 156 wpm)
        节点 Node: \(document.nodeName)
        语言 Language: \(language.resolved.nativeName)
        \(language.isChinese ? "请写口播脚本。" : "Write the spoken script.")
        """
    }

    /// Caption chunks: sentence-ish splits, then hard wrapping so a long clause
    /// never runs off the 1920 px slate.
    func anchorLines(from script: String) -> [String] {
        let paragraphs = script
            .split(whereSeparator: { $0 == "\n" })
            .flatMap { piece -> [String] in
                var buffer = ""
                var chunks: [String] = []
                for token in piece.split(whereSeparator: { $0 == " " || $0 == "　" }) {
                    buffer += (buffer.isEmpty ? "" : " ") + token
                    if buffer.count >= 34 {
                        chunks.append(buffer)
                        buffer = ""
                    }
                }
                if !buffer.isEmpty { chunks.append(buffer) }
                return chunks
            }
        return paragraphs.map { TextKit.truncate($0, to: 46) }.filter { !$0.isEmpty }
    }

    /// Narration-length estimate at 156 wpm / ≈2.6 CJK glyphs per second.
    func anchorDuration(for script: String) -> Double {
        max(8, min(180, Double(script.count) / 2.6))
    }

    /// Minimal but valid ASS document. Colours are `&HAABBGGRR`, alignment 2 is
    /// bottom-centre, and every line is escaped so a quote or brace inside the
    /// script cannot open a new style override.
    func anchorASS(title: String, lines: [String], seconds: Double) -> String {
        let perLine = max(1.2, seconds / Double(max(lines.count, 1)))
        var events: [String] = []
        if !title.isEmpty {
            events.append("Dialogue: 0,\(assTime(0.2)),\(assTime(min(3.0, perLine))),Title,,0,0,0,,\(assEscape(title))")
        }
        for (index, line) in lines.enumerated() {
            let start = 0.4 + Double(index) * perLine
            let end = min(seconds - 0.2, start + perLine - 0.1)
            guard end > start else { break }
            events.append("Dialogue: 0,\(assTime(start)),\(assTime(end)),Anchor,,0,0,0,,\(assEscape(line))")
        }
        return """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1920
        PlayResY: 1080
        WrapStyle: 0
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Title,PingFang SC,52,&H008CD8FF,&H000000FF,&H000E1116,&H80000000,-1,0,0,0,100,100,1,0,1,2,1,8,140,140,120,1
        Style: Anchor,PingFang SC,62,&H00FFFFFF,&H000000FF,&H000E1116,&H80000000,0,0,0,0,100,100,0,0,1,3,1,2,140,140,140,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        \(events.joined(separator: "\n"))
        """
    }

    func assTime(_ seconds: Double) -> String {
        let total = max(0, seconds)
        return String(
            format: "%d:%02d:%02d.%02d",
            Int(total) / 3600,
            (Int(total) / 60) % 60,
            Int(total) % 60,
            Int((total - floor(total)) * 100)
        )
    }

    func assEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\u{5C}")
            .replacingOccurrences(of: "{", with: "(")
            .replacingOccurrences(of: "}", with: ")")
            .replacingOccurrences(of: "\n", with: "\\N")
    }

}
