//
//  AgentLeaseInvocationTracker.swift
//  PopopxMacNode — the in-flight half of lease revocation.
//
//  `AgentLeaseManager.authorize` is a point-in-time admission: it re-reads the
//  ledger on every call, so a revoked lease cannot start a *new* invocation.
//  The invocation it already admitted is a different question. This actor holds
//  one cancellable task per in-flight engine call, keyed by lease id, so a
//  revoke can signal cancellation into work that is already running instead of
//  letting it run to completion behind an owner's kill switch.
//
//  Cancellation is cooperative: an engine awaiting the network or a model stops
//  at its next suspension point, while a synchronous side effect that already
//  began cannot be un-started. The revoke report therefore says how many calls
//  were *signalled*, never that their effects were rolled back.
//

import Foundation

public actor AgentLeaseInvocationTracker {
    private struct Entry {
        let cancel: @Sendable () -> Void
    }

    private var tasks: [String: [UUID: Entry]] = [:]

    public init() {}

    /// Registers a running invocation and returns its ticket. `cancel` must
    /// signal cancellation into that invocation (`Task.cancel`); callers pair
    /// every ticket with `finish` on the same lease id.
    @discardableResult
    public func register(leaseID: String, cancel: @escaping @Sendable () -> Void) -> UUID {
        let ticket = UUID()
        tasks[leaseID, default: [:]][ticket] = Entry(cancel: cancel)
        return ticket
    }

    public func finish(leaseID: String, ticket: UUID) {
        tasks[leaseID]?[ticket] = nil
        if tasks[leaseID]?.isEmpty == true {
            tasks.removeValue(forKey: leaseID)
        }
    }

    /// Signals cancellation to every in-flight invocation of one lease and
    /// returns how many were signalled.
    @discardableResult
    public func cancelAll(for leaseID: String) -> Int {
        guard let bucket = tasks.removeValue(forKey: leaseID) else { return 0 }
        for (_, entry) in bucket { entry.cancel() }
        return bucket.count
    }

    /// `revokeAll` has no single id to key on, so it drains the whole table.
    @discardableResult
    public func cancelEverything() -> Int {
        let drained = tasks
        tasks.removeAll()
        for (_, bucket) in drained {
            for (_, entry) in bucket { entry.cancel() }
        }
        return drained.values.reduce(0) { $0 + $1.count }
    }

    public func inFlightCount(for leaseID: String) -> Int {
        tasks[leaseID]?.count ?? 0
    }

    public var totalInFlight: Int {
        tasks.values.reduce(0) { $0 + $1.count }
    }
}
