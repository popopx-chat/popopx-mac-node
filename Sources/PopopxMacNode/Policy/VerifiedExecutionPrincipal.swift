//
//  VerifiedExecutionPrincipal.swift
//  PopopxMacNode — the identity a sensitive operation is executed as.
//
//  `SoloExecutionPipeline` used to accept any non-empty `deviceID` string as
//  its identity gate; this file replaces that with a principal that only the
//  registry can mint:
//
//  * a signed-challenge session proves possession of the device's Ed25519 key
//    (the pairing identity) against a registry-issued, one-shot nonce;
//  * a phone-channel session is minted for a command the pairing bridge has
//    already admitted, and derives its capabilities from the device provider,
//    never from the caller;
//  * an operator session represents the loopback console (bearer-token
//    authenticated by the web server) and exists only when the composition
//    root enables it with an explicit capability ceiling.
//
//  `VerifiedExecutionPrincipal` has no public initializer and no Codable
//  conformance: a "verified" mark cannot be constructed or decoded by a
//  caller. Every sensitive hop re-validates through the registry, which
//  re-asks the device provider on each call — a persisted revocation
//  invalidates live sessions immediately, not at expiry.
//

import Foundation
import CryptoKit

// MARK: - Status and assurance

public enum VerifiedPairingStatus: String, Codable, Sendable, Equatable {
    case paired
    case revoked
}

/// How the session was proven. Kept visible so callers can apply
/// assurance-sensitive policy instead of treating every principal alike.
public enum PrincipalAssurance: String, Codable, Sendable, Equatable {
    /// Ed25519 challenge-response against the pairing key.
    case signedChallenge = "signed_challenge"
    /// A command admitted by the pairing bridge (contact whitelist identity).
    case phoneChannel = "phone_channel"
    /// The loopback console, after bearer-token authentication.
    case operatorLoopback = "operator_loopback"
}

/// What the device provider knows about one pairing identity at this instant.
public struct VerifiedDevice: Sendable, Equatable {
    public var deviceID: String
    public var publicKeyBase64URL: String
    public var admittedCapabilities: Set<String>
    public var revoked: Bool

    public init(
        deviceID: String,
        publicKeyBase64URL: String,
        admittedCapabilities: Set<String>,
        revoked: Bool = false
    ) {
        self.deviceID = deviceID
        self.publicKeyBase64URL = publicKeyBase64URL
        self.admittedCapabilities = admittedCapabilities
        self.revoked = revoked
    }
}

// MARK: - Refusals

public enum PrincipalRefusal: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case malformedRequest(String)
    case unknownDevice(String)
    case deviceRevoked(String)
    case challengeUnknown(String)
    case challengeExpired
    case invalidProof
    case capabilityNotGranted(String)
    case sessionUnknown(String)
    case sessionExpired
    case sessionCapacityReached
    case operatorSessionsDisabled

    public var category: NodeErrorCategory {
        switch self {
        case .malformedRequest: return .userInput
        case .unknownDevice, .deviceRevoked, .sessionUnknown, .sessionExpired,
             .sessionCapacityReached, .operatorSessionsDisabled: return .permission
        case .challengeUnknown, .challengeExpired, .invalidProof: return .securityViolation
        case .capabilityNotGranted: return .permission
        }
    }

    public var description: String {
        switch self {
        case let .malformedRequest(field): return "principal: invalid \(field)"
        case let .unknownDevice(device): return "principal: device \(device) is not paired"
        case let .deviceRevoked(device): return "principal: device \(device) is revoked"
        case let .challengeUnknown(id): return "principal: challenge \(id) is unknown or already used"
        case .challengeExpired: return "principal: challenge expired"
        case .invalidProof: return "principal: challenge proof does not verify"
        case let .capabilityNotGranted(capability): return "principal: capability \(capability) not granted"
        case let .sessionUnknown(id): return "principal: session \(id) is unknown"
        case .sessionExpired: return "principal: session expired"
        case .sessionCapacityReached: return "principal: session capacity reached"
        case .operatorSessionsDisabled: return "principal: operator sessions are disabled"
        }
    }
}

// MARK: - Challenge

/// A one-shot proof request. `signingBody` is exactly what the device signs;
/// the registry recomputes it from its own stored copy, so a caller cannot
/// substitute fields.
public struct PrincipalChallenge: Sendable, Equatable {
    public let id: String
    public let nonce: String
    public let publicKeyBase64URL: String
    public let expiresAt: Date

    public init(id: String, nonce: String, publicKeyBase64URL: String, expiresAt: Date) {
        self.id = id
        self.nonce = nonce
        self.publicKeyBase64URL = publicKeyBase64URL
        self.expiresAt = expiresAt
    }

    public var signingBody: String {
        Self.body(id: id, nonce: nonce, publicKeyBase64URL: publicKeyBase64URL)
    }

    static func body(id: String, nonce: String, publicKeyBase64URL: String) -> String {
        MeshCrypto.signingBody([
            ("principal-proof.v1", id),
            ("nonce", nonce),
            ("publicKey", publicKeyBase64URL)
        ])
    }
}

// MARK: - Principal

/// The verified identity of one execution. No public initializer: values are
/// minted by `VerifiedPrincipalRegistry` only.
public struct VerifiedExecutionPrincipal: Sendable, Equatable {
    public let sessionID: String
    public let deviceID: String
    public let publicKeyFingerprint: String
    public let pairingStatus: VerifiedPairingStatus
    public let assurance: PrincipalAssurance
    public let authenticatedAt: Date
    public let expiresAt: Date
    public let allowedCapabilities: Set<String>

    init(
        sessionID: String,
        deviceID: String,
        publicKeyFingerprint: String,
        pairingStatus: VerifiedPairingStatus,
        assurance: PrincipalAssurance,
        authenticatedAt: Date,
        expiresAt: Date,
        allowedCapabilities: Set<String>
    ) {
        self.sessionID = sessionID
        self.deviceID = deviceID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.pairingStatus = pairingStatus
        self.assurance = assurance
        self.authenticatedAt = authenticatedAt
        self.expiresAt = expiresAt
        self.allowedCapabilities = allowedCapabilities
    }

    public func allows(_ capability: String) -> Bool {
        pairingStatus == .paired && allowedCapabilities.contains(capability)
    }
}

/// The handle a caller executes as. Holding it proves nothing on its own:
/// every `validate` goes back to the registry, which re-checks expiry, the
/// capability and the *live* device state.
public struct VerifiedPrincipalSession: Sendable {
    public let principal: VerifiedExecutionPrincipal
    private let registry: VerifiedPrincipalRegistry

    public var sessionID: String { principal.sessionID }

    init(principal: VerifiedExecutionPrincipal, registry: VerifiedPrincipalRegistry) {
        self.principal = principal
        self.registry = registry
    }

    @discardableResult
    public func validate(capability: String? = nil) async throws -> VerifiedExecutionPrincipal {
        try await registry.validate(sessionID: principal.sessionID, capability: capability)
    }
}

// MARK: - Registry

public actor VerifiedPrincipalRegistry {
    public typealias DeviceProvider = @Sendable (String) async -> VerifiedDevice?

    public static let defaultSessionTTL: TimeInterval = 900
    public static let defaultChallengeLifetime: TimeInterval = 60
    public static let sessionCapacity = 2_048

    private struct StoredChallenge {
        var publicKeyBase64URL: String
        var nonce: String
        var expiresAt: Date
    }

    private struct StoredSession {
        var principal: VerifiedExecutionPrincipal
        /// Nil for operator sessions, which have no pairing key to re-check.
        var publicKeyBase64URL: String?
    }

    private let deviceProvider: DeviceProvider
    private let clock: @Sendable () -> Date
    private let sessionTTL: TimeInterval
    private let challengeLifetime: TimeInterval
    private let operatorCapabilities: Set<String>?

    private var challenges: [String: StoredChallenge] = [:]
    private var sessions: [String: StoredSession] = [:]
    private var mintedCount = 0
    private var refusedCount = 0
    private var revocationRefusals = 0

    /// - Parameter operatorCapabilities: pass `nil` (the default) to disable
    ///   operator sessions entirely; the composition root enables them with an
    ///   explicit ceiling. There is no other way to obtain one.
    public init(
        deviceProvider: @escaping DeviceProvider,
        clock: @escaping @Sendable () -> Date = { Date() },
        sessionTTLSeconds: TimeInterval = VerifiedPrincipalRegistry.defaultSessionTTL,
        challengeLifetimeSeconds: TimeInterval = VerifiedPrincipalRegistry.defaultChallengeLifetime,
        operatorCapabilities: Set<String>? = nil
    ) {
        self.deviceProvider = deviceProvider
        self.clock = clock
        self.sessionTTL = min(max(30, sessionTTLSeconds), 24 * 60 * 60)
        self.challengeLifetime = min(max(5, challengeLifetimeSeconds), 300)
        self.operatorCapabilities = operatorCapabilities
    }

    public func counters() -> [String: Int] {
        [
            "sessions": sessions.count,
            "challenges": challenges.count,
            "minted": mintedCount,
            "refused": refusedCount,
            "revocationRefusals": revocationRefusals
        ]
    }

    // MARK: Mint — signed challenge

    /// Step 1: refuse unknown or revoked devices up front; hand the live one a
    /// one-shot nonce to sign.
    public func beginChallenge(publicKeyBase64URL: String) async throws -> PrincipalChallenge {
        do {
            guard !publicKeyBase64URL.isEmpty else {
                throw PrincipalRefusal.malformedRequest("publicKeyBase64URL")
            }
            guard let device = await deviceProvider(publicKeyBase64URL) else {
                throw PrincipalRefusal.unknownDevice(publicKeyBase64URL)
            }
            guard !device.revoked else {
                revocationRefusals += 1
                throw PrincipalRefusal.deviceRevoked(device.deviceID)
            }
            let now = clock()
            challenges = challenges.filter { $0.value.expiresAt > now }
            guard challenges.count < Self.sessionCapacity else {
                throw PrincipalRefusal.sessionCapacityReached
            }
            let challenge = PrincipalChallenge(
                id: "challenge-" + MeshCrypto.randomToken(12),
                nonce: MeshCrypto.randomToken(24),
                publicKeyBase64URL: publicKeyBase64URL,
                expiresAt: now.addingTimeInterval(challengeLifetime)
            )
            challenges[challenge.id] = StoredChallenge(
                publicKeyBase64URL: publicKeyBase64URL,
                nonce: challenge.nonce,
                expiresAt: challenge.expiresAt
            )
            return challenge
        } catch {
            refusedCount += 1
            throw error
        }
    }

    /// Step 2: verify the Ed25519 proof over the stored challenge, re-ask the
    /// device provider, and filter the requested capabilities through the
    /// device's admission — a caller can narrow, never widen.
    public func mint(
        publicKeyBase64URL: String,
        challenge: PrincipalChallenge,
        signatureBase64URL: String,
        capabilities: Set<String>
    ) async throws -> VerifiedPrincipalSession {
        do {
            guard let stored = challenges.removeValue(forKey: challenge.id) else {
                throw PrincipalRefusal.challengeUnknown(challenge.id)
            }
            let now = clock()
            guard now < stored.expiresAt else {
                throw PrincipalRefusal.challengeExpired
            }
            guard stored.publicKeyBase64URL == publicKeyBase64URL,
                  stored.nonce == challenge.nonce,
                  challenge.publicKeyBase64URL == publicKeyBase64URL else {
                throw PrincipalRefusal.invalidProof
            }
            let body = PrincipalChallenge.body(
                id: challenge.id,
                nonce: stored.nonce,
                publicKeyBase64URL: publicKeyBase64URL
            )
            guard MeshCrypto.verify(
                body: body,
                signatureBase64URL: signatureBase64URL,
                publicKeyBase64URL: publicKeyBase64URL
            ) else {
                throw PrincipalRefusal.invalidProof
            }
            guard let device = await deviceProvider(publicKeyBase64URL),
                  device.publicKeyBase64URL == publicKeyBase64URL else {
                throw PrincipalRefusal.unknownDevice(publicKeyBase64URL)
            }
            guard !device.revoked else {
                revocationRefusals += 1
                throw PrincipalRefusal.deviceRevoked(device.deviceID)
            }
            for capability in capabilities where !device.admittedCapabilities.contains(capability) {
                throw PrincipalRefusal.capabilityNotGranted(capability)
            }
            let session = try makeSession(
                deviceID: device.deviceID,
                publicKeyBase64URL: publicKeyBase64URL,
                capabilities: capabilities,
                assurance: .signedChallenge,
                now: now
            )
            mintedCount += 1
            return session
        } catch {
            refusedCount += 1
            throw error
        }
    }

    // MARK: Mint — phone channel

    /// For a command the pairing bridge already admitted. The bridge proves the
    /// contact identity on the wire; the registry still re-checks the live
    /// pairing state and *derives* the capability set — there is no parameter
    /// to propose one.
    public func mintChannelSession(publicKeyBase64URL: String) async throws -> VerifiedPrincipalSession {
        do {
            guard !publicKeyBase64URL.isEmpty else {
                throw PrincipalRefusal.malformedRequest("publicKeyBase64URL")
            }
            guard let device = await deviceProvider(publicKeyBase64URL) else {
                throw PrincipalRefusal.unknownDevice(publicKeyBase64URL)
            }
            guard !device.revoked else {
                revocationRefusals += 1
                throw PrincipalRefusal.deviceRevoked(device.deviceID)
            }
            let session = try makeSession(
                deviceID: device.deviceID,
                publicKeyBase64URL: publicKeyBase64URL,
                capabilities: device.admittedCapabilities,
                assurance: .phoneChannel,
                now: clock()
            )
            mintedCount += 1
            return session
        } catch {
            refusedCount += 1
            throw error
        }
    }

    // MARK: Mint — operator loopback

    /// The console path. Enabled only by construction (`operatorCapabilities`);
    /// the requested set is filtered through that ceiling.
    public func mintOperatorSession(capabilities: Set<String>) throws -> VerifiedPrincipalSession {
        guard let ceiling = operatorCapabilities else {
            refusedCount += 1
            throw PrincipalRefusal.operatorSessionsDisabled
        }
        for capability in capabilities where !ceiling.contains(capability) {
            refusedCount += 1
            throw PrincipalRefusal.capabilityNotGranted(capability)
        }
        do {
            let now = clock()
            let session = try makeSession(
                deviceID: "operator-console",
                publicKeyBase64URL: nil,
                capabilities: capabilities,
                assurance: .operatorLoopback,
                now: now,
                fingerprint: "operator:loopback"
            )
            mintedCount += 1
            return session
        } catch {
            refusedCount += 1
            throw error
        }
    }

    // MARK: Validate

    /// The live gate. Order: session → expiry → capability → device provider.
    /// A provider that no longer admits the device drops the session, so a
    /// persisted revocation takes effect at the next hop, not at expiry.
    @discardableResult
    public func validate(
        sessionID: String,
        capability: String? = nil
    ) async throws -> VerifiedExecutionPrincipal {
        guard let stored = sessions[sessionID] else {
            throw PrincipalRefusal.sessionUnknown(sessionID)
        }
        let now = clock()
        guard now < stored.principal.expiresAt else {
            sessions.removeValue(forKey: sessionID)
            throw PrincipalRefusal.sessionExpired
        }
        if let capability, !stored.principal.allows(capability) {
            throw PrincipalRefusal.capabilityNotGranted(capability)
        }
        if let key = stored.publicKeyBase64URL {
            guard let device = await deviceProvider(key) else {
                sessions.removeValue(forKey: sessionID)
                revocationRefusals += 1
                throw PrincipalRefusal.unknownDevice(stored.principal.deviceID)
            }
            guard !device.revoked, device.deviceID == stored.principal.deviceID else {
                sessions.removeValue(forKey: sessionID)
                revocationRefusals += 1
                throw PrincipalRefusal.deviceRevoked(stored.principal.deviceID)
            }
        }
        return stored.principal
    }

    public func invalidate(sessionID: String) {
        sessions.removeValue(forKey: sessionID)
    }

    public func invalidateDevice(publicKeyBase64URL: String) {
        sessions = sessions.filter { $0.value.publicKeyBase64URL != publicKeyBase64URL }
    }

    public func sessionCount() -> Int { sessions.count }

    // MARK: Internals

    private func makeSession(
        deviceID: String,
        publicKeyBase64URL: String?,
        capabilities: Set<String>,
        assurance: PrincipalAssurance,
        now: Date,
        fingerprint: String? = nil
    ) throws -> VerifiedPrincipalSession {
        sessions = sessions.filter { $0.value.principal.expiresAt > now }
        guard sessions.count < Self.sessionCapacity else {
            throw PrincipalRefusal.sessionCapacityReached
        }
        guard !deviceID.isEmpty else {
            throw PrincipalRefusal.malformedRequest("deviceID")
        }
        let principal = VerifiedExecutionPrincipal(
            sessionID: "principal-" + MeshCrypto.randomToken(18),
            deviceID: deviceID,
            publicKeyFingerprint: fingerprint
                ?? publicKeyBase64URL.map(MeshCrypto.fingerprint(publicKeyBase64URL:))
                ?? "unknown",
            pairingStatus: .paired,
            assurance: assurance,
            authenticatedAt: now,
            expiresAt: now.addingTimeInterval(sessionTTL),
            allowedCapabilities: capabilities
        )
        sessions[principal.sessionID] = StoredSession(
            principal: principal,
            publicKeyBase64URL: publicKeyBase64URL
        )
        return VerifiedPrincipalSession(principal: principal, registry: self)
    }
}
