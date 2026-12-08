//
//  NodeNotificationModels.swift
//  PopopxMacNode — P4-07: local notification vocabulary.
//
//  Categories are exactly the console's `ConsoleEvent.Channel` cases: a
//  notification can only exist for something the node already publishes, so
//  the mute sheet and the event feed cannot drift apart. A record stores the
//  rendered line and its delivery outcome — never the event payload, never a
//  token, never user content beyond the already-public console line.
//

import Foundation

public enum NodeNotificationLimits {
    public static let maximumRecords = 200
    public static let minimumRetentionDays = 1
    public static let maximumRetentionDays = 30
    public static let defaultRetentionDays = 7
    public static let maximumTitleLength = 80
    public static let maximumMessageLength = 240
    public static let defaultReportLimit = 20
    public static let maximumReportLimit = 200
    public static let defaultCategories = ConsoleEvent.Channel.allCases
}

/// How one record left the process, or why it did not.
public enum NotificationDelivery: String, Codable, Sendable {
    /// The deliverer confirmed the banner was handed to the system.
    case delivered
    /// The category is muted: recorded for the inbox, never delivered.
    case muted
    /// macOS notification permission is denied — the inbox shows this state
    /// instead of pretending the banner appeared.
    case permissionDenied
    /// No OS deliverer is assembled (library-only hosts, tests).
    case unavailable
    /// The deliverer itself failed; the detail stays in the delivery detail.
    case failed
}

public enum NotificationDeliveryOutcome: Sendable, Equatable {
    case delivered
    case permissionDenied
    case unavailable
    case failed(String)

    public var recordValue: NotificationDelivery {
        switch self {
        case .delivered: return .delivered
        case .permissionDenied: return .permissionDenied
        case .unavailable: return .unavailable
        case .failed: return .failed
        }
    }
}

/// The narrow seam the App fills with the real `UserNotifications` bridge.
/// The library ships only the silent deliverer, which answers honestly that
/// no banner was shown.
public protocol NotificationDeliverer: Sendable {
    func deliver(_ record: NodeNotificationRecord) async -> NotificationDeliveryOutcome
}

public struct SilentNotificationDeliverer: NotificationDeliverer {
    public init() {}
    public func deliver(_ record: NodeNotificationRecord) async -> NotificationDeliveryOutcome {
        .unavailable
    }
}

public struct NodeNotificationRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var category: ConsoleEvent.Channel
    public var level: EventLevel
    public var title: String
    public var message: String
    public var createdAt: Date
    public var delivery: NotificationDelivery

    public init(
        id: String = UUID().uuidString,
        category: ConsoleEvent.Channel,
        level: EventLevel,
        title: String,
        message: String,
        createdAt: Date,
        delivery: NotificationDelivery
    ) {
        self.id = id
        self.category = category
        self.level = level
        self.title = title
        self.message = message
        self.createdAt = createdAt
        self.delivery = delivery
    }
}

public struct NodeNotificationSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    /// Category raw values, kept sorted so the document is deterministic.
    public var muted: [String]
    public var retentionDays: Int

    public init(
        enabled: Bool = true,
        muted: [String] = [],
        retentionDays: Int = NodeNotificationLimits.defaultRetentionDays
    ) {
        self.enabled = enabled
        self.muted = muted
        self.retentionDays = retentionDays
    }

    public func isMuted(_ category: ConsoleEvent.Channel) -> Bool {
        muted.contains(category.rawValue)
    }
}

public enum NotificationPublishOutcome: Sendable, Equatable {
    /// Master switch off or the ledger is read-only: nothing was recorded or
    /// delivered, and the reason says which of the two it was.
    case ignored(String)
    case recorded(NodeNotificationRecord)
}

// MARK: - Control wire

public struct NotificationControlRequest: Codable, Sendable {
    public var verb: String
    public var enabled: Bool?
    public var category: String?
    public var days: Int?
    public var limit: Int?

    public init(
        verb: String,
        enabled: Bool? = nil,
        category: String? = nil,
        days: Int? = nil,
        limit: Int? = nil
    ) {
        self.verb = verb
        self.enabled = enabled
        self.category = category
        self.days = days
        self.limit = limit
    }
}

public struct NotificationControlReport: Codable, Sendable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var settings: NodeNotificationSettings
    public var records: [NodeNotificationRecord]
    public var total: Int
    public var warning: String?
    public var readOnly: Bool
    /// The delivery outcome of a `test` publish, so the page can show
    /// 「权限被拒」 as a state instead of an assumed success.
    public var delivery: NotificationDelivery?

    public init(
        ok: Bool,
        verb: String,
        detail: String,
        settings: NodeNotificationSettings = NodeNotificationSettings(),
        records: [NodeNotificationRecord] = [],
        total: Int = 0,
        warning: String? = nil,
        readOnly: Bool = false,
        delivery: NotificationDelivery? = nil
    ) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.settings = settings
        self.records = records
        self.total = total
        self.warning = warning
        self.readOnly = readOnly
        self.delivery = delivery
    }

    public static func unavailable(verb: String) -> NotificationControlReport {
        NotificationControlReport(
            ok: false, verb: verb,
            detail: "本节点未装配通知中心 / the notification center is not assembled")
    }
}

public enum NotificationError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidRequest(String)
    case ledgerReadOnly(String)
    case persistence(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest: return .userInput
        case .ledgerReadOnly: return .permission
        case .persistence: return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case .invalidRequest(let detail): return detail
        case .ledgerReadOnly(let detail): return detail
        case .persistence(let detail): return detail
        }
    }
}
