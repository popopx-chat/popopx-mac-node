//
//  TenBusinessEngines+ZeroTraceStudio.swift
//  PopopxMacNode — Engine 3 · zerotrace_studio, split verbatim out of TenBusinessEngines.swift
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

/// Engine 3's own failure vocabulary, classified once so failure sites report
/// a machine-readable `errorCategory` next to the display message.
enum ZeroTraceStudioError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case ffmpegMissing
    case nothingToProcess
    case sanitiseAllFailed
    case anchorRenderFailed

    var category: NodeErrorCategory {
        switch self {
        case .ffmpegMissing: return .externalDependency
        case .nothingToProcess: return .userInput
        case .sanitiseAllFailed: return .externalDependency
        case .anchorRenderFailed: return .externalDependency
        }
    }

    var description: String {
        switch self {
        case .ffmpegMissing: return "zerotrace_studio: ffmpeg not installed"
        case .nothingToProcess: return "zerotrace_studio: nothing to process"
        case .sanitiseAllFailed: return "zerotrace_studio: every input failed to sanitise"
        case .anchorRenderFailed: return "zerotrace_studio: anchor render failed"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 3 · zerotrace_studio

    /// Full de-identification pipeline: strip → extract facts on-device →
    /// synthesise a neutral anchor clip → destroy the original.
    func studioProcess(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let capability = await ffmpeg()
        guard let ffmpeg = capability.ffmpeg else {
            return CommandResult(
                commandID: commandID,
                engine: .zerotraceStudio,
                ok: false,
                headline: "需要 ffmpeg · ffmpeg not installed.",
                body: "`-map_metadata -1` is the only reliable way to drop the QuickTime device atoms. Install the toolchain in wizard step 1.",
                metrics: [
                    "ffmpeg": .bool(false),
                    "errorCategory": .string(ZeroTraceStudioError.ffmpegMissing.category.rawValue)
                ]
            )
        }
        let inputs = studioInputs(from: payload, document: document)
        guard !inputs.isEmpty else {
            return CommandResult(
                commandID: commandID,
                engine: .zerotraceStudio,
                ok: false,
                headline: "没有可处理素材 · nothing to process.",
                body: "Pass `input` (a file) or add ingest directories in `StudioConfig.ingestDirectories`. The engine never scans the home directory on its own.",
                metrics: [
                    "ingestDirectories": .int(document.studio.ingestDirectories.count),
                    "errorCategory": .string(ZeroTraceStudioError.nothingToProcess.category.rawValue)
                ]
            )
        }
        guard await ENGOllama.isReachable() else {
            return await modelRefusal(.zerotraceStudio, model: ENGOllama.resolvedModel(settings: document, plan: plan), commandID: commandID)
        }

        let gateGB = requirementGB(for: .heavy, plan: plan)
        guard let slot = await gate.reserve(weight: .heavy, memoryGB: gateGB) else {
            return await memoryRefusal(.zerotraceStudio, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        var cleaned: [URL] = []
        var shredded: [URL] = []
        var reEncoded: [URL] = []
        var failures: [String] = []
        var ocrLines = 0
        var factBlocks: [String] = []

        for input in inputs.prefix(12) {
            let strip = await studioStrip(input: input, ffmpeg: ffmpeg, capability: capability, plan: plan)
            guard let clean = strip.output else {
                failures.append("\(input.lastPathComponent): \(strip.reason.prefix(180))")
                continue
            }
            cleaned.append(clean)
            if strip.reEncoded { reEncoded.append(clean) }

            let images = await studioSampleImages(for: clean, ffmpeg: ffmpeg, capability: capability)
            let recognised = await ocrText(in: images)
            ocrLines += recognised.count
            let facts = studioFactsText(recognised: recognised)
            if !facts.isEmpty {
                factBlocks.append("[\(clean.lastPathComponent)]\n\(facts)")
            }

            if document.studio.shredOriginals {
                if await shredSecurely(input) {
                    shredded.append(input)
                } else {
                    failures.append("could not destroy \(AppPaths.anonymise(url: input))")
                }
            }
        }

        guard !cleaned.isEmpty else {
            return CommandResult(
                commandID: commandID,
                engine: .zerotraceStudio,
                ok: false,
                headline: "脱敏全部失败 · every input failed to sanitise.",
                body: failures.joined(separator: "\n"),
                metrics: [
                    "inputs": .int(inputs.count),
                    "failures": .int(failures.count),
                    "errorCategory": .string(ZeroTraceStudioError.sanitiseAllFailed.category.rawValue)
                ]
            )
        }

        let model = ENGOllama.resolvedModel(settings: document, plan: plan)
        let prompt = studioPrompt(
            cleaned: cleaned,
            reEncoded: reEncoded,
            shredded: shredded,
            facts: factBlocks.joined(separator: "\n\n"),
            language: document.language
        )
        let reply: ENGOllama.Reply
        do {
            reply = try await ENGOllama.generate(
                model: model,
                prompt: prompt,
                system: studioSystem(document.language),
                temperature: 0.2,
                contextTokens: 3072,
                timeout: 180
            )
        } catch {
            return CommandResult(
                commandID: commandID,
                engine: .zerotraceStudio,
                ok: resultIsPartial(cleaned: cleaned),
                headline: "事实提取失败 · fact extraction failed.",
                body: "\(error)\n\nDe-identified copies exist at \(cleaned.count) path(s); originals were \(document.studio.shredOriginals ? "destroyed" : "kept").",
                artifacts: cleaned.map { AppPaths.anonymise(url: $0) },
                metrics: ["cleaned": .int(cleaned.count), "shredded": .int(shredded.count), "model": .string(model)]
            )
        }

        let anchor = await studioRenderAnchor(
            script: reply.text,
            title: bi(document, zh: "现场简报", en: "Field briefing"),
            plan: plan,
            capability: capability
        )

        let factsURL = ENGFFmpeg.outputURL("zerotrace-facts-\(ENGFiles.stamp())", fileExtension: "md")
        _ = ENGFiles.write(studioFactCard(
            reply: reply.text,
            ocrLines: ocrLines,
            cleaned: cleaned,
            shredded: shredded,
            reEncoded: reEncoded,
            model: model
        ), to: factsURL)

        var artifacts = [AppPaths.anonymise(url: factsURL)] + cleaned.map { AppPaths.anonymise(url: $0) }
        if let anchor { artifacts.append(AppPaths.anonymise(url: anchor)) }
        return CommandResult(
            commandID: commandID,
            engine: .zerotraceStudio,
            ok: true,
            headline: "脱敏完成 · \(cleaned.count) copies sanitised, \(shredded.count) originals destroyed",
            body: reply.text
                + "\n\n——\n元数据 Metadata: `-map_metadata -1 -fflags +bitexact`"
                + (reEncoded.isEmpty ? "" : "\n重编码 Re-encode fallback used on \(reEncoded.count) file(s): a generation was taken to guarantee the device atoms are gone.")
                + "\n视觉 OCR: \(ocrLines) lines read on-device by Vision (revision-pinned, accurate level); no image ever left this machine."
                + "\n粉碎 Shred: \(shredded.count) original(s) overwritten with random bytes then unlinked. See the limitation note in the fact card — on APFS this is best effort, not a guarantee.",
            artifacts: artifacts,
            metrics: [
                "inputs": .int(inputs.count),
                "cleaned": .int(cleaned.count),
                "reEncoded": .int(reEncoded.count),
                "shredded": .int(shredded.count),
                "ocrLines": .int(ocrLines),
                "anchorRendered": .bool(anchor != nil),
                "model": .string(reply.model),
                "generatedTokens": .int(reply.generatedTokens),
                "sampleRateHz": .int(plan.audioSampleRateHz)
            ]
        )
    }

    func resultIsPartial(cleaned: [URL]) -> Bool { !cleaned.isEmpty }

    /// Strip-only path: useful when the owner just wants the clean copy and
    /// keeps the original.
    func studioStrip(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let capability = await ffmpeg()
        guard let ffmpeg = capability.ffmpeg else {
            return CommandResult.failure(
                .zerotraceStudio,
                "ffmpeg is required.",
                commandID: commandID,
                category: ZeroTraceStudioError.ffmpegMissing.category
            )
        }
        let inputs = studioInputs(from: payload, document: document)
        guard !inputs.isEmpty else { return ENGPayload.missing("input", engine: .zerotraceStudio, commandID: commandID) }

        let gateGB = requirementGB(for: .light, plan: plan)
        guard let slot = await gate.reserve(weight: .light, memoryGB: gateGB) else {
            return await memoryRefusal(.zerotraceStudio, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        var outputs: [URL] = []
        var notes: [String] = []
        for input in inputs.prefix(24) {
            let strip = await studioStrip(input: input, ffmpeg: ffmpeg, capability: capability, plan: plan)
            if let output = strip.output {
                outputs.append(output)
                if strip.reEncoded { notes.append("\(input.lastPathComponent): re-encoded to drop atoms") }
            } else {
                notes.append("\(input.lastPathComponent): \(strip.reason.prefix(160))")
            }
        }
        return CommandResult(
            commandID: commandID,
            engine: .zerotraceStudio,
            ok: !outputs.isEmpty,
            headline: "元数据已剥离 · \(outputs.count) clean copies",
            body: (outputs.map { AppPaths.anonymise(url: $0) }.joined(separator: "\n")
                + (notes.isEmpty ? "" : "\n\n" + notes.joined(separator: "\n"))),
            artifacts: outputs.map { AppPaths.anonymise(url: $0) },
            metrics: ["inputs": .int(inputs.count), "outputs": .int(outputs.count), "modelInvolved": .bool(false)]
        )
    }

    /// Renders only the anchor briefing clip from an existing clean copy or a
    /// supplied text.
    func studioAnchor(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let capability = await ffmpeg()
        guard capability.isUsable else {
            return CommandResult.failure(
                .zerotraceStudio,
                "ffmpeg is required to render the anchor clip.",
                commandID: commandID,
                category: ZeroTraceStudioError.ffmpegMissing.category
            )
        }
        let script = ENGPayload.string(payload, "script", default: ENGPayload.string(payload, "text"))
        guard !script.isEmpty else { return ENGPayload.missing("script", engine: .zerotraceStudio, commandID: commandID) }

        let gateGB = requirementGB(for: .heavy, plan: plan)
        guard let slot = await gate.reserve(weight: .heavy, memoryGB: gateGB) else {
            return await memoryRefusal(.zerotraceStudio, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        guard let url = await studioRenderAnchor(
            script: script,
            title: ENGPayload.string(payload, "title", default: document.nodeName),
            plan: plan,
            capability: capability
        ) else {
            return CommandResult.failure(
                .zerotraceStudio,
                "Anchor render failed — see the console log for the ffmpeg error.",
                commandID: commandID,
                category: ZeroTraceStudioError.anchorRenderFailed.category
            )
        }
        return CommandResult(
            commandID: commandID,
            engine: .zerotraceStudio,
            ok: true,
            headline: "数字播报员成片就绪 · anchor clip ready",
            body: script,
            artifacts: [AppPaths.anonymise(url: url)],
            metrics: ["sampleRateHz": .int(plan.audioSampleRateHz), "scriptChars": .int(script.count), "modelInvolved": .bool(false)]
        )
    }

    /// Explicit destroy path, for the case where the owner sanitised earlier and
    /// now wants the source gone.
    func studioShred(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let inputs = studioInputs(from: payload, document: document)
        guard !inputs.isEmpty else { return ENGPayload.missing("input", engine: .zerotraceStudio, commandID: commandID) }
        var destroyed: [String] = []
        var refused: [String] = []
        for input in inputs.prefix(24) where ENGFiles.exists(input) {
            if await shredSecurely(input) {
                destroyed.append(AppPaths.anonymise(url: input))
            } else {
                refused.append(AppPaths.anonymise(url: input))
            }
        }
        await emit(
            .engine,
            "zerotrace shred: \(destroyed.count) destroyed, \(refused.count) refused",
            level: refused.isEmpty ? .success : .warning,
            payload: ["destroyed": .int(destroyed.count), "refused": .int(refused.count)]
        )
        return CommandResult(
            commandID: commandID,
            engine: .zerotraceStudio,
            ok: !destroyed.isEmpty,
            headline: "原始素材已粉碎 · \(destroyed.count) original(s) destroyed",
            body: destroyed.joined(separator: "\n")
                + (refused.isEmpty ? "" : "\n\n拒绝 Refused (protected store or unwritable):\n" + refused.joined(separator: "\n"))
                + "\n\nBest-effort warning: APFS is copy-on-write and SSDs wear-level, so an overwrite cannot provably remove every physical copy. `shred` semantics are not guaranteed here; unlinking plus overwrite defeats ordinary recovery, not a forensic chip read.",
            metrics: [
                "destroyed": .int(destroyed.count),
                "refused": .int(refused.count),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// Files to work on: the explicit `input`, plus whatever sits in the
    /// owner-configured ingest directories.
    func studioInputs(from payload: JSONValue, document: NodeSettings) -> [URL] {
        var inputs: [URL] = []
        let explicit = ENGPayload.strings(payload, "inputs") + [ENGPayload.path(payload)]
        for text in explicit where !text.isEmpty {
            guard let url = resolveInput(text) else { continue }
            if ENGFiles.isDirectory(url) {
                inputs.append(contentsOf: ENGFiles.mediaFiles(in: url, limit: 24))
            } else {
                inputs.append(url)
            }
        }
        for raw in document.studio.ingestDirectories {
            guard let url = AppPaths.resolve(userPath: raw), ENGFiles.isDirectory(url) else { continue }
            inputs.append(contentsOf: ENGFiles.mediaFiles(in: url, limit: 24))
        }
        var seen = Set<String>()
        return inputs.filter { seen.insert($0.path).inserted }
    }

    /// Runs the brief's command, then the re-encode fallback if stream copy is
    /// rejected by the container.
    func studioStrip(
        input: URL,
        ffmpeg: String,
        capability: ENGFFmpeg.Capability,
        plan: ModelPlan
    ) async -> (output: URL?, reEncoded: Bool, reason: String) {
        let base = AppPaths.output
        let stem = TextKit.safeFileName(input.deletingPathExtension().lastPathComponent, fallback: "clean")
        let ext = input.pathExtension.lowercased()
        let first = prepared(base).appendingPathComponent("clean-\(stem)-\(TextKit.fingerprint(input.path, length: 6)).\(ext.isEmpty ? "mov" : ext)")
        let copy = await ENGFFmpeg.stripMetadata(ffmpeg: ffmpeg, input: input, output: first, timeout: 240)
        if copy.succeeded, ENGFiles.size(first) > 0 {
            return (first, false, "")
        }
        let reencoded = prepared(base).appendingPathComponent("clean-\(stem)-\(TextKit.fingerprint(input.path, length: 6)).mp4")
        let fallback = await ENGFFmpeg.stripMetadataReencode(
            ffmpeg: ffmpeg,
            input: input,
            output: reencoded,
            sampleRateHz: plan.audioSampleRateHz,
            preferX264: capability.hasLibx264,
            timeout: 900
        )
        if fallback.succeeded, ENGFiles.size(reencoded) > 0 {
            try? AppPaths.fileManager.removeItem(at: first)
            return (reencoded, true, "")
        }
        return (nil, false, copy.combinedOutput.isEmpty ? fallback.combinedOutput : copy.combinedOutput + "\n" + fallback.combinedOutput)
    }

    /// Frames the OCR stage may look at: PDF pages rasterised locally, video
    /// frames sampled, still images used directly.
    func studioSampleImages(for url: URL, ffmpeg: String?, capability: ENGFFmpeg.Capability) async -> [URL] {
        let ext = url.pathExtension.lowercased()
        if ENGFiles.imageExtensions.contains(ext) { return [url] }
        if ext == "pdf" { return rasterizePDF(url, maxPages: 8) }
        guard let ffmpeg else { return [] }
        let directory = prepared(AppPaths.quarantine.appendingPathComponent("frames-\(ENGFiles.stamp())-\(TextKit.fingerprint(url.path, length: 6))"))
        let frames = await Shell.run(
            ffmpeg,
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-i", url.path,
                "-vf", "fps=1/4,scale=1600:-2:flags=bicubic",
                "-frames:v", "12",
                directory.appendingPathComponent("frame-%03d.png").path
            ],
            timeout: 180
        )
        guard frames.succeeded else { return [] }
        return ((try? AppPaths.fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension == "png" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Vision text recognition, on-device. Runs the whole OCR pass in one
    /// detached task so a 12-page report cannot stall the actor that answers the
    /// console; only `Sendable` values (URLs, strings) cross that boundary.
    func ocrText(in images: [URL]) async -> [String] {
        #if canImport(Vision)
        guard !images.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> [String] in
            var lines: [String] = []
            for url in images {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                // Pinned revision for reproducible readings. Revision 1 is still
                // selectable but predates the CJK coverage a Chinese lab report
                // or a bilingual field note needs, so the node pins the newest
                // text revision available on macOS 14.
                request.revision = VNRecognizeTextRequestRevision3
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    continue
                }
                for observation in request.results ?? [] {
                    if let candidate = observation.topCandidates(1).first {
                        let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { lines.append(text) }
                    }
                }
            }
            return lines
        }.value
        #else
        return []
        #endif
    }

    /// Rasterises PDF pages into the quarantine directory.
    func rasterizePDF(_ url: URL, maxPages: Int) -> [URL] {
        #if canImport(PDFKit)
        guard let document = PDFDocument(url: url) else { return [] }
        let directory = prepared(AppPaths.quarantine.appendingPathComponent("pdf-\(ENGFiles.stamp())-\(TextKit.fingerprint(url.path, length: 6))"))
        var outputs: [URL] = []
        let pages = min(document.pageCount, max(1, maxPages))
        for index in 0..<pages {
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let scale: CGFloat = 2.5
            let width = max(1, Int(bounds.width * scale))
            let height = max(1, Int(bounds.height * scale))
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { continue }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            page.draw(with: .mediaBox, to: context)
            guard let image = context.makeImage() else { continue }
            let target = directory.appendingPathComponent("page-\(String(format: "%03d", index)).png")
            guard let destination = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination) { outputs.append(target) }
        }
        return outputs
        #else
        return []
        #endif
    }

    /// Joins OCR output, then lets NaturalLanguage pull obvious entities so the
    /// model gets structured facts instead of a wall of recognised strings.
    func studioFactsText(recognised: [String]) -> String {
        let joined = recognised.joined(separator: "\n")
        let entities = studioEntities(in: joined)
        var output = joined.isEmpty ? "" : String(joined.prefix(6_000))
        if !entities.isEmpty {
            output += "\n\n[entities] " + entities.prefix(40).joined(separator: ", ")
        }
        return output
    }

    /// Person/location/date organisation tags from the recognised text. Used
    /// only to seed the prompt; the model still has to justify every claim.
    func studioEntities(in text: String) -> [String] {
        #if canImport(NaturalLanguage)
        guard !text.isEmpty else { return [] }
        // Bounded on purpose: tagger cost is linear in the string, and an OCR
        // dump from a 40-page scan would otherwise stall the actor.
        let scan = String(text.prefix(4_000))
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = scan
        var found: [String] = []
        tagger.enumerateTags(
            in: scan.startIndex..<scan.endIndex,
            unit: .word,
            scheme: .nameType,
            options: [.omitPunctuation, .omitWhitespace]
        ) { tag, tokenRange in
            let interesting: [NLTag] = [.personalName, .placeName, .organizationName]
            if let tag, interesting.contains(tag) {
                found.append(String(scan[tokenRange]))
            }
            return true
        }
        return Array(Set(found).sorted())
        #else
        return []
        #endif
    }

    /// Writes the deterministic fact card that records exactly what was removed
    /// and what was destroyed — the audit trail a lawyer or an editor asks for.
    func studioFactCard(
        reply: String,
        ocrLines: Int,
        cleaned: [URL],
        shredded: [URL],
        reEncoded: [URL],
        model: String
    ) -> String {
        """
        # 零痕脱敏记录 · Zero-Trace De-identification Record
        时间 When: \(Date().ppxISO8601)
        本机模型 Model: \(model)

        ## 核心事实 Core facts
        \(reply)

        ## 处理 Processed
        - 干净副本 Clean copies: \(cleaned.map { AppPaths.anonymise(url: $0) }.joined(separator: ", "))
        - 重编码 Re-encode fallback: \(reEncoded.isEmpty ? "none" : reEncoded.map(\.lastPathComponent).joined(separator: ", "))
        - OCR 行数 Lines read on-device: \(ocrLines)

        ## 销毁 Destroyed originals
        \(shredded.isEmpty ? "— none (shredOriginals is off or nothing was destroyed)" : shredded.map { AppPaths.anonymise(url: $0) }.joined(separator: "\n"))

        > Limitation: APFS is copy-on-write and NVMe wear-levels. Overwrite-then-unlink
        > defeats recovery by ordinary tools; it is not provably identical to a
        > single-write platter erase, and this node does not claim otherwise.
        """
    }

    func studioSystem(_ language: ConsoleLanguage) -> String {
        Self.systemTemplate(
            language,
            zh: "你是新闻事实核查助手。只从给定 OCR 文本中提取：谁、何时、何地、发生了什么、还有哪些不确定。不得补充文本中没有的细节。输出不超过 220 字的中文要点清单。",
            en: "You are a news fact-checker. From the supplied OCR text only, extract who, when, where, what happened, and what remains uncertain. Invent nothing that is not in the text. Reply with bullet points under 200 words."
        )
    }

    func studioPrompt(
        cleaned: [URL],
        reEncoded: [URL],
        shredded: [URL],
        facts: String,
        language: ConsoleLanguage
    ) -> String {
        // The generate call below asks for a 3072-token window, so the OCR dump
        // is capped here rather than letting a 12-file batch overflow the model.
        let evidence = facts.isEmpty
            ? (language.isChinese ? "（本机 OCR 未识别到任何文字）" : "(on-device OCR recognised no text)")
            : String(facts.prefix(6_000))
        return """
        已脱敏文件 Files sanitised: \(cleaned.map { $0.lastPathComponent }.joined(separator: ", "))
        重编码 Re-encoded: \(reEncoded.map { $0.lastPathComponent }.joined(separator: ", "))
        已销毁 Destroyed: \(shredded.map { $0.lastPathComponent }.joined(separator: ", "))

        \(language.isChinese ? "请从下面附带的本机 OCR 文本中提取核心事实。" : "Extract the core facts from the on-device OCR text appended below.")

        \(evidence)
        """
    }

    /// The secure destroy: random overwrite of every allocated block, sync, then
    /// unlink.
    ///
    /// Disclosed honestly in every result that uses it: APFS writes new blocks
    /// for a modified file (copy-on-write) and SSD controllers remap logical
    /// blocks, so overwriting the logical range does not prove the old physical
    /// bytes are gone. It removes the file from the filesystem, clears the
    /// common recovery tools, and is the best this API can do without
    /// `SecItem`-level hardware erase. The chunk buffer is reused across files
    /// so a 4K video costs one allocation, not one per block.
    func shredSecurely(_ url: URL) async -> Bool {
        guard ENGFiles.exists(url) else { return false }
        let bytes = ENGFiles.size(url)
        if bytes > 0 {
            let chunkSize = 1 << 20
            var chunk = ENGFiles.randomBytes(chunkSize)
            do {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(0))
                var remaining = bytes
                while remaining > 0 {
                    let take = Int(min(Int64(chunkSize), remaining))
                    if take == chunk.count {
                        try handle.write(contentsOf: chunk)
                    } else {
                        chunk = Data(chunk.prefix(take))
                        try handle.write(contentsOf: chunk)
                    }
                    remaining -= Int64(take)
                    if remaining > 0 { await Task.yield() }
                }
                try handle.synchronize()
            } catch {
                return false
            }
        }
        do {
            try AppPaths.fileManager.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

}
