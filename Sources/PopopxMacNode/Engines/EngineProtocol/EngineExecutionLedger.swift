//
//  EngineExecutionLedger.swift
//  PopopxMacNode — P4-03: identity-bearing execution history for direct calls.
//
//  Until this file existed only the agent pipeline and the compute manager
//  produced receipts; a console button press or a paired-phone command left
//  a hub event but no durable record of who ran what, with what outcome, and
//  how long it took. The record here answers exactly those questions and
//  deliberately carries no content: no headline, no body, no payload, no
//  artifact path. A paired phone is identified by a SHA-256 prefix of its
//  public key (a public value, but still compacted), never by the raw key.
//
//  Persistence uses `AgentJSONLedger` — the same schema envelope, quarantine,
//  O_EXLOCK, 0600/0700 and fsync discipline as the agent ledgers — so a crash
//  cannot truncate the history and a corrupt file is isolated rather than
//  overwritten. Reads never repair; the in-memory ring keeps serving even
//  when the document is read-only.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Where a direct engine call came from. The ledger records this so "who
/// pressed the button" survives a restart; it is not an authorization — the
/// gates already ran before the call arrived.
public enum EngineCallOrigin: Sendable, Equatable {
    case localConsole
    case pairedDevice(fingerprint: String)
    case agent
    case scheduler

    public var label: String {
        switch self {
        case .localConsole: return "console"
        case .pairedDevice: return "phone"
        case .agent: return "agent"
        case .scheduler: return "scheduler"
        }
    }

    public var caller: String? {
        switch self {
        case let .pairedDevice(fingerprint): return fingerprint
        case .localConsole, .agent, .scheduler: return nil
        }
    }

    /// `sha256:<12 hex>` of a paired sender's public key. Public keys already
    /// cross the wire; the digest keeps the ledger line short and makes two
    /// devices distinguishable without being a verifier for anything.
    public static func fingerprint(of publicKey: String) -> String {
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: Data(publicKey.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "sha256:\(hex.prefix(12))"
        #else
        return "key:\(publicKey.prefix(8))"
        #endif
    }
}

/// One finished execution. Times are wall-clock (ISO-8601 on disk); duration
/// is the same measured value the engine stamps into `CommandResult`.
public struct EngineExecutionRecord: Codable, Sendable, Equatable {
    public var executionID: String?
    public var engine: String
    public var action: String
    public var source: String
    public var caller: String?
    public var commandID: String?
    public var startedAt: Date
    public var endedAt: Date
    public var durationMs: Int
    public var ok: Bool
    public var errorCategory: String?
    public var artifacts: Int
    public var deterministic: Bool
}

/// The persisted document. `AgentJSONLedger` adds the schema envelope.
struct EngineExecutionDocument: Codable, Sendable, Equatable {
    var records: [EngineExecutionRecord]

    static let empty = EngineExecutionDocument(records: [])

    static let maximumRecords = 512

    mutating func append(_ record: EngineExecutionRecord) {
        records.append(record)
        if records.count > Self.maximumRecords {
            records.removeFirst(records.count - Self.maximumRecords)
        }
    }

    /// Newest first, optionally narrowed to one engine.
    func recent(engine: String?, limit: Int) -> [EngineExecutionRecord] {
        let filtered = engine.map { raw in records.filter { $0.engine == raw } } ?? records
        return Array(filtered.suffix(max(1, limit)).reversed())
    }
}

/// Ledger health, surfaced next to the history so a read-only or unwritable
/// document is visible rather than silently fresh-looking.
public struct EngineExecutionLedgerStatus: Sendable, Equatable {
    public var recordCount: Int
    public var warning: String?
    public var readOnly: Bool
}

/// `POST /api/engine/history` request: an optional engine id (aliases fold as
/// on the wire) and a bounded limit. Read-only; there is no verb to mutate.
public struct EngineHistoryRequest: Codable, Sendable, Equatable {
    public var engine: String?
    public var limit: Int?

    public init(engine: String? = nil, limit: Int? = nil) {
        self.engine = engine
        self.limit = limit
    }
}

public struct EngineHistoryReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var records: [EngineExecutionRecord]
    public var warning: String?
    public var readOnly: Bool

    public init(ok: Bool, records: [EngineExecutionRecord], warning: String?, readOnly: Bool) {
        self.ok = ok
        self.records = records
        self.warning = warning
        self.readOnly = readOnly
    }

    /// What a facade without an engine layer answers: honest emptiness, not a
    /// fabricated history.
    public static let unavailable = EngineHistoryReport(
        ok: false,
        records: [],
        warning: "本节点未装配引擎历史 / engine execution history is not wired on this node",
        readOnly: false
    )
}
