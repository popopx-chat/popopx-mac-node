//
//  ZeroTrustDecisionPoint.swift
//  PopopxMacNode — the single fail-closed runtime policy point.
//
//  The audit found no node-level zero-trust PDP: `zero_trust_warroom` is a GOP
//  watermark engine, not an authorization service. This actor is the missing
//  decision point, kept deliberately small:
//
//  * default deny: an empty policy refuses everything, and a request must
//    match one rule (device + operation + resource prefix) to be authorized;
//  * one-time HMAC credential: `authorize` mints a credential bound to
//    taskID + deviceID + operation + resource + expiration + nonce, signed
//    with a node-held HMAC-SHA256 key (0600 on disk);
//  * `redeem` re-verifies the signature, the binding, the expiry and a
//    persistent nonce ledger, so a tampered, expired, mismatched or replayed
//    credential is refused — including across a process restart;
//  * revocation is persistent: revoking a device stops both new authorizations
//    and credentials that were minted before the revocation.
//

import CryptoKit
import Foundation

// MARK: - Policy

/// One allow rule. Anything not matched by a rule is denied. A `"*"` device
/// is accepted so the owner can write "any paired device may read the
/// workspace". Operations are always explicit. A `"*"` resource prefix admits
/// any resource; it exists for flows whose resources are runtime-named (solo
/// steps authorize workspace-relative paths), where the operation list remains
/// the gate and the executor enforces resource containment.
public struct ZeroTrustRule: Codable, Sendable, Equatable {
    public var deviceID: String
    public var operations: [String]
    public var resourcePrefixes: [String]

    public init(deviceID: String, operations: [String], resourcePrefixes: [String]) {
        self.deviceID = deviceID
        self.operations = operations
        self.resourcePrefixes = resourcePrefixes
    }
}

public struct ZeroTrustPolicy: Codable, Sendable, Equatable {
    public var rules: [ZeroTrustRule]

    public init(rules: [ZeroTrustRule]) {
        self.rules = rules
    }

    public static let denyAll = ZeroTrustPolicy(rules: [])

    /// Component-aware prefix match: `workspace` admits `workspace/a.mp4`
    /// but never `workspace2/a.mp4`. Logical resources (`solo.render:x`) end
    /// in a separator of their own. `"*"` admits everything.
    static func resourceMatches(_ resource: String, prefixes: [String]) -> Bool {
        for prefix in prefixes where !prefix.isEmpty {
            if prefix == "*" { return true }
            if resource == prefix { return true }
            let boundary: String
            if prefix.hasSuffix("/") || prefix.hasSuffix(":") || prefix.hasSuffix(".") {
                boundary = prefix
            } else {
                boundary = prefix + "/"
            }
            if resource.hasPrefix(boundary) { return true }
        }
        return false
    }
}

// MARK: - Credential

public struct ZeroTrustCredential: Codable, Sendable, Equatable {
    public var taskID: String
    public var deviceID: String
    public var operation: String
    public var resource: String
    public var nonce: String
    public var issuedAt: Date
    public var expiresAt: Date
    public var signature: String

    public init(
        taskID: String,
        deviceID: String,
        operation: String,
        resource: String,
        nonce: String,
        issuedAt: Date,
        expiresAt: Date,
        signature: String
    ) {
        self.taskID = taskID
        self.deviceID = deviceID
        self.operation = operation
        self.resource = resource
        self.nonce = nonce
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.signature = signature
    }

    /// The exact bytes the HMAC covers. Field order is fixed and every
    /// security-relevant attribute is inside the signature.
    public var signingBody: String {
        ZeroTrustSigner.body(
            taskID: taskID,
            deviceID: deviceID,
            operation: operation,
            resource: resource,
            nonce: nonce,
            issuedAt: issuedAt,
            expiresAt: expiresAt
        )
    }
}

/// The proof a successful `redeem` hands back: what was authorized, for which
/// task and device, and when it was consumed.
public struct ZeroTrustRedemption: Sendable, Equatable {
    public let taskID: String
    public let deviceID: String
    public let operation: String
    public let resource: String
    public let nonce: String
    public let redeemedAt: Date
}

public enum ZeroTrustRefusal: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case malformedRequest(String)
    case policyDenied(String)
    case deviceRevoked(String)
    case tampered
    case expired
    case notYetValid
    case bindingMismatch(String)
    case replayed(String)
    case ledgerUnavailable(String)

    public var category: NodeErrorCategory {
        switch self {
        case .malformedRequest: return .userInput
        case .policyDenied, .deviceRevoked, .ledgerUnavailable: return .permission
        case .tampered, .bindingMismatch, .replayed: return .securityViolation
        case .expired, .notYetValid: return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case let .malformedRequest(field): return "zero-trust: invalid \(field)"
        case let .policyDenied(reason): return "zero-trust: denied by policy (\(reason))"
        case let .deviceRevoked(device): return "zero-trust: device \(device) is revoked"
        case .tampered: return "zero-trust: credential signature does not verify"
        case .expired: return "zero-trust: credential expired"
        case .notYetValid: return "zero-trust: credential issued in the future"
        case let .bindingMismatch(field): return "zero-trust: credential binding mismatch on \(field)"
        case let .replayed(nonce): return "zero-trust: nonce \(nonce) was already used"
        case let .ledgerUnavailable(detail): return "zero-trust: nonce ledger unavailable (\(detail))"
        }
    }
}

// MARK: - Signer

public struct ZeroTrustSigner: Sendable {
    public let key: Data
    /// False when the key exists only in memory (unreadable or unwritable
    /// key file); the PDP still works, but credentials die with the process.
    public let persisted: Bool

    public init(key: Data, persisted: Bool = true) {
        self.key = key
        self.persisted = persisted
    }

    public static func loadOrCreate(at url: URL) -> ZeroTrustSigner {
        switch ApprovalKeyFile.loadOrCreate(at: url, generate: randomKey) {
        case let .loaded(data):
            return ZeroTrustSigner(key: data)
        case let .created(data, persisted):
            return ZeroTrustSigner(key: data, persisted: persisted)
        }
    }

    static func randomKey() -> Data {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0) }
    }

    static func body(
        taskID: String,
        deviceID: String,
        operation: String,
        resource: String,
        nonce: String,
        issuedAt: Date,
        expiresAt: Date
    ) -> String {
        "zerotrust.v1|task=\(taskID)|device=\(deviceID)|operation=\(operation)"
            + "|resource=\(resource)|nonce=\(nonce)"
            + "|issued=\(Int(issuedAt.timeIntervalSince1970))"
            + "|expires=\(Int(expiresAt.timeIntervalSince1970))"
    }

    func signature(for body: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(body.utf8),
            using: SymmetricKey(data: key)
        )
        return TextKit.base64URL(Data(mac))
    }

    func validates(_ candidate: String, body: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return Digest.matches(trimmed, signature(for: body))
    }
}

// MARK: - Decision point

public actor ZeroTrustDecisionPoint {
    public static let defaultCredentialLifetime: TimeInterval = 120
    public static let maximumCredentialLifetime: TimeInterval = 600
    public static let nonceCapacity = 4_096
    private static let clockSkewTolerance: TimeInterval = 5

    struct NonceRecord: Codable, Sendable, Equatable {
        var nonce: String
        var expiresAt: Date
    }

    struct LedgerState: Codable {
        var revokedDevices: [String]
        var nonces: [NonceRecord]

        init(revokedDevices: [String] = [], nonces: [NonceRecord] = []) {
            self.revokedDevices = revokedDevices
            self.nonces = nonces
        }
    }

    private let signer: ZeroTrustSigner
    private var policy: ZeroTrustPolicy
    private let clock: @Sendable () -> Date
    private let credentialLifetime: TimeInterval
    private var ledger: AgentJSONLedger<LedgerState>? = nil
    private var revoked: Set<String>
    private var nonces: [String: Date]
    private let ledgerWarning: String?
    private let ledgerReadOnly: Bool
    private var issuedCount = 0
    private var redeemedCount = 0
    private var refusedCount = 0

    public init(
        ledgerURL: URL? = nil,
        signer: ZeroTrustSigner,
        policy: ZeroTrustPolicy,
        credentialLifetimeSeconds: TimeInterval = ZeroTrustDecisionPoint.defaultCredentialLifetime,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.signer = signer
        self.policy = policy
        self.clock = clock
        self.credentialLifetime = min(
            max(1, credentialLifetimeSeconds),
            ZeroTrustDecisionPoint.maximumCredentialLifetime
        )
        if let ledgerURL {
            let ledger = AgentJSONLedger<LedgerState>(
                url: ledgerURL,
                schemaVersion: 1,
                makeEmpty: { LedgerState() }
            )
            self.ledger = ledger
            let loaded = ledger.load()
            self.ledgerWarning = loaded.warning
            self.ledgerReadOnly = loaded.readOnly
            let now = clock()
            let live = loaded.state.nonces.filter { $0.expiresAt > now }
            self.nonces = Dictionary(uniqueKeysWithValues: live.map { ($0.nonce, $0.expiresAt) })
            self.revoked = Set(loaded.state.revokedDevices)
        } else {
            self.ledgerWarning = nil
            self.ledgerReadOnly = false
            self.nonces = [:]
            self.revoked = []
        }
    }

    /// Convenience factory that loads (or creates) the HMAC key next to the
    /// nonce ledger.
    public static func make(
        ledgerURL: URL,
        policy: ZeroTrustPolicy,
        credentialLifetimeSeconds: TimeInterval = 120
    ) -> ZeroTrustDecisionPoint {
        let signer = ZeroTrustSigner.loadOrCreate(
            at: ledgerURL.deletingLastPathComponent().appendingPathComponent("zero-trust.key")
        )
        return ZeroTrustDecisionPoint(
            ledgerURL: ledgerURL,
            signer: signer,
            policy: policy,
            credentialLifetimeSeconds: credentialLifetimeSeconds
        )
    }

    public func warning() -> String? { ledgerWarning }

    /// Replaces the rule set. The composition root seeds one rule per live
    /// paired device (rebuilt when the pairing directory changes), so the
    /// default-deny policy tracks pairings without a PDP restart. Revocation
    /// stays in the persistent ledger and is checked independently of rules.
    public func updatePolicy(_ policy: ZeroTrustPolicy) {
        self.policy = policy
    }

    public func policySnapshot() -> ZeroTrustPolicy { policy }

    public func isRevoked(_ deviceID: String) -> Bool { revoked.contains(deviceID) }

    public func counters() -> [String: Int] {
        ["issued": issuedCount, "redeemed": redeemedCount, "refused": refusedCount]
    }

    // MARK: Authorize

    /// Mints a one-time credential for one (task, device, operation, resource)
    /// binding. Refusals are thrown so the caller cannot accidentally continue
    /// on an implicit nil.
    public func authorize(
        taskID: String,
        deviceID: String,
        operation: String,
        resource: String
    ) throws -> ZeroTrustCredential {
        do {
            try validateFields(taskID: taskID, deviceID: deviceID, operation: operation, resource: resource)
            guard !revoked.contains(deviceID) else {
                throw ZeroTrustRefusal.deviceRevoked(deviceID)
            }
            guard Self.policyAllows(policy, deviceID: deviceID, operation: operation, resource: resource) else {
                throw ZeroTrustRefusal.policyDenied("no rule admits \(operation) on \(resource)")
            }
            let now = clock()
            let credential = ZeroTrustCredential(
                taskID: taskID,
                deviceID: deviceID,
                operation: operation,
                resource: resource,
                nonce: UUID().uuidString.lowercased(),
                issuedAt: now,
                expiresAt: now.addingTimeInterval(credentialLifetime),
                signature: ""
            )
            let signed = ZeroTrustCredential(
                taskID: credential.taskID,
                deviceID: credential.deviceID,
                operation: credential.operation,
                resource: credential.resource,
                nonce: credential.nonce,
                issuedAt: credential.issuedAt,
                expiresAt: credential.expiresAt,
                signature: signer.signature(for: credential.signingBody)
            )
            issuedCount += 1
            return signed
        } catch {
            refusedCount += 1
            throw error
        }
    }

    private static func policyAllows(
        _ policy: ZeroTrustPolicy,
        deviceID: String,
        operation: String,
        resource: String
    ) -> Bool {
        policy.rules.contains { rule in
            (rule.deviceID == deviceID || rule.deviceID == "*")
                && rule.operations.contains(operation)
                && ZeroTrustPolicy.resourceMatches(resource, prefixes: rule.resourcePrefixes)
        }
    }

    // MARK: Redeem

    /// Consumes a credential exactly once. Order matters: signature → binding
    /// → clock → revocation → replay → persist. A credential that cannot be
    /// recorded is refused rather than honored (fail closed).
    public func redeem(
        _ credential: ZeroTrustCredential,
        taskID: String,
        deviceID: String,
        operation: String,
        resource: String
    ) throws -> ZeroTrustRedemption {
        guard signer.validates(credential.signature, body: credential.signingBody) else {
            refusedCount += 1
            throw ZeroTrustRefusal.tampered
        }
        if credential.taskID != taskID {
            refusedCount += 1
            throw ZeroTrustRefusal.bindingMismatch("taskID")
        }
        if credential.deviceID != deviceID {
            refusedCount += 1
            throw ZeroTrustRefusal.bindingMismatch("deviceID")
        }
        if credential.operation != operation {
            refusedCount += 1
            throw ZeroTrustRefusal.bindingMismatch("operation")
        }
        if credential.resource != resource {
            refusedCount += 1
            throw ZeroTrustRefusal.bindingMismatch("resource")
        }
        let now = clock()
        guard credential.issuedAt <= now.addingTimeInterval(Self.clockSkewTolerance) else {
            refusedCount += 1
            throw ZeroTrustRefusal.notYetValid
        }
        guard credential.expiresAt > now else {
            refusedCount += 1
            throw ZeroTrustRefusal.expired
        }
        guard !revoked.contains(credential.deviceID) else {
            refusedCount += 1
            throw ZeroTrustRefusal.deviceRevoked(credential.deviceID)
        }
        pruneExpiredNonces(now: now)
        guard nonces[credential.nonce] == nil else {
            refusedCount += 1
            throw ZeroTrustRefusal.replayed(credential.nonce)
        }
        guard nonces.count < Self.nonceCapacity else {
            refusedCount += 1
            throw ZeroTrustRefusal.ledgerUnavailable("nonce ledger is at capacity")
        }
        let updated = nonces.merging([credential.nonce: credential.expiresAt]) { _, new in new }
        try persist(revoked: revoked, nonces: updated)
        nonces = updated
        redeemedCount += 1
        return ZeroTrustRedemption(
            taskID: credential.taskID,
            deviceID: credential.deviceID,
            operation: credential.operation,
            resource: credential.resource,
            nonce: credential.nonce,
            redeemedAt: now
        )
    }

    // MARK: Revocation

    /// Persistent and idempotent. Refuses to pretend success when the record
    /// cannot be written, because a revocation that disappears on restart is
    /// worse than none.
    public func revoke(deviceID: String) throws {
        guard !deviceID.isEmpty else {
            throw ZeroTrustRefusal.malformedRequest("deviceID")
        }
        guard !revoked.contains(deviceID) else { return }
        var updated = revoked
        updated.insert(deviceID)
        try persist(revoked: updated, nonces: nonces)
        revoked = updated
    }

    // MARK: Persistence

    private func pruneExpiredNonces(now: Date) {
        nonces = nonces.filter { $0.value > now }
    }

    private func persist(revoked: Set<String>, nonces: [String: Date]) throws {
        guard let ledger else { return }
        guard !ledgerReadOnly else {
            throw ZeroTrustRefusal.ledgerUnavailable(ledgerWarning ?? "ledger is read-only")
        }
        let state = LedgerState(
            revokedDevices: revoked.sorted(),
            nonces: nonces
                .map { NonceRecord(nonce: $0.key, expiresAt: $0.value) }
                .sorted { $0.expiresAt < $1.expiresAt }
        )
        do {
            try ledger.save(state)
        } catch {
            throw ZeroTrustRefusal.ledgerUnavailable("\(error)")
        }
    }

    private func validateFields(
        taskID: String,
        deviceID: String,
        operation: String,
        resource: String
    ) throws {
        guard !taskID.isEmpty else { throw ZeroTrustRefusal.malformedRequest("taskID") }
        guard !deviceID.isEmpty else { throw ZeroTrustRefusal.malformedRequest("deviceID") }
        guard !operation.isEmpty else { throw ZeroTrustRefusal.malformedRequest("operation") }
        guard !resource.isEmpty else { throw ZeroTrustRefusal.malformedRequest("resource") }
    }
}
