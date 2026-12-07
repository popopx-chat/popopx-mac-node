import Foundation

/// P1-03 gateway adoption: the App's serial command router queues through an
/// `EngineScheduler` narrowed to one running job, so the one-command-at-a-time
/// order the router had as a plain `await` loop is kept while the queue gains
/// execution records, a wedge backstop and a submit that returns immediately
/// (the router loop no longer blocks on a slow command).
///
/// Control-plane cancels never pass through here: the bridge answers
/// `cancel_execution` ahead of the backlog and routes it directly (P1-02).
public actor CommandGateway {
    /// Every routed command is one budget unit; concurrency 1 is the contract.
    public static let commandCost = 1

    /// A gateway command must never hang the node's whole control path, so the
    /// timeout is a backstop for a wedged route, not a work limit. Real engine
    /// work carries its own deadlines (compute run limits, deliveries).
    public static let defaultCommandTimeout: TimeInterval = 24 * 60 * 60

    private let scheduler: EngineScheduler
    private let jobTimeoutSeconds: TimeInterval

    public init(scheduler: EngineScheduler, jobTimeoutSeconds: TimeInterval = CommandGateway.defaultCommandTimeout) {
        self.scheduler = scheduler
        self.jobTimeoutSeconds = jobTimeoutSeconds
    }

    @discardableResult
    public func submit(id: String, operation: @escaping @Sendable () async -> Void) async -> SchedulerSubmission {
        await scheduler.submit(SchedulerJob(
            id: id,
            priority: .normal,
            cost: Self.commandCost,
            timeoutSeconds: jobTimeoutSeconds,
            retry: .none,
            operation: operation
        ))
    }

    public func shutdown(_ mode: SchedulerShutdownMode = .cancelQueued) async {
        await scheduler.shutdown(mode)
    }

    /// Bounded-drain support for `stop()`: one actor hop instead of two.
    public func runningCount() async -> Int {
        await scheduler.snapshot().runningCount
    }

    public func snapshot() async -> SchedulerSnapshot {
        await scheduler.snapshot()
    }

    public func records(limit: Int = 50) async -> [SchedulerRecord] {
        await scheduler.records(limit: limit)
    }
}
