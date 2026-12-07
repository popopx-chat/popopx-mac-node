//
//  IntegrationContract.swift
//  PopopxMacNode — P2-05: the versioned integration contract.
//
//  An integration is only addressable through a contract: what it accepts,
//  what it returns, which engines/tools/operations it may touch, what network
//  and budget it may consume, how it reports errors, how the node checks its
//  health, and how it is revoked. The registry stores those contracts with
//  semantic versions and refuses versions that cannot run against this host,
//  so an integration written for one contract generation can never silently
//  execute under an incompatible one.
//
//  Compatibility is checked in three layers:
//
//   1. the contract's own window (`minimumHostVersion`…`maximumHostVersion`),
//   2. major-version equality with the host contract generation,
//   3. the integration must not be newer than the host (the host executes the
//      contract, so it has to speak at least that revision).
//
//  Old versions stay in history: upgrading an integration does not invalidate
//  the contracts already registered, and a revoked ID stays dead until an
//  operator re-registers it with an operator-visible audit trail.
//

import Foundation

// MARK: - Version

/// The node-side contract generation this host speaks. Intentionally a distinct
/// type from `SemanticVersion`: a contract version is a wire-compatibility
/// promise, not a build number.
public struct ContractVersion: Codable, Sendable, Equatable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(_ raw: String) {
        guard let semantic = SemanticVersion(raw) else { return nil }
        self.init(major: semantic.major, minor: semantic.minor, patch: semantic.patch)
    }

    public static func < (lhs: ContractVersion, rhs: ContractVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }
}

// MARK: - Contract model

public struct ContractCompatibility: Codable, Sendable, Equatable {
    public var minimumHostVersion: ContractVersion
    /// `nil` means “open-ended upper bound”; the major-version rule still applies.
    public var maximumHostVersion: ContractVersion?

    public init(minimumHostVersion: ContractVersion, maximumHostVersion: ContractVersion? = nil) {
        self.minimumHostVersion = minimumHostVersion
        self.maximumHostVersion = maximumHostVersion
    }

    public func supports(host: ContractVersion) -> Bool {
        guard minimumHostVersion <= host else { return false }
        if let maximumHostVersion, host > maximumHostVersion { return false }
        return true
    }
}

public struct IntegrationNetworkRequirement: Codable, Sendable, Equatable {
    /// Exact hostnames or `*.suffix` entries. Loopback is a separate flag.
    public var allowedHosts: [String]
    public var allowLoopback: Bool
    public var tlsRequired: Bool

    public init(allowedHosts: [String] = [], allowLoopback: Bool = false, tlsRequired: Bool = true) {
        self.allowedHosts = allowedHosts
        self.allowLoopback = allowLoopback
        self.tlsRequired = tlsRequired
    }

    public func allows(host: String) -> Bool {
        let lowered = host.lowercased()
        if lowered == "localhost" || lowered == "127.0.0.1" || lowered == "::1" {
            return allowLoopback
        }
        for entry in allowedHosts {
            let pattern = entry.lowercased()
            if pattern.hasPrefix("*.") {
                let suffix = String(pattern.dropFirst(1))
                if lowered.hasSuffix(suffix), lowered.count > suffix.count { return true }
            } else if lowered == pattern {
                return true
            }
        }
        return false
    }
}

public struct IntegrationBudget: Codable, Sendable, Equatable {
    public var maxRunsPerHour: Int
    public var maxRuntimeSeconds: Int
    public var maxPayloadBytes: Int

    public init(maxRunsPerHour: Int, maxRuntimeSeconds: Int, maxPayloadBytes: Int) {
        self.maxRunsPerHour = maxRunsPerHour
        self.maxRuntimeSeconds = maxRuntimeSeconds
        self.maxPayloadBytes = maxPayloadBytes
    }
}

public struct IntegrationContract: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var version: ContractVersion
    public var compatibility: ContractCompatibility
    public var inputSchema: ToolParameterSchema
    public var outputSchema: ToolParameterSchema
    public var requiredOperations: [String]
    public var allowedEngines: [String]
    public var allowedTools: [String]
    public var network: IntegrationNetworkRequirement
    public var budget: IntegrationBudget
    public var timeoutSeconds: Int
    /// The refusal categories this integration documents, e.g. `denied`,
    /// `timeout`, `rateLimited`. The node refuses contracts that do not
    /// declare at least one.
    public var errorModel: [String]
    /// Health-check path inside the integration's own endpoint, e.g. `/healthz`.
    public var healthCheckPath: String
    public var registeredAt: Date?
    public var revokedAt: Date?

    public init(
        id: String,
        name: String,
        version: ContractVersion,
        compatibility: ContractCompatibility,
        inputSchema: ToolParameterSchema = ToolParameterSchema(),
        outputSchema: ToolParameterSchema = ToolParameterSchema(),
        requiredOperations: [String],
        allowedEngines: [String] = [],
        allowedTools: [String] = [],
        network: IntegrationNetworkRequirement = IntegrationNetworkRequirement(),
        budget: IntegrationBudget,
        timeoutSeconds: Int,
        errorModel: [String],
        healthCheckPath: String = "/healthz"
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.compatibility = compatibility
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.requiredOperations = requiredOperations
        self.allowedEngines = allowedEngines
        self.allowedTools = allowedTools
        self.network = network
        self.budget = budget
        self.timeoutSeconds = timeoutSeconds
        self.errorModel = errorModel
        self.healthCheckPath = healthCheckPath
        self.registeredAt = nil
        self.revokedAt = nil
    }

    public var isRevoked: Bool { revokedAt != nil }
}

// MARK: - Validation

public struct IntegrationContractValidator: Sendable {
    public static let contractIDPattern = "^[a-z0-9][a-z0-9._-]{2,119}$"
    public static let maximumContractIDLength = 120

    /// Returns every defect; an empty array means the contract is acceptable.
    public static func validate(_ contract: IntegrationContract) -> [String] {
        var issues: [String] = []
        if contract.id.range(of: contractIDPattern, options: .regularExpression) == nil {
            issues.append("id must be 3–120 lowercase characters from [a-z0-9._-]")
        }
        if contract.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("name must be non-empty")
        }
        if contract.requiredOperations.isEmpty {
            issues.append("requiredOperations must list at least one operation")
        }
        if contract.requiredOperations.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            issues.append("requiredOperations must not contain empty operations")
        }
        if contract.allowedEngines.isEmpty && contract.allowedTools.isEmpty {
            issues.append("the contract must name at least one engine or tool it may touch")
        }
        if contract.timeoutSeconds <= 0 || contract.timeoutSeconds > 86_400 {
            issues.append("timeoutSeconds must be 1–86400")
        }
        if contract.budget.maxRunsPerHour <= 0 || contract.budget.maxRunsPerHour > 100_000 {
            issues.append("maxRunsPerHour must be 1–100000")
        }
        if contract.budget.maxRuntimeSeconds <= 0 || contract.budget.maxRuntimeSeconds > 86_400 {
            issues.append("maxRuntimeSeconds must be 1–86400")
        }
        if contract.budget.maxPayloadBytes <= 0 || contract.budget.maxPayloadBytes > 8 * 1024 * 1024 {
            issues.append("maxPayloadBytes must be 1 byte – 8 MiB")
        }
        if contract.errorModel.isEmpty {
            issues.append("errorModel must declare at least one refusal category")
        }
        guard contract.healthCheckPath.hasPrefix("/"), contract.healthCheckPath.count > 1 else {
            issues.append("healthCheckPath must be an absolute path")
            return issues
        }
        let inputIssues = ToolSchemaValidator.validateSchema(contract.inputSchema)
        if !inputIssues.isEmpty {
            issues.append("inputSchema is outside the supported subset: \(inputIssues.joined(separator: "; "))")
        }
        let outputIssues = ToolSchemaValidator.validateSchema(contract.outputSchema)
        if !outputIssues.isEmpty {
            issues.append("outputSchema is outside the supported subset: \(outputIssues.joined(separator: "; "))")
        }
        return issues
    }
}

// MARK: - Compatibility

public enum ContractCompatibilityVerdict: Sendable, Equatable {
    case compatible
    case incompatible(String)
}

public struct IntegrationCompatibilityChecker: Sendable {
    public var hostVersion: ContractVersion

    public init(hostVersion: ContractVersion) {
        self.hostVersion = hostVersion
    }

    public func check(_ contract: IntegrationContract) -> ContractCompatibilityVerdict {
        if !contract.compatibility.supports(host: hostVersion) {
            let upper = contract.compatibility.maximumHostVersion.map(\.description) ?? "any"
            return .incompatible(
                "the contract window [\(contract.compatibility.minimumHostVersion) … \(upper)] does not include host \(hostVersion)"
            )
        }
        guard contract.version.major == hostVersion.major else {
            return .incompatible(
                "contract major \(contract.version.major) differs from host major \(hostVersion.major)"
            )
        }
        guard contract.version <= hostVersion else {
            return .incompatible(
                "contract \(contract.version) is newer than host contract \(hostVersion)"
            )
        }
        return .compatible
    }
}

// MARK: - Errors

public enum IntegrationContractError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidContract(String)
    case duplicateVersion(id: String, version: String)
    case staleVersion(id: String, current: String, candidate: String)
    case incompatibleVersion(id: String, detail: String)
    case revokedContract(String)
    case unknownContract(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidContract, .duplicateVersion, .staleVersion, .unknownContract:
            return .userInput
        case .incompatibleVersion:
            return .nonRetryable
        case .revokedContract:
            return .permission
        case .ledgerReadOnly:
            return .permission
        }
    }
}

public struct IntegrationAuditEvent: Codable, Sendable, Equatable {
    public var at: Date
    public var verb: String
    public var contractID: String
    public var version: String
    public var outcome: String
    public var detail: String
}

// MARK: - Registry

public actor IntegrationRegistry {
    public static let auditLimit = 256

    struct LedgerState: Codable {
        var contracts: [String: IntegrationContract]
        var history: [IntegrationContract]
        var audit: [IntegrationAuditEvent]
    }

    private let ledger: AgentJSONLedger<LedgerState>
    private let clock: @Sendable () -> Date
    private var contracts: [String: IntegrationContract]
    private var history: [IntegrationContract]
    private var audit: [IntegrationAuditEvent]
    private var writesBlocked: Bool
    private let ledgerWarning: String?
    public let hostVersion: ContractVersion
    private let checker: IntegrationCompatibilityChecker

    public init(
        ledgerURL: URL,
        hostVersion: ContractVersion = ContractVersion(major: 1, minor: 0, patch: 0),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(contracts: [:], history: [], audit: []) }
        )
        self.ledger = ledger
        self.clock = now
        self.hostVersion = hostVersion
        self.checker = IntegrationCompatibilityChecker(hostVersion: hostVersion)
        let loaded = ledger.load()
        self.contracts = loaded.state.contracts
        self.history = loaded.state.history
        self.audit = loaded.state.audit
        self.writesBlocked = loaded.readOnly
        self.ledgerWarning = loaded.warning
    }

    public func warning() -> String? { ledgerWarning }

    // MARK: Reads

    public func contract(_ id: String) -> IntegrationContract? { contracts[id] }

    public func activeContracts() -> [IntegrationContract] {
        contracts.values.filter { !$0.isRevoked }.sorted { $0.id < $1.id }
    }

    public func allContracts() -> [IntegrationContract] {
        contracts.values.sorted { $0.id < $1.id }
    }

    /// Every version ever registered for `id`, oldest first — old contracts
    /// stay addressable so an integration already running is not invalidated
    /// by a newer registration.
    public func versionHistory(_ id: String) -> [IntegrationContract] {
        history.filter { $0.id == id }.sorted { $0.version < $1.version }
    }

    public func auditEvents(limit: Int = 50) -> [IntegrationAuditEvent] {
        Array(audit.suffix(max(0, limit)))
    }

    // MARK: Mutation

    @discardableResult
    public func register(_ contract: IntegrationContract) throws -> IntegrationContract {
        let issues = IntegrationContractValidator.validate(contract)
        guard issues.isEmpty else {
            throw IntegrationContractError.invalidContract(issues.joined(separator: "; "))
        }
        if let existing = contracts[contract.id], existing.isRevoked {
            throw IntegrationContractError.revokedContract(contract.id)
        }
        switch checker.check(contract) {
        case .incompatible(let detail):
            throw IntegrationContractError.incompatibleVersion(id: contract.id, detail: detail)
        case .compatible:
            break
        }
        if let existing = contracts[contract.id] {
            if existing.version == contract.version {
                throw IntegrationContractError.duplicateVersion(id: contract.id, version: contract.version.description)
            }
            if contract.version < existing.version {
                throw IntegrationContractError.staleVersion(
                    id: contract.id,
                    current: existing.version.description,
                    candidate: contract.version.description
                )
            }
        }
        var stored = contract
        stored.registeredAt = clock()
        stored.revokedAt = nil
        var nextContracts = contracts
        nextContracts[contract.id] = stored
        var nextHistory = history
        nextHistory.append(stored)
        var nextAudit = audit
        nextAudit.append(IntegrationAuditEvent(
            at: stored.registeredAt ?? clock(),
            verb: "register",
            contractID: stored.id,
            version: stored.version.description,
            outcome: "ok",
            detail: "operations=\(stored.requiredOperations.joined(separator: ","))"
        ))
        try persist(contracts: nextContracts, history: nextHistory, audit: nextAudit)
        return stored
    }

    @discardableResult
    public func revoke(id: String) throws -> IntegrationContract {
        guard var contract = contracts[id] else {
            throw IntegrationContractError.unknownContract(id)
        }
        if contract.isRevoked { return contract }
        contract.revokedAt = clock()
        var nextContracts = contracts
        nextContracts[id] = contract
        var nextAudit = audit
        nextAudit.append(IntegrationAuditEvent(
            at: contract.revokedAt ?? clock(),
            verb: "revoke",
            contractID: id,
            version: contract.version.description,
            outcome: "ok",
            detail: "revoked by operator path"
        ))
        try persist(contracts: nextContracts, history: history, audit: nextAudit)
        return contract
    }

    // MARK: Persistence

    private func persist(
        contracts: [String: IntegrationContract],
        history: [IntegrationContract],
        audit: [IntegrationAuditEvent]
    ) throws {
        guard !writesBlocked else {
            throw IntegrationContractError.ledgerReadOnly(ledgerWarning ?? "ledger is read-only")
        }
        var nextAudit = audit
        if nextAudit.count > Self.auditLimit {
            nextAudit.removeFirst(nextAudit.count - Self.auditLimit)
        }
        do {
            try ledger.save(LedgerState(contracts: contracts, history: history, audit: nextAudit))
        } catch let error as PersistenceError {
            throw error
        } catch {
            throw PersistenceError.writeFailed("\(error)")
        }
        self.contracts = contracts
        self.history = history
        self.audit = nextAudit
    }
}

// MARK: - Health

public enum IntegrationHealthState: String, Codable, Sendable, Equatable {
    case unknown
    case healthy
    case degraded
    case unhealthy
}

public struct IntegrationHealthSnapshot: Codable, Sendable, Equatable {
    public var contractID: String
    public var state: IntegrationHealthState
    public var lastHeartbeat: Date?
    public var consecutiveFailures: Int
    public var lastDetail: String
}

public actor IntegrationHealthMonitor {
    public static let defaultTimeout: TimeInterval = 120
    public static let defaultFailureThreshold = 3

    private struct Record {
        var lastHeartbeat: Date?
        var consecutiveFailures = 0
        var lastDetail = ""
    }

    private let clock: @Sendable () -> Date
    private let timeout: TimeInterval
    private let failureThreshold: Int
    private var records: [String: Record] = [:]

    public init(
        clock: @escaping @Sendable () -> Date = { Date() },
        timeout: TimeInterval = IntegrationHealthMonitor.defaultTimeout,
        failureThreshold: Int = IntegrationHealthMonitor.defaultFailureThreshold
    ) {
        self.clock = clock
        self.timeout = max(1, timeout)
        self.failureThreshold = max(1, failureThreshold)
    }

    @discardableResult
    public func recordHeartbeat(id: String) -> IntegrationHealthState {
        var record = records[id] ?? Record()
        record.lastHeartbeat = clock()
        record.consecutiveFailures = 0
        record.lastDetail = "heartbeat"
        records[id] = record
        return evaluate(record, at: clock())
    }

    @discardableResult
    public func recordFailure(id: String, reason: String = "health check failed") -> IntegrationHealthState {
        var record = records[id] ?? Record()
        record.consecutiveFailures += 1
        record.lastDetail = TextKit.truncate(reason, to: 200)
        records[id] = record
        return evaluate(record, at: clock())
    }

    public func state(id: String) -> IntegrationHealthState {
        guard let record = records[id] else { return .unknown }
        return evaluate(record, at: clock())
    }

    public func snapshot() -> [IntegrationHealthSnapshot] {
        let now = clock()
        return records.map { id, record in
            IntegrationHealthSnapshot(
                contractID: id,
                state: evaluate(record, at: now),
                lastHeartbeat: record.lastHeartbeat,
                consecutiveFailures: record.consecutiveFailures,
                lastDetail: record.lastDetail
            )
        }.sorted { $0.contractID < $1.contractID }
    }

    private func evaluate(_ record: Record, at now: Date) -> IntegrationHealthState {
        if record.consecutiveFailures >= failureThreshold { return .unhealthy }
        guard let lastHeartbeat = record.lastHeartbeat else { return .unknown }
        if now.timeIntervalSince(lastHeartbeat) > timeout { return .degraded }
        if record.consecutiveFailures > 0 { return .degraded }
        return .healthy
    }
}
