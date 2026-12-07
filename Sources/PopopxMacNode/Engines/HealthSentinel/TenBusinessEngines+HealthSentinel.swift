//
//  TenBusinessEngines+HealthSentinel.swift
//  PopopxMacNode — Engine 9 · health_sentinel, split verbatim out of TenBusinessEngines.swift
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

/// Engine 9's own failure vocabulary, classified once so failure sites report
/// a machine-readable `errorCategory` next to the display message.
enum HealthSentinelError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case reportNotFoundOrRefused
    case unsupportedFileType(String)
    case noRecognisedText
    case toneWriteFailed

    var category: NodeErrorCategory {
        switch self {
        case .reportNotFoundOrRefused, .unsupportedFileType, .noRecognisedText:
            return .userInput
        case .toneWriteFailed:
            return .retryable
        }
    }

    var description: String {
        switch self {
        case .reportNotFoundOrRefused: return "health_sentinel: report not found or path refused"
        case let .unsupportedFileType(ext): return "health_sentinel: unsupported file type .\(ext)"
        case .noRecognisedText: return "health_sentinel: no text found in the document"
        case .toneWriteFailed: return "health_sentinel: could not write the tone"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 9 · health_sentinel

    /// Reads a lab report locally and interprets it against the owner's own
    /// reference ranges.
    ///
    /// Two properties are enforced structurally rather than by convention: there
    /// is no model call in this function (`EngineKind.healthSentinel
    /// .usesModelInLoop` is `false`, and nothing here touches `ENGOllama` or
    /// `ENGNet`), and there is no artifact — the interpretation comes back as text
    /// only, so no file containing a diagnosis can be picked up by the mesh, the
    /// outbox, or the console's file browser.
    func healthRead(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let inputText = ENGPayload.path(payload)
        guard !inputText.isEmpty else { return ENGPayload.missing("input", engine: .healthSentinel, commandID: commandID) }
        guard let input = resolveInput(inputText), ENGFiles.exists(input) else {
            return CommandResult.failure(
                .healthSentinel,
                "Report not found or path refused: \(AppPaths.anonymise(inputText))",
                commandID: commandID,
                category: HealthSentinelError.reportNotFoundOrRefused.category
            )
        }
        let gateGB = requirementGB(for: .light, plan: await modelPlan())
        guard let slot = await gate.reserve(weight: .light, memoryGB: gateGB) else {
            return await memoryRefusal(.healthSentinel, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        let ext = input.pathExtension.lowercased()
        var pages: [URL] = []
        var inlineText: [String] = []
        switch ext {
        case "pdf":
            pages = rasterizePDF(input, maxPages: min(24, max(1, ENGPayload.int(payload, "pages", default: 12))))
        case let e where ENGFiles.imageExtensions.contains(e):
            pages = [input] + ENGPayload.strings(payload, "extraPages").compactMap { resolveInput($0) }.filter { ENGFiles.imageExtensions.contains($0.pathExtension.lowercased()) }
        case "txt", "md", "csv", "text":
            inlineText = (ENGFiles.readText(input) ?? "").split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        default:
            return CommandResult(
                commandID: commandID,
                engine: .healthSentinel,
                ok: false,
                headline: "不支持的格式 · unsupported file type “.\(ext)”.",
                body: "This engine reads PDF, images, and plain text with PDFKit + Vision on this machine. It will not forward a report to a cloud OCR service, so anything else has to be converted locally first.",
                metrics: [
                    "extension": .string(ext),
                    "errorCategory": .string(HealthSentinelError.unsupportedFileType(ext).category.rawValue)
                ]
            )
        }
        let recognised: [String] = inlineText.isEmpty ? await ocrText(in: pages) : inlineText
        guard !recognised.isEmpty else {
            return CommandResult(
                commandID: commandID,
                engine: .healthSentinel,
                ok: false,
                headline: "无可识别文字 · no text found in the document.",
                body: "Either the scan is too low resolution or the PDF has no text layer and no scannable content. Re-scan at 300 dpi or higher. Nothing was uploaded anywhere to try again.",
                metrics: [
                    "pages": .int(pages.count),
                    "ocrLines": .int(0),
                    "errorCategory": .string(HealthSentinelError.noRecognisedText.category.rawValue)
                ]
            )
        }
        let text = recognised.joined(separator: "\n")
        let parsed = ENGIndicator.read(text: text, references: document.health.referenceRanges)
        let outOfRange = parsed.readings.filter { $0.verdict == .low || $0.verdict == .high }

        var lines: [String] = ["指标 Indicator | 数值 Value | 参考 Reference | 判定 Verdict"]
        for reading in parsed.readings {
            let unit = reading.unit.map { " \($0)" } ?? ""
            lines.append("\(reading.verdict.glyph) \(reading.label): \(ENGIndicator.format(reading.value))\(unit) — \(reading.rangeText ?? "no range set") [\(reading.verdict.rawValue)]")
        }
        if !parsed.unmatched.isEmpty {
            lines.append("\n未对照（你未设定参考区间）Unmatched: " + parsed.unmatched.prefix(24).map {
                "\($0.0)=\(ENGIndicator.format($0.1))\($0.2.map { " \($0)" } ?? "")"
            }.joined(separator: ", "))
        }
        await settings.mutate { document in
            document.health.lastReportAt = Date()
        }
        return CommandResult(
            commandID: commandID,
            engine: .healthSentinel,
            ok: true,
            headline: "报告已本机解读 · \(parsed.readings.count) indicators, \(outOfRange.count) out of range",
            body: """
            \(lines.joined(separator: "\n"))

            \(healthGuidance(outOfRange: outOfRange, language: document.language))

            全程离线 Processed entirely on this Mac: PDFKit rasterisation, Vision OCR, then arithmetic against the ranges you typed into the wizard. No model was consulted, no network request was made, and no file was written — `artifacts` is empty by design, not by omission.
            免责 This is not a diagnosis. Reference ranges are population averages; only a clinician who knows your history can read a result in context.
            """,
            artifacts: [],
            metrics: [
                "pages": .int(pages.count),
                "ocrLines": .int(recognised.count),
                "indicators": .int(parsed.readings.count),
                "outOfRange": .int(outOfRange.count),
                "unmatched": .int(parsed.unmatched.count),
                "referenceRanges": .int(document.health.referenceRanges.count),
                "modelInvolved": .bool(false),
                "networkUsed": .bool(false),
                "artifactsWritten": .int(0)
            ]
        )
    }

    /// Pure-math binaural / isochronic tone, synthesised block by block.
    func healthBinaural(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let parameters = ENGWav.Params(
            sampleRateHz: ENGPayload.int(payload, "sampleRateHz", default: plan.audioSampleRateHz),
            carrierHz: ENGPayload.double(payload, "carrierHz", default: document.health.binauralCarrierHz),
            beatHz: ENGPayload.double(payload, "beatHz", default: document.health.binauralBeatHz),
            seconds: ENGPayload.int(payload, "seconds", default: document.health.binauralDurationSeconds),
            rampSeconds: ENGPayload.double(payload, "rampSeconds", default: 6),
            isochronic: ENGPayload.bool(payload, "isochronic", default: false),
            peakLevel: ENGPayload.double(payload, "peakLevel", default: 0.62)
        )
        let gateGB = requirementGB(for: .light, plan: plan)
        guard let slot = await gate.reserve(weight: .light, memoryGB: gateGB) else {
            return await memoryRefusal(.healthSentinel, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        let url = ENGFFmpeg.outputURL(
            "binaural-\(Int(parameters.carrierHz))hz-\(String(format: "%.1f", parameters.beatHz))hz-\(parameters.seconds)s",
            fileExtension: "wav"
        )
        // `ENGWav.write` streams through a `FileHandle` it does not create, so the
        // file is made empty here first. That is also why a two-hour tone never
        // allocates its own ~1.4 GB in RAM.
        AppPaths.fileManager.createFile(atPath: url.path, contents: nil, attributes: nil)
        let watch = Stopwatch()
        do {
            let written = try await ENGWav.write(to: url, parameters: parameters, blockSeconds: 2)
            let band = ENGWav.bandName(beat: parameters.beatHz)
            return CommandResult(
                commandID: commandID,
                engine: .healthSentinel,
                ok: true,
                headline: "双耳节拍已生成 · \(String(format: "%.1f", parameters.beatHz)) Hz \(parameters.isochronic ? "isochronic" : "binaural") × \(parameters.seconds) s",
                body: """
                载波 Carrier: \(String(format: "%.1f", parameters.carrierHz)) Hz · 差频 Beat: \(String(format: "%.2f", parameters.beatHz)) Hz (\(band) band)
                采样 Format: \(parameters.sampleRateHz) Hz, \(parameters.bitsPerSample)-bit stereo PCM, peak \(Int(parameters.peakLevel * 100))%
                渐变 Ramps: \(String(format: "%.1f", parameters.rampSeconds)) s raised-cosine in/out — a linear ramp leaves a kink you can hear at the seam
                生成 Synthesis: \(watch.elapsedMs) ms, streamed in 2-second blocks
                文件 File: \(AppPaths.anonymise(url: url))

                必须戴耳机 Headphones are mandatory: with \(parameters.isochronic ? "isochronic stimulation the beat is amplitude modulation, identical in both ears" : "binaural beats the difference only exists between the two ears; a speaker mixes them back into one signal and the effect disappears").
                安全 Safety: do not use while driving or operating machinery. If you have epilepsy, avoid isochronic stimulation and beat rates above 20 Hz. This is an auditory aid built from the numbers you set — no clinical claim is made, and no health data was used to generate it.
                """,
                // Unlike `read`, a generated tone carries no health information, so
                // returning the artifact is safe and lets the phone fetch it.
                artifacts: [AppPaths.anonymise(url: url)],
                metrics: [
                    "carrierHz": .double(parameters.carrierHz),
                    "beatHz": .double(parameters.beatHz),
                    "band": .string(band),
                    "seconds": .int(parameters.seconds),
                    "sampleRateHz": .int(parameters.sampleRateHz),
                    "isochronic": .bool(parameters.isochronic),
                    "bytes": .int(Int(written)),
                    "generateMs": .int(watch.elapsedMs),
                    "modelInvolved": .bool(false),
                    "networkUsed": .bool(false)
                ]
            )
        } catch {
            try? AppPaths.fileManager.removeItem(at: url)
            return CommandResult(
                commandID: commandID,
                engine: .healthSentinel,
                ok: false,
                headline: "生成失败 · could not write the tone.",
                body: String(describing: error),
                metrics: [
                    "seconds": .int(parameters.seconds),
                    "errorCategory": .string(HealthSentinelError.toneWriteFailed.category.rawValue)
                ]
            )
        }
    }

    /// Rule-based commentary, phrased as "take this to a clinician" and never as a
    /// diagnosis: an out-of-range flag is arithmetic, not medicine.
    func healthGuidance(outOfRange: [ENGIndicator.Reading], language: ConsoleLanguage) -> String {
        guard !outOfRange.isEmpty else {
            return language.isChinese
                ? "所有解析到的指标都落在你自己设定的参考区间内。这只是与你录入区间的算术比较，不等于健康证明。"
                : "Every parsed indicator sits inside the reference ranges you configured. That is an arithmetic comparison against your own table, not a clean bill of health."
        }
        let lines = outOfRange.prefix(12).map { reading in
            "\(reading.verdict.glyph) \(reading.label) = \(ENGIndicator.format(reading.value))\(reading.unit.map { " \($0)" } ?? "") vs \(reading.rangeText ?? "—") → \(reading.verdict.rawValue)"
        }
        let header = language.isChinese
            ? "以下数值超出你设定的参考区间，请与医生讨论，不要自行判断："
            : "These values sit outside the ranges you configured. Take them to a clinician rather than deciding here:"
        return header + "\n" + lines.joined(separator: "\n")
    }

}
