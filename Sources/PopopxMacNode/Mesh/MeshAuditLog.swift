//
//  MeshAuditLog.swift
//  PopopxMacNode — P3-11: append-only, hash-chained mesh audit.
//
//  Every security-relevant mesh event lands here as one JSON line carrying the
//  hash of its predecessor: dispatch recorded/answered, retry attempts, data
//  policy refusals, checkpoint recoveries. Editing any line breaks every later
//  hash, which `verify()` reports at the exact sequence number. The chain
//  proves internal continuity only — an attacker who rewrites the whole file
//  still owns the anchor — so the first entry's `previousHash` is treated as
//  the file's anchor, and rotation (which drops a prefix) re-anchors for the
//  same reason. A tampered file refuses appends: auditing fails closed.
//

import Foundation

public enum MeshAuditError: Error, Equatable, Sendable, NodeStructuredError {
    case chainBroken(String)
    case full(String)
    case writeFailed(String)
    case invalidRotation(String)

    public var category: NodeErrorCategory {
        switch self {
        case .chainBroken: return .securityViolation
        case .full: return .resourceExhausted
        case .writeFailed: return .retryable
        case .invalidRotation: return .userInput
        }
    }
}

public enum MeshAuditEventKind: String, Codable, Sendable, CaseIterable {
    case dispatchRecorded
    case dispatchSucceeded
    case dispatchFailed
    case dispatchRejected
    case dispatchCancelled
    case dispatchIndeterminate
    case dispatchRefused
    case retryAttempted
    case dataPolicyRefused
    case recoveryResumed
    case recoveryRefused

    // P3.1 (R-53): decision events that were previously unaudited.
    case pairingCreated
    case pairingConfirmed
    case pairingRevoked
    case nodeTrusted
    case nodeUntrusted
    case nodeSuspended
    case leaseIssued
    case leaseRevoked
    case keyRotated
    case capabilityChanged
    case approvalGranted
    case approvalDenied
    case approvalConsumed
    /// R-53: the execution lifecycle is part of the required audit surface,
    /// distinct from the dispatch answers the scheduler records.
    case executionCompleted
    case executionFailed
    // P3.1 (R-41): the signed remote-cancellation trail.
    case cancellationRequested
    case cancellationConfirmed
    case cancellationRefused
    case cancellationUnknown
    // P3.1 (R-52): revocation propagation.
    case revocationIssued
    case revocationApplied
    case revocationAcknowledged
    case revocationDeliveryFailed
}

public struct MeshAuditEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: Int { sequence }
    public var sequence: Int
    public var at: Date
    public var kind: MeshAuditEventKind
    /// The node/task/request the event is about.
    public var subject: String
    public var detail: String
    /// The predecessor's hash; "genesis" for the first entry of a file.
    public var previousHash: String
    public var hash: String

    public var computedHash: String {
        MeshCrypto.sha256Hex(MeshCrypto.signingBody([
            ("mesh-audit.v1", String(sequence)),
            ("at", String(Int(at.timeIntervalSince1970))),
            ("kind", kind.rawValue),
            ("subject", subject),
            ("detail", detail),
            ("previous", previousHash)
        ]))
    }
}

public enum MeshAuditVerification: Sendable, Equatable {
    case valid(count: Int)
    case broken(sequence: Int, reason: String)
}

public actor MeshAuditLog {
    public static let maxEntries = 4_096
    public static let genesis = "genesis"

    private let url: URL
    private let clock: @Sendable () -> Date
    private var entries: [MeshAuditEntry]
    private var brokenReason: String?
    private let loadWarning: String?

    public init(url: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.url = url
        self.clock = now
        var loaded: [MeshAuditEntry] = []
        var problem: String?
        var warning: String?
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            let decoder = NodeJSON.decoder()
            let lines = String(decoding: data, as: UTF8.self)
                .split(separator: "\n", omittingEmptySubsequences: true)
            for (index, line) in lines.enumerated() {
                guard let lineData = line.data(using: .utf8),
                      let entry = try? decoder.decode(MeshAuditEntry.self, from: lineData) else {
                    problem = "line \(index + 1) is not a decodable audit entry"
                    break
                }
                loaded.append(entry)
            }
            if problem == nil {
                switch Self.verifyChain(loaded) {
                case .valid:
                    break
                case let .broken(sequence, reason):
                    problem = "entry \(sequence): \(reason)"
                }
            }
            if let problem {
                warning = "the mesh audit chain is broken at \(problem); appends are refused until an operator rotates the file"
            }
        }
        self.entries = loaded
        self.brokenReason = problem
        self.loadWarning = warning
    }

    public func loadWarningText() -> String? { loadWarning }

    public func isBroken() -> Bool { brokenReason != nil }

    public func entriesSnapshot() -> [MeshAuditEntry] { entries }

    public func verify() -> MeshAuditVerification {
        Self.verifyChain(entries)
    }

    @discardableResult
    public func append(
        kind: MeshAuditEventKind,
        subject: String,
        detail: String = ""
    ) throws -> MeshAuditEntry {
        if let brokenReason {
            throw MeshAuditError.chainBroken(brokenReason)
        }
        guard entries.count < Self.maxEntries else {
            throw MeshAuditError.full("the audit log holds \(Self.maxEntries) entries; rotate it first")
        }
        var entry = MeshAuditEntry(
            sequence: (entries.last?.sequence ?? 0) + 1,
            at: clock(),
            kind: kind,
            subject: subject,
            detail: detail,
            previousHash: entries.last?.hash ?? Self.genesis,
            hash: ""
        )
        entry.hash = entry.computedHash
        entries.append(entry)
        do {
            try persist()
        } catch {
            entries.removeLast()
            throw error
        }
        return entry
    }

    /// Drops the oldest entries down to `keeping` and re-anchors the chain at
    /// the new first entry. This is an operator escape hatch after `verify()`
    /// reports damage — it deliberately discards the broken prefix's evidence,
    /// so it is never automatic.
    public func rotate(keeping: Int) throws {
        guard keeping >= 0 else {
            throw MeshAuditError.invalidRotation("keeping must be ≥ 0, got \(keeping)")
        }
        let kept = Array(entries.suffix(keeping))
        let previous = entries
        entries = kept
        brokenReason = nil
        do {
            try persist()
        } catch {
            entries = previous
            throw error
        }
    }

    // MARK: Internals

    private static func verifyChain(_ entries: [MeshAuditEntry]) -> MeshAuditVerification {
        var previous: MeshAuditEntry?
        for entry in entries {
            guard entry.hash == entry.computedHash else {
                return .broken(sequence: entry.sequence, reason: "content does not match its hash")
            }
            if let previous {
                guard entry.sequence == previous.sequence + 1 else {
                    return .broken(sequence: entry.sequence, reason: "sequence jumps from \(previous.sequence)")
                }
                guard entry.previousHash == previous.hash else {
                    return .broken(sequence: entry.sequence, reason: "previous-hash does not match the predecessor")
                }
            }
            previous = entry
        }
        return .valid(count: entries.count)
    }

    private func persist() throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw MeshAuditError.writeFailed("audit directory: \(error)")
        }
        let encoder = NodeJSON.encoder()
        var data = Data()
        do {
            for entry in entries {
                data.append(try encoder.encode(entry))
                data.append(0x0A)
            }
        } catch {
            throw MeshAuditError.writeFailed("audit encoding: \(error)")
        }
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw MeshAuditError.writeFailed("audit write: \(error)")
        }
    }
}
