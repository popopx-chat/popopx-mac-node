//
//  ENGStudioFlow.swift
//  PopopxMacNode — shared engine support, extracted from the owning engine's
//  extension under P4-F12 (the helpers were reachable from three engines while
//  living in one engine's file). Bodies are byte-verbatim; only the file that
//  owns them changed.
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

extension TenBusinessEngines {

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
}
