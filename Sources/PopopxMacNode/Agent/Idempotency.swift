//
//  Idempotency.swift
//  PopopxMacNode — P2-07: idempotency keys, deduplication and execution
//  receipts.
//
//  The honest vocabulary first, because these three words are not synonyms:
//
//   * `atMostOnce`   — the node will never start the operation twice; a retry
//                      after an ambiguous failure is refused because the first
//                      attempt may already have had its external effect.
//   * `atLeastOnce`  — the operation is safe to repeat (no external side
//                      effect); retries are allowed after retryable failures.
//   * `effectivelyOnce` — the caller supplies an idempotency key and the node
//                      deduplicates on it: the second request with the same
//                      key and the same payload returns the first receipt and
//                      runs nothing.
//
//  What is *not* claimed: exactly-once delivery. A process crash between the
//  external side effect and the receipt write leaves a real gap; the receipt
//  records `effectivelyOnce` only as "deduplicated within this node's ledger",
//  never as a distributed transaction.
//
//  Unsafe-to-repeat side effects (mail, calendar writes, publishing, webhooks,
//  payments, external system changes) never auto-retry, keyed or not. A failed
//  keyed attempt stays failed: replaying the key answers with the failed
//  receipt instead of a second attempt, because the first may have landed.
//

import Foundation

// MARK: - Guarantees and side effects

public enum ExecutionGuarantee: String, Codable, Sendable, CaseIterable {
    case atMostOnce
    case atLeastOnce
    case effectivelyOnce

    public var summary: String {
        switch self {
        case .atMostOnce: return "never started twice; retries refused"
        case .atLeastOnce: return "safe to repeat; retried after retryable failures"
        case .effectivelyOnce: return "deduplicated on the idempotency key within this node"
        }
    }
}

public enum ExternalSideEffectKind: String, Codable, Sendable, CaseIterable {
    case none
    case email
    case calendar
    case publish
    case webhook
    case fileWrite
    case payment
    case externalSystem

    /// Anything outside the node's own state is unsafe to repeat blindly.
    /// A local file write is placed on the unsafe side deliberately: the
    /// node cannot know whether the file matters.
    public var isUnsafeToRepeat: Bool { self != .none }

    public static func forTool(sideEffect: ExternalSideEffectKind, hasIdempotencyKey: Bool) -> ExecutionGuarantee {
        if hasIdempotencyKey { return .effectivelyOnce }
        return sideEffect.isUnsafeToRepeat ? .atMostOnce : .atLeastOnce
    }
}

// MARK: - Keys

public struct IdempotencyKey: Codable, Sendable, Equatable, Hashable {
    public let value: String

    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._:-"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        value = trimmed
    }
}

/// Canonical digest of a request. Sorted keys and stable ordering mean the
/// same logical payload always produces the same digest, so a substituted
/// payload cannot pass for a replayed one.
public enum ExecutionFingerprint {
    public static func digest(agentID: String, toolID: String, arguments: [String: JSONValue]) -> String {
        let canonical = "\(agentID)|\(toolID)|\(render(.object(arguments)))"
        return Digest.sha256Hex(Data(canonical.utf8))
    }

    public static func digest(_ text: String) -> String {
        Digest.sha256Hex(Data(text.utf8))
    }

    private static func render(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case let .bool(v): return v ? "true" : "false"
        case let .int(v): return String(v)
        case let .double(v): return String(v)
        case let .string(v): return quote(v)
        case let .array(items): return "[" + items.map(render).joined(separator: ",") + "]"
        case let .object(fields):
            let rendered = fields.keys.sorted().map { "\(quote($0)):\(render(fields[$0]!))" }
            return "{" + rendered.joined(separator: ",") + "}"
        }
    }

    private static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

// MARK: - Retry policy

public struct ExecutionRetryPolicy: Codable, Sendable, Equatable {
    public var maximumAttempts: Int
    public var initialBackoffSeconds: Double
    public var retryableCategories: [NodeErrorCategory]

    public init(
        maximumAttempts: Int = 3,
        initialBackoffSeconds: Double = 0.5,
        retryableCategories: [NodeErrorCategory] = [.retryable]
    ) {
        self.maximumAttempts = maximumAttempts
        self.initialBackoffSeconds = initialBackoffSeconds
        self.retryableCategories = retryableCategories
    }

    public static let none = ExecutionRetryPolicy(maximumAttempts: 1, initialBackoffSeconds: 0, retryableCategories: [])

    /// Auto-retry is only ever granted to operations with no external side
    /// effect, whose failure classified as retryable, under the attempt cap.
    public func permitsRetry(
        completedAttempts: Int,
        sideEffect: ExternalSideEffectKind,
        category: NodeErrorCategory?
    ) -> Bool {
        guard completedAttempts < maximumAttempts else { return false }
        guard !sideEffect.isUnsafeToRepeat else { return false }
        guard let category, retryableCategories.contains(category) else { return false }
        return true
    }

    public func backoffSeconds(afterAttempt attempt: Int) -> Double {
        let exponent = max(0, attempt - 1)
        return min(initialBackoffSeconds * pow(2, Double(exponent)), 60)
    }
}

// MARK: - Receipts

public enum ExecutionReceiptState: String, Codable, Sendable, CaseIterable {
    case succeeded
    case failed
    case cancelled
    case timedOut

    public var isTerminal: Bool { true }
}

public struct ExecutionReceipt: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var requestID: String
    public var executionID: String
    public var idempotencyKey: String?
    public var agentID: String
    public var toolID: String
    public var engine: String?
    public var state: ExecutionReceiptState
    public var guarantee: ExecutionGuarantee
    public var resultDigest: String
    public var attempts: Int
    public var at: Date
    public var detail: String

    public init(
        id: String,
        requestID: String,
        executionID: String,
        idempotencyKey: String?,
        agentID: String,
        toolID: String,
        engine: String?,
        state: ExecutionReceiptState,
        guarantee: ExecutionGuarantee,
        resultDigest: String,
        attempts: Int,
        at: Date,
        detail: String = ""
    ) {
        self.id = id
        self.requestID = requestID
        self.executionID = executionID
        self.idempotencyKey = idempotencyKey
        self.agentID = agentID
        self.toolID = toolID
        self.engine = engine
        self.state = state
        self.guarantee = guarantee
        self.resultDigest = resultDigest
        self.attempts = attempts
        self.at = at
        self.detail = detail
    }
}

// MARK: - Errors

public enum IdempotencyError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidKey(String)
    case conflictingPayload(key: String)
    case duplicateInFlight(key: String)
    case unsafeRetryRefused(key: String, sideEffect: ExternalSideEffectKind)
    case unknownKey(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidKey:
            return .userInput
        case .conflictingPayload:
            return .securityViolation
        case .duplicateInFlight, .unsafeRetryRefused:
            return .nonRetryable
        case .unknownKey:
            return .userInput
        case .ledgerReadOnly:
            return .permission
        }
    }
}

// MARK: - Store

public enum DeduplicationBegin: Sendable, Equatable {
    /// No key: nothing to deduplicate. Guarantee chosen by the caller.
    case unkeyed
    /// The key is new (or its previous attempt failed for a safe operation).
    case fresh(attempt: Int)
    /// The same key is running right now; the caller must not start it.
    case duplicateInFlight(receiptID: String?)
    /// The key already completed; this receipt is the answer.
    case duplicateCompleted(receipt: ExecutionReceipt)
    /// The key failed on an unsafe-to-repeat operation; replaying it refuses
    /// instead of attempting the side effect a second time.
    case duplicateFailedRefused(receipt: ExecutionReceipt)
}

public actor DeduplicationStore {
    public static let receiptLimit = 256
    public static let entryLimit = 256

    struct Entry: Codable, Sendable, Equatable {
        var key: String
        var requestDigest: String
        var executionID: String
        var agentID: String
        var toolID: String
        var state: String        // inFlight | completed | failed
        var attempts: Int
        var receiptID: String?
        var updatedAt: Date
    }

    struct LedgerState: Codable {
        var entries: [Entry]
        var receipts: [ExecutionReceipt]
    }

    private let ledger: AgentJSONLedger<LedgerState>
    private let clock: @Sendable () -> Date
    private var entries: [Entry]
    private var receipts: [ExecutionReceipt]
    private var writesBlocked: Bool
    private let ledgerWarning: String?
    /// P4-08/F04: how many persisted in-flight entries were resolved as
    /// "outcome unknown" when this store opened. Zero in a clean boot.
    private let recoveredCount: Int

    /// `recoverInterruptedInFlight` is opt-in: a persisted in-flight entry
    /// belongs to a process that is gone, and its external effect may have
    /// landed. With the flag, each one is closed as a failed receipt whose
    /// detail says exactly that — an unsafe replay is then refused by
    /// `begin`, and the ledger no longer claims the work is "still running"
    /// forever. Off by default so a library-only host keeps the raw document
    /// until it knows recovery is its job.
    public init(
        ledgerURL: URL,
        recoverInterruptedInFlight: Bool = false,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(entries: [], receipts: []) }
        )
        self.ledger = ledger
        self.clock = now
        let loaded = ledger.load()
        var resolvedEntries = loaded.state.entries
        var resolvedReceipts = loaded.state.receipts
        var recovered = 0
        if recoverInterruptedInFlight, !loaded.readOnly {
            let now = clock()
            for index in resolvedEntries.indices where resolvedEntries[index].state == "inFlight" {
                let entry = resolvedEntries[index]
                let receipt = ExecutionReceipt(
                    id: "receipt-\(UUID().uuidString)",
                    requestID: "",
                    executionID: entry.executionID,
                    idempotencyKey: entry.key,
                    agentID: entry.agentID,
                    toolID: entry.toolID,
                    engine: nil,
                    state: .failed,
                    guarantee: .effectivelyOnce,
                    resultDigest: "",
                    attempts: entry.attempts,
                    at: now,
                    detail: "进程重启：执行结果未知，副作用可能已经发生 / the process restarted; the outcome is unknown and the side effect may have landed")
                resolvedEntries[index].state = "failed"
                resolvedEntries[index].receiptID = receipt.id
                resolvedEntries[index].updatedAt = now
                resolvedReceipts.append(receipt)
                recovered += 1
            }
            if recovered > 0 {
                if (try? ledger.save(LedgerState(
                    entries: resolvedEntries, receipts: resolvedReceipts))) == nil {
                    resolvedEntries = loaded.state.entries
                    resolvedReceipts = loaded.state.receipts
                    recovered = 0
                }
            }
        }
        self.entries = resolvedEntries
        self.receipts = resolvedReceipts
        self.writesBlocked = loaded.readOnly
        self.ledgerWarning = loaded.warning
        self.recoveredCount = recovered
    }

    public func warning() -> String? { ledgerWarning }

    public func recoveredInFlightCount() -> Int { recoveredCount }

    public func receipt(forKey key: String) -> ExecutionReceipt? {
        receipts.last { $0.idempotencyKey == key }
    }

    public func receipt(forExecution executionID: String) -> ExecutionReceipt? {
        receipts.first { $0.executionID == executionID }
    }

    /// Read-only replay probe: what a call with this key and payload already
    /// recorded, without starting anything. A different payload digest is a
    /// conflict and throws; an in-flight entry answers `nil` (nothing to reuse
    /// yet). The pipeline uses this before approval so an owner is never asked
    /// twice for work that already completed.
    public func priorOutcome(forKey key: String, requestDigest: String) throws -> ExecutionReceipt? {
        guard let existing = entries.first(where: { $0.key == key }) else { return nil }
        guard existing.requestDigest == requestDigest else {
            throw IdempotencyError.conflictingPayload(key: key)
        }
        guard existing.state != "inFlight" else { return nil }
        return receipts.last { $0.id == existing.receiptID }
    }

    public func allReceipts() -> [ExecutionReceipt] { receipts }

    /// Starts (or refuses) one execution under `key`. `sideEffect` decides what
    /// a replay of a failed attempt means; `requestDigest` decides whether a
    /// replay is the *same* request at all.
    public func begin(
        key: IdempotencyKey?,
        requestDigest: String,
        executionID: String,
        agentID: String,
        toolID: String,
        sideEffect: ExternalSideEffectKind
    ) throws -> DeduplicationBegin {
        guard let key else { return .unkeyed }
        let now = clock()
        if let index = entries.firstIndex(where: { $0.key == key.value }) {
            let existing = entries[index]
            guard existing.requestDigest == requestDigest else {
                throw IdempotencyError.conflictingPayload(key: key.value)
            }
            switch existing.state {
            case "inFlight":
                return .duplicateInFlight(receiptID: existing.receiptID)
            case "completed":
                if let receipt = receipts.last(where: { $0.id == existing.receiptID }) {
                    return .duplicateCompleted(receipt: receipt)
                }
                // A completed entry without its receipt is a ledger defect;
                // refusing is safer than re-running a completed side effect.
                throw IdempotencyError.unknownKey(key.value)
            case "failed":
                if let receipt = receipts.last(where: { $0.id == existing.receiptID }) {
                    if sideEffect.isUnsafeToRepeat {
                        return .duplicateFailedRefused(receipt: receipt)
                    }
                    var next = entries
                    next[index].state = "inFlight"
                    next[index].executionID = executionID
                    next[index].attempts += 1
                    next[index].updatedAt = now
                    try persist(entries: next, receipts: receipts)
                    return .fresh(attempt: next[index].attempts)
                }
                throw IdempotencyError.unknownKey(key.value)
            default:
                throw IdempotencyError.unknownKey(key.value)
            }
        }
        var next = entries
        next.append(Entry(
            key: key.value,
            requestDigest: requestDigest,
            executionID: executionID,
            agentID: agentID,
            toolID: toolID,
            state: "inFlight",
            attempts: 1,
            receiptID: nil,
            updatedAt: now
        ))
        if next.count > Self.entryLimit {
            let evictable = next.indices.filter { next[$0].state != "inFlight" }
            for index in evictable.reversed().prefix(max(0, next.count - Self.entryLimit)) {
                next.remove(at: index)
            }
        }
        try persist(entries: next, receipts: receipts)
        return .fresh(attempt: 1)
    }

    /// Records the terminal outcome for a keyed execution.
    public func finish(key: IdempotencyKey?, receipt: ExecutionReceipt) throws {
        var nextReceipts = receipts
        if let index = nextReceipts.firstIndex(where: { $0.id == receipt.id }) {
            nextReceipts[index] = receipt
        } else {
            nextReceipts.append(receipt)
        }
        if nextReceipts.count > Self.receiptLimit {
            nextReceipts.removeFirst(nextReceipts.count - Self.receiptLimit)
        }
        var nextEntries = entries
        if let key, let index = nextEntries.firstIndex(where: { $0.key == key.value }) {
            nextEntries[index].state = receipt.state == .succeeded ? "completed" : "failed"
            nextEntries[index].receiptID = receipt.id
            nextEntries[index].updatedAt = clock()
        }
        try persist(entries: nextEntries, receipts: nextReceipts)
    }

    private func persist(entries: [Entry], receipts: [ExecutionReceipt]) throws {
        guard !writesBlocked else {
            throw IdempotencyError.ledgerReadOnly(ledgerWarning ?? "ledger is read-only")
        }
        let state = LedgerState(entries: entries, receipts: receipts)
        do {
            try ledger.save(state)
        } catch let error as PersistenceError {
            throw error
        } catch {
            throw PersistenceError.writeFailed("\(error)")
        }
        self.entries = entries
        self.receipts = receipts
    }
}
