import Foundation

/// The seven distinctions every structured error must express (upprompt1207.md
/// P1-04). One flat enum, so callers can switch exhaustively and map an error to
/// a decision without parsing message strings.
public enum NodeErrorCategory: String, Codable, Sendable, CaseIterable {
    case retryable
    case nonRetryable
    case userInput
    case permission
    case securityViolation
    case resourceExhausted
    case externalDependency
}

/// An error that states its own category instead of leaving callers to guess
/// from a description. Retry safety defaults to "only `.retryable`": an error
/// merely caused by an unavailable dependency does not tell us whether the
/// operation is idempotent, so the caller has to decide that with the retry
/// policy in hand instead of being nudged into a blind retry.
public protocol NodeStructuredError: Error {
    var category: NodeErrorCategory { get }
}

public extension NodeStructuredError {
    var isRetryable: Bool { category == .retryable }
}

public extension Error {
    /// The category when the error adopts the taxonomy, `nil` otherwise.
    var nodeErrorCategory: NodeErrorCategory? {
        (self as? NodeStructuredError)?.category
    }
}

// MARK: - Canonical error types

public enum AuthenticationError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case missingCredential
    case invalidCredential
    case expired
    case throttled(retryAfterSeconds: Int)

    public var category: NodeErrorCategory {
        switch self {
        case .missingCredential, .invalidCredential, .expired: return .permission
        case .throttled: return .retryable
        }
    }

    public var description: String {
        switch self {
        case .missingCredential: return "authentication: no credential presented"
        case .invalidCredential: return "authentication: credential not recognised"
        case .expired: return "authentication: credential expired"
        case let .throttled(seconds): return "authentication: throttled for \(seconds)s"
        }
    }
}

public enum AuthorizationError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case notAuthorized(scope: String)
    case engineNotAllowed(engine: String, leaseID: String)
    case leaseExpired
    case leaseRevoked
    case leaseFrozen
    case replayDetected(commandId: String)

    public var category: NodeErrorCategory {
        switch self {
        case .notAuthorized, .engineNotAllowed, .leaseExpired, .leaseRevoked, .leaseFrozen:
            return .permission
        case .replayDetected:
            return .securityViolation
        }
    }

    public var description: String {
        switch self {
        case let .notAuthorized(scope): return "authorization: not authorised for \(scope)"
        case let .engineNotAllowed(engine, leaseID): return "authorization: engine \(engine) is not in lease \(leaseID)'s allow-list"
        case .leaseExpired: return "authorization: lease expired"
        case .leaseRevoked: return "authorization: lease revoked"
        case .leaseFrozen: return "authorization: lease frozen"
        case let .replayDetected(id): return "authorization: replayed command \(id)"
        }
    }
}

public enum PersistenceError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case directoryCreationFailed(String)
    case permissionFailed(String)
    case unsafePath(String)
    case readFailed(String)
    case writeFailed(String)
    case corrupted(String)
    case incompatibleSchema(found: Int, supported: Int)
    case encodingFailed(String)
    /// The target document refuses writes by design (a newer schema, or bytes
    /// that could not be quarantined). Retrying will not help; a retryable
    /// write error would invite a loop that can never succeed.
    case readOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .directoryCreationFailed, .readFailed, .writeFailed: return .retryable
        case .permissionFailed, .unsafePath: return .securityViolation
        case .corrupted, .incompatibleSchema, .encodingFailed, .readOnly: return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case let .directoryCreationFailed(detail): return "persistence: directory creation failed: \(detail)"
        case let .permissionFailed(detail): return "persistence: permission change failed: \(detail)"
        case let .unsafePath(detail): return "persistence: unsafe path refused: \(detail)"
        case let .readFailed(detail): return "persistence: read failed: \(detail)"
        case let .writeFailed(detail): return "persistence: write failed: \(detail)"
        case let .corrupted(detail): return "persistence: data corrupted: \(detail)"
        case let .incompatibleSchema(found, supported): return "persistence: schema v\(found) > supported v\(supported)"
        case let .encodingFailed(detail): return "persistence: encoding failed: \(detail)"
        case let .readOnly(detail): return "persistence: document is read-only: \(detail)"
        }
    }
}

public enum LeaseError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case unknownToken
    case expired(Date)
    case revoked(Date)
    case frozen(Date)
    case notAllowed(engine: String, leaseID: String)
    case invalidRequest(String)
    case persistenceFailed(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unknownToken, .expired, .revoked, .frozen, .notAllowed: return .permission
        case .invalidRequest: return .userInput
        case .persistenceFailed: return .securityViolation
        }
    }

    public var description: String {
        switch self {
        case .unknownToken: return "lease: token not recognised"
        case let .expired(at): return "lease: expired at \(Int(at.timeIntervalSince1970))"
        case let .revoked(at): return "lease: revoked at \(Int(at.timeIntervalSince1970))"
        case let .frozen(at): return "lease: frozen at \(Int(at.timeIntervalSince1970))"
        case let .notAllowed(engine, leaseID): return "lease: engine \(engine) not in lease \(leaseID)'s allow-list"
        case let .invalidRequest(detail): return "lease: invalid request: \(detail)"
        case let .persistenceFailed(detail): return "lease: ledger could not be persisted: \(detail)"
        }
    }
}

public enum SandboxError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case invalidTaskID
    case invalidKeyMaterial(String)
    case memoryCeilingExceeded(requiredBytes: Int64, availableBytes: Int64)
    case directoryCreationFailed(String)
    case unknownTask
    case sealFailed(String)
    case keyZeroized

    public var category: NodeErrorCategory {
        switch self {
        case .invalidTaskID: return .userInput
        case .invalidKeyMaterial, .keyZeroized: return .securityViolation
        case .memoryCeilingExceeded: return .resourceExhausted
        case .directoryCreationFailed: return .retryable
        case .unknownTask, .sealFailed: return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case .invalidTaskID: return "sandbox: unsafe task id"
        case let .invalidKeyMaterial(detail): return "sandbox: invalid key material: \(detail)"
        case let .memoryCeilingExceeded(required, available): return "sandbox: memory ceiling \(required) > available \(available)"
        case let .directoryCreationFailed(detail): return "sandbox: directory creation failed: \(detail)"
        case .unknownTask: return "sandbox: no sandbox open for this task"
        case let .sealFailed(detail): return "sandbox: sealing the output failed: \(detail)"
        case .keyZeroized: return "sandbox: ephemeral key already zeroized"
        }
    }
}

public enum EngineError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case notFound(String)
    case disabled(String)
    case invalidInput(String)
    case executionFailed(String)
    case crashed(String)
    case timedOut(seconds: Double)
    case cancelled
    /// The loopback model or a local tool the engine needs never answered.
    case dependencyUnavailable(String)
    /// The admission gate refused the job; retrying without freeing memory cannot help.
    case resourceExhausted(String)
    /// The sender key is not on the paired-device whitelist.
    case senderNotWhitelisted

    public var category: NodeErrorCategory {
        switch self {
        case .notFound, .invalidInput: return .userInput
        case .disabled, .senderNotWhitelisted: return .permission
        case .timedOut: return .retryable
        case .dependencyUnavailable: return .externalDependency
        case .resourceExhausted: return .resourceExhausted
        case .executionFailed, .crashed, .cancelled: return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case let .notFound(engine): return "engine: \(engine) not found"
        case let .disabled(engine): return "engine: \(engine) disabled"
        case let .invalidInput(detail): return "engine: invalid input: \(detail)"
        case let .executionFailed(detail): return "engine: execution failed: \(detail)"
        case let .crashed(detail): return "engine: crashed: \(detail)"
        case let .timedOut(seconds): return "engine: timed out after \(seconds)s"
        case .cancelled: return "engine: cancelled"
        case let .dependencyUnavailable(detail): return "engine: dependency unavailable: \(detail)"
        case let .resourceExhausted(detail): return "engine: resource exhausted: \(detail)"
        case .senderNotWhitelisted: return "engine: sender key is not on the paired-device whitelist"
        }
    }
}

public enum NetworkError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case offline
    case unreachable(host: String)
    case timedOut(seconds: Double)
    case tlsFailed(String)
    case httpStatus(code: Int)
    case malformedResponse(String)

    public var category: NodeErrorCategory {
        switch self {
        case .offline, .unreachable, .timedOut, .httpStatus, .malformedResponse:
            return .externalDependency
        case .tlsFailed:
            return .securityViolation
        }
    }

    public var description: String {
        switch self {
        case .offline: return "network: offline"
        case let .unreachable(host): return "network: \(host) unreachable"
        case let .timedOut(seconds): return "network: timed out after \(seconds)s"
        case let .tlsFailed(detail): return "network: TLS verification failed: \(detail)"
        case let .httpStatus(code): return "network: HTTP \(code)"
        case let .malformedResponse(detail): return "network: malformed response: \(detail)"
        }
    }
}

public enum SchedulerError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case rejected(reason: String)
    case emptyJobID
    case duplicateJob(id: String)
    case unknownJob(id: String)
    case shuttingDown
    case approvalRequired(id: String)
    case costBudgetExceeded(required: Int, maximum: Int)
    case concurrencyLimitReached(maximum: Int)

    public var category: NodeErrorCategory {
        switch self {
        case .rejected, .emptyJobID, .duplicateJob, .unknownJob: return .userInput
        case .shuttingDown: return .nonRetryable
        case .approvalRequired: return .permission
        case .costBudgetExceeded, .concurrencyLimitReached: return .resourceExhausted
        }
    }

    public var description: String {
        switch self {
        case let .rejected(reason): return "scheduler: rejected (\(reason))"
        case .emptyJobID: return "scheduler: job id must not be empty"
        case let .duplicateJob(id): return "scheduler: duplicate job id \(id)"
        case let .unknownJob(id): return "scheduler: unknown job \(id)"
        case .shuttingDown: return "scheduler: shutting down"
        case let .approvalRequired(id): return "scheduler: job \(id) needs approval"
        case let .costBudgetExceeded(required, maximum): return "scheduler: cost \(required) exceeds budget \(maximum)"
        case let .concurrencyLimitReached(maximum): return "scheduler: concurrency limit \(maximum) reached"
        }
    }
}

public enum ApprovalError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case unknownProposal(id: String)
    case alreadyConsumed(id: String)
    case expired(id: String)
    case rejected(id: String)
    case mismatch(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unknownProposal: return .userInput
        case .alreadyConsumed, .mismatch: return .securityViolation
        case .expired: return .nonRetryable
        case .rejected: return .permission
        }
    }

    public var description: String {
        switch self {
        case let .unknownProposal(id): return "approval: unknown proposal \(id)"
        case let .alreadyConsumed(id): return "approval: proposal \(id) already consumed"
        case let .expired(id): return "approval: proposal \(id) expired"
        case let .rejected(id): return "approval: proposal \(id) rejected"
        case let .mismatch(detail): return "approval: receipt mismatch: \(detail)"
        }
    }
}

public enum ConfigurationError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case missingKey(String)
    case invalidValue(key: String, detail: String)
    case unsupportedVersion(found: Int, supported: Int)
    case notWritable(String)
    case corrupted(String)

    public var category: NodeErrorCategory {
        switch self {
        case .missingKey, .invalidValue: return .userInput
        case .unsupportedVersion, .corrupted: return .nonRetryable
        case .notWritable: return .permission
        }
    }

    public var description: String {
        switch self {
        case let .missingKey(key): return "configuration: missing key \(key)"
        case let .invalidValue(key, detail): return "configuration: invalid value for \(key): \(detail)"
        case let .unsupportedVersion(found, supported): return "configuration: version \(found) > supported \(supported)"
        case let .notWritable(detail): return "configuration: not writable: \(detail)"
        case let .corrupted(detail): return "configuration: corrupted: \(detail)"
        }
    }
}

// MARK: - Adoption by the existing security-critical stores
//
// The stores below keep their long-standing case names and behaviour; each
// extension only classifies them. A persistence failure on a revocation path is
// `.securityViolation`, not `.retryable`: the security control could not be
// enforced, so the caller must treat the operation as refused and never
// auto-retry it.

extension AgentLeaseError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .unknownToken, .expired, .revoked, .frozen, .engineNotAllowed,
             .remoteScopeRequired, .remoteScopeMismatch, .toolNotAllowed, .notYetValid:
            return .permission
        case .invalidRequest: return .userInput
        case .persistenceFailed: return .securityViolation
        }
    }
}

extension AgentLeasePersistenceError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .directoryCreationFailed, .writeFailed: return .retryable
        case .permissionFailed, .unsafePath: return .securityViolation
        case .readFailed: return .retryable
        case .corrupted, .incompatibleSchema, .encodingFailed: return .nonRetryable
        }
    }
}

extension PairingDeviceLedgerError: NodeStructuredError {
    var category: NodeErrorCategory {
        switch self {
        case .directoryCreationFailed, .writeFailed, .readFailed: return .retryable
        case .permissionFailed, .unsafePath: return .securityViolation
        case .corrupted, .incompatibleSchema, .encodingFailed: return .nonRetryable
        }
    }
}

extension RequestAuditError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .io: return .retryable
        case .unsafePath: return .securityViolation
        }
    }
}

extension AgentApprovalStoreError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .unsafePath: return .securityViolation
        }
    }
}

extension HardenedSandboxError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .invalidTaskID: return .userInput
        case .invalidKeyMaterial, .keyZeroized: return .securityViolation
        case .memoryCeilingExceeded: return .resourceExhausted
        case .directoryCreationFailed: return .retryable
        case .unknownTask, .sealFailed: return .nonRetryable
        }
    }
}

// MARK: - Adoption by the remaining module surfaces
//
// Same discipline as above: case names and behaviour are untouched, the
// extension only states what kind of failure each case is. Every switch is
// exhaustive, so a case added without a category fails to compile instead of
// silently falling back to "unknown". The engine-owned enums classify at their
// declaration sites (`TenBusinessEngines+<Engine>.swift`); the ones below live
// with their module and are classified here, except the two private Discover
// enums, which conform inside their own file.

extension AssistantGateError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest, .unknownProposal, .notPending: return .userInput
        case .queueFull: return .resourceExhausted
        case .notApproved, .rejected: return .permission
        case .expired: return .nonRetryable
        case .receiptInvalid, .bindingMismatch, .alreadyExecuted: return .securityViolation
        }
    }
}

extension OneShotApprovalError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest, .unknownRequest, .notPending: return .userInput
        case .queueFull: return .resourceExhausted
        case .notApproved, .denied: return .permission
        case .expired: return .nonRetryable
        case .receiptInvalid, .bindingMismatch, .alreadyUsed: return .securityViolation
        }
    }
}

extension ScheduleNegotiationError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .invalidFrame, .invalidRequest, .unknownNegotiation, .staleRound: return .userInput
        case .disabled, .writeRefused: return .permission
        case .queueFull: return .resourceExhausted
        case .noConsensus, .sessionClosed, .approvalMintFailed: return .nonRetryable
        }
    }
}

extension ComputeError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .invalidTaskID: return .userInput
        case .unsafeFileName, .pathOutsideWorkspace, .symlinkRefused: return .securityViolation
        case .permissionDenied, .tokenInvalid, .tokenExpired, .tokenRevoked, .automationWriteRefused,
             .localModelDisabled: return .permission
        case .fileLimitExceeded, .workspaceLimitExceeded, .fileTooLarge: return .resourceExhausted
        case .writeFailed, .readFailed: return .retryable
        case .workerUnavailable, .automationToolMissing: return .externalDependency
        case .runtimeFailure, .cancelled: return .nonRetryable
        }
    }
}

extension VoiceTranscriptionError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .unavailable: return .externalDependency
        case .refused: return .permission
        case .timedOut: return .retryable
        case .empty: return .userInput
        }
    }
}

extension MailTransportError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .refused, .protocolError, .timedOut, .closed: return .externalDependency
        case .authFailed: return .permission
        }
    }
}

extension InklingTransportError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .badURL: return .nonRetryable
        case .notHTTP: return .externalDependency
        }
    }
}

extension InklingAdapterError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .httpStatus, .badResponse, .noRuntime, .noModel: return .externalDependency
        }
    }
}

extension InklingMediaRefusal: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .disabled, .noDirectories: return .permission
        case .emptyPath, .notFound, .isDirectory, .notMedia: return .userInput
        case .pathTraversal, .sensitivePath, .outsideSandbox: return .securityViolation
        case .tooLarge: return .resourceExhausted
        case .unreadable: return .retryable
        case .pdfRasterFailed: return .externalDependency
        }
    }
}

extension SBSigning.OfferMintFailure: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .body, .signing: return .nonRetryable
        case .selfCheck: return .securityViolation
        }
    }
}

extension ENGNet.NetError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .unsupportedScheme: return .userInput
        case .server, .transport: return .externalDependency
        case .tooLarge: return .resourceExhausted
        }
    }
}

extension GodsEyeRuntimeError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .notExecutable, .launchFailed: return .externalDependency
        }
    }
}

extension CalDavError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .insecureTransport: return .securityViolation
        case .unusableCredential, .emptyCalendar: return .userInput
        case .httpStatus, .unexpectedContentType, .malformedDocument: return .externalDependency
        case .responseTooLarge, .tooManyResults: return .resourceExhausted
        }
    }
}

extension EdgeBoundaryError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .missingHost, .unsupportedScheme, .portOutOfRange, .defaultPortUnknown: return .userInput
        case .credentialsInURL, .nonCanonicalHost: return .securityViolation
        case .hostOutsideMdns, .publicAddress, .loopbackOnly: return .permission
        }
    }
}

extension ExternalIMAdapterError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .api, .malformed, .http: return .externalDependency
        case .missingSecret, .refused: return .permission
        }
    }
}

extension ExternalIMAES.Failure: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .invalidKey: return .userInput
        case .invalidCiphertext, .wrongCorpID: return .securityViolation
        case .cryptFailed: return .nonRetryable
        case .malformedPayload: return .externalDependency
        }
    }
}

extension ExternalIMPolicyError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .notOfficialHost: return .permission
        case .invalidURL, .invalidConversation, .invalidText: return .userInput
        }
    }
}

extension ExternalIMHTTPError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .timedOut, .connectFailed, .httpStatus, .transport: return .externalDependency
        case .responseTooLarge: return .resourceExhausted
        }
    }
}

extension HubLinkError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .notConnected, .alreadyConnected: return .nonRetryable
        case .connectFailed, .writeFailed, .readFailed, .timedOut, .peerClosed: return .externalDependency
        case .invalidTarget: return .userInput
        }
    }
}

extension MCPRpcError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .malformed, .invalidResponse, .server: return .externalDependency
        case .mismatchedIdentifier: return .securityViolation
        }
    }
}

extension MQTTCodecError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        // Caller-supplied arguments (encoder-side checks).
        case .invalidQoS, .emptyTopic, .topicTooLong, .packetIdMissing: return .userInput
        // Bytes offered by the peer that are not a legal MQTT frame.
        case .truncated, .malformedRemainingLength, .remainingLengthTooLong, .unsupportedProtocolLevel,
             .reservedFlagSet, .reservedPacketType, .serverInitiatedPacket, .malformedBody:
            return .externalDependency
        }
    }
}

extension HomeAssistantError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .missingToken, .rejectedCredential: return .permission
        case .unreachable, .status, .unexpectedBody: return .externalDependency
        case .responseTooLarge: return .resourceExhausted
        case .invalidEntity: return .userInput
        }
    }
}

extension NodeFailure: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .permissionDenied, .unpairedSender, .engineDisabled: return .permission
        case .invalidPayload: return .userInput
        case .storageFull: return .resourceExhausted
        case .timedOut: return .retryable
        case .missingBinary, .networkUnavailable: return .externalDependency
        case .subprocessFailed, .lockedUntil: return .nonRetryable
        case .cryptoFailure: return .securityViolation
        }
    }
}

extension ModelPullError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .badEndpoint: return .securityViolation
        case .notHTTP, .http, .refused: return .externalDependency
        }
    }
}

extension OpaquePairingError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .payloadRequired, .payloadShape, .payloadScheme, .payloadTooLong, .nonceLength,
             .linkPrefix, .codeShape, .codeLength, .envelopeTooShort, .payloadNotUTF8: return .userInput
        case .entropyUnavailable: return .resourceExhausted
        case .tampered: return .securityViolation
        }
    }
}

extension WorkspaceError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case let .refusal(refusal, _):
            switch refusal {
            case .bridgeDisabled, .readDisabled, .writeDisabled, .noDirectories: return .permission
            case .emptyPath, .notFound, .isDirectory, .notText, .sourceMissing, .targetExists: return .userInput
            case .pathTraversal, .sensitivePath, .outsideSandbox: return .securityViolation
            case .tooLarge: return .resourceExhausted
            }
        }
    }
}

extension UpdateURLPolicy.Failure: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .credentialsInURL: return .securityViolation
        case .hostNotPinned: return .permission
        case .missingURL, .unsupportedScheme, .missingHost, .nonDefaultPort: return .userInput
        }
    }
}

extension UpdateTransportError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .notHTTPS: return .securityViolation
        case .hostNotPinned: return .permission
        case .httpStatus, .malformedResponse: return .externalDependency
        case .tooManyBytes: return .resourceExhausted
        }
    }
}

extension WEBConsoleError: NodeStructuredError {
    public var category: NodeErrorCategory {
        switch self {
        case .unauthorized, .leaseRefused, .agentRefused, .meshRefused, .papRefused, .csrfRefused: return .permission
        case .rateLimited, .listenerFailed: return .retryable
        case .foreignAuthority, .addressNotLoopback, .websocketUnsupported: return .securityViolation
        case .notFound, .portOutOfRange, .missingContentLength, .malformedHeaders, .unsupportedEncoding,
             .targetTooLong, .emptyBody, .undecodableBody, .unsupportedMethod, .noPairingOffer,
             .unknownEngine, .badEngine, .configurationRefused, .meshInvalid, .papInvalid: return .userInput
        case .payloadTooLarge, .oversizedHead, .agentConflict: return .resourceExhausted
        case .notListening, .alreadyListening, .writerClosed: return .nonRetryable
        case .sendFailed, .connectionClosed, .agentFailed, .agentUnavailable, .meshUnavailable,
             .papUnavailable, .onboardingUnavailable: return .externalDependency
        case .channels(let failure): return failure.category
        }
    }
}
