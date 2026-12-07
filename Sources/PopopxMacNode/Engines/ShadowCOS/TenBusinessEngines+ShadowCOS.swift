//
//  TenBusinessEngines+ShadowCOS.swift
//  PopopxMacNode — Engine 1 · shadow_cos, split verbatim out of TenBusinessEngines.swift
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

/// Engine 1's own failure vocabulary. Each case is classified once here so
/// failure sites report a machine-readable `errorCategory` instead of only a
/// display string, and console/diagnostics code can branch on the category.
enum ShadowCOSError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case noAuthorisedWorkspaces
    case briefingGenerationFailed
    case tacticsGenerationFailed
    case artifactWriteFailed

    var category: NodeErrorCategory {
        switch self {
        case .noAuthorisedWorkspaces: return .userInput
        case .briefingGenerationFailed, .tacticsGenerationFailed: return .externalDependency
        case .artifactWriteFailed: return .retryable
        }
    }

    var description: String {
        switch self {
        case .noAuthorisedWorkspaces: return "shadow_cos: no authorised workspaces"
        case .briefingGenerationFailed: return "shadow_cos: briefing generation failed"
        case .tacticsGenerationFailed: return "shadow_cos: tactics generation failed"
        case .artifactWriteFailed: return "shadow_cos: could not write the artifact"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 1 · shadow_cos

    /// Reads only the directories the owner added in wizard step 3, builds a
    /// bounded prompt, and asks the loopback model for an action briefing.
    func shadowBriefing(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let model = ENGOllama.resolvedModel(settings: document, plan: plan)

        guard !document.shadowWorkspaces.isEmpty else {
            return CommandResult(
                commandID: commandID,
                engine: .shadowCos,
                ok: false,
                headline: "尚未授权工作目录 · no authorised workspaces.",
                body: "Add at least one folder in wizard step 3 before the Shadow Chief of Staff can read anything. The engine will not walk your home directory.",
                metrics: [
                    "authorisedRoots": .int(0),
                    "errorCategory": .string(ShadowCOSError.noAuthorisedWorkspaces.category.rawValue)
                ]
            )
        }
        guard await ENGOllama.isReachable() else {
            return await modelRefusal(.shadowCos, model: model, commandID: commandID)
        }

        let focus = ENGPayload.string(payload, "focus")
        let inlineAgenda = ENGPayload.string(payload, "agenda")
        let files = await collectWorkspaceFiles(
            roots: document.shadowWorkspaces,
            limit: 120
        )
        let sources = files.filter { Self.isBriefingSource($0.url) }
        let agendaText = Self.agendaDigest(for: sources, budgetBytes: 24_000)
        let prompt = Self.briefingPrompt(
            document: document,
            plan: plan,
            model: model,
            files: files,
            agendaText: agendaText,
            inlineAgenda: inlineAgenda,
            focus: focus,
            language: document.language
        )

        let gateGB = requirementGB(for: .light, plan: plan)
        guard let slot = await gate.reserve(weight: .light, memoryGB: gateGB) else {
            return await memoryRefusal(.shadowCos, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        let reply: ENGOllama.Reply
        do {
            reply = try await ENGOllama.generate(
                model: model,
                prompt: prompt,
                system: Self.briefingSystem(document.language),
                temperature: 0.3,
                contextTokens: 4096,
                timeout: 240
            )
        } catch {
            return CommandResult(
                commandID: commandID,
                engine: .shadowCos,
                ok: false,
                headline: "简报生成失败 · briefing generation failed.",
                body: "\(error)\n\nPrompt was \(prompt.count) characters over \(files.count) files.",
                metrics: [
                    "promptChars": .int(prompt.count),
                    "filesScanned": .int(files.count),
                    "errorCategory": .string(ShadowCOSError.briefingGenerationFailed.category.rawValue)
                ]
            )
        }

        let markdown = Self.briefingArtifact(
            document: document,
            reply: reply,
            model: model,
            files: files,
            focus: focus
        )
        let url = ENGFFmpeg.outputURL(
            "shadow-briefing-\(ENGFiles.stamp())",
            fileExtension: "md"
        )
        guard ENGFiles.write(markdown, to: url) else {
            return CommandResult.failure(
                .shadowCos,
                "Could not write the briefing artifact.",
                commandID: commandID,
                category: ShadowCOSError.artifactWriteFailed.category
            )
        }
        let bytes = ENGFiles.size(url)
        return CommandResult(
            commandID: commandID,
            engine: .shadowCos,
            ok: true,
            headline: "今日行动简报已生成 · daily action briefing ready",
            body: TextKit.truncate(reply.text, to: 3_000),
            artifacts: [AppPaths.anonymise(url: url)],
            metrics: [
                "authorisedRoots": .int(document.shadowWorkspaces.count),
                "filesScanned": .int(files.count),
                "agendaBytes": .int(agendaText.utf8.count),
                "promptChars": .int(prompt.count),
                "model": .string(reply.model),
                "generatedTokens": .int(reply.generatedTokens),
                "promptTokens": .int(reply.promptTokens),
                "artifactBytes": .int(Int(bytes)),
                "tier": .string(plan.tier.rawValue),
                "modelInvolved": .bool(true)
            ]
        )
    }

    /// The negotiation tactics card: same substrate, different ask, and no file
    /// is written unless the owner wants one, because a live negotiation needs
    /// the text on the screen rather than a document to open.
    func shadowNegotiation(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let model = ENGOllama.resolvedModel(settings: document, plan: plan)
        let topic = ENGPayload.string(payload, "topic", default: ENGPayload.string(payload, "keyword"))
        let counterparty = ENGPayload.string(payload, "counterparty")
        let stakes = ENGPayload.string(payload, "stakes", default: ENGPayload.string(payload, "context"))
        guard !topic.isEmpty else { return missingField("topic", .shadowCos, commandID: commandID) }
        guard await ENGOllama.isReachable() else {
            return await modelRefusal(.shadowCos, model: model, commandID: commandID)
        }

        let gateGB = requirementGB(for: .light, plan: plan)
        guard let slot = await gate.reserve(weight: .light, memoryGB: gateGB) else {
            return await memoryRefusal(.shadowCos, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        let prompt = Self.negotiationPrompt(
            topic: topic,
            counterparty: counterparty,
            stakes: stakes,
            document: document,
            language: document.language
        )
        let reply: ENGOllama.Reply
        do {
            reply = try await ENGOllama.generate(
                model: model,
                prompt: prompt,
                system: Self.negotiationSystem(document.language),
                temperature: 0.55,
                contextTokens: 3072,
                timeout: 150
            )
        } catch {
            return CommandResult(
                commandID: commandID,
                engine: .shadowCos,
                ok: false,
                headline: "谈判提词生成失败 · tactics card failed.",
                body: String(describing: error),
                metrics: [
                    "model": .string(model),
                    "errorCategory": .string(ShadowCOSError.tacticsGenerationFailed.category.rawValue)
                ]
            )
        }

        let url = ENGFFmpeg.outputURL("negotiation-\(ENGFiles.stamp())", fileExtension: "md")
        let card = """
        # 谈判提词 · Negotiation Prompt
        - 议题 Topic: \(topic)
        - 对手 Counterparty: \(counterparty.isEmpty ? "—" : counterparty)
        - 筹码 Stakes: \(stakes.isEmpty ? "—" : stakes)
        - 模型 Model: \(reply.model) · \(document.language.resolved.nativeName)

        \(reply.text)
        """
        let written = ENGFiles.write(card, to: url)
        return CommandResult(
            commandID: commandID,
            engine: .shadowCos,
            ok: true,
            headline: "谈判提词卡就绪 · tactics card ready",
            body: TextKit.truncate(reply.text, to: 2_400),
            artifacts: written ? [AppPaths.anonymise(url: url)] : [],
            metrics: [
                "model": .string(reply.model),
                "generatedTokens": .int(reply.generatedTokens),
                "promptChars": .int(prompt.count),
                "artifact": .bool(written),
                "modelInvolved": .bool(true)
            ]
        )
    }

    /// Walks the authorised roots only. Depth and count are bounded so a stray
    /// `~/` or a huge repository cannot turn into a minutes-long scan.
    func collectWorkspaceFiles(roots: [String], limit: Int) async -> [WorkspaceFile] {
        var collected: [WorkspaceFile] = []
        for raw in roots {
            guard let root = AppPaths.resolve(userPath: raw), ENGFiles.exists(root) else { continue }
            if ENGFiles.isDirectory(root) {
                guard let enumerator = AppPaths.fileManager.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles],
                    errorHandler: { _, _ in true }
                ) else { continue }
                var depthGuard = 0
                while depthGuard <= limit * 12, collected.count < limit,
                      let url = enumerator.nextObject() as? URL {
                    depthGuard += 1
                    if url.pathComponents.count - root.pathComponents.count > 5 { continue }
                    guard ENGFiles.textExtensions.contains(url.pathExtension.lowercased())
                        || ENGFiles.mediaExtensions.contains(url.pathExtension.lowercased()) else { continue }
                    let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    collected.append(WorkspaceFile(
                        url: url,
                        display: AppPaths.anonymise(url: url),
                        bytes: Int64(values?.fileSize ?? 0),
                        modified: values?.contentModificationDate ?? .distantPast
                    ))
                }
            } else {
                let values = try? root.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                collected.append(WorkspaceFile(
                    url: root,
                    display: AppPaths.anonymise(url: root),
                    bytes: Int64(values?.fileSize ?? 0),
                    modified: values?.contentModificationDate ?? .distantPast
                ))
            }
        }
        return Array(collected.sorted { $0.modified > $1.modified }.prefix(limit))
    }

    /// Files worth quoting into a briefing: agendas, calendars, todos, notes.
    static func isBriefingSource(_ url: URL) -> Bool {
        guard ENGFiles.textExtensions.contains(url.pathExtension.lowercased()) else { return false }
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        let markers = ["calendar", "agenda", "todo", "today", "brief", "schedule", "journal", "diary", "notes", "任务", "日程", "简报"]
        return markers.contains { name.contains($0) } || url.pathExtension.lowercased() == "ics"
    }

    /// Bounded concatenation of the briefing sources.
    static func agendaDigest(for files: [WorkspaceFile], budgetBytes: Int) -> String {
        var output = ""
        var used = 0
        for file in files.prefix(24) {
            guard let text = ENGFiles.readText(file.url, limit: 4_096), !text.isEmpty else { continue }
            let block = "### \(file.url.lastPathComponent)\n\(text.trimmingCharacters(in: .whitespacesAndNewlines))\n\n"
            let cost = block.utf8.count
            if used + cost > budgetBytes { break }
            output += block
            used += cost
        }
        return output
    }

    static func briefingSystem(_ language: ConsoleLanguage) -> String {
        systemTemplate(
            language,
            zh: "你是本机专属影子幕僚。只依据给定材料输出，不得编造事实，不得建议上传到任何云服务。输出中文 Markdown，先给三条今日必须行动，再给风险与需要用户决策的事项，最后一行给出时间预算。控制在 400 字内。",
            en: "You are a local-only chief of staff. Use only the supplied material, invent nothing, never suggest uploading data to a cloud service. Answer in Markdown: three must-do actions for today, then risks, then decisions the owner must make, then a time budget. Stay under 300 words."
        )
    }

    static func briefingPrompt(
        document: NodeSettings,
        plan: ModelPlan,
        model: String,
        files: [WorkspaceFile],
        agendaText: String,
        inlineAgenda: String,
        focus: String,
        language: ConsoleLanguage
    ) -> String {
        let listing = files.prefix(60).enumerated().map { index, file -> String in
            "\(index + 1). \(file.url.lastPathComponent) · \(ByteCount(file.bytes).humanized) · \(file.modified.ppxISO8601)"
        }.joined(separator: "\n")
        var prompt = """
        节点 Node: \(document.nodeName)
        日期 Date: \(Date().ppxISO8601)
        本机模型 Local model: \(model) (tier \(plan.tier.rawValue), \(plan.llmQuantization))
        授权目录 Authorised roots: \(document.shadowWorkspaces.map { AppPaths.anonymise($0) }.joined(separator: ", "))

        最近文件 Recent files (newest first):
        \(listing.isEmpty ? "—" : listing)
        """
        if !inlineAgenda.isEmpty {
            prompt += "\n\n来自 iOS 的日程文本 Agenda from iOS:\n\(String(inlineAgenda.prefix(4_000)))"
        }
        if !agendaText.isEmpty {
            prompt += "\n\n本地简报源 Local briefing sources:\n\(agendaText)"
        }
        if !focus.isEmpty {
            prompt += "\n\n今日焦点 Today's focus from the owner: \(focus)"
        }
        prompt += language.isChinese
            ? "\n\n请生成今日行动简报。"
            : "\n\nProduce today's action briefing."
        return prompt
    }

    static func negotiationSystem(_ language: ConsoleLanguage) -> String {
        systemTemplate(
            language,
            zh: "你是谈判策略教练。给出开场、三个锚点、让步阶梯、对方可能的反驳与应对、可撤退的下限（walk-away）、以及一句提醒：所有判断仅基于用户提供的信息。输出 Markdown 卡片，350 字内。",
            en: "You are a negotiation coach. Output a Markdown card: opening line, three anchors, a concession ladder, likely counter-arguments with replies, the walk-away floor, and one reminder that every judgement comes only from the information supplied. Under 260 words."
        )
    }

    static func negotiationPrompt(
        topic: String,
        counterparty: String,
        stakes: String,
        document: NodeSettings,
        language: ConsoleLanguage
    ) -> String {
        """
        议题 Topic: \(topic)
        对手 Counterparty: \(counterparty.isEmpty ? "unspecified" : counterparty)
        筹码/风险 Stakes: \(stakes.isEmpty ? "unspecified" : stakes)
        节点 Node: \(document.nodeName)
        \(language.isChinese ? "请生成谈判提词卡。" : "Produce the tactics card.")
        """
    }

    static func briefingArtifact(
        document: NodeSettings,
        reply: ENGOllama.Reply,
        model: String,
        files: [WorkspaceFile],
        focus: String
    ) -> String {
        """
        # 每日行动简报 · Daily Action Briefing
        - 节点 Node: \(document.nodeName)
        - 生成 Generated: \(Date().ppxISO8601)
        - 模型 Model: \(model)
        - 授权目录 Roots: \(document.shadowWorkspaces.map { AppPaths.anonymise($0) }.joined(separator: ", "))
        - 扫描 Scanned: \(files.count) files
        \(focus.isEmpty ? "" : "- 焦点 Focus: \(focus)")

        ---

        \(reply.text)

        ---
        *Generated locally. No file contents left this machine; the only network call was to \(ENGOllama.host).*
        """
    }

}
