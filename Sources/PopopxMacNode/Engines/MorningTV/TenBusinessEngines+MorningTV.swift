//
//  TenBusinessEngines+MorningTV.swift
//  PopopxMacNode — Engine 6 · morning_tv, split verbatim out of TenBusinessEngines.swift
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

/// Engine 6's own failure vocabulary, classified once so failure sites report
/// a machine-readable `errorCategory` next to the display message.
enum MorningTVError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case outsideBroadcastWindow
    case alreadyBroadcastToday
    case noFeedsConfigured
    case feedsReturnedNothing
    case scriptGenerationFailed

    var category: NodeErrorCategory {
        switch self {
        case .outsideBroadcastWindow, .alreadyBroadcastToday, .noFeedsConfigured:
            return .userInput
        case .feedsReturnedNothing, .scriptGenerationFailed:
            return .externalDependency
        }
    }

    var description: String {
        switch self {
        case .outsideBroadcastWindow: return "morning_tv: not the scheduled time"
        case .alreadyBroadcastToday: return "morning_tv: already broadcast today"
        case .noFeedsConfigured: return "morning_tv: no feeds configured"
        case .feedsReturnedNothing: return "morning_tv: feeds returned nothing usable"
        case .scriptGenerationFailed: return "morning_tv: script generation failed"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 6 · morning_tv

    /// The dawn bulletin: pull the owner's RSS/Atom list, deduplicate, write a
    /// spoken script with the local model, and render it as a captioned
    /// broadcast. `forced` is the console button; the scheduler path passes
    /// `false` so the fire-time gate actually means something.
    func morningBroadcast(payload: JSONValue, commandID: String?, forced: Bool) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let capability = await ffmpeg()
        let now = Date()
        let calendar = Calendar.current

        if !forced {
            guard morningWindowOpen(at: now, config: document.morningTv, calendar: calendar) else {
                return CommandResult(
                    commandID: commandID,
                    engine: .morningTv,
                    ok: false,
                    headline: "不在播出窗口 · not the scheduled time.",
                    body: "本节点设定 \(String(format: "%02d:%02d", document.morningTv.fireHour, document.morningTv.fireMinute)) 播出。The scheduled slot is \(String(format: "%02d:%02d", document.morningTv.fireHour, document.morningTv.fireMinute)); the next window opens \(morningCountdown(from: now, config: document.morningTv, calendar: calendar)). Use 立即播出 (forced) from the console to override.",
                    metrics: [
                        "fireHour": .int(document.morningTv.fireHour),
                        "fireMinute": .int(document.morningTv.fireMinute),
                        "inWindow": .bool(false),
                        "errorCategory": .string(MorningTVError.outsideBroadcastWindow.category.rawValue)
                    ]
                )
            }
            if let last = document.morningTv.lastBroadcastAt, calendar.isDate(last, inSameDayAs: now) {
                return CommandResult(
                    commandID: commandID,
                    engine: .morningTv,
                    ok: false,
                    headline: "今日已播出 · already broadcast today.",
                    body: "Last bulletin \(last.ppxISO8601). The scheduler will not repeat itself on the same morning; force it from the console if you want a second pass.",
                    metrics: [
                        "lastBroadcastAt": .string(last.ppxISO8601),
                        "inWindow": .bool(true),
                        "errorCategory": .string(MorningTVError.alreadyBroadcastToday.category.rawValue)
                    ]
                )
            }
        }

        let model = ENGOllama.resolvedModel(settings: document, plan: plan)
        let targets = morningFeedList(payload: payload, document: document)
        guard !targets.isEmpty else {
            return CommandResult(
                commandID: commandID,
                engine: .morningTv,
                ok: false,
                headline: "没有订阅源 · no feeds configured.",
                body: "Add RSS or Atom URLs in `MorningTvConfig.feeds` (wizard step 3) or pass `feeds` in the payload.",
                metrics: [
                    "feeds": .int(0),
                    "errorCategory": .string(MorningTVError.noFeedsConfigured.category.rawValue)
                ]
            )
        }

        let gateGB = requirementGB(for: .heavy, plan: plan)
        guard let slot = await gate.reserve(weight: .heavy, memoryGB: gateGB) else {
            return await memoryRefusal(.morningTv, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        let fetched = await fetchFeeds(targets, perFeed: 12)
        let deduped = dedupeFeeds(fetched.items)
        guard !deduped.kept.isEmpty else {
            return CommandResult(
                commandID: commandID,
                engine: .morningTv,
                ok: false,
                headline: "订阅源无可用条目 · feeds returned nothing usable.",
                body: (fetched.failures.isEmpty ? "All \(fetched.fetched) feed(s) parsed but produced no titled items." : fetched.failures.joined(separator: "\n"))
                    + "\n\nOnly RSS 2.0 and Atom are parsed, from the URLs you configured. This engine does not scrape sites and does not use a third-party news API.",
                metrics: [
                    "feeds": .int(targets.count),
                    "fetched": .int(fetched.fetched),
                    "items": .int(0),
                    "errorCategory": .string(MorningTVError.feedsReturnedNothing.category.rawValue)
                ]
            )
        }
        guard await ENGOllama.isReachable() else {
            return await modelRefusal(.morningTv, model: model, commandID: commandID)
        }

        let words = Int(Double(document.morningTv.targetMinutes * 60) * 2.6)
        let reply: ENGOllama.Reply
        do {
            reply = try await ENGOllama.generate(
                model: model,
                prompt: morningScriptPrompt(items: deduped.kept, minutes: document.morningTv.targetMinutes, words: words, nodeName: document.nodeName, language: document.language),
                system: morningScriptSystem(document.language),
                temperature: 0.45,
                contextTokens: 4_096,
                timeout: 240
            )
        } catch {
            return CommandResult(
                commandID: commandID,
                engine: .morningTv,
                ok: false,
                headline: "播报稿生成失败 · script failed.",
                body: String(describing: error),
                metrics: [
                    "items": .int(deduped.kept.count),
                    "feeds": .int(fetched.fetched),
                    "errorCategory": .string(MorningTVError.scriptGenerationFailed.category.rawValue)
                ]
            )
        }

        let scriptURL = ENGFFmpeg.outputURL("morning-script-\(ENGFiles.stamp())", fileExtension: "md")
        _ = ENGFiles.write(morningScriptDocument(
            script: reply.text,
            items: deduped.kept,
            feeds: targets,
            model: reply.model,
            minutes: document.morningTv.targetMinutes,
            language: document.language
        ), to: scriptURL)

        var artifacts = [AppPaths.anonymise(url: scriptURL)]
        var videoRendered = false
        var bumperURL: URL?

        if capability.isUsable, let ffmpeg = capability.ffmpeg {
            if plan.heavyVideoLocally && document.morningTv.targetMinutes >= 3 {
                let bumper = prepared(AppPaths.quarantine)
                    .appendingPathComponent("morning-bumper-\(ENGFiles.stamp()).mp4")
                if (await renderWithLTX(prompt: morningBumperPrompt(language: document.language), seconds: 6, output: bumper, plan: plan)).succeeded,
                   ENGFiles.size(bumper) > 0 {
                    bumperURL = bumper
                }
            }
            if let clip = await studioRenderAnchor(
                script: reply.text,
                title: "\(String(format: "%02d:%02d", document.morningTv.fireHour, document.morningTv.fireMinute)) · \(document.nodeName)",
                plan: plan,
                capability: capability
            ) {
                let parts = [bumperURL, clip].compactMap { $0 }
                if parts.count > 1 {
                    let joined = ENGFFmpeg.outputURL("morning-tv-\(ENGFiles.stamp())", fileExtension: "mp4")
                    if await concatVideo(ffmpeg: ffmpeg, parts: parts, output: joined) {
                        artifacts.append(AppPaths.anonymise(url: joined))
                        videoRendered = true
                    }
                }
                if !videoRendered {
                    if let bumperURL { artifacts.append(AppPaths.anonymise(url: bumperURL)) }
                    artifacts.append(AppPaths.anonymise(url: clip))
                    videoRendered = true
                }
            }
        }
        if !videoRendered, let audio = await studioNarrate(script: reply.text, plan: plan) {
            artifacts.append(AppPaths.anonymise(url: audio))
        }

        await settings.mutate { document in
            document.morningTv.lastBroadcastAt = now
        }
        await emit(
            .engine,
            "morning tv: \(deduped.kept.count) headlines → \(reply.text.count) chars, video \(videoRendered ? "rendered" : "audio only")",
            level: .success,
            payload: ["feeds": .int(fetched.fetched), "items": .int(deduped.kept.count), "video": .bool(videoRendered)]
        )

        return CommandResult(
            commandID: commandID,
            engine: .morningTv,
            ok: true,
            headline: "晨间电视已生成 · \(deduped.kept.count) headlines in a \(document.morningTv.targetMinutes)-minute bulletin",
            body: reply.text
                + "\n\n——\n订阅源 Feeds: \(fetched.fetched)/\(targets.count) reached"
                + (fetched.failures.isEmpty ? "" : ", \(fetched.failures.count) failed")
                + "\n去重 Deduplicated: \(deduped.dropped) syndicated duplicates dropped (Jaccard ≥ 0.72 on title tokens)"
                + "\n视频 Video: \(videoRendered ? "captioned slate" : "narration only")"
                + (bumperURL == nil ? "" : " + LTX bumper")
                + "\n音频 Audio: \(plan.audioSampleRateHz) Hz · 本机模型 model \(reply.model). Headlines were fetched over plain HTTPS from your own feed list; nothing went to a news aggregator.",
            artifacts: artifacts,
            metrics: [
                "feedsConfigured": .int(targets.count),
                "feedsReached": .int(fetched.fetched),
                "feedFailures": .int(fetched.failures.count),
                "items": .int(deduped.kept.count),
                "duplicatesDropped": .int(deduped.dropped),
                "scriptChars": .int(reply.text.count),
                "targetWords": .int(words),
                "videoRendered": .bool(videoRendered),
                "bumperRendered": .bool(bumperURL != nil),
                "sampleRateHz": .int(plan.audioSampleRateHz),
                "model": .string(reply.model),
                "generatedTokens": .int(reply.generatedTokens)
            ]
        )
    }

    /// Text/audio only — the "read me the headlines now" button, no render.
    func morningDigest(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let plan = await modelPlan()
        let targets = morningFeedList(payload: payload, document: document)
        guard !targets.isEmpty else { return ENGPayload.missing("feeds", engine: .morningTv, commandID: commandID) }
        let gateGB = requirementGB(for: .light, plan: plan)
        guard let slot = await gate.reserve(weight: .light, memoryGB: gateGB) else {
            return await memoryRefusal(.morningTv, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        let fetched = await fetchFeeds(targets, perFeed: ENGPayload.int(payload, "limit", default: 10))
        let deduped = dedupeFeeds(fetched.items)
        let listing = deduped.kept.prefix(30).enumerated().map { index, item -> String in
            let stamp = item.publishedAt.map { $0.ppxClock } ?? "—"
            return "\(index + 1). [\(item.feed)] \(TextKit.truncate(item.title, to: 110)) · \(stamp)"
        }.joined(separator: "\n")
        let url = ENGFFmpeg.outputURL("morning-digest-\(ENGFiles.stamp())", fileExtension: "md")
        _ = ENGFiles.write("""
        # 晨间摘要 · Morning digest
        生成 Generated: \(Date().ppxISO8601)
        订阅源 Feeds: \(targets.count) configured, \(fetched.fetched) reached
        条目 Items: \(deduped.kept.count) after dedupe (\(deduped.dropped) dropped)

        \(listing.isEmpty ? "（无条目 nothing parsed）" : listing)

        \(fetched.failures.isEmpty ? "" : "## 失败 Failures\n" + fetched.failures.joined(separator: "\n"))
        """, to: url)

        return CommandResult(
            commandID: commandID,
            engine: .morningTv,
            ok: !deduped.kept.isEmpty,
            headline: "摘要就绪 · \(deduped.kept.count) headlines",
            body: deduped.kept.isEmpty
                ? fetched.failures.joined(separator: "\n")
                : listing,
            artifacts: [AppPaths.anonymise(url: url)],
            metrics: [
                "feeds": .int(targets.count),
                "reached": .int(fetched.fetched),
                "items": .int(deduped.kept.count),
                "duplicatesDropped": .int(deduped.dropped),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// Reports the schedule so the console can show a countdown, and so the
    /// composition root can verify the gate the scheduler depends on.
    func morningSchedule(commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let calendar = Calendar.current
        let now = Date()
        let next = nextMorningFire(from: now, config: document.morningTv, calendar: calendar)
        return CommandResult(
            commandID: commandID,
            engine: .morningTv,
            ok: true,
            headline: "播出计划 · \(String(format: "%02d:%02d", document.morningTv.fireHour, document.morningTv.fireMinute)) daily",
            body: "下一次 Next: \(next.ppxISO8601) (\(morningCountdown(from: now, config: document.morningTv, calendar: calendar)))\n窗口 Window: fire time + 90 min, so a laptop that was asleep at 06:30 still broadcasts when it wakes.\n上次 Last: \(document.morningTv.lastBroadcastAt?.ppxISO8601 ?? "never")\n语音 Voice: \(document.morningTv.voiceRef)\n订阅源 Feeds: \(document.morningTv.feeds.count)",
            metrics: [
                "fireHour": .int(document.morningTv.fireHour),
                "fireMinute": .int(document.morningTv.fireMinute),
                "nextFireAt": .string(next.ppxISO8601),
                "inWindow": .bool(morningWindowOpen(at: now, config: document.morningTv, calendar: calendar)),
                "targetMinutes": .int(document.morningTv.targetMinutes),
                "feeds": .int(document.morningTv.feeds.count)
            ]
        )
    }

    /// Feed list: configured first, payload additions after, deduplicated.
    func morningFeedList(payload: JSONValue, document: NodeSettings) -> [String] {
        var seen = Set<String>()
        return (document.morningTv.feeds + ENGPayload.strings(payload, "feeds"))
            .filter { !$0.isEmpty && ENGNet.url($0) != nil && seen.insert($0).inserted }
    }

    /// Fetches in parallel but keeps failure reporting per-feed, because a single
    /// dead subscription should never sink the bulletin.
    func fetchFeeds(_ targets: [String], perFeed: Int) async -> (items: [ENGFeedItem], fetched: Int, failures: [String]) {
        var failures: [String] = []
        var parsed: [(String, [ENGFeedItem])] = []
        await withTaskGroup(of: (String, Result<ENGNet.Response, ENGNet.NetError>).self) { group in
            for target in targets.prefix(12) {
                group.addTask { (target, await ENGNet.get(target, timeout: 12)) }
            }
            for await (target, result) in group {
                switch result {
                case .success(let response):
                    // Parsing happens here, not inside the child task: the
                    // `XMLParser` delegate is a class and stays on one context.
                    parsed.append((target, ENGFeedParser.parse(data: response.data, feed: target, limit: max(1, perFeed))))
                case .failure(let error):
                    failures.append("\(String(target.prefix(70))): \(error)")
                }
            }
        }
        let ordering = Dictionary(uniqueKeysWithValues: targets.prefix(12).enumerated().map { ($0.element, $0.offset) })
        parsed.sort { (ordering[$0.0] ?? 0) < (ordering[$1.0] ?? 0) }
        return (parsed.flatMap(\.1), parsed.count, failures)
    }

    /// Syndicated wire copy appears in several feeds at once; near-duplicate
    /// titles are collapsed so the spoken script does not read the same story
    /// three times.
    func dedupeFeeds(_ items: [ENGFeedItem]) -> (kept: [ENGFeedItem], dropped: Int) {
        var kept: [ENGFeedItem] = []
        var fingerprints: [Set<String>] = []
        var dropped = 0
        for item in items {
            let tokens = ENGFeedParser.tokens(item.title)
            if tokens.isEmpty {
                dropped += 1
                continue
            }
            if fingerprints.contains(where: { ENGFeedParser.jaccard(tokens, $0) >= 0.72 }) {
                dropped += 1
                continue
            }
            fingerprints.append(tokens)
            kept.append(item)
        }
        let latest = kept.sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
        return (latest, dropped)
    }

    /// The fire gate: the configured minute plus a 90-minute grace so a sleeping
    /// Mac still broadcasts on wake, but a stray command at 15:00 does not.
    func morningWindowOpen(at date: Date, config: MorningTvConfig, calendar: Calendar) -> Bool {
        guard let fire = calendar.date(bySettingHour: config.fireHour, minute: config.fireMinute, second: 0, of: date) else { return false }
        if date < fire { return false }
        return date.timeIntervalSince(fire) <= 90 * 60
    }

    func nextMorningFire(from date: Date, config: MorningTvConfig, calendar: Calendar) -> Date {
        guard let today = calendar.date(bySettingHour: config.fireHour, minute: config.fireMinute, second: 0, of: date) else {
            return date.addingTimeInterval(24 * 3_600)
        }
        return today > date ? today : calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(24 * 3_600)
    }

    func morningCountdown(from date: Date, config: MorningTvConfig, calendar: Calendar) -> String {
        let interval = max(0, nextMorningFire(from: date, config: config, calendar: calendar).timeIntervalSince(date))
        let hours = Int(interval) / 3_600
        let minutes = (Int(interval) % 3_600) / 60
        return "in \(hours) h \(minutes) min"
    }

    // MARK: - P4-F09: the scheduler the 「按计划」 action claimed

    /// The due predicate, pure and testable: the engine is switched on, at
    /// least one feed is configured, the fire window is open, and no bulletin
    /// has gone out today. The broadcast itself re-checks the window and the
    /// same-day bookmark; this predicate only decides whether a tick is worth
    /// starting (and keeps an empty-window tick from minting a failed receipt
    /// every 60 seconds).
    func morningScheduledDue(now: Date, document: NodeSettings, calendar: Calendar) -> Bool {
        guard document.isEnabled(.morningTv), !document.morningTv.feeds.isEmpty else { return false }
        guard morningWindowOpen(at: now, config: document.morningTv, calendar: calendar) else { return false }
        if let last = document.morningTv.lastBroadcastAt, calendar.isDate(last, inSameDayAs: now) {
            return false
        }
        return true
    }

    /// One scheduler tick: runs the real 「按计划」 broadcast when due, nil when
    /// not. The composition root's app tick calls this every minute; the
    /// runner is injectable so tests can prove the trigger without network or
    /// ffmpeg. The real path writes `lastBroadcastAt` when it produces the
    /// bulletin, which is what makes the next same-day tick a no-op.
    public func morningScheduledTick(
        now: Date = Date(),
        calendar: Calendar = .current,
        broadcast: (@Sendable () async -> CommandResult)? = nil
    ) async -> CommandResult? {
        await bootstrap()
        let document = await settings.current()
        guard morningScheduledDue(now: now, document: document, calendar: calendar) else { return nil }
        let executionID = UUID()
        return await tracked(
            .morningTv,
            action: "scheduled",
            commandID: nil,
            origin: .scheduler,
            executionID: executionID
        ) {
            if let broadcast {
                return await broadcast()
            }
            return await self.morningBroadcast(payload: .object([:]), commandID: nil, forced: false)
        }
    }

    func morningScriptSystem(_ language: ConsoleLanguage) -> String {
        Self.systemTemplate(
            language,
            zh: "你是晨间广播编辑。只使用提供的标题与摘要，不得补充外部知识。输出适合口播的中文播报稿：开场一句、每条新闻一到两句、结尾一句。不要使用项目符号，不要输出链接，总字数按要求的字数控制。",
            en: "You are a morning radio editor. Use only the supplied headlines and summaries; add no outside knowledge. Output broadcast-ready prose: one opening line, one or two sentences per story, one closing line. No bullet points, no links, respect the requested length."
        )
    }

    func morningScriptPrompt(
        items: [ENGFeedItem],
        minutes: Int,
        words: Int,
        nodeName: String,
        language: ConsoleLanguage
    ) -> String {
        let listing = items.prefix(40).enumerated().map { index, item -> String in
            "\(index + 1). [\(item.feed)] \(TextKit.truncate(item.title, to: 160))"
                + (item.summary.isEmpty ? "" : " — \(TextKit.truncate(item.summary, to: 260))")
        }.joined(separator: "\n")
        return """
        节点 Node: \(nodeName)
        目标时长 Target: \(minutes) min ≈ \(words) words
        条目 Items (\(items.count)):
        \(listing)

        \(language.isChinese ? "请写出口播播报稿。" : "Write the spoken bulletin now.")
        """
    }

    func morningBumperPrompt(language: ConsoleLanguage) -> String {
        language.isChinese
            ? "6 秒开场动画：深蓝色背景上浮现柔和的晨光光晕，缓慢推进，无任何文字与品牌标识。"
            : "Six second opening bumper: a slow push into a soft dawn glow over deep blue, no text, no logos."
    }

    func morningScriptDocument(
        script: String,
        items: [ENGFeedItem],
        feeds: [String],
        model: String,
        minutes: Int,
        language: ConsoleLanguage
    ) -> String {
        let sources = items.prefix(40).enumerated().map { index, item -> String in
            "\(index + 1). \(item.title)\n   \(item.link.isEmpty ? "(no link)" : item.link) · \(item.publishedAt?.ppxISO8601 ?? "undated")"
        }.joined(separator: "\n")
        return """
        # 晨间电视播报稿 · Morning TV bulletin
        时间 When: \(Date().ppxISO8601)
        长度 Target: \(minutes) min
        模型 Model: \(model)
        订阅源 Feeds: \(feeds.joined(separator: ", "))

        ## 口播稿 Script
        \(script)

        ## 来源 Sources
        \(sources)
        """
    }

}
