//
//  PluginRegistry.swift
//  PopopxMacNode — P2-06: plugin registration and verification, execution BLOCKED.
//
//  The node does not run arbitrary third-party code in its main process. This
//  build has no isolation mechanism strong enough to host such code safely, so
//  the honest design is:
//
//   * plugins may be *registered* as metadata (identity, version, declared
//     capability surface, expected entry point) and *verified* by an operator,
//   * `executionVerdict(pluginID:)` always refuses — for built-in, verified
//     and untrusted plugins alike — because execution requires isolation this
//     build does not provide.
//
//  Registration therefore grants no execution right by construction, not by
//  configuration. The registry exists so the verification workflow and its
//  audit trail are real today, and so the refusal is a typed, test-covered
//  answer instead of a silent absence.
//

import Foundation

public enum PluginTrustLevel: String, Codable, Sendable, Equatable, CaseIterable {
    /// Compiled into the node. Never registrable through this API.
    case builtIn
    /// Third-party metadata checked by an operator; still not executable.
    case verified
    /// Registered metadata only; never executable.
    case untrusted
}

public struct PluginRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var version: String
    public var trustLevel: PluginTrustLevel
    /// Human-readable locator of the code artifact (path or digest), never a
    /// load instruction. The node does not load it.
    public var artifactReference: String
    public var declaredEngines: [String]
    public var declaredTools: [String]
    public var declaredOperations: [String]
    public var registeredAt: Date
    public var verifiedAt: Date?
    public var verifiedBy: String?
    public var revokedAt: Date?

    public var isRevoked: Bool { revokedAt != nil }
}

public enum PluginExecutionVerdict: Sendable, Equatable {
    case refused(reason: String)

    public var isAllowed: Bool { false }
}

public enum PluginRegistryError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidPlugin(String)
    case duplicatePlugin(String)
    case unknownPlugin(String)
    case revokedPlugin(String)
    case invalidTrustTransition(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidPlugin, .duplicatePlugin, .unknownPlugin, .invalidTrustTransition:
            return .userInput
        case .revokedPlugin:
            return .permission
        case .ledgerReadOnly:
            return .permission
        }
    }
}

public struct PluginAuditEvent: Codable, Sendable, Equatable {
    public var at: Date
    public var verb: String
    public var pluginID: String
    public var outcome: String
    public var detail: String
}

public actor PluginRegistry {
    public static let pluginLimit = 128
    public static let auditLimit = 256

    struct LedgerState: Codable {
        var plugins: [String: PluginRecord]
        var audit: [PluginAuditEvent]
    }

    private let ledger: AgentJSONLedger<LedgerState>
    private let clock: @Sendable () -> Date
    private var plugins: [String: PluginRecord]
    private var audit: [PluginAuditEvent]
    private var writesBlocked: Bool
    private let ledgerWarning: String?

    public init(ledgerURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(plugins: [:], audit: []) }
        )
        self.ledger = ledger
        self.clock = now
        let loaded = ledger.load()
        self.plugins = loaded.state.plugins
        self.audit = loaded.state.audit
        self.writesBlocked = loaded.readOnly
        self.ledgerWarning = loaded.warning
    }

    public func warning() -> String? { ledgerWarning }

    // MARK: Reads

    public func plugin(_ id: String) -> PluginRecord? { plugins[id] }

    public func allPlugins() -> [PluginRecord] {
        plugins.values.sorted { $0.id < $1.id }
    }

    public func auditEvents(limit: Int = 50) -> [PluginAuditEvent] {
        Array(audit.suffix(max(0, limit)))
    }

    /// Always refuses. Third-party execution requires process isolation this
    /// build does not implement; registering or verifying a plugin must never
    /// read as “runnable”.
    public func executionVerdict(pluginID: String) -> PluginExecutionVerdict {
        if let record = plugins[pluginID] {
            if record.isRevoked {
                return .refused(reason: "plugin \(pluginID) is revoked")
            }
            return .refused(
                reason: "execution of plugin \(pluginID) is BLOCKED: in-process third-party execution is not isolated in this build"
            )
        }
        return .refused(reason: "execution of unknown plugin \(pluginID) is BLOCKED")
    }

    // MARK: Mutation (metadata only)

    @discardableResult
    public func register(_ record: PluginRecord) throws -> PluginRecord {
        guard record.trustLevel != .builtIn else {
            throw PluginRegistryError.invalidPlugin("built-in plugins are compiled in and cannot be registered through the plugin API")
        }
        guard record.id.range(of: "^[a-z0-9][a-z0-9._-]{2,119}$", options: .regularExpression) != nil else {
            throw PluginRegistryError.invalidPlugin("plugin id must be 3–120 lowercase characters from [a-z0-9._-]")
        }
        guard !record.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PluginRegistryError.invalidPlugin("plugin name must be non-empty")
        }
        guard SemanticVersion(record.version) != nil else {
            throw PluginRegistryError.invalidPlugin("plugin version must be x.y.z")
        }
        guard !record.artifactReference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PluginRegistryError.invalidPlugin("artifactReference must be non-empty")
        }
        if let existing = plugins[record.id] {
            if existing.isRevoked {
                throw PluginRegistryError.revokedPlugin(record.id)
            }
            throw PluginRegistryError.duplicatePlugin(record.id)
        }
        guard plugins.count < Self.pluginLimit else {
            throw PluginRegistryError.invalidPlugin("the plugin catalog is full (\(Self.pluginLimit))")
        }
        var stored = record
        stored.registeredAt = clock()
        stored.verifiedAt = nil
        stored.verifiedBy = nil
        stored.revokedAt = nil
        var nextPlugins = plugins
        nextPlugins[stored.id] = stored
        var nextAudit = audit
        nextAudit.append(PluginAuditEvent(
            at: stored.registeredAt,
            verb: "register",
            pluginID: stored.id,
            outcome: "ok",
            detail: "trust=\(stored.trustLevel.rawValue) note=execution remains blocked"
        ))
        try persist(plugins: nextPlugins, audit: nextAudit)
        return stored
    }

    /// Operator verification of plugin metadata. Does not enable execution.
    @discardableResult
    public func verify(id: String, verifiedBy: String) throws -> PluginRecord {
        guard let record = plugins[id] else {
            throw PluginRegistryError.unknownPlugin(id)
        }
        if record.isRevoked {
            throw PluginRegistryError.revokedPlugin(id)
        }
        guard !verifiedBy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PluginRegistryError.invalidTrustTransition("verification requires a named operator")
        }
        var updated = record
        updated.trustLevel = .verified
        updated.verifiedAt = clock()
        updated.verifiedBy = verifiedBy
        var nextPlugins = plugins
        nextPlugins[id] = updated
        var nextAudit = audit
        nextAudit.append(PluginAuditEvent(
            at: updated.verifiedAt ?? clock(),
            verb: "verify",
            pluginID: id,
            outcome: "ok",
            detail: "by=\(verifiedBy) note=execution remains blocked"
        ))
        try persist(plugins: nextPlugins, audit: nextAudit)
        return updated
    }

    @discardableResult
    public func revoke(id: String) throws -> PluginRecord {
        guard var record = plugins[id] else {
            throw PluginRegistryError.unknownPlugin(id)
        }
        if record.isRevoked { return record }
        record.revokedAt = clock()
        var nextPlugins = plugins
        nextPlugins[id] = record
        var nextAudit = audit
        nextAudit.append(PluginAuditEvent(
            at: record.revokedAt ?? clock(),
            verb: "revoke",
            pluginID: id,
            outcome: "ok",
            detail: "revoked by operator path"
        ))
        try persist(plugins: nextPlugins, audit: nextAudit)
        return record
    }

    // MARK: Persistence

    private func persist(plugins: [String: PluginRecord], audit: [PluginAuditEvent]) throws {
        guard !writesBlocked else {
            throw PluginRegistryError.ledgerReadOnly(ledgerWarning ?? "ledger is read-only")
        }
        var nextAudit = audit
        if nextAudit.count > Self.auditLimit {
            nextAudit.removeFirst(nextAudit.count - Self.auditLimit)
        }
        do {
            try ledger.save(LedgerState(plugins: plugins, audit: nextAudit))
        } catch let error as PersistenceError {
            throw error
        } catch {
            throw PersistenceError.writeFailed("\(error)")
        }
        self.plugins = plugins
        self.audit = nextAudit
    }
}
