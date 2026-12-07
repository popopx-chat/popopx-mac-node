import Foundation

/// The lifecycle a scheduled job moves through.
///
/// `pending` means admitted but not yet runnable — held by a retry backoff or by
/// the scheduler's cost budget; `queued` means runnable and waiting only for a
/// concurrency slot. Terminal states are `succeeded`, `failed`, `cancelled` and
/// `timedOut`.
public enum SchedulerTaskState: String, Codable, Sendable, CaseIterable {
    case pending
    case queued
    case running
    case waitingApproval
    case succeeded
    case failed
    case cancelled
    case timedOut

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled, .timedOut:
            return true
        case .pending, .queued, .running, .waitingApproval:
            return false
        }
    }
}

/// Higher raw values are scheduled first; ties are FIFO by submission order.
public enum SchedulerPriority: Int, Codable, Sendable, CaseIterable, Comparable {
    case low = 0
    case normal = 1
    case high = 2

    public static func < (lhs: SchedulerPriority, rhs: SchedulerPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Retry policy for one job. `maximumAttempts` counts the first try, so
/// `maximumAttempts: 1` means no retry. The delay before attempt `n + 1` is
/// `baseDelaySeconds * 2^(n - 1)`, capped at `maximumDelaySeconds`.
public struct SchedulerRetryPolicy: Sendable, Equatable {
    public var maximumAttempts: Int
    public var baseDelaySeconds: TimeInterval
    public var maximumDelaySeconds: TimeInterval

    public init(
        maximumAttempts: Int = 1,
        baseDelaySeconds: TimeInterval = 0.5,
        maximumDelaySeconds: TimeInterval = 30
    ) {
        self.maximumAttempts = max(1, maximumAttempts)
        self.baseDelaySeconds = max(0, baseDelaySeconds)
        self.maximumDelaySeconds = max(self.baseDelaySeconds, maximumDelaySeconds)
    }

    public static let none = SchedulerRetryPolicy()
    public static let standard = SchedulerRetryPolicy(
        maximumAttempts: 3,
        baseDelaySeconds: 1,
        maximumDelaySeconds: 15
    )

    public func delaySeconds(forAttempt attempt: Int) -> TimeInterval {
        guard attempt >= 1 else { return 0 }
        return min(maximumDelaySeconds, baseDelaySeconds * pow(2, Double(attempt - 1)))
    }
}
