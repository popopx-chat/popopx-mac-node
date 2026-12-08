//
//  NodeNotificationCenter.swift
//  PopopxMacNode — P4-07: the local notification inbox and delivery engine.
//
//  One hardened single-document ledger (`notifications.json`) holds the
//  settings and a bounded inbox. Publishing is: master switch → mute check →
//  sanitize → persist → deliver. The store never receives a `ConsoleEvent`
//  payload: the tap in the App passes only the channel, the level and the
//  already-rendered console line, so a notification record cannot become a
//  second, unredacted copy of event data.
//
//  Delivery is honest by construction: the library ships only the silent
//  deliverer (`.unavailable`), the App injects the `UserNotifications` bridge,
//  and a denied permission is recorded as `permissionDenied` — the inbox shows
//  it rather than claiming a banner appeared. No remote push exists here.
//

import Foundation

public actor NodeNotificationCenter {
    struct NotificationsDocument: Codable {
        var settings: NodeNotificationSettings
        var records: [NodeNotificationRecord]
    }

    private let ledger: AgentJSONLedger<NotificationsDocument>
    private let deliverer: NotificationDeliverer
    private let clock: @Sendable () -> Date
    private var settings: NodeNotificationSettings
    private var records: [NodeNotificationRecord]
    private let writesBlocked: Bool
    private let ledgerWarning: String?

    public init(
        url: URL,
        deliverer: NotificationDeliverer = SilentNotificationDeliverer(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let ledger = AgentJSONLedger<NotificationsDocument>(
            url: url,
            schemaVersion: 1,
            makeEmpty: {
                NotificationsDocument(settings: NodeNotificationSettings(), records: [])
            }
        )
        self.ledger = ledger
        self.deliverer = deliverer
        self.clock = now
        let loaded = ledger.load()
        self.settings = loaded.state.settings
        self.records = loaded.state.records
        self.writesBlocked = loaded.readOnly
        self.ledgerWarning = loaded.warning
    }

    public func warning() -> String? { ledgerWarning }
    public func isReadOnly() -> Bool { writesBlocked }

    public func currentSettings() -> NodeNotificationSettings { settings }

    public func recentRecords(limit: Int) -> [NodeNotificationRecord] {
        let bounded = min(max(limit, 1), NodeNotificationLimits.maximumReportLimit)
        return Array(records.suffix(bounded).reversed())
    }

    public func recordCount() -> Int { records.count }

    // MARK: - Publish

    /// The App's hub tap calls this for every `ConsoleEvent`. The message is
    /// cut to one sanitized line and stored with its delivery outcome; the
    /// event payload is not a parameter, so it cannot leak into the ledger.
    @discardableResult
    public func publish(
        category: ConsoleEvent.Channel,
        level: EventLevel,
        title: String,
        message: String
    ) async -> NotificationPublishOutcome {
        guard settings.enabled else {
            return .ignored("master switch is off")
        }
        guard !writesBlocked else {
            return .ignored("the notification ledger is read-only")
        }
        let now = clock()
        let muted = settings.isMuted(category)
        var record = NodeNotificationRecord(
            category: category,
            level: level,
            title: Self.sanitize(title, limit: NodeNotificationLimits.maximumTitleLength)
                ?? category.rawValue,
            message: Self.sanitize(message, limit: NodeNotificationLimits.maximumMessageLength) ?? "",
            createdAt: now,
            delivery: muted ? .muted : .unavailable
        )
        var next = records
        next.append(record)
        next = Self.pruned(next, settings: settings, now: now)
        do {
            try persist(settings: settings, records: next)
        } catch {
            return .ignored("could not persist the notification: \(error)")
        }
        records = next
        guard !muted else { return .recorded(record) }

        let outcome = await deliverer.deliver(record)
        record.delivery = outcome.recordValue
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            var updated = records
            updated[index] = record
            // The banner already left the process; a failing second write is
            // reported through the returned record, not by undelivering it.
            if (try? persist(settings: settings, records: updated)) != nil {
                records = updated
            }
        }
        return .recorded(record)
    }

    // MARK: - Control surface

    public func control(_ request: NotificationControlRequest) async -> NotificationControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        do {
            switch verb {
            case "list":
                return listReport(
                    verb: verb,
                    detail: "已列出通知设置与收件箱 / notification settings and inbox listed",
                    limit: request.limit)
            case "setenabled":
                guard let enabled = request.enabled else {
                    throw NotificationError.invalidRequest("enabled 必填 / enabled is required")
                }
                var next = settings
                next.enabled = enabled
                try persistSettings(next)
                settings = next
                return listReport(
                    verb: verb,
                    detail: enabled
                        ? "本地通知已开启 / local notifications enabled"
                        : "本地通知已关闭 / local notifications disabled")
            case "mute":
                let category = try validatedCategory(request.category)
                var muted = Set(settings.muted)
                muted.insert(category.rawValue)
                var next = settings
                next.muted = muted.sorted()
                try persistSettings(next)
                settings = next
                return listReport(
                    verb: verb,
                    detail: "已静音类别 / category muted: \(category.rawValue)")
            case "unmute":
                let category = try validatedCategory(request.category)
                var next = settings
                next.muted.removeAll { $0 == category.rawValue }
                try persistSettings(next)
                settings = next
                return listReport(
                    verb: verb,
                    detail: "已恢复类别 / category unmuted: \(category.rawValue)")
            case "retention":
                guard let days = request.days else {
                    throw NotificationError.invalidRequest("days 必填 / days is required")
                }
                guard days >= NodeNotificationLimits.minimumRetentionDays,
                      days <= NodeNotificationLimits.maximumRetentionDays else {
                    throw NotificationError.invalidRequest(
                        "保留天数须为 \(NodeNotificationLimits.minimumRetentionDays)–\(NodeNotificationLimits.maximumRetentionDays) / "
                            + "retention must be \(NodeNotificationLimits.minimumRetentionDays)–\(NodeNotificationLimits.maximumRetentionDays) days")
                }
                var next = settings
                next.retentionDays = days
                let pruned = Self.pruned(records, settings: next, now: clock())
                try persist(settings: next, records: pruned)
                settings = next
                records = pruned
                return listReport(
                    verb: verb,
                    detail: "保留期已设为 \(days) 天 / retention set to \(days) day(s)")
            case "clear":
                let removed = records.count
                try persist(settings: settings, records: [])
                records = []
                return listReport(
                    verb: verb,
                    detail: "收件箱已清空，删除 \(removed) 条记录 / inbox cleared, \(removed) record(s) removed")
            case "test":
                let outcome = await publish(
                    category: .system,
                    level: .info,
                    title: "POPOPX 测试通知 / test notification",
                    message: "这是一条本地测试通知；未记录任何载荷 / a local test notification; no payload was recorded")
                switch outcome {
                case .ignored(let reason):
                    var report = listReport(
                        verb: verb, detail: "测试通知未记录 / the test notification was not recorded: \(reason)")
                    report.ok = false
                    return report
                case .recorded(let record):
                    var report = listReport(
                        verb: verb,
                        detail: "测试通知已记录，投递状态 / test notification recorded, delivery: \(record.delivery.rawValue)")
                    report.delivery = record.delivery
                    return report
                }
            default:
                var report = listReport(verb: verb, detail: "")
                report.ok = false
                report.detail = "未知通知指令 / unknown notification verb: \(verb)"
                return report
            }
        } catch let error as NotificationError {
            return failure(verb: verb, detail: error.description)
        } catch {
            return failure(verb: verb, detail: String(describing: error))
        }
    }

    // MARK: - Internals

    private func persistSettings(_ next: NodeNotificationSettings) throws {
        try persist(settings: next, records: records)
    }

    private func persist(settings: NodeNotificationSettings,
                         records: [NodeNotificationRecord]) throws {
        try refuseIfBlocked()
        do {
            try ledger.save(NotificationsDocument(settings: settings, records: records))
        } catch {
            throw NotificationError.persistence(
                "写入通知账本失败 / could not persist the notification ledger: \(error)")
        }
    }

    private func refuseIfBlocked() throws {
        guard !writesBlocked else {
            throw NotificationError.ledgerReadOnly(
                "通知账本为只读 / the notification ledger is read-only: \(ledgerWarning ?? "unknown reason")")
        }
    }

    private func validatedCategory(_ raw: String?) throws -> ConsoleEvent.Channel {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let category = ConsoleEvent.Channel(rawValue: trimmed) else {
            throw NotificationError.invalidRequest(
                "未知通知类别 / unknown notification category: \(trimmed) · 支持 / supported: "
                    + NodeNotificationLimits.defaultCategories.map(\.rawValue).joined(separator: ", "))
        }
        return category
    }

    private func listReport(verb: String, detail: String, limit: Int? = nil) -> NotificationControlReport {
        NotificationControlReport(
            ok: true,
            verb: verb,
            detail: detail,
            settings: settings,
            records: recentRecords(limit: limit ?? NodeNotificationLimits.defaultReportLimit),
            total: records.count,
            warning: ledgerWarning,
            readOnly: writesBlocked
        )
    }

    private func failure(verb: String, detail: String) -> NotificationControlReport {
        NotificationControlReport(
            ok: false,
            verb: verb,
            detail: detail,
            settings: settings,
            records: recentRecords(limit: NodeNotificationLimits.defaultReportLimit),
            total: records.count,
            warning: ledgerWarning,
            readOnly: writesBlocked
        )
    }

    /// Newest-last storage with a two-sided bound: the ring cap always holds,
    /// and the retention window always holds relative to the injected clock.
    static func pruned(
        _ records: [NodeNotificationRecord],
        settings: NodeNotificationSettings,
        now: Date
    ) -> [NodeNotificationRecord] {
        let days = min(
            max(settings.retentionDays, NodeNotificationLimits.minimumRetentionDays),
            NodeNotificationLimits.maximumRetentionDays)
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        var kept = records.filter { $0.createdAt >= cutoff }
        if kept.count > NodeNotificationLimits.maximumRecords {
            kept.removeFirst(kept.count - NodeNotificationLimits.maximumRecords)
        }
        return kept
    }

    /// Collapses every line break and control scalar into single spaces, trims
    /// the edges and caps the length. Returns nil for an empty result so the
    /// caller can substitute a fallback.
    static func sanitize(_ text: String, limit: Int) -> String? {
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(min(text.unicodeScalars.count, limit))
        var previousWasSpace = false
        for scalar in text.unicodeScalars {
            let isSpace = CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
            if isSpace {
                if !previousWasSpace, !scalars.isEmpty { scalars.append(" ") }
                previousWasSpace = true
            } else {
                scalars.append(scalar)
                previousWasSpace = false
            }
        }
        var line = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if line.count > limit {
            line = String(line.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return line.isEmpty ? nil : line
    }
}
