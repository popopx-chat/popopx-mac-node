//
//  PAPPersistence.swift
//  PopopxMacNode — durable state for the PAP v1 worker.
//
//  Two documents, both written through `AgentJSONLedger` (0700 directory,
//  O_NOFOLLOW, O_EXLOCK, 0600 temp + fsync + renameat, corrupt quarantine):
//
//    pap-messages.json   every accepted `message_id` plus its expiry. Written
//                        *before* the executor runs, so a restart inside the
//                        replay window can no longer forget that the task ran.
//    pap-callbacks.json  callbacks that could not be delivered, with attempt
//                        count and next-attempt time. A retry re-signs the
//                        callback with a fresh `issued_at`; it never re-runs
//                        the task.
//
//  Both documents are capped. The message ledger refuses new work when the cap
//  is reached instead of evicting an unexpired ID, because eviction would hand
//  an attacker a replay slot; the callback outbox drops its oldest entry and
//  counts the abandonment, because an ever-growing file eventually fails every
//  write.
//

import Foundation

// MARK: - Message ledger

/// One accepted task ID. `expiresAt` is the moment after which forgetting the
/// ID cannot enable a replay: it is far beyond the wire's ±120 s window.
struct PAPMessageRecord: Codable, Sendable, Equatable {
    var messageID: String
    var firstSeen: Date
    var expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case firstSeen = "first_seen"
        case expiresAt = "expires_at"
    }
}

struct PAPMessageLedgerDocument: Codable, Sendable, Equatable {
    var entries: [PAPMessageRecord]

    init(entries: [PAPMessageRecord] = []) {
        self.entries = entries
    }

    static let empty = PAPMessageLedgerDocument()

    enum CodingKeys: String, CodingKey {
        case entries
    }
}

public enum PAPMessageLedger {
    public static let fileName = "pap-messages.json"
    /// A day is three orders of magnitude wider than the wire replay window,
    /// so a clock jump or a short outage cannot reopen an old message.
    public static let defaultRetentionSeconds: TimeInterval = 86_400
    /// At 4096 IDs/day this holds a sustained ~0.05 tasks/s. A busier or
    /// hostile stream is refused (fail closed), never silently evicted.
    public static let defaultCapacity = 4_096
}

// MARK: - Callback outbox

/// One undelivered callback. The payload is exactly what the signed callback
/// carried — digest-only result, never content.
struct PAPOutboxRecord: Codable, Sendable, Equatable {
    var messageID: String
    var taskID: String
    var capability: String
    var status: PAPTaskStatus
    var result: PAPTaskResult?
    var errorCode: String?
    var callbackURL: String
    var metrics: PAPTimingMetrics
    var createdAt: Date
    /// Failed delivery attempts so far. `0` means the record is still waiting
    /// for its first attempt (a crash between enqueue and POST).
    var attempts: Int
    var nextAttemptAt: Date
    var lastDetail: String?

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case taskID = "task_id"
        case capability
        case status
        case result
        case errorCode = "error_code"
        case callbackURL = "callback_url"
        case metrics
        case createdAt = "created_at"
        case attempts
        case nextAttemptAt = "next_attempt_at"
        case lastDetail = "last_detail"
    }
}

struct PAPCallbackOutboxDocument: Codable, Sendable, Equatable {
    var entries: [PAPOutboxRecord]
    /// Cumulative callbacks dropped after exhausting the retry budget. Surfaced
    /// in the console snapshot; never silently reset.
    var abandoned: Int

    init(entries: [PAPOutboxRecord] = [], abandoned: Int = 0) {
        self.entries = entries
        self.abandoned = abandoned
    }

    static let empty = PAPCallbackOutboxDocument()

    enum CodingKeys: String, CodingKey {
        case entries
        case abandoned
    }
}

public enum PAPCallbackOutbox {
    public static let fileName = "pap-callbacks.json"
    public static let defaultCapacity = 256
}

/// Retry timing. `delays[i]` is the wait after the (i+1)-th failed attempt;
/// the last value repeats. With the standard policy a callback gets the
/// immediate attempt plus five retries over ~60 minutes, then is abandoned
/// and counted.
public struct PAPCallbackBackoff: Sendable, Equatable {
    public var delays: [TimeInterval]
    public var maximumAttempts: Int

    public init(delays: [TimeInterval], maximumAttempts: Int) {
        self.delays = delays
        self.maximumAttempts = max(1, maximumAttempts)
    }

    public static let standard = PAPCallbackBackoff(
        delays: [5, 15, 60, 300, 900, 1_800],
        maximumAttempts: 6
    )

    /// Wait after `failedAttempts` consecutive failures (1-based).
    public func delay(afterAttempt failedAttempts: Int) -> TimeInterval {
        guard !delays.isEmpty else { return 0 }
        let index = min(max(failedAttempts, 1) - 1, delays.count - 1)
        return max(0, delays[index])
    }
}

/// What one drain pass did, reported so tests and the console can tell a real
/// retry from an assumption.
public struct PAPOutboxDrainReport: Sendable, Equatable {
    public var attempted: Int
    public var delivered: Int
    public var abandoned: Int
    public var stillPending: Int

    public init(attempted: Int, delivered: Int, abandoned: Int, stillPending: Int) {
        self.attempted = attempted
        self.delivered = delivered
        self.abandoned = abandoned
        self.stillPending = stillPending
    }
}
