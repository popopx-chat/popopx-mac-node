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
    /// the `< 48 GB` rung of the ladder requires.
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
        routed.body = "本机内存 < 48 GB（\(plan.tier.titleEn)），重视频渲染不在本机执行。\n"
            + "This node is under 48 GB, so the \(seconds) s render for “\(topic)” was queued for an edge-compute peer instead of being run locally.\n\n"
            + accepted.body
        routed.metrics["localRenderRefused"] = JSONValue.bool(true)
        routed.metrics["tier"] = JSONValue.string(plan.tier.rawValue)
        return routed
    }

    /// Invokes the LTX-2.5 MLX workspace the installer creates.
    ///
    /// The probe order is deliberately explicit: a venv interpreter inside
    /// `AppPaths.ltxWorkspace`, then a runner script the 模块一 installer is
    /// expected to drop there, then a module import. If none exist the engine
    /// reports the exact command it would have run, rather than pretending a
    /// render happened — the failure is actionable instead of mysterious.
    func renderWithLTX(
        prompt: String,
        seconds: Int,
        output: URL,
        plan: ModelPlan
    ) async -> (succeeded: Bool, detail: String) {
        let venvPython = AppPaths.ltxVenv.appendingPathComponent("bin/python")
        let candidates = [venvPython.path, Shell.which("python3") ?? "", Shell.which("uv") ?? ""]
        guard let python = candidates.first(where: { !$0.isEmpty && FileManager.default.isExecutableFile(atPath: $0) }) else {
            return (false, """
            No Python found in the LTX workspace.
            Expected: \(AppPaths.anonymise(url: venvPython))
            Run the one-click installer (wizard step 1) to create the ltx-2-mlx workspace and download \(plan.ltxWeightsHint).
            """)
        }
        guard ENGFiles.exists(AppPaths.ltxWorkspace) else {
            return (false, "LTX workspace is missing at \(AppPaths.anonymise(url: AppPaths.ltxWorkspace)); the installer has not run yet.")
        }
        _ = prepared(output.deletingLastPathComponent())

        let runnerNames = ["render_clip.py", "generate.py", "ltx_render.py", "cli.py"]
        let searchRoots = [AppPaths.ltxWorkspace, AppPaths.ltxRepo]
        var runner: URL?
        for root in searchRoots {
            for name in runnerNames {
                let candidate = root.appendingPathComponent(name)
                if ENGFiles.exists(candidate) { runner = candidate; break }
            }
            if runner != nil { break }
        }

        let promptFile = prepared(AppPaths.quarantine)
            .appendingPathComponent("ltx-prompt-\(ENGFiles.stamp()).txt")
        _ = ENGFiles.write(prompt, to: promptFile)

        var arguments: [String]
        var tried = ""
        if let runner {
            arguments = [
                runner.path,
                "--prompt-file", promptFile.path,
                "--seconds", String(seconds),
                "--output", output.path,
                "--precision", plan.videoPrecision,
                "--model-dir", AppPaths.ltxModelDir.path
            ]
            tried = "\(AppPaths.anonymise(url: runner))"
        } else {
            let module = "ltx_2_mlx.generate"
            arguments = [
                "-m", module,
                "--prompt-file", promptFile.path,
                "--seconds", String(seconds),
                "--output", output.path,
                "--model-dir", AppPaths.ltxModelDir.path
            ]
            tried = "python -m \(module)"
        }

        let budget = max(240, seconds * 30)
        let result = await Shell.runAbsolute(
            launchPath: python,
            arguments,
            at: AppPaths.ltxWorkspace,
            environment: [
                "PPX_LTX_WEIGHTS": AppPaths.weights.path,
                "PPX_LTX_PRECISION": plan.videoPrecision,
                "PYTHONDONTWRITEBYTECODE": "1"
            ],
            timeout: TimeInterval(budget)
        )
        guard result.succeeded, ENGFiles.size(output) > 0 else {
            return (false, """
            Tried: \(tried)
            Exit: \(result.exitCode)\(result.timedOut ? " (killed by the watchdog after \(budget) s)" : "")
            \(String(result.combinedOutput.prefix(900)))
            """)
        }
        return (true, "rendered with \(tried)")
    }

    /// Local narration through `/usr/bin/say`. If the voice is missing, the
    /// caller gets `nil` and the clip ships with a silent 48 kHz track plus
    /// burned captions instead of failing.
    func studioNarrate(script: String, plan: ModelPlan) async -> URL? {
        guard Shell.isPresent("say"), !script.isEmpty else { return nil }
        let directory = prepared(AppPaths.quarantine)
        let voiceText = String(script.prefix(2_500))
        let scriptFile = directory.appendingPathComponent("narration-\(ENGFiles.stamp()).txt")
        guard ENGFiles.write(voiceText, to: scriptFile) else { return nil }
        let audio = directory.appendingPathComponent("narration-\(ENGFiles.stamp()).m4a")
        let result = await Shell.run(
            "say",
            [
                "-o", audio.path,
                "--data-format=aac",
                "-r", "178",
                "-f", scriptFile.path
            ],
            timeout: 180
        )
        guard result.succeeded, ENGFiles.size(audio) > 0 else { return nil }
        // Resample to the plan's rate so the mux never has to guess.
        let normalised = directory.appendingPathComponent("narration-\(ENGFiles.stamp())-\(plan.audioSampleRateHz).m4a")
        if let ffmpeg = (await ffmpeg()).ffmpeg {
            let resample = await ENGFFmpeg.convert(
                ffmpeg: ffmpeg,
                input: audio,
                output: normalised,
                extraArguments: ["-ar", String(plan.audioSampleRateHz), "-ac", "1", "-c:a", "aac", "-b:a", "128k"],
                timeout: 120
            )
            if resample.succeeded, ENGFiles.size(normalised) > 0 { return normalised }
        }
        return audio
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

    /// The anchor briefing clip: neutral slate, timed captions, local narration,
    /// 48 kHz audio. Built from primitives that exist on every Mac (`ffmpeg`
    /// `color=` source plus `/usr/bin/say`), so a solo creator with no LTX
    /// weights still gets a publishable file instead of an error.
    func studioRenderAnchor(
        script: String,
        title: String,
        plan: ModelPlan,
        capability: ENGFFmpeg.Capability
    ) async -> URL? {
        guard let ffmpeg = capability.ffmpeg, !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let lines = anchorLines(from: script)
        guard !lines.isEmpty else { return nil }
        let seconds = anchorDuration(for: script)
        let directory = prepared(AppPaths.quarantine)

        let plate = directory.appendingPathComponent("anchor-plate-\(ENGFiles.stamp()).mov")
        let plateResult = await ENGFFmpeg.colorPlate(
            ffmpeg: ffmpeg,
            output: plate,
            seconds: seconds,
            size: "1920x1080",
            color: "0x0E1116",
            frameRate: 30,
            timeout: 300
        )
        guard plateResult.succeeded, ENGFiles.size(plate) > 0 else { return nil }

        let captioned = directory.appendingPathComponent("anchor-captioned-\(ENGFiles.stamp()).mp4")
        let burned: ShellResult
        if capability.hasAssBurnIn {
            let assFile = directory.appendingPathComponent("anchor-\(ENGFiles.stamp()).ass")
            guard ENGFiles.write(anchorASS(title: title, lines: lines, seconds: seconds), to: assFile) else { return nil }
            burned = await ENGFFmpeg.burnAss(
                ffmpeg: ffmpeg,
                input: plate,
                assFile: assFile,
                output: captioned,
                sampleRateHz: plan.audioSampleRateHz,
                timeout: 600
            )
        } else {
            let captionFile = directory.appendingPathComponent("anchor-\(ENGFiles.stamp()).txt")
            guard ENGFiles.write(lines.prefix(6).joined(separator: "\n"), to: captionFile) else { return nil }
            burned = await ENGFFmpeg.burnText(
                ffmpeg: ffmpeg,
                input: plate,
                captionFile: captionFile,
                output: captioned,
                fontPath: ENGFFmpeg.captionFont(),
                fontSize: 44,
                sampleRateHz: plan.audioSampleRateHz,
                seconds: seconds,
                timeout: 600
            )
        }
        guard burned.succeeded, ENGFiles.size(captioned) > 0 else {
            try? AppPaths.fileManager.removeItem(at: plate)
            return nil
        }

        let final = ENGFFmpeg.outputURL("anchor-\(ENGFiles.stamp())", fileExtension: "mp4")
        if let narration = await studioNarrate(script: script, plan: plan) {
            let mux = await ENGFFmpeg.convert(
                ffmpeg: ffmpeg,
                input: captioned,
                output: final,
                extraArguments: [
                    "-i", narration.path,
                    "-map", "0:v", "-map", "1:a",
                    "-c:v", "copy",
                    "-c:a", "aac", "-b:a", "160k",
                    "-ar", String(plan.audioSampleRateHz),
                    "-shortest",
                    "-movflags", "+faststart"
                ],
                timeout: 300
            )
            if mux.succeeded, ENGFiles.size(final) > 0 {
                try? AppPaths.fileManager.removeItem(at: plate)
                try? AppPaths.fileManager.removeItem(at: captioned)
                return final
            }
        }
        if ENGFiles.size(final) == 0 {
            do {
                try AppPaths.fileManager.moveItem(at: captioned, to: final)
            } catch {
                return nil
            }
        }
        try? AppPaths.fileManager.removeItem(at: plate)
        return final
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
