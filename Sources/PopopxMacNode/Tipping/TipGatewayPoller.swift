//
//  TipGatewayPoller.swift
//  PopopxMacNode — lightweight background settlement poller.
//
//  The loop only contacts the local engine while an unexpired UNPAID/PARTIAL
//  order exists, every 12 seconds (inside the 10–15 s budget). With nothing
//  pending it performs one local expiry sweep and then sleeps on the pending
//  notifier until a new order wakes it or the task is cancelled.
//

import Foundation

public struct TipGatewayPoller: Sendable {
    public static let defaultIntervalSeconds: TimeInterval = 12

    public let service: TipGatewayService
    public let intervalSeconds: TimeInterval
    private let clock: @Sendable () -> Date

    public init(service: TipGatewayService,
                intervalSeconds: TimeInterval = TipGatewayPoller.defaultIntervalSeconds,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.service = service
        self.intervalSeconds = intervalSeconds
        self.clock = clock
    }

    public func run() async {
        let notifier = service.pendingNotifier
        while !Task.isCancelled {
            let observed = notifier.currentGeneration
            let hasPending = await service.hasActivePendingOrders(now: clock())
            if hasPending {
                _ = try? await service.pollOnce(now: clock())
                await Self.sleep(seconds: intervalSeconds)
            } else {
                // Local-only sweep: marks overdue orders EXPIRED without any engine call.
                _ = try? await service.pollOnce(now: clock())
                await notifier.wait(since: observed)
            }
        }
    }

    static func sleep(seconds: TimeInterval) async {
        let bounded = max(0, seconds)
        let nanoseconds = UInt64(bounded * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
    }
}
