//
//  MeshHealth.swift
//  PopopxMacNode — P3-10: the mesh node's own health picture.
//
//  One read-only snapshot answers "is this node healthy as a mesh member?":
//  which mode it is in, how its registry views its peers, and how the
//  dispatch ledger's records are distributed — including the age of the
//  oldest indeterminate record, which is the number an operator must watch
//  when deliveries stop being confirmable.
//

import Foundation

public struct MeshHealthSnapshot: Codable, Sendable, Equatable {
    public struct NodeSummary: Codable, Sendable, Equatable {
        public var total: Int
        public var trusted: Int
        public var online: Int
        public var revoked: Int
    }

    public struct LedgerSummary: Codable, Sendable, Equatable {
        public var total: Int
        public var queued: Int
        public var dispatched: Int
        public var succeeded: Int
        public var failed: Int
        public var rejected: Int
        public var cancelled: Int
        public var indeterminate: Int
        /// When the oldest still-unresolved indeterminate dispatch was first
        /// recorded; nil when there are none.
        public var oldestIndeterminateAt: Date?

        public var resolvedCount: Int { succeeded + failed + rejected + cancelled }
    }

    public var nodeID: String?
    public var mode: MeshMode
    public var recordedAt: Date
    public var nodes: NodeSummary
    public var ledger: LedgerSummary
    /// Operator-facing degradations (ledger warnings, rejected heartbeats…).
    public var warnings: [String]
}

public actor MeshHealthCollector {
    private let identity: NodeIdentityManager?
    private let registry: NodeRegistry
    private let modeGate: MeshModeGate
    private let ledger: MeshTaskLedger
    private let clock: @Sendable () -> Date

    public init(
        identity: NodeIdentityManager? = nil,
        registry: NodeRegistry,
        modeGate: MeshModeGate,
        ledger: MeshTaskLedger,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.identity = identity
        self.registry = registry
        self.modeGate = modeGate
        self.ledger = ledger
        self.clock = now
    }

    public func snapshot() async -> MeshHealthSnapshot {
        let mode = await modeGate.current()
        let nodeID = await identity?.current()?.nodeID
        let records = await registry.allRecords()
        let ledgerRecords = await ledger.allRecords()

        var ledgerSummary = MeshHealthSnapshot.LedgerSummary(
            total: ledgerRecords.count,
            queued: 0,
            dispatched: 0,
            succeeded: 0,
            failed: 0,
            rejected: 0,
            cancelled: 0,
            indeterminate: 0,
            oldestIndeterminateAt: nil
        )
        for record in ledgerRecords {
            switch record.state {
            case .queued: ledgerSummary.queued += 1
            case .dispatched: ledgerSummary.dispatched += 1
            case .succeeded: ledgerSummary.succeeded += 1
            case .failed: ledgerSummary.failed += 1
            case .rejected: ledgerSummary.rejected += 1
            case .cancelled: ledgerSummary.cancelled += 1
            case .indeterminate:
                ledgerSummary.indeterminate += 1
                if ledgerSummary.oldestIndeterminateAt == nil || record.createdAt < ledgerSummary.oldestIndeterminateAt! {
                    ledgerSummary.oldestIndeterminateAt = record.createdAt
                }
            }
        }

        var warnings: [String] = []
        if let warning = await ledger.ledgerWarning() {
            warnings.append("dispatch ledger: \(warning)")
        }

        return MeshHealthSnapshot(
            nodeID: nodeID,
            mode: mode,
            recordedAt: clock(),
            nodes: MeshHealthSnapshot.NodeSummary(
                total: records.count,
                trusted: records.filter { $0.isTrusted }.count,
                online: records.filter {
                    !$0.isRevoked && ($0.health == .healthy || $0.health == .degraded)
                }.count,
                revoked: records.filter { $0.isRevoked }.count
            ),
            ledger: ledgerSummary,
            warnings: warnings
        )
    }
}
