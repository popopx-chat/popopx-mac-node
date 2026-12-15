//
//  MacNodeModels.swift
//  PopopxMacNode — shared model layer.
//
//  This file is the frozen contract between every module of POPOPX Mac Node:
//  the hardware probe, the SMP signalling bridge, the ten business engines,
//  the loopback web console and the menu-bar host. Types, wire constants and
//  actor protocols declared here are the only surface modules are allowed to
//  share; anything private stays inside its own file.
//
//  Privacy red line: no absolute developer paths anywhere. Every writable
//  location is derived from the running user's Application Support directory.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif

// MARK: - Node constants

/// Wire-level and product-level constants shared by the bridge, the engines and
/// the web console. Changing a value here changes the protocol — treat these as
/// versioned on-disk/on-wire identifiers.
public enum NodeWire {
    /// Marker prefix of every command the iOS "Discover" service account sends.
    ///
    /// The iOS side already defines the outer marker `::popopx_sys::` and splits
    /// the text after it on the **first** `::` into a kind plus an opaque payload
    /// (`PopopxSysMarker` / `PopopxCommerceSignalKind`, apps/ios/Shared/Features/
    /// BadgeCredits/PopopxBadgeCreditsModels.swift:1136-1159). `NODE_CMD` is the
    /// kind this product adds, and the three segments below it are ours — which is
    /// why the payload may itself contain `::` and must be re-joined, not split.
    public static let commandPrefix = "::popopx_sys::NODE_CMD::"

    /// `::popopx_sys::NODE_CMD::{serviceId}::{action}::{payload}`
    /// Number of `::`-separated segments after the marker prefix.
    public static let commandSegmentCount = 3

    /// Reserved action that cancels the sender's own in-flight runs on one
    /// engine service. The phone never learns a node-minted execution id, so
    /// it names the service it started; the node answers this before dispatch,
    /// and it is not an engine capability — a cancel is never business work.
    public static let cancelExecutionAction = "cancel_execution"

    /// Outer silent-signal marker understood by the iOS client.
    public static let signalMarker = "::popopx_sys::"

    /// The iOS parser rejects any payload longer than this
    /// (`PopopxCommerceLimits.maximumSignalPayloadCharacters`), so a result card
    /// that exceeds it must be shortened or carried as an artifact file instead.
    public static let maxSignalPayloadCharacters = 1_024

    /// Prefix of a pairing code rendered as a QR payload.
    public static let pairingCodePrefix = "PPXNODE1"

    /// Loopback console port.
    public static let consolePort: UInt16 = 18920

    /// Local chat-daemon WebSocket control port. The daemon has **no** default:
    /// it only listens when `--chat-server-port` is passed, and it binds
    /// `127.0.0.1` with plain `ws://` and no authentication. 5225 is the value the
    /// client libraries use, so we pass it explicitly.
    public static let popopxControlPort: UInt16 = 5225

    /// Flag that turns the daemon into a WebSocket server (`short 'p'`).
    public static let chatServerPortFlag = "--chat-server-port"

    /// The only daemon this node drives is our fork's `popopx-chat`. An upstream
    /// build is never probed: it speaks a different wire, so resolving it would
    /// turn a visible "missing dependency" into an unexplainable handshake failure.
    public static let chatDaemonCandidates: [String] = ["popopx-chat"]

    /// Connection-request scheme actually emitted by the fork
    /// (`ServiceScheme.hs:23` — `SSPopopx -> "popopx:"`).
    public static let invitationScheme = "popopx:/"

    /// Web host that `popopx:/` links are rewritten to, and back.
    public static let invitationShareHost = "https://popopx.chat/"

    /// Invitation links become one space-separated command-line argument, so the
    /// client caps their length and forbids shell-sensitive characters.
    public static let maxInvitationLinkCharacters = 2_048
    public static let forbiddenLinkCharacters: [Character] = ["\"", "'", "`", "\\", "$", " "]

    /// Local Ollama HTTP port.
    public static let ollamaPort: UInt16 = 11434

    /// Host the console binds. Never anything but loopback.
    public static let consoleHost = "127.0.0.1"

    /// Header carrying the per-launch console token.
    public static let consoleTokenHeader = "X-PPX-Token"

    /// Query item carrying the per-launch console token.
    public static let consoleTokenQuery = "t"

    /// Deterministic lock triggers that bypass every model.
    public static let lockTriggers: [String] = ["🔒", "LOCK_ALL", "lock_all"]

    /// Default lifetime of a one-time pairing offer.
    public static let pairingOfferLifetime: TimeInterval = 15 * 60

    /// How long a privacy-bridge proposal stays approvable. Same 15 minutes as a
    /// pairing offer, and for the same reason: long enough to answer from a phone,
    /// short enough that an unanswered proposal is not a standing permission.
    public static let proposalLifetime: TimeInterval = 15 * 60

    /// Minimum wall time between two console heartbeat events.
    public static let heartbeatInterval: TimeInterval = 20

    /// Services this node will run: the ten engines, plus the two privacy-bridge
    /// namespaces and the two control namespaces this release adds. None of them
    /// is an `EngineKind` case — that enum is the subscription catalogue, it drives
    /// the engine grid, the pull ladder and the generated `service-table.json` — but
    /// a confirmation card has to be replayable through this parser, so the grammar
    /// accepts both.
    public static func isKnownService(_ serviceId: String) -> Bool {
        EngineKind(rawValue: serviceId) != nil
            || PrivacyToolNamespace(rawValue: serviceId) != nil
            || serviceId == "updates"
            || serviceId == "discover"
            || serviceId == "assistant"
            || serviceId == TippingCommand.serviceID
    }

    /// The one and only parser for `::popopx_sys::NODE_CMD::{serviceId}::{action}::{payload}`.
    ///
    /// Exactly two separators are consumed, so a JSON payload that contains `::`
    /// survives intact — matching the iOS parser, which also splits on the first
    /// `::` only and treats everything after it as opaque. Returns nil (never a
    /// partially-filled command) for a foreign marker, a missing segment, an
    /// unknown service id, or a payload over the length the iOS side accepts.
    public static func parseCommand(
        _ text: String,
        senderPublicKey: String = "local-console",
        authenticated: Bool = false
    ) -> NodeCommand? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(commandPrefix) else { return nil }
        let body = String(trimmed.dropFirst(commandPrefix.count))
        let segments = body.components(separatedBy: "::")
        guard segments.count >= commandSegmentCount else { return nil }
        let serviceId = segments[0].trimmingCharacters(in: .whitespaces)
        let action = segments[1].trimmingCharacters(in: .whitespaces)
        let payload = segments[2...].joined(separator: "::")
        guard !serviceId.isEmpty, !action.isEmpty, !payload.isEmpty else { return nil }
        guard isKnownService(serviceId) else { return nil }
        // The 1024-char ceiling the iOS parser enforces covers everything after
        // `::popopx_sys::NODE_CMD::`, so the two leading segments are charged too.
        let used = serviceId.count + action.count + 2
        guard payload.count <= maxSignalPayloadCharacters - used else { return nil }
        return NodeCommand(
            serviceId: serviceId,
            action: action,
            payload: payload,
            senderPublicKey: senderPublicKey,
            authenticated: authenticated
        )
    }
}

/// Product identity strings surfaced in the console, the menu bar and `--version`.
public struct NodeVersion: Codable, Sendable, Equatable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let channel: String

    public init(major: Int, minor: Int, patch: Int, channel: String = "stable") {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.channel = channel
    }

    public static let current = NodeVersion(major: 1, minor: 1, patch: 0)

    /// Anything that must survive a restart but may legitimately change.
    public static let schemaRevision = 3

    public var semanticString: String { "\(major).\(minor).\(patch)" }
    public var description: String { "POPOPX Mac Node \(semanticString) (\(channel))" }
}

// MARK: - JSON value

/// A Codable, `Sendable`, hashable JSON tree. Engine payloads, SSE frames and
/// the console snapshot all traffic through this type so that no module ever
/// has to pass untyped `[String: Any]` across an actor boundary.
public enum JSONValue: Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

extension JSONValue: Equatable {}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Value is not representable as JSONValue"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension JSONValue: Hashable {
    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null: hasher.combine(0)
        case .bool(let value): hasher.combine(1); hasher.combine(value)
        case .int(let value): hasher.combine(2); hasher.combine(value)
        case .double(let value): hasher.combine(3); hasher.combine(value)
        case .string(let value): hasher.combine(4); hasher.combine(value)
        case .array(let value): hasher.combine(5); hasher.combine(value)
        case .object(let value):
            hasher.combine(6)
            for key in value.keys.sorted() { hasher.combine(key); hasher.combine(value[key]) }
        }
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

public extension JSONValue {
    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        if case .int(let value) = self { return value != 0 }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int(value)
        case .bool(let value): return value ? 1 : 0
        case .string(let value): return Int(value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        case .string(let value): return Double(value)
        default: return nil
        }
    }

    var stringValue: String? {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .bool(let value): return String(value)
        default: return nil
        }
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let value) = self { return value[key] }
        return nil
    }

    subscript(index: Int) -> JSONValue? {
        if case .array(let value) = self, value.indices.contains(index) { return value[index] }
        return nil
    }

    /// `true` for `.null` and for empty strings/containers.
    var isEmptyValue: Bool {
        switch self {
        case .null: return true
        case .string(let value): return value.isEmpty
        case .array(let value): return value.isEmpty
        case .object(let value): return value.isEmpty
        default: return false
        }
    }

    /// Compact one-line rendering used by log lines and the audit table.
    var debugSummary: String {
        switch self {
        case .null: return "null"
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .string(let value): return value.count > 96 ? String(value.prefix(93)) + "..." : value
        case .array(let value): return "[\(value.count)]"
        case .object(let value): return "{\(value.keys.sorted().prefix(6).joined(separator: ","))}"
        }
    }

    /// Best-effort conversion of a decoded JSON document into `JSONValue`.
    init(fromAny value: Any) {
        switch value {
        case is NSNull:
            self = .null
        case let value as Bool:
            self = .bool(value)
        case let value as Int:
            self = .int(value)
        case let value as NSNumber:
            self = CFGetTypeID(value) == CFBooleanGetTypeID()
                ? .bool(value.boolValue)
                : .double(value.doubleValue)
        case let value as Double:
            self = .double(value)
        case let value as String:
            self = .string(value)
        case let value as [Any]:
            self = .array(value.map(JSONValue.init(fromAny:)))
        case let value as [String: Any]:
            self = .object(value.mapValues(JSONValue.init(fromAny:)))
        default:
            self = .string(String(describing: value))
        }
    }

    /// Parses a JSON document, falling back to `.string(raw)` when the text is
    /// not JSON at all (iOS sends plain-text payloads for several actions).
    static func parse(_ text: String) -> JSONValue {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return .string(text) }
        return JSONValue(fromAny: object)
    }

    /// Serialises back to JSON text; `.string` values are re-emitted verbatim so
    /// that `parse`/`serialized` round-trips user text.
    func serialized(pretty: Bool = false) -> String {
        let encoder = NodeJSON.encoder(prettyPrinted: pretty)
        if let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) {
            return text
        }
        if case .string(let value) = self { return value }
        return "{}"
    }
}

// MARK: - JSON plumbing

public extension CodingUserInfoKey {
    /// Set on an encoder that feeds a *displayed* surface — the console snapshot, the
    /// rotate response — rather than the node's own store. Objects use it to add
    /// derived privacy fields (an opaque link, a mask) without those values ever
    /// being written to disk, where a fresh nonce would rewrite the file on every
    /// poll and put a second copy of a credential in the store.
    static let popopxDisplaysOpaqueLinks = CodingUserInfoKey(rawValue: "popopxDisplaysOpaqueLinks")!
}

/// One encoder/decoder configuration for the whole node so that file formats,
/// the REST console and the SMP wire never disagree about dates or key order.
public enum NodeJSON {
    public static func encoder(prettyPrinted: Bool = false, displayingOpaqueLinks: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = prettyPrinted
            ? [.prettyPrinted, .sortedKeys]
            : [.sortedKeys]
        if displayingOpaqueLinks {
            encoder.userInfo[.popopxDisplaysOpaqueLinks] = true
        }
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func encodeLine<T: Encodable>(_ value: T) -> Data? {
        try? encoder().encode(value)
    }

    public static func encodePretty<T: Encodable>(_ value: T) -> Data? {
        try? encoder(prettyPrinted: true).encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        try? decoder().decode(type, from: data)
    }
}

public extension Date {
    var ppxISO8601: String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: self)
    }

    var ppxClock: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: self)
    }

    static func ppxFromISO8601(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }
}

// MARK: - Errors

public enum NodeFailure: Error, LocalizedError, Equatable {
    case missingBinary(String)
    case permissionDenied(String)
    case invalidPayload(String)
    case unpairedSender(String)
    case engineDisabled(String)
    case storageFull(requiredBytes: Int64, availableBytes: Int64)
    case timedOut(String)
    case subprocessFailed(executable: String, exitCode: Int32, stderr: String)
    case networkUnavailable(String)
    case cryptoFailure(String)
    case lockedUntil(Date)

    public var errorDescription: String? {
        switch self {
        case .missingBinary(let name):
            return "Required binary is not installed: \(name)"
        case .permissionDenied(let target):
            return "The node does not have permission to touch: \(target)"
        case .invalidPayload(let detail):
            return "Malformed command payload: \(detail)"
        case .unpairedSender(let key):
            return "Refused a command from an unpaired device key: \(key.prefix(16))…"
        case .engineDisabled(let engine):
            return "Engine is switched off in the console: \(engine)"
        case .storageFull(let required, let available):
            return "Not enough free disk: need \(ByteCount(required).humanized), have \(ByteCount(available).humanized)"
        case .timedOut(let stage):
            return "Timed out during: \(stage)"
        case .subprocessFailed(let executable, let code, let stderr):
            return "\(executable) exited with \(code): \(stderr.prefix(240))"
        case .networkUnavailable(let host):
            return "Local service unreachable: \(host)"
        case .cryptoFailure(let detail):
            return "Cryptographic operation failed: \(detail)"
        case .lockedUntil(let date):
            return "Time-locked vault stays sealed until \(date.ppxISO8601)"
        }
    }
}

// MARK: - Byte counts

/// Human-readable byte counts used by the hardware dashboard and the installer
/// progress lines. Base-2 sizes, matching what macOS Finder reports.
public struct ByteCount: Codable, Sendable, Equatable, Comparable, ExpressibleByIntegerLiteral {
    public let bytes: Int64

    public init(bytes: Int64) { self.bytes = bytes }
    public init(_ bytes: Int64) { self.bytes = bytes }
    public init(integerLiteral value: Int64) { self.bytes = value }

    public var mebibytes: Double { Double(bytes) / 1_048_576 }
    public var gibibytes: Double { Double(bytes) / 1_073_741_824 }

    public var humanized: String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        guard bytes > 0 else { return "\(bytes) B" }
        var value = Double(bytes)
        var index = 0
        while value >= 1024 && index < units.count - 1 {
            value /= 1024
            index += 1
        }
        if index == 0 { return "\(bytes) B" }
        return String(format: "%.1f %@", value, units[index])
    }

    public var roundedGibibytes: Int { Int((gibibytes).rounded()) }

    public static func < (lhs: ByteCount, rhs: ByteCount) -> Bool { lhs.bytes < rhs.bytes }
}

// MARK: - Hardware model

/// Coarse capability ladder driven purely by unified-memory size, exactly as the
/// product brief specifies.
public enum ComputeTier: String, Codable, Sendable, CaseIterable {
    /// 96 GB and above — full-precision local video plus a large quantised LLM.
    case flagship
    /// 48–63 GB — quantised local video, quantised LLM.
    case high
    /// Below 48 GB — light inference only, heavy video routed to the mesh.
    case light

    public init(memoryGB: Int) {
        switch memoryGB {
        case 96...: self = .flagship
        case 48..<96: self = .high
        default: self = .light
        }
    }

    public var titleZh: String {
        switch self {
        case .flagship: return "满血本机档"
        case .high: return "量化本机档"
        case .light: return "轻量推理档"
        }
    }

    public var titleEn: String {
        switch self {
        case .flagship: return "Full-precision local"
        case .high: return "Quantised local"
        case .light: return "Light inference"
        }
    }

    /// The memory band this tier covers, for the console ladder table.
    public var memoryBand: String {
        switch self {
        case .flagship: return ">= 96 GB"
        case .high: return "48 - 95 GB"
        case .light: return "< 48 GB"
        }
    }
}

/// Everything the wizard shows on step 1.
public struct MacHardwareProfile: Codable, Sendable, Equatable {
    public var chipName: String
    public var modelIdentifier: String
    public var cpuArchitecture: String
    public var logicalCPUCount: Int
    public var physicalCPUCount: Int
    public var performanceCoreCount: Int
    public var efficiencyCoreCount: Int
    public var memoryTotal: ByteCount
    public var memoryGB: Int
    public var freeDisk: ByteCount
    public var totalDisk: ByteCount
    public var systemVolumeName: String
    public var operatingSystem: String
    public var kernelVersion: String
    public var serialMasked: String
    public var isAppleSilicon: Bool
    public var sampledAt: Date

    public init(
        chipName: String,
        modelIdentifier: String,
        cpuArchitecture: String,
        logicalCPUCount: Int,
        physicalCPUCount: Int,
        performanceCoreCount: Int,
        efficiencyCoreCount: Int,
        memoryTotal: ByteCount,
        freeDisk: ByteCount,
        totalDisk: ByteCount,
        systemVolumeName: String,
        operatingSystem: String,
        kernelVersion: String,
        serialMasked: String,
        sampledAt: Date = Date()
    ) {
        self.chipName = chipName
        self.modelIdentifier = modelIdentifier
        self.cpuArchitecture = cpuArchitecture
        self.logicalCPUCount = logicalCPUCount
        self.physicalCPUCount = physicalCPUCount
        self.performanceCoreCount = performanceCoreCount
        self.efficiencyCoreCount = efficiencyCoreCount
        self.memoryTotal = memoryTotal
        self.memoryGB = memoryTotal.roundedGibibytes
        self.freeDisk = freeDisk
        self.totalDisk = totalDisk
        self.systemVolumeName = systemVolumeName
        self.operatingSystem = operatingSystem
        self.kernelVersion = kernelVersion
        self.serialMasked = serialMasked
        self.isAppleSilicon = cpuArchitecture.contains("arm") || chipName.hasPrefix("Apple ")
        self.sampledAt = sampledAt
    }

    public var tier: ComputeTier { ComputeTier(memoryGB: memoryGB) }

    /// One-line summary for the menu bar.
    public var shortLabel: String { "\(chipName) · \(memoryGB) GB" }

    /// Cores the LTX renderer may occupy without starving the UI session.
    public var renderWorkerBudget: Int { max(2, min(12, physicalCPUCount - 2)) }

    /// Soft ceiling for the edge-compute mesh, leaving headroom for the owner.
    public var meshMemoryCeilingGB: Int { max(8, Int(Double(memoryGB) * 0.55)) }
}

/// The concrete model stack derived from a hardware tier.
public struct ModelPlan: Codable, Sendable, Equatable {
    public var tier: ComputeTier
    public var llmRef: String
    public var llmQuantization: String
    public var llmParameterBillions: Double?
    public var videoRef: String
    public var videoPrecision: String
    public var videoBackend: String
    public var audioSampleRateHz: Int
    public var expectedResidentGB: Int
    public var heavyVideoLocally: Bool
    public var routeHeavyVideoToMesh: Bool
    public var ollamaModelPull: String
    public var ltxWeightsHint: String
    public var rationale: String

    public init(
        tier: ComputeTier,
        llmRef: String,
        llmQuantization: String,
        llmParameterBillions: Double?,
        videoRef: String,
        videoPrecision: String,
        videoBackend: String,
        audioSampleRateHz: Int,
        expectedResidentGB: Int,
        heavyVideoLocally: Bool,
        routeHeavyVideoToMesh: Bool,
        ollamaModelPull: String,
        ltxWeightsHint: String,
        rationale: String
    ) {
        self.tier = tier
        self.llmRef = llmRef
        self.llmQuantization = llmQuantization
        self.llmParameterBillions = llmParameterBillions
        self.videoRef = videoRef
        self.videoPrecision = videoPrecision
        self.videoBackend = videoBackend
        self.audioSampleRateHz = audioSampleRateHz
        self.expectedResidentGB = expectedResidentGB
        self.heavyVideoLocally = heavyVideoLocally
        self.routeHeavyVideoToMesh = routeHeavyVideoToMesh
        self.ollamaModelPull = ollamaModelPull
        self.ltxWeightsHint = ltxWeightsHint
        self.rationale = rationale
    }

    /// Deterministic ladder mandated by the brief:
    /// `>= 96 GB` → LTX-2.5 BF16 full weights + Qwen3.8-27B Q8_0,
    /// `48 - 95 GB` → LTX-2.5 MLX 8-bit + Qwen3.8-27B Q4_K_M,
    /// `< 48 GB` → light inference, heavy video delegated to the mesh.
    public static func recommend(for profile: MacHardwareProfile) -> ModelPlan {
        recommend(memoryGB: profile.memoryGB)
    }

    public static func recommend(memoryGB: Int) -> ModelPlan {
        switch ComputeTier(memoryGB: memoryGB) {
        case .flagship:
            return ModelPlan(
                tier: .flagship,
                llmRef: "qwen3.8:27b-q8_0",
                llmQuantization: "Q8_0",
                llmParameterBillions: 27,
                videoRef: "ltx-2.5",
                videoPrecision: "BF16 full weights",
                videoBackend: "MLX",
                audioSampleRateHz: 48_000,
                expectedResidentGB: min(memoryGB - 12, 84),
                heavyVideoLocally: true,
                routeHeavyVideoToMesh: false,
                ollamaModelPull: "ollama pull qwen3.8:27b-q8_0",
                ltxWeightsHint: "LTX-2-MLX/LTX-2.5-BF16",
                rationale: "Unified memory is large enough to keep the full-precision LTX-2.5 graph and a Q8_0 27B dialogue model resident at the same time."
            )
        case .high:
            return ModelPlan(
                tier: .high,
                llmRef: "qwen3.8:27b-q4_k_m",
                llmQuantization: "Q4_K_M",
                llmParameterBillions: 27,
                videoRef: "ltx-2.5-mlx-8bit",
                videoPrecision: "MLX 8-bit quantised",
                videoBackend: "MLX",
                audioSampleRateHz: 48_000,
                expectedResidentGB: min(memoryGB - 10, 52),
                heavyVideoLocally: true,
                routeHeavyVideoToMesh: false,
                ollamaModelPull: "ollama pull qwen3.8:27b-q4_k_m",
                ltxWeightsHint: "LTX-2-MLX/LTX-2.5-8bit",
                rationale: "An 8-bit LTX graph plus a Q4_K_M 27B model fits the 48-95 GB band with room for the desktop session."
            )
        case .light:
            return ModelPlan(
                tier: .light,
                llmRef: "qwen3.8:9b-q4_k_m",
                llmQuantization: "Q4_K_M",
                llmParameterBillions: 9,
                videoRef: "ltx-2.5-mlx-4bit",
                videoPrecision: "MLX 4-bit quantised",
                videoBackend: "MLX",
                audioSampleRateHz: 48_000,
                expectedResidentGB: min(memoryGB - 8, 28),
                heavyVideoLocally: false,
                routeHeavyVideoToMesh: true,
                ollamaModelPull: "ollama pull qwen3.8:9b-q4_k_m",
                ltxWeightsHint: "LTX-2-MLX/LTX-2.5-4bit (short clips only)",
                rationale: "Below 48 GB the node keeps short renders local and offers heavy video jobs to edge-compute shared nodes."
            )
        }
    }

    /// Memory the desktop session keeps whatever the model needs. The three
    /// figures are the ones `recommend(memoryGB:)` already subtracts, pulled here
    /// so the ladder and a re-drawn plan cannot drift apart.
    public var systemFloorGB: Int {
        switch tier {
        case .flagship: return 12
        case .high: return 10
        case .light: return 8
        }
    }

    /// The most this machine may let one model hold, after the desktop floor.
    public func residentCeilingGB(memoryGB: Int) -> Int {
        max(1, memoryGB - systemFloorGB)
    }

    /// Re-draws the plan around a model the owner picked in the console.
    ///
    /// Only the language model and the memory it may hold change; the video and
    /// audio choices stay with the hardware tier, because a 16 GB Mac does not
    /// gain memory by asking for a 20 GB model.
    ///
    /// A pin the catalog has never heard of still re-points the plan, because
    /// `ENGOllama.resolvedModel` honours it and the console must not name a model
    /// the engine will not ask for; its memory figures stay with the tier, since
    /// nothing can estimate an unknown footprint. Anything that is not a plain
    /// reference is dropped, so a typo degrades to the ladder rather than to a null
    /// model.
    ///
    /// `overrides`/`environment` are injectable so a test can pin a reference
    /// without editing the machine's `config/model_refs.json`.
    public func applying(selection raw: String, memoryGB: Int, overrides: ModelRefOverrides? = nil, environment: [String: String]? = nil) -> ModelPlan {
        let trimmed = raw.trimmedWireReference
        guard !trimmed.isEmpty else { return self }
        var next = self
        guard let option = ModelCatalog.option(matching: trimmed) else {
            guard ModelRefOverrides.isValid(trimmed) else { return self }
            next.llmRef = trimmed
            next.llmQuantization = "—"
            next.llmParameterBillions = nil
            next.ollamaModelPull = "ollama pull \(trimmed)"
            next.rationale = "\(trimmed) is not in the model catalog, so these memory figures still come from the \(tier.titleEn) tier."
            return next
        }
        let ref = ModelRefOverrides.resolve(option: option, submitted: trimmed, environment: environment, file: overrides)
        next.llmRef = ref
        next.llmQuantization = option.quantization
        next.llmParameterBillions = option.parameterBillions
        next.expectedResidentGB = min(option.estimatedResidentGB, residentCeilingGB(memoryGB: memoryGB))
        next.ollamaModelPull = option.pullCommand(for: ref)
        next.rationale = option.memoryNote(ref: ref, memoryGB: memoryGB)
        return next
    }
}

// MARK: - Model catalog

/// How much of this Mac one model may be given, decided from unified memory alone.
///
/// The verdict is an admission gate, not a measurement: it comes from the weight
/// footprint the catalog declares, so it is stable across launches and cannot be
/// talked out of by a momentary spike in `vm_stat`.
public enum ModelAdmission: String, Codable, Sendable, CaseIterable {
    /// Enough memory to hold the model alongside ordinary media and system work.
    case coResident
    /// Enough memory for the model as the node's main load.
    case recommended
    /// Above the swap line, below the recommendation: short contexts only.
    case constrained
    /// At or below the swap line — compression and paging are expected and the box
    /// can hang. The node refuses heavy local jobs here.
    case swapWarning

    /// `false` only for `swapWarning`: refuse rather than risk an OOM hang.
    public var permitsLocalLoad: Bool { self != .swapWarning }

    public var titleZh: String {
        switch self {
        case .coResident: return "可并行运行"
        case .recommended: return "达到推荐内存"
        case .constrained: return "低于推荐值"
        case .swapWarning: return "内存交换预警"
        }
    }

    public var titleEn: String {
        switch self {
        case .coResident: return "Safe alongside other work"
        case .recommended: return "Meets the recommended memory"
        case .constrained: return "Below the recommendation"
        case .swapWarning: return "Memory swap warning"
        }
    }
}

/// One local LLM the node can drive through the loopback Ollama daemon.
///
/// The memory figures cover weights plus the key/value cache of a 4096-token
/// context (the `ENGOllama.generate` default), which is what the render gate has
/// to reserve. They are estimates from the published quantisation size, not lab
/// measurements, and the console says so.
public struct LLMModelOption: Codable, Sendable, Equatable, Identifiable {
    /// Stable key, and the default Ollama model name. Also the override lookup key.
    public var id: String
    public var displayName: String
    /// The model half of the Ollama reference (`inkling-2-mini`).
    public var ollamaModel: String
    /// The tag half of the default reference. Empty means untagged, which is what
    /// a plain `ollama pull inkling-2-mini` installs.
    public var defaultTag: String
    public var quantization: String
    /// `nil` where the node has no published parameter count to assert — a
    /// hand-imported GGUF is sized by its file, not by its architecture.
    public var parameterBillions: Double?
    public var weightGigabytes: Int
    public var contextOverheadGB: Int
    public var recommendedMemoryGB: Int
    public var coResidentMemoryGB: Int
    /// A machine with this much memory or less is warned, not admitted.
    public var swapWarningMemoryGB: Int
    /// Shown when the reference arrives from `ollama create` rather than the hub.
    public var ggufCreateHint: String?
    public var noteZh: String
    public var noteEn: String

    public init(
        id: String,
        displayName: String,
        ollamaModel: String,
        defaultTag: String,
        quantization: String,
        parameterBillions: Double?,
        weightGigabytes: Int,
        contextOverheadGB: Int,
        recommendedMemoryGB: Int,
        coResidentMemoryGB: Int,
        swapWarningMemoryGB: Int,
        ggufCreateHint: String? = nil,
        noteZh: String,
        noteEn: String
    ) {
        self.id = id
        self.displayName = displayName
        self.ollamaModel = ollamaModel
        self.defaultTag = defaultTag
        self.quantization = quantization
        self.parameterBillions = parameterBillions
        self.weightGigabytes = weightGigabytes
        self.contextOverheadGB = contextOverheadGB
        self.recommendedMemoryGB = recommendedMemoryGB
        self.coResidentMemoryGB = coResidentMemoryGB
        self.swapWarningMemoryGB = swapWarningMemoryGB
        self.ggufCreateHint = ggufCreateHint
        self.noteZh = noteZh
        self.noteEn = noteEn
    }

    /// The reference sent to Ollama when nothing overrides it.
    public var ollamaRef: String {
        defaultTag.isEmpty ? ollamaModel : "\(ollamaModel):\(defaultTag)"
    }

    public var estimatedResidentGB: Int { weightGigabytes + contextOverheadGB }

    public func admission(memoryGB: Int) -> ModelAdmission {
        if memoryGB >= coResidentMemoryGB { return .coResident }
        if memoryGB >= recommendedMemoryGB { return .recommended }
        if memoryGB > swapWarningMemoryGB { return .constrained }
        return .swapWarning
    }

    public func pullCommand(for ref: String) -> String { "ollama pull \(ref)" }

    /// The line the console shows under the picker: the estimate, whether this Mac
    /// clears it, and how to bring in a GGUF the hub does not carry.
    public func memoryNote(ref: String, memoryGB: Int) -> String {
        let verdict = admission(memoryGB: memoryGB)
        var note = "\(weightGigabytes) GB weights + \(contextOverheadGB) GB context ≈ \(estimatedResidentGB) GB resident; " +
            "\(memoryGB) GB machine → \(verdict.titleEn.lowercased()) " +
            "(recommended ≥ \(recommendedMemoryGB) GB, co-resident ≥ \(coResidentMemoryGB) GB). " +
            "Pull with \(pullCommand(for: ref))."
        if let ggufCreateHint { note += " Custom GGUF: \(ggufCreateHint)." }
        return note
    }
}

/// Every local model the console may offer. `Qwen3.8` stays the default on all
/// three tiers, so an install that never pulled anything else keeps working.
public enum ModelCatalog {
    public static let qwen38_27b_q8 = LLMModelOption(
        id: "qwen3.8-27b-q8_0",
        displayName: "Qwen3.8-27B · Q8_0",
        ollamaModel: "qwen3.8",
        defaultTag: "27b-q8_0",
        quantization: "Q8_0",
        parameterBillions: 27,
        weightGigabytes: 29,
        contextOverheadGB: 6,
        recommendedMemoryGB: 96,
        coResidentMemoryGB: 96,
        swapWarningMemoryGB: 47,
        noteZh: "旗舰档默认：全精度 LTX-2.5 与 Q8_0 27B 同时常驻。",
        noteEn: "Flagship default: the full-precision LTX-2.5 graph and a Q8_0 27B stay resident together."
    )

    public static let qwen38_27b_q4 = LLMModelOption(
        id: "qwen3.8-27b-q4_k_m",
        displayName: "Qwen3.8-27B · Q4_K_M",
        ollamaModel: "qwen3.8",
        defaultTag: "27b-q4_k_m",
        quantization: "Q4_K_M",
        parameterBillions: 27,
        weightGigabytes: 17,
        contextOverheadGB: 5,
        recommendedMemoryGB: 48,
        coResidentMemoryGB: 64,
        swapWarningMemoryGB: 23,
        noteZh: "量化档默认：8-bit LTX 与 Q4_K_M 27B 在 48–95 GB 之间共存。",
        noteEn: "Quantised default: an 8-bit LTX graph and a Q4_K_M 27B share the 48-95 GB band."
    )

    public static let qwen38_9b_q4 = LLMModelOption(
        id: "qwen3.8-9b-q4_k_m",
        displayName: "Qwen3.8-9B · Q4_K_M",
        ollamaModel: "qwen3.8",
        defaultTag: "9b-q4_k_m",
        quantization: "Q4_K_M",
        parameterBillions: 9,
        weightGigabytes: 6,
        contextOverheadGB: 3,
        recommendedMemoryGB: 16,
        coResidentMemoryGB: 32,
        swapWarningMemoryGB: 11,
        noteZh: "轻量档默认：短任务本机完成，重型视频交给边缘算力。",
        noteEn: "Light default: short jobs stay local, heavy video goes to the mesh."
    )

    /// 20 GB of Q4_K_M weights. The node publishes no parameter count for it, so
    /// `parameterBillions` stays nil rather than guessing one into the interface.
    public static let inkling2Mini = LLMModelOption(
        id: "inkling-2-mini",
        displayName: "Inkling-2-Mini",
        ollamaModel: "inkling-2-mini",
        defaultTag: "",
        quantization: "Q4_K_M",
        parameterBillions: nil,
        weightGigabytes: 20,
        contextOverheadGB: 4,
        recommendedMemoryGB: 32,
        coResidentMemoryGB: 48,
        swapWarningMemoryGB: 24,
        ggufCreateHint: "ollama create inkling-2-mini:q4_k_m -f Inkling-2-Mini.Modelfile",
        noteZh: "可选本地模型：约 20 GB 权重，建议 32 GB 起步；48 GB 起可与常规多媒体、系统服务并行；24 GB 及以下触发内存交换预警，节点将拒绝本机重载任务，以免 OOM 卡死。",
        noteEn: "Optional local model: about 20 GB of weights, 32 GB recommended. From 48 GB it runs alongside ordinary media and system services; at 24 GB or below it raises a swap warning and the node refuses heavy local jobs rather than risk an OOM hang."
    )

    /// The order the console lists them in.
    public static let options: [LLMModelOption] = [
        qwen38_27b_q8, qwen38_27b_q4, qwen38_9b_q4, inkling2Mini
    ]

    public static func option(id: String) -> LLMModelOption? {
        options.first { $0.id == id }
    }

    /// Matches a submitted Ollama reference against the catalog. A tagged
    /// reference whose tag the catalog does not list (`inkling-2-mini:q4_k_m`, the
    /// form an override produces) still resolves through its base model name, so
    /// the admission verdict follows the weights rather than the spelling.
    public static func option(matching ref: String) -> LLMModelOption? {
        let trimmed = ref.trimmedWireReference
        guard !trimmed.isEmpty else { return nil }
        if let exact = options.first(where: { $0.ollamaRef == trimmed }) { return exact }
        if let byID = option(id: trimmed) { return byID }
        let base = trimmed.components(separatedBy: ":").first ?? trimmed
        return options.first { $0.ollamaModel == base || $0.ollamaModel == trimmed }
    }
}

// MARK: - Model reference overrides

/// Maps a catalog id to the reference actually imported on this machine.
///
/// A hand-built GGUF lands as `inkling-2-mini:q4_k_m` while the catalog still
/// says `inkling-2-mini`. Rather than fork the catalog per site, the owner writes
/// one line into `config/model_refs.json` or sets `POPOPX_OLLAMA_REF_INKLING_2_MINI`,
/// and the node asks for the tag that exists locally.
public struct ModelRefOverrides: Codable, Sendable, Equatable {
    /// `POPOPX_OLLAMA_REF_<ID>`: the id uppercased, every non-alphanumeric `_`.
    public static let envPrefix = "POPOPX_OLLAMA_REF_"

    public var refs: [String: String]

    public init(refs: [String: String] = [:]) {
        self.refs = refs
    }

    public static func envKey(forID id: String) -> String {
        let folded = id.uppercased().map { $0.isLetter || $0.isNumber ? $0 : Character("_") }
        return envPrefix + String(folded)
    }

    /// A reference reaches `ollama` as one argument-vector element, so a control
    /// character cannot break out into a shell — but a leading `-` would still be
    /// read as a flag, and `registry:5000/ns/model` is not a local tag at all: it
    /// is an address, and Ollama would go and fetch from it. Odd values are dropped,
    /// which falls back to the catalog default.
    public static func isValid(_ ref: String) -> Bool {
        guard !ref.isEmpty, ref.count <= 128, !ref.hasPrefix("-") else { return false }
        guard !ref.contains(".."), !ref.hasPrefix("/"), !ref.hasSuffix("/"), !ref.contains("//") else { return false }
        // At most one namespace separator, and no colon ahead of it. `library/x:tag`
        // is still a model name; `http://host/x` and `host:5000/x/y` are not.
        if let slash = ref.firstIndex(of: "/") {
            guard !ref[ref.index(after: slash)...].contains("/") else { return false }
            guard !ref[..<slash].contains(":") else { return false }
        }
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-:/")
        return ref.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Reads `AppPaths.modelRefsFile`. An unreadable or malformed file means "no
    /// overrides", so a bad edit cannot stop the node from reaching its models.
    public static func load(from url: URL = AppPaths.modelRefsFile) -> ModelRefOverrides {
        guard let data = try? Data(contentsOf: url),
              let document = NodeJSON.decode(ModelRefOverrides.self, from: data) else {
            return ModelRefOverrides()
        }
        return ModelRefOverrides(refs: document.refs.filter { isValid($0.value) })
    }

    /// env → config file → the reference the caller already had.
    public static func resolve(
        option: LLMModelOption,
        submitted: String? = nil,
        environment: [String: String]? = nil,
        file: ModelRefOverrides? = nil
    ) -> String {
        let submittedRef = (submitted ?? "").trimmedWireReference
        // A catalog id is a user-interface token, not an Ollama name — the menu bar
        // and the console both submit it. Only a reference the daemon could actually
        // resolve may fall back, so an id maps to its catalog reference.
        let resolvedFallback = submittedRef.isEmpty || submittedRef == option.id ? option.ollamaRef : submittedRef
        let env = environment ?? ProcessInfo.processInfo.environment
        if let fromEnv = env[envKey(forID: option.id)]?.trimmedWireReference, isValid(fromEnv) {
            return fromEnv
        }
        let overrides = file ?? load()
        if let fromFile = overrides.refs[option.id]?.trimmedWireReference, isValid(fromFile) {
            return fromFile
        }
        return resolvedFallback
    }
}

extension String {
    /// Trims the surrounding whitespace a copied-and-pasted reference arrives with.
    var trimmedWireReference: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Live load numbers shown next to the static hardware profile.
public struct SystemLoad: Codable, Sendable, Equatable {
    public var cpuLoadPercent: Double
    public var memoryUsed: ByteCount
    public var memoryPressure: MemoryPressure
    public var activeProcessCount: Int
    public var throughputMBps: Double?
    public var sampledAt: Date

    public enum MemoryPressure: String, Codable, Sendable {
        case nominal, warning, critical

        public var isSafeToStartHeavyJob: Bool { self != .critical }
    }

    public init(
        cpuLoadPercent: Double,
        memoryUsed: ByteCount,
        memoryPressure: MemoryPressure,
        activeProcessCount: Int,
        throughputMBps: Double? = nil,
        sampledAt: Date = Date()
    ) {
        self.cpuLoadPercent = cpuLoadPercent
        self.memoryUsed = memoryUsed
        self.memoryPressure = memoryPressure
        self.activeProcessCount = activeProcessCount
        self.throughputMBps = throughputMBps
        self.sampledAt = sampledAt
    }
}

// MARK: - Environment installer

public enum InstallPhase: String, Codable, Sendable, CaseIterable {
    case idle
    case detecting
    case provisioning
    case pullingLLM
    case preparingWorkspace
    case downloadingWeights
    case verifying
    case ready
    case failed
    case cancelled
}

public enum EventLevel: String, Codable, Sendable {
    case debug, info, notice, success, warning, error

    public var glyph: String {
        switch self {
        case .debug: return "·"
        case .info: return "›"
        case .notice: return "•"
        case .success: return "✓"
        case .warning: return "!"
        case .error: return "✕"
        }
    }
}

public enum StepState: String, Codable, Sendable {
    case pending, running, done, skipped, failed
}

/// One line of the streaming installer log, mirrored into SSE and the audit file.
public struct InstallEvent: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(seq)" }
    public var seq: Int
    public var phase: InstallPhase
    public var level: EventLevel
    public var text: String
    public var progress: Double
    public var at: Date

    public init(
        seq: Int,
        phase: InstallPhase,
        level: EventLevel,
        text: String,
        progress: Double = 0,
        at: Date = Date()
    ) {
        self.seq = seq
        self.phase = phase
        self.level = level
        self.text = text
        self.progress = min(max(progress, 0), 1)
        self.at = at
    }
}

/// A checklist row in the wizard.
public struct InstallStep: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var titleZh: String
    public var titleHant: String
    public var titleEn: String
    public var state: StepState
    public var detail: String
    public var progress: Double
    public var updatedAt: Date

    /// `titleHant` is frozen at initialisation from `titleZh`, the same way
    /// `EngineDescriptor` carries it: the broadcast snapshot cannot know which
    /// language each tab is displaying.
    public init(
        id: String,
        titleZh: String,
        titleEn: String,
        state: StepState = .pending,
        detail: String = "",
        progress: Double = 0,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.titleZh = titleZh
        self.titleHant = TraditionalChinese.render(titleZh)
        self.titleEn = titleEn
        self.state = state
        self.detail = detail
        self.progress = min(max(progress, 0), 1)
        self.updatedAt = updatedAt
    }
}

public struct InstallState: Codable, Sendable, Equatable {
    public var phase: InstallPhase
    public var running: Bool
    public var progress: Double
    public var steps: [InstallStep]
    public var startedAt: Date?
    public var finishedAt: Date?
    public var lastError: String?
    public var tail: [InstallEvent]

    public init(
        phase: InstallPhase = .idle,
        running: Bool = false,
        progress: Double = 0,
        steps: [InstallStep] = [],
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        lastError: String? = nil,
        tail: [InstallEvent] = []
    ) {
        self.phase = phase
        self.running = running
        self.progress = min(max(progress, 0), 1)
        self.steps = steps
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.lastError = lastError
        self.tail = tail
    }

    public var isComplete: Bool { phase == .ready }
}

/// Presence/version probe results for the host toolchain.
public struct ToolchainProbe: Codable, Sendable, Equatable {
    public var name: String
    public var resolvedPath: String?
    public var versionLine: String?
    public var present: Bool
    public var checkedAt: Date

    public init(
        name: String,
        resolvedPath: String?,
        versionLine: String?,
        present: Bool,
        checkedAt: Date = Date()
    ) {
        self.name = name
        self.resolvedPath = resolvedPath
        self.versionLine = versionLine
        self.present = present
        self.checkedAt = checkedAt
    }
}

// MARK: - Pairing, SMP bridge

public struct NodeIdentity: Codable, Sendable, Equatable {
    public var nodeId: String
    public var publicKey: String
    public var displayName: String
    public var version: String
    public var schemaRevision: Int
    public var startedAt: Date

    public init(
        nodeId: String,
        publicKey: String,
        displayName: String,
        version: String = NodeVersion.current.semanticString,
        schemaRevision: Int = NodeVersion.schemaRevision,
        startedAt: Date = Date()
    ) {
        self.nodeId = nodeId
        self.publicKey = publicKey
        self.displayName = displayName
        self.version = version
        self.schemaRevision = schemaRevision
        self.startedAt = startedAt
    }
}

/// The QR payload minted on wizard step 2.
///
/// Three strings, three jobs. The QR and every copyable link carry
/// `OpaquePairingCodec`'s envelope of `code`, so nothing that leaves the Mac names
/// a relay; `code` itself is the signed credential the pairing whitelist records and
/// what the diagnostics panel shows the node's owner; `invitationURI` is the raw
/// daemon link, kept for the same panel and for a manual paste that cannot work
/// without it.
public struct PairingOffer: Codable, Sendable, Equatable, Identifiable {
    public var id: String { code }

    /// `PPXNODE1-<base64url(body)>.<base64url(signature)>`
    public var code: String
    /// Real connection-request link from the daemon: `popopx:/invitation#/?v=…&smp=…`
    /// (long form) or `popopx:/i#<linkId>/<linkKey>` (short form, what we render).
    /// `https://popopx.chat/…` is the share spelling of the same link. The
    /// `simplex://ssmp/#/vi/…` shape written in the product spec does not exist in
    /// either fork, so nothing on earth would parse it — see `NodeWire.invitationScheme`.
    public var invitationURI: String
    public var nodePublicKey: String
    public var issuedAt: Date
    public var expiresAt: Date
    public var oneTime: Bool
    public var used: Bool

    private enum CodingKeys: String, CodingKey {
        case code, invitationURI, nodePublicKey, issuedAt, expiresAt, oneTime, used
    }

    /// Not stored properties, so they stay out of `init(from:)`: the envelope a
    /// displayed surface shows is derived from `code` on every encode.
    private enum DerivedKeys: String, CodingKey {
        case pairingLink, pairingMask
    }

    public init(
        code: String,
        invitationURI: String,
        nodePublicKey: String,
        issuedAt: Date,
        expiresAt: Date,
        oneTime: Bool = true,
        used: Bool = false
    ) {
        self.code = code
        self.invitationURI = invitationURI
        self.nodePublicKey = nodePublicKey
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.oneTime = oneTime
        self.used = used
    }

    public var isValid: Bool { !used && Date() < expiresAt }

    public func secondsRemaining(at now: Date = Date()) -> Int {
        max(0, Int(expiresAt.timeIntervalSince(now)))
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(code, forKey: .code)
        try box.encode(invitationURI, forKey: .invitationURI)
        try box.encode(nodePublicKey, forKey: .nodePublicKey)
        try box.encode(issuedAt, forKey: .issuedAt)
        try box.encode(expiresAt, forKey: .expiresAt)
        try box.encode(oneTime, forKey: .oneTime)
        try box.encode(used, forKey: .used)
        // A displayed surface shows the envelope, never the raw credential: the same
        // bytes the QR carries, so what a user copies is what a phone scans.
        guard encoder.userInfo[.popopxDisplaysOpaqueLinks] != nil,
              let link = try? OpaquePairingCodec.pairingLink(code) else { return }
        var derived = encoder.container(keyedBy: DerivedKeys.self)
        try derived.encode(link, forKey: .pairingLink)
        try derived.encode(OpaquePairingCodec.mask(link), forKey: .pairingMask)
    }
}

/// A rendered QR code, PNG bytes already produced by CoreImage.
public struct QRAsset: Sendable, Equatable {
    public var png: Data
    public var pixelSize: Int
    public var generatedAt: Date

    public init(png: Data, pixelSize: Int, generatedAt: Date = Date()) {
        self.png = png
        self.pixelSize = pixelSize
        self.generatedAt = generatedAt
    }
}

/// One answer to the console's 「生成一次性配对二维码」: a freshly minted offer
/// plus the same sealed payload already rendered as a standalone SVG, so the
/// page needs no second round trip to paint the code. `svg` is nil when the
/// SVG emitter refused (an empty payload has no modules); the page then falls
/// back to `/api/pairing/qr.png`, which carries the same bytes.
public struct PairingGeneration: Codable, Sendable, Equatable {
    public var offer: PairingOffer
    public var svg: String?

    public init(offer: PairingOffer, svg: String? = nil) {
        self.offer = offer
        self.svg = svg
    }
}

public enum DaemonState: String, Codable, Sendable {
    case stopped
    case starting
    case running
    case degraded
    case missingBinary

    public var isLive: Bool { self == .running || self == .degraded }
}

/// Derives "is the control channel alive" from evidence that keeps moving
/// rather than from a flag latched at connect time. A socket stranded by sleep
/// keeps its `websocketConnected` boolean `true` forever; a timestamp that
/// stops advancing cannot lie.
public struct BridgeLiveness: Sendable, Equatable {
    /// How long the channel may go without any inbound frame or pong before it
    /// is declared dead.
    public var timeout: TimeInterval
    /// How often the bridge pings the daemon to manufacture that evidence. The
    /// Haskell server answers Protocol-level PINGs itself, so a healthy socket
    /// always refreshes the timestamp without touching the command wire.
    public var probeInterval: TimeInterval

    public init(timeout: TimeInterval = 30, probeInterval: TimeInterval = 10) {
        self.timeout = timeout
        self.probeInterval = probeInterval
    }

    public static let standard = BridgeLiveness()

    public func isAlive(websocketConnected: Bool, lastHeartbeatAt: Date?, at now: Date) -> Bool {
        guard websocketConnected, let last = lastHeartbeatAt else { return false }
        return now.timeIntervalSince(last) <= timeout
    }
}

public struct BridgeStatus: Codable, Sendable, Equatable {
    public var daemon: DaemonState
    public var binaryPath: String?
    public var controlPort: UInt16
    public var websocketConnected: Bool
    public var pairedDevices: Int
    public var acceptedCommands: Int
    public var rejectedCommands: Int
    public var deliveredResults: Int
    public var outboxDepth: Int
    public var uptimeSeconds: Int
    public var lastError: String?
    /// When the control channel last produced evidence of life (an inbound
    /// frame or a pong). `websocketConnected` is derived from this against
    /// `BridgeLiveness.timeout`, so a stalled channel reads as disconnected.
    public var lastHeartbeatAt: Date?
    public var sampledAt: Date

    public init(
        daemon: DaemonState,
        binaryPath: String? = nil,
        controlPort: UInt16 = NodeWire.popopxControlPort,
        websocketConnected: Bool = false,
        pairedDevices: Int = 0,
        acceptedCommands: Int = 0,
        rejectedCommands: Int = 0,
        deliveredResults: Int = 0,
        outboxDepth: Int = 0,
        uptimeSeconds: Int = 0,
        lastError: String? = nil,
        lastHeartbeatAt: Date? = nil,
        sampledAt: Date = Date()
    ) {
        self.daemon = daemon
        self.binaryPath = binaryPath
        self.controlPort = controlPort
        self.websocketConnected = websocketConnected
        self.pairedDevices = pairedDevices
        self.acceptedCommands = acceptedCommands
        self.rejectedCommands = rejectedCommands
        self.deliveredResults = deliveredResults
        self.outboxDepth = outboxDepth
        self.uptimeSeconds = uptimeSeconds
        self.lastError = lastError
        self.lastHeartbeatAt = lastHeartbeatAt
        self.sampledAt = sampledAt
    }
}

/// One iPhone that completed the QR handshake.
public struct PairedDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: String { publicKey }
    public var publicKey: String
    /// A short display fingerprint of `publicKey` (`TextKit.fingerprint`), so
    /// two phones' long keys can be told apart in the device list. nil on rows
    /// persisted before the field existed; the page derives the same value.
    public var fingerprint: String?
    public var label: String
    public var deviceModel: String?
    public var pairedAt: Date
    public var lastSeenAt: Date?
    public var revoked: Bool

    public init(
        publicKey: String,
        fingerprint: String? = nil,
        label: String,
        deviceModel: String? = nil,
        pairedAt: Date,
        lastSeenAt: Date? = nil,
        revoked: Bool = false
    ) {
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        self.label = label
        self.deviceModel = deviceModel
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.revoked = revoked
    }
}

// MARK: - Commands and results

/// A decoded, authenticated instruction from the iOS "Discover" service account.
public struct NodeCommand: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var serviceId: String
    public var action: String
    public var payload: String
    public var senderPublicKey: String
    public var receivedAt: Date
    public var authenticated: Bool

    public init(
        id: String = UUID().uuidString,
        serviceId: String,
        action: String,
        payload: String,
        senderPublicKey: String,
        receivedAt: Date = Date(),
        authenticated: Bool = true
    ) {
        self.id = id
        self.serviceId = serviceId
        self.action = action
        self.payload = payload
        self.senderPublicKey = senderPublicKey
        self.receivedAt = receivedAt
        self.authenticated = authenticated
    }

    /// Payload decoded as JSON when possible, otherwise as a bare string.
    public var jsonPayload: JSONValue { JSONValue.parse(payload) }

    public var isDeterministicLock: Bool {
        let probe = action.trimmingCharacters(in: .whitespacesAndNewlines)
        let alt = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        return NodeWire.lockTriggers.contains(probe) || NodeWire.lockTriggers.contains(alt)
    }

    /// Serialises back to the `::popopx_sys::…` wire form (audit logs, console
    /// command injection on the wizard's developer panel).
    public var wireString: String {
        "\(NodeWire.commandPrefix)\(serviceId)::\(action)::\(payload)"
    }
}

/// What an engine hands back; the bridge turns this into a card plus artifacts.
public struct CommandResult: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var commandID: String?
    public var engine: EngineKind
    public var ok: Bool
    public var deterministic: Bool
    public var headline: String
    public var body: String
    public var artifacts: [String]
    public var durationMs: Int
    public var at: Date
    public var metrics: [String: JSONValue]
    /// Names the card when the reply is not one of the ten subscription businesses.
    /// The privacy bridges ride this same struct because it is what the outbox
    /// stores, and their cards must not sign as "Shadow Chief of Staff".
    ///
    /// Optional on purpose: `Codable` synthesises a *required* key for
    /// `String = ""`, so a non-optional field would fail to decode every outbox
    /// file written before it existed, silently dropping queued results.
    public var cardLabel: String?

    public init(
        id: String = UUID().uuidString,
        commandID: String? = nil,
        engine: EngineKind,
        ok: Bool,
        deterministic: Bool = false,
        headline: String,
        body: String = "",
        artifacts: [String] = [],
        durationMs: Int = 0,
        at: Date = Date(),
        metrics: [String: JSONValue] = [:],
        cardLabel: String? = nil
    ) {
        self.id = id
        self.commandID = commandID
        self.engine = engine
        self.ok = ok
        self.deterministic = deterministic
        self.headline = headline
        self.body = body
        self.artifacts = artifacts
        self.durationMs = durationMs
        self.at = at
        self.metrics = metrics
        self.cardLabel = cardLabel
    }

    public static func failure(
        _ engine: EngineKind,
        _ message: String,
        commandID: String? = nil,
        category: NodeErrorCategory? = nil
    ) -> CommandResult {
        CommandResult(
            commandID: commandID,
            engine: engine,
            ok: false,
            headline: message,
            metrics: category.map { ["errorCategory": .string($0.rawValue)] } ?? [:]
        )
    }

    /// Compact card text delivered over SMP when there is no attachment.
    public var cardText: String {
        let flag = ok ? "✅" : "⚠️"
        let timing = durationMs > 0 ? " · \(durationMs) ms" : ""
        let who = cardLabel ?? engine.displayNameEn
        return "\(flag) \(who) · \(headline)\(timing)"
    }
}

// MARK: - Engines

/// The ten subscription businesses the node executes locally. Raw values are the
/// stable iOS-facing identifiers and must never change.
public enum EngineKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case shadowCos = "shadow_cos"
    case zeroTrustWarroom = "zero_trust_warroom"
    case zerotraceStudio = "zerotrace_studio"
    case soloAutopilot = "solo_autopilot"
    case edgeComputeMesh = "edge_compute_mesh"
    case morningTv = "morning_tv"
    case phantomSentinel = "phantom_sentinel"
    case chronoArk = "chrono_ark"
    case healthSentinel = "health_sentinel"
    case creatorPaywallHub = "creator_paywall_hub"

    public var id: String { rawValue }

    public var displayNameZh: String {
        switch self {
        case .shadowCos: return "影子首席幕僚"
        case .zeroTrustWarroom: return "零信任微团队暗室"
        case .zerotraceStudio: return "零痕视觉脱敏工作台"
        case .soloAutopilot: return "一人公司全自动流水线"
        case .edgeComputeMesh: return "边缘算力共享节点"
        case .morningTv: return "私人定制早间电视台"
        case .phantomSentinel: return "物理空间哨兵"
        case .chronoArk: return "时光数字方舟"
        case .healthSentinel: return "零泄露私人健康哨兵"
        case .creatorPaywallHub: return "大 V 防盗版付费频道管家"
        }
    }

    public var displayNameEn: String {
        switch self {
        case .shadowCos: return "Shadow Chief of Staff"
        case .zeroTrustWarroom: return "Zero-Trust War Room"
        case .zerotraceStudio: return "Zero-Trace Studio"
        case .soloAutopilot: return "Solo Autopilot"
        case .edgeComputeMesh: return "Edge Compute Mesh"
        case .morningTv: return "Morning TV"
        case .phantomSentinel: return "Phantom Sentinel"
        case .chronoArk: return "Chrono Ark"
        case .healthSentinel: return "Health Sentinel"
        case .creatorPaywallHub: return "Creator Paywall Hub"
        }
    }

    /// The engine name as this node displays it. Ten businesses have two
    /// maintained names, not seventeen, so a Hungarian menu reads English
    /// rather than a machine-guessed translation — the same rule the console
    /// catalogs and the report copy follow.
    public func displayName(for language: ConsoleLanguage) -> String {
        language.text(zh: displayNameZh, en: displayNameEn)
    }

    public var taglineZh: String {
        switch self {
        case .shadowCos: return "本地简报与谈判提词"
        case .zeroTrustWarroom: return "A/B 切片隐形水印与逆向溯源"
        case .zerotraceStudio: return "抹除指纹并生成数字播报员"
        case .soloAutopilot: return "脚本到成片的全自动短视屏"
        case .edgeComputeMesh: return "空闲时段出借算力赚取算力点"
        case .morningTv: return "清晨定时聚合专属播报"
        case .phantomSentinel: return "确定性一键闭锁状态机"
        case .chronoArk: return "时间锁保险箱与失联托付"
        case .healthSentinel: return "离线解读报告与双耳节拍"
        case .creatorPaywallHub: return "验票、指纹分发与红包核销"
        }
    }

    public var taglineEn: String {
        switch self {
        case .shadowCos: return "Local briefings and negotiation prompts"
        case .zeroTrustWarroom: return "A/B slice blind watermarking and reverse tracing"
        case .zerotraceStudio: return "Strip fingerprints, synthesise an anchor"
        case .soloAutopilot: return "Script to finished clip, unattended"
        case .edgeComputeMesh: return "Lend idle cycles for compute points"
        case .morningTv: return "Scheduled dawn aggregation broadcast"
        case .phantomSentinel: return "Deterministic lockdown state machine"
        case .chronoArk: return "Time-locked vault and succession"
        case .healthSentinel: return "Offline report reading and binaural beats"
        case .creatorPaywallHub: return "Ticket checks, fingerprinted drops, red packets"
        }
    }

    /// SF Symbols name used by the menu and the web console.
    public var symbolName: String {
        switch self {
        case .shadowCos: return "brain.head.profile"
        case .zeroTrustWarroom: return "water.waves"
        case .zerotraceStudio: return "eye.slash"
        case .soloAutopilot: return "film.stack"
        case .edgeComputeMesh: return "point.3.connected.trianglepath.dotted"
        case .morningTv: return "sun.horizon"
        case .phantomSentinel: return "lock.shield"
        case .chronoArk: return "hourglass"
        case .healthSentinel: return "heart.text.square"
        case .creatorPaywallHub: return "play.tv"
        }
    }

    /// `true` when the engine must never call a language model, per the brief.
    public var isDeterministic: Bool {
        self == .phantomSentinel
    }

    /// Substrate the engine leans on, surfaced in the capability matrix.
    public var substrate: String {
        switch self {
        case .shadowCos: return "Ollama / Qwen3.8"
        case .zeroTrustWarroom: return "FFmpeg + GOP slicer"
        case .zerotraceStudio: return "FFmpeg + Vision + Ollama"
        case .soloAutopilot: return "LTX-2.5 MLX + FFmpeg"
        case .edgeComputeMesh: return "Sandboxed Process + CryptoKit"
        case .morningTv: return "RSS + LTX-2.5 MLX"
        case .phantomSentinel: return "AppKit + diskutil + Webhook"
        case .chronoArk: return "CryptoKit hash-chain lock"
        case .healthSentinel: return "Vision + waveform synthesiser"
        case .creatorPaywallHub: return "Watermark engine + ledger"
        }
    }

    public var usesModelInLoop: Bool {
        switch self {
        case .shadowCos, .zerotraceStudio, .soloAutopilot, .morningTv, .edgeComputeMesh, .creatorPaywallHub:
            return true
        case .zeroTrustWarroom, .phantomSentinel, .chronoArk, .healthSentinel:
            return false
        }
    }

    /// Engines that may be switched on before the AI stack is installed.
    public var worksWithoutLocalModels: Bool {
        switch self {
        case .zeroTrustWarroom, .phantomSentinel, .chronoArk, .healthSentinel:
            return true
        case .shadowCos, .zerotraceStudio, .soloAutopilot, .edgeComputeMesh, .morningTv, .creatorPaywallHub:
            return false
        }
    }

    /// Ordering used by the wizard and the menu.
    public static let displayOrder: [EngineKind] = EngineKind.allCases
}

/// Static description of an engine, rendered once into the wizard.
public struct EngineDescriptor: Codable, Sendable, Equatable, Identifiable {
    public var id: String { kind.rawValue }
    public var kind: EngineKind
    public var titleZh: String
    public var titleHant: String
    public var titleEn: String
    public var taglineZh: String
    public var taglineHant: String
    public var taglineEn: String
    public var symbolName: String
    public var deterministic: Bool
    public var requires: [String]
    public var order: Int

    /// The `Hant` fields travel on the wire because one snapshot is broadcast to
    /// every browser tab, so the Traditional rendering has to be produced by the
    /// node rather than by whichever language the viewer happens to pick.
    public init(kind: EngineKind, order: Int) {
        self.kind = kind
        self.titleZh = kind.displayNameZh
        self.titleHant = TraditionalChinese.render(kind.displayNameZh)
        self.titleEn = kind.displayNameEn
        self.taglineZh = kind.taglineZh
        self.taglineHant = TraditionalChinese.render(kind.taglineZh)
        self.taglineEn = kind.taglineEn
        self.symbolName = kind.symbolName
        self.deterministic = kind.isDeterministic
        self.requires = kind.worksWithoutLocalModels ? ["ffmpeg"] : ["ffmpeg", "ollama"]
        self.order = order
    }
}

/// Live per-engine state.
public struct EngineRuntime: Codable, Sendable, Equatable, Identifiable {
    public var id: String { kind.rawValue }
    public var kind: EngineKind
    public var enabled: Bool
    public var busy: Bool
    public var runs: Int
    public var failures: Int
    public var lastRunAt: Date?
    public var lastSummary: String?
    public var lastDurationMs: Int?
    public var artifactsProduced: Int

    public init(
        kind: EngineKind,
        enabled: Bool,
        busy: Bool = false,
        runs: Int = 0,
        failures: Int = 0,
        lastRunAt: Date? = nil,
        lastSummary: String? = nil,
        lastDurationMs: Int? = nil,
        artifactsProduced: Int = 0
    ) {
        self.kind = kind
        self.enabled = enabled
        self.busy = busy
        self.runs = runs
        self.failures = failures
        self.lastRunAt = lastRunAt
        self.lastSummary = lastSummary
        self.lastDurationMs = lastDurationMs
        self.artifactsProduced = artifactsProduced
    }
}

// MARK: - Engine configuration documents

/// A weekday/interval window in which the node may accept mesh work.
public struct TimeWindow: Codable, Sendable, Equatable, Hashable {
    public var startHour: Int
    public var endHour: Int
    public var weekdays: [Int]

    public init(startHour: Int, endHour: Int, weekdays: [Int] = Array(2...6)) {
        self.startHour = min(max(startHour, 0), 23)
        self.endHour = min(max(endHour, 0), 23)
        self.weekdays = weekdays.isEmpty ? Array(2...6) : weekdays
    }

    /// `true` when `date` falls inside the window, wrapping past midnight.
    public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let parts = calendar.dateComponents([.weekday, .hour], from: date)
        guard let weekday = parts.weekday, let hour = parts.hour else { return false }
        guard weekdays.contains(weekday) else { return false }
        if startHour <= endHour {
            return hour >= startHour && hour < endHour
        }
        return hour >= startHour || hour < endHour
    }

    public var label: String {
        String(format: "%02d:00-%02d:00", startHour, endHour)
    }
}

public struct MeshConfig: Codable, Sendable, Equatable {
    public var sharingEnabled: Bool
    public var maxMemoryGB: Int
    public var maxConcurrentJobs: Int
    public var idleWindows: [TimeWindow]
    public var minFreeDiskGB: Int
    public var requireOwnerPresent: Bool
    public var accruedPoints: Int
    public var settledJobs: Int

    public init(
        sharingEnabled: Bool = false,
        maxMemoryGB: Int = 16,
        maxConcurrentJobs: Int = 1,
        idleWindows: [TimeWindow] = [TimeWindow(startHour: 1, endHour: 7)],
        minFreeDiskGB: Int = 40,
        requireOwnerPresent: Bool = true,
        accruedPoints: Int = 0,
        settledJobs: Int = 0
    ) {
        self.sharingEnabled = sharingEnabled
        self.maxMemoryGB = max(4, maxMemoryGB)
        self.maxConcurrentJobs = max(1, maxConcurrentJobs)
        self.idleWindows = idleWindows
        self.minFreeDiskGB = max(10, minFreeDiskGB)
        self.requireOwnerPresent = requireOwnerPresent
        self.accruedPoints = accruedPoints
        self.settledJobs = settledJobs
    }

    public func acceptingWork(at date: Date = Date()) -> Bool {
        sharingEnabled && idleWindows.contains { $0.contains(date) }
    }
}

public struct SentinelConfig: Codable, Sendable, Equatable {
    /// Default debounce between two accepted lockdown triggers. A panic button
    /// gets pressed twice by shaky hands; the second press must not repeat the
    /// irreversible halfway through the first.
    public static let defaultCooldownSeconds = 30
    public static let maximumCooldownSeconds = 600

    public var clipboardClear: Bool
    public var unmountPaths: [String]
    public var lockScreen: Bool
    public var sleepDisplays: Bool
    public var webhookURL: String
    public var webhookSecret: String
    public var triggerPhrases: [String]
    public var lastLockAt: Date?
    /// Debounce window between two accepted triggers. `0` disables it.
    public var cooldownSeconds: Int
    /// The owner's explicit opt-out from the one-shot phone approval demanded
    /// for irreversible steps. Off by default: a panic trigger must not clear a
    /// clipboard or eject a disk without the owner saying so twice.
    public var emergencyLocalShortcut: Bool

    public init(
        clipboardClear: Bool = true,
        unmountPaths: [String] = [],
        lockScreen: Bool = true,
        sleepDisplays: Bool = true,
        webhookURL: String = "",
        webhookSecret: String = "",
        triggerPhrases: [String] = NodeWire.lockTriggers,
        lastLockAt: Date? = nil,
        cooldownSeconds: Int = SentinelConfig.defaultCooldownSeconds,
        emergencyLocalShortcut: Bool = false
    ) {
        self.clipboardClear = clipboardClear
        self.unmountPaths = unmountPaths
        self.lockScreen = lockScreen
        self.sleepDisplays = sleepDisplays
        self.webhookURL = webhookURL
        self.webhookSecret = webhookSecret
        self.triggerPhrases = triggerPhrases.isEmpty ? NodeWire.lockTriggers : triggerPhrases
        self.lastLockAt = lastLockAt
        self.cooldownSeconds = min(max(cooldownSeconds, 0), SentinelConfig.maximumCooldownSeconds)
        self.emergencyLocalShortcut = emergencyLocalShortcut
    }

    /// Tolerant decode: every key older builds wrote stays readable, and the
    /// two gate fields default instead of failing the whole settings document
    /// when a `sentinel` object written before them is loaded.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clipboardClear = try container.decodeIfPresent(Bool.self, forKey: .clipboardClear) ?? true
        unmountPaths = try container.decodeIfPresent([String].self, forKey: .unmountPaths) ?? []
        lockScreen = try container.decodeIfPresent(Bool.self, forKey: .lockScreen) ?? true
        sleepDisplays = try container.decodeIfPresent(Bool.self, forKey: .sleepDisplays) ?? true
        webhookURL = try container.decodeIfPresent(String.self, forKey: .webhookURL) ?? ""
        webhookSecret = try container.decodeIfPresent(String.self, forKey: .webhookSecret) ?? ""
        let phrases = try container.decodeIfPresent([String].self, forKey: .triggerPhrases) ?? []
        triggerPhrases = phrases.isEmpty ? NodeWire.lockTriggers : phrases
        lastLockAt = try container.decodeIfPresent(Date.self, forKey: .lastLockAt)
        let cooldown = try container.decodeIfPresent(Int.self, forKey: .cooldownSeconds)
            ?? SentinelConfig.defaultCooldownSeconds
        cooldownSeconds = min(max(cooldown, 0), SentinelConfig.maximumCooldownSeconds)
        emergencyLocalShortcut = try container.decodeIfPresent(Bool.self, forKey: .emergencyLocalShortcut) ?? false
    }
}

public struct ArkConfig: Codable, Sendable, Equatable {
    public var heartbeatIntervalHours: Int
    public var missedHeartbeatsBeforeRelease: Int
    public var timelockSeconds: Int
    public var sealedArchives: [String]
    public var beneficiaryName: String
    public var beneficiaryQueue: String
    public var blessingClipPath: String?
    public var lastHeartbeatAt: Date?
    public var releasedAt: Date?

    public init(
        heartbeatIntervalHours: Int = 72,
        missedHeartbeatsBeforeRelease: Int = 4,
        timelockSeconds: Int = 60 * 60 * 24 * 365,
        sealedArchives: [String] = [],
        beneficiaryName: String = "",
        beneficiaryQueue: String = "",
        blessingClipPath: String? = nil,
        lastHeartbeatAt: Date? = nil,
        releasedAt: Date? = nil
    ) {
        self.heartbeatIntervalHours = max(1, heartbeatIntervalHours)
        self.missedHeartbeatsBeforeRelease = max(1, missedHeartbeatsBeforeRelease)
        self.timelockSeconds = max(60, timelockSeconds)
        self.sealedArchives = sealedArchives
        self.beneficiaryName = beneficiaryName
        self.beneficiaryQueue = beneficiaryQueue
        self.blessingClipPath = blessingClipPath
        self.lastHeartbeatAt = lastHeartbeatAt
        self.releasedAt = releasedAt
    }

    /// Wall-clock moment at which the grace period expires.
    public var releaseDeadline: Date? {
        guard let last = lastHeartbeatAt ?? releasedAt else { return nil }
        let grace = TimeInterval(heartbeatIntervalHours * max(1, missedHeartbeatsBeforeRelease) * 3600)
        return last.addingTimeInterval(grace)
    }

    /// Absolute expiry derived from the hash-chain time lock.
    public var timelockExpiry: Date? {
        guard lastHeartbeatAt != nil || !sealedArchives.isEmpty else { return nil }
        let anchor = lastHeartbeatAt ?? Date()
        return anchor.addingTimeInterval(TimeInterval(timelockSeconds))
    }
}

public struct WarroomConfig: Codable, Sendable, Equatable {
    public var payloadBits: Int
    public var segmentsPerVideo: Int
    public var queueRegistry: [String: Int]
    public var lastTraceHit: String?

    public init(
        payloadBits: Int = 16,
        segmentsPerVideo: Int = 16,
        queueRegistry: [String: Int] = [:],
        lastTraceHit: String? = nil
    ) {
        self.payloadBits = min(max(payloadBits, 8), 32)
        self.segmentsPerVideo = min(max(segmentsPerVideo, 8), 64)
        self.queueRegistry = queueRegistry
        self.lastTraceHit = lastTraceHit
    }
}

public struct MorningTvConfig: Codable, Sendable, Equatable {
    public var fireHour: Int
    public var fireMinute: Int
    public var feeds: [String]
    public var targetMinutes: Int
    public var voiceRef: String
    public var lastBroadcastAt: Date?

    public init(
        fireHour: Int = 6,
        fireMinute: Int = 30,
        feeds: [String] = [
            "https://feeds.bbci.co.uk/news/technology/rss.xml",
            "https://www.reutersagency.com/feed/?best-topics=tech&post_type=best"
        ],
        targetMinutes: Int = 5,
        voiceRef: String = "default",
        lastBroadcastAt: Date? = nil
    ) {
        self.fireHour = min(max(fireHour, 0), 23)
        self.fireMinute = min(max(fireMinute, 0), 59)
        self.feeds = feeds
        self.targetMinutes = min(max(targetMinutes, 1), 15)
        self.voiceRef = voiceRef
        self.lastBroadcastAt = lastBroadcastAt
    }
}

public struct StudioConfig: Codable, Sendable, Equatable {
    public var ingestDirectories: [String]
    public var shredOriginals: Bool
    public var stripGPS: Bool
    public var stripDeviceTags: Bool
    public var anchorStyle: String

    public init(
        ingestDirectories: [String] = [],
        shredOriginals: Bool = true,
        stripGPS: Bool = true,
        stripDeviceTags: Bool = true,
        anchorStyle: String = "studio-neutral"
    ) {
        self.ingestDirectories = ingestDirectories
        self.shredOriginals = shredOriginals
        self.stripGPS = stripGPS
        self.stripDeviceTags = stripDeviceTags
        self.anchorStyle = anchorStyle
    }
}

public struct HealthConfig: Codable, Sendable, Equatable {
    public var referenceRanges: [String: String]
    public var binauralCarrierHz: Double
    public var binauralBeatHz: Double
    public var binauralDurationSeconds: Int
    public var lastReportAt: Date?

    public init(
        referenceRanges: [String: String] = [
            "systolic": "90-120 mmHg",
            "diastolic": "60-80 mmHg",
            "fasting-glucose": "3.9-6.1 mmol/L",
            "ldl": "< 3.4 mmol/L",
            "hdl": "> 1.0 mmol/L"
        ],
        binauralCarrierHz: Double = 200,
        binauralBeatHz: Double = 2.5,
        binauralDurationSeconds: Int = 600,
        lastReportAt: Date? = nil
    ) {
        self.referenceRanges = referenceRanges
        self.binauralCarrierHz = min(max(binauralCarrierHz, 60), 1200)
        self.binauralBeatHz = min(max(binauralBeatHz, 0.5), 40)
        self.binauralDurationSeconds = min(max(binauralDurationSeconds, 10), 7200)
        self.lastReportAt = lastReportAt
    }
}

public struct PaywallConfig: Codable, Sendable, Equatable {
    public var channelName: String
    public var ticketPublicKey: String
    public var redPacketBudgetPoints: Int
    public var verifiedMembers: [String]
    public var lastDropAt: Date?

    public init(
        channelName: String = "",
        ticketPublicKey: String = "",
        redPacketBudgetPoints: Int = 0,
        verifiedMembers: [String] = [],
        lastDropAt: Date? = nil
    ) {
        self.channelName = channelName
        self.ticketPublicKey = ticketPublicKey
        self.redPacketBudgetPoints = max(0, redPacketBudgetPoints)
        self.verifiedMembers = verifiedMembers
        self.lastDropAt = lastDropAt
    }
}

/// The whole document behind wizard step 3, persisted as `config/settings.json`.
public struct NodeSettings: Codable, Sendable, Equatable {
    public var language: ConsoleLanguage
    public var nodeName: String
    public var enginesEnabled: [String: Bool]
    public var autoStartConsole: Bool
    public var launchAtLogin: Bool
    public var mesh: MeshConfig
    public var sentinel: SentinelConfig
    public var ark: ArkConfig
    public var warroom: WarroomConfig
    public var morningTv: MorningTvConfig
    public var studio: StudioConfig
    public var health: HealthConfig
    public var paywall: PaywallConfig
    public var shadowWorkspaces: [String]
    public var llmModelOverride: String
    /// The owner's explicit zero-model switch. Optional so a settings document
    /// written by an earlier build still decodes; absent reads as off.
    public var lightweight: Bool?
    /// When the four-step wizard was last finished (or skipped into lightweight
    /// mode). Absent means "never completed", which is what opens it on first run.
    public var wizardCompletedAt: Date?
    public var privacyBridges: PrivacyBridgeConfig?
    public var hubBridges: HubConfig?
    public var updates: UpdateConfig?
    public var discover: DiscoverConfig?
    public var godsEye: GodsEyeViewConfig?
    public var assistant: AssistantConfig?
    /// Ephemeral compute workspaces. Optional so a document from an earlier
    /// build still decodes; absent reads as disabled.
    public var compute: ComputeConfig?
    /// Optional Delistd connector. Optional like every other feature document:
    /// absent reads as off, and the gate policy is pinned by `DelistdConfig`.
    public var delistd: DelistdConfig?
    /// Optional Frigate/cctvQL vision connector. Absent reads as off; the
    /// approval switch and biometrics policy are pinned by `CctvQLConfig`.
    public var cctvql: CctvQLConfig?
    /// Optional Telegram / WhatsApp / WeCom official bridges. Absent reads as
    /// off; `approvalRequired` is pinned true by `ExternalIMConfig`.
    public var externalIM: ExternalIMConfig?
    /// Native direct video channel delivery mode. Optional so a document from an
    /// earlier build still decodes; absent reads as `dualHybrid`.
    public var videoChannelDeliveryMode: VideoChannelDeliveryMode?
    /// Independent switch for the local direct video channel endpoints. Absent
    /// reads as enabled, gated by [videoChannelDeliveryMode].
    public var directChannelEnabled: Bool?
    public var revision: Int
    public var updatedAt: Date

    public init(
        language: ConsoleLanguage = .system,
        nodeName: String = "POPOPX Node",
        enginesEnabled: [String: Bool] = NodeSettings.defaultEngineSwitches(),
        autoStartConsole: Bool = true,
        launchAtLogin: Bool = false,
        mesh: MeshConfig = MeshConfig(),
        sentinel: SentinelConfig = SentinelConfig(),
        ark: ArkConfig = ArkConfig(),
        warroom: WarroomConfig = WarroomConfig(),
        morningTv: MorningTvConfig = MorningTvConfig(),
        studio: StudioConfig = StudioConfig(),
        health: HealthConfig = HealthConfig(),
        paywall: PaywallConfig = PaywallConfig(),
        shadowWorkspaces: [String] = [],
        llmModelOverride: String = "",
        lightweight: Bool? = nil,
        wizardCompletedAt: Date? = nil,
        privacyBridges: PrivacyBridgeConfig? = nil,
        hubBridges: HubConfig? = nil,
        updates: UpdateConfig? = nil,
        discover: DiscoverConfig? = nil,
        godsEye: GodsEyeViewConfig? = nil,
        assistant: AssistantConfig? = nil,
        compute: ComputeConfig? = nil,
        delistd: DelistdConfig? = nil,
        cctvql: CctvQLConfig? = nil,
        externalIM: ExternalIMConfig? = nil,
        videoChannelDeliveryMode: VideoChannelDeliveryMode? = nil,
        directChannelEnabled: Bool? = nil,
        revision: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.language = language
        self.nodeName = nodeName
        self.enginesEnabled = enginesEnabled
        self.autoStartConsole = autoStartConsole
        self.launchAtLogin = launchAtLogin
        self.mesh = mesh
        self.sentinel = sentinel
        self.ark = ark
        self.warroom = warroom
        self.morningTv = morningTv
        self.studio = studio
        self.health = health
        self.paywall = paywall
        self.shadowWorkspaces = shadowWorkspaces
        self.llmModelOverride = llmModelOverride
        self.lightweight = lightweight
        self.wizardCompletedAt = wizardCompletedAt
        self.privacyBridges = privacyBridges
        self.hubBridges = hubBridges
        self.updates = updates
        self.discover = discover
        self.godsEye = godsEye
        self.assistant = assistant
        self.compute = compute
        self.delistd = delistd
        self.cctvql = cctvql
        self.externalIM = externalIM
        self.videoChannelDeliveryMode = videoChannelDeliveryMode
        self.directChannelEnabled = directChannelEnabled
        self.revision = revision
        self.updatedAt = updatedAt
    }

    public static func defaultEngineSwitches() -> [String: Bool] {
        Dictionary(uniqueKeysWithValues: EngineKind.displayOrder.map { kind in
            (kind.rawValue, kind != .edgeComputeMesh)
        })
    }

    public func isEnabled(_ kind: EngineKind) -> Bool {
        enginesEnabled[kind.rawValue] ?? (kind != .edgeComputeMesh)
    }

    public func withEnabled(_ kind: EngineKind, _ value: Bool) -> NodeSettings {
        var copy = self
        copy.enginesEnabled[kind.rawValue] = value
        return copy
    }

    /// Every engine switch name → on/off pair the console can render directly.
    public var enabledEngineList: [EngineKind] {
        EngineKind.displayOrder.filter { isEnabled($0) }
    }

    /// The bridges as they behave when nothing has been stored yet: everything
    /// off. Reading a missing document as "disabled" is what lets the calendar and
    /// workspace tools stay opt-in across an upgrade.
    public var bridges: PrivacyBridgeConfig { privacyBridges ?? PrivacyBridgeConfig.disabled }

    public func withBridges(_ config: PrivacyBridgeConfig) -> NodeSettings {
        var copy = self
        copy.privacyBridges = config
        return copy
    }

    /// The v1.1 edge-hub switches, read the same way: absent means everything off.
    public var hubs: HubConfig { hubBridges ?? HubConfig.disabled }

    public func withHubs(_ config: HubConfig) -> NodeSettings {
        var copy = self
        copy.hubBridges = config
        return copy
    }

    /// Signed-update switches, read like the bridges: absent means off.
    public var updateConfig: UpdateConfig { updates ?? UpdateConfig.disabled }

    public func withUpdates(_ config: UpdateConfig) -> NodeSettings {
        var copy = self
        copy.updates = config
        return copy
    }

    /// Discover aggregator switches, read like the bridges: absent means off.
    public var discoverConfig: DiscoverConfig { discover ?? DiscoverConfig.disabled }

    public func withDiscover(_ config: DiscoverConfig) -> NodeSettings {
        var copy = self
        copy.discover = config
        return copy
    }

    /// Gods Eye View switches, read like the bridges: absent means off.
    public var godsEyeConfig: GodsEyeViewConfig { godsEye ?? .disabled }

    public func withGodsEye(_ config: GodsEyeViewConfig) -> NodeSettings {
        var copy = self
        copy.godsEye = config
        return copy
    }

    /// The private assistant as it behaves when nothing has been stored yet:
    /// switched off, both loops off, mail off.
    public var assistantConfig: AssistantConfig { assistant ?? .disabled }

    public func withAssistant(_ config: AssistantConfig) -> NodeSettings {
        var copy = self
        copy.assistant = config
        return copy
    }

    /// Ephemeral compute workspaces, read like every other feature: absent means
    /// off, so upgrading a node never turns it into a worker by default.
    public var computeConfig: ComputeConfig { compute ?? .disabled }

    public func withCompute(_ config: ComputeConfig) -> NodeSettings {
        var copy = self
        copy.compute = config
        return copy
    }

    /// The Delistd connector, read like every other feature: absent means off.
    public var delistdConfig: DelistdConfig { delistd ?? .disabled }

    public func withDelistd(_ config: DelistdConfig) -> NodeSettings {
        var copy = self
        copy.delistd = config
        return copy
    }

    /// The Frigate/cctvQL connector, read like every other feature: absent means
    /// off.
    public var cctvqlConfig: CctvQLConfig { cctvql ?? .disabled }

    public func withCctvql(_ config: CctvQLConfig) -> NodeSettings {
        var copy = self
        copy.cctvql = config
        return copy
    }

    /// The external-IM bridges, read like every other feature: absent means off.
    public var externalIMConfig: ExternalIMConfig { externalIM ?? .disabled }

    public func withExternalIM(_ config: ExternalIMConfig) -> NodeSettings {
        var copy = self
        copy.externalIM = config
        return copy
    }

    /// Absent reads as the recommended dual-hybrid mode.
    public var resolvedVideoChannelDeliveryMode: VideoChannelDeliveryMode {
        videoChannelDeliveryMode ?? .dualHybrid
    }

    public func withVideoChannelDeliveryMode(_ mode: VideoChannelDeliveryMode) -> NodeSettings {
        var copy = self
        copy.videoChannelDeliveryMode = mode
        return copy
    }

    public var isDirectChannelEnabled: Bool { directChannelEnabled ?? true }

    public func withDirectChannelEnabled(_ enabled: Bool) -> NodeSettings {
        var copy = self
        copy.directChannelEnabled = enabled
        return copy
    }

    /// The zero-model switch, read like the bridges: absent means "AI enhanced".
    public var isLightweight: Bool { lightweight ?? false }

    public func withLightweight(_ value: Bool, now: Date = Date()) -> NodeSettings {
        var copy = self
        copy.lightweight = value
        copy.updatedAt = now
        return copy
    }

    /// True once the wizard has been finished or deliberately skipped.
    public var wizardCompleted: Bool { wizardCompletedAt != nil }

    public func withWizardCompleted(_ date: Date = Date()) -> NodeSettings {
        var copy = self
        copy.wizardCompletedAt = date
        copy.updatedAt = date
        return copy
    }
}

// MARK: - Privacy bridges

/// The raw-data capabilities the node may exercise on the owner's behalf, and the
/// availability defaults the calendar tool applies when a caller leaves a probe
/// field out.
///
/// Every capability starts closed and stays closed until the owner flips it in the
/// console, because each one grants access to data that never leaves this Mac:
/// calendar detail, and the file contents inside the authorized directories.
public struct PrivacyBridgeConfig: Codable, Sendable, Equatable {
    /// Hard ceiling on authorized directories. Three is enough for the
    /// "Documents / Projects / Desktop" case and keeps the review surface small.
    public static let maximumDirectories = 3

    public var allowCalendarAccess: Bool
    public var allowWorkspaceRead: Bool
    public var allowWorkspaceWrite: Bool
    /// User-shaped paths (`~/Documents/POPOPX-Workspace`), resolved at use time.
    /// Storing the raw text rather than a resolved URL keeps a settings document
    /// portable across machines and users.
    public var workspaceDirectories: [String]
    /// Empty means "the Mac's current zone", resolved per call rather than frozen
    /// into the settings document.
    public var timezoneIdentifier: String
    public var workingStartHour: Int
    public var workingEndHour: Int
    /// ISO weekday numbers, 1 = Monday … 7 = Sunday.
    public var workdays: [Int]
    public var blockLunch: Bool
    public var lunchStartHour: Int
    public var lunchEndHour: Int
    public var bufferMinutes: Int
    public var defaultDurationMinutes: Int
    /// macOS Notification Center reminder for a new proposal. Tests and headless
    /// runs turn this off; nothing else depends on it.
    public var notifyOnProposal: Bool
    /// Template for the call link written into a created event's `LOCATION` and
    /// `DESCRIPTION`, with `{ref}` and `{node}` placeholders — empty means the tool
    /// proposes meetings without a link.
    ///
    /// A template rather than a constant because the node does not own the call
    /// scheme: minting a plausible `https://…` link here would put a dead button in
    /// the owner's calendar, and the operator pastes their real one once.
    public var callLinkTemplate: String

    public init(
        allowCalendarAccess: Bool = false,
        allowWorkspaceRead: Bool = false,
        allowWorkspaceWrite: Bool = false,
        workspaceDirectories: [String] = [],
        timezoneIdentifier: String = "",
        workingStartHour: Int = 9,
        workingEndHour: Int = 18,
        workdays: [Int] = [1, 2, 3, 4, 5],
        blockLunch: Bool = false,
        lunchStartHour: Int = 12,
        lunchEndHour: Int = 13,
        bufferMinutes: Int = 0,
        defaultDurationMinutes: Int = 30,
        notifyOnProposal: Bool = true,
        callLinkTemplate: String = ""
    ) {
        self.allowCalendarAccess = allowCalendarAccess
        self.allowWorkspaceRead = allowWorkspaceRead
        self.allowWorkspaceWrite = allowWorkspaceWrite
        self.workspaceDirectories = workspaceDirectories
        self.timezoneIdentifier = timezoneIdentifier
        self.workingStartHour = workingStartHour
        self.workingEndHour = workingEndHour
        self.workdays = workdays
        self.blockLunch = blockLunch
        self.lunchStartHour = lunchStartHour
        self.lunchEndHour = lunchEndHour
        self.bufferMinutes = bufferMinutes
        self.defaultDurationMinutes = defaultDurationMinutes
        self.notifyOnProposal = notifyOnProposal
        self.callLinkTemplate = callLinkTemplate
    }

    public static let disabled = PrivacyBridgeConfig()

    /// Clamped copy: the tools read hours and minutes straight from this, so the
    /// bounds are enforced once, on the way in, instead of at every call site.
    public var normalised: PrivacyBridgeConfig {
        var copy = self
        copy.workspaceDirectories = copy.workspaceDirectories
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // The ceiling is enforced once, here, so no call site has to remember it and a
        // hand-edited settings document cannot widen the readable set past three.
        if copy.workspaceDirectories.count > Self.maximumDirectories {
            copy.workspaceDirectories = Array(copy.workspaceDirectories.prefix(Self.maximumDirectories))
        }
        copy.workingStartHour = min(max(copy.workingStartHour, 0), 23)
        copy.workingEndHour = min(max(copy.workingEndHour, 1), 24)
        if copy.workingEndHour <= copy.workingStartHour { copy.workingEndHour = copy.workingStartHour + 1 }
        copy.lunchStartHour = min(max(copy.lunchStartHour, 0), 23)
        copy.lunchEndHour = min(max(copy.lunchEndHour, 1), 24)
        if copy.lunchEndHour <= copy.lunchStartHour { copy.lunchEndHour = copy.lunchStartHour + 1 }
        copy.workdays = Array(Set(copy.workdays.filter { (1...7).contains($0) })).sorted()
        copy.bufferMinutes = min(max(copy.bufferMinutes, 0), 240)
        copy.defaultDurationMinutes = min(max(copy.defaultDurationMinutes, 5), 720)
        copy.callLinkTemplate = String(copy.callLinkTemplate.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
        return copy
    }
}

// MARK: - Console language

/// Simplified → Traditional conversion with Apple's own converter, so the node
/// can serve a Traditional interface from the one Chinese catalog it maintains
/// instead of keeping a second copy of every string to drift.
///
/// The conversion is character-wise. That is right for nearly all of this
/// product's wording and wrong for a small class of one-character-two-words
/// cases, and for one variant: the converter answers 启 with 啓, while the
/// standard Traditional form used by macOS's own UI is 啟. Everything the audit
/// of the shipped strings found is listed in `fixUps` and asserted in
/// `MacNodeContractTests`, so the guesswork is visible rather than silent.
public enum TraditionalChinese {
    /// `simplified` must be the node's own `zh` copy, not arbitrary text: the
    /// fix-up table is keyed on phrases from that copy.
    public static func render(_ simplified: String) -> String {
        guard simplified.rangeOfCharacter(from: Self.hanzi) != nil else { return simplified }
        let buffer = NSMutableString(string: simplified) as CFMutableString
        guard CFStringTransform(buffer, nil, Self.transformName as CFString, false) else {
            return simplified
        }
        var converted = buffer as String
        for (wrong, right) in fixUps where converted.contains(wrong) {
            converted = converted.replacingOccurrences(of: wrong, with: right)
        }
        return converted
    }

    /// `CFStringTransform` names its conversions by string, not by constant, so
    /// the spelling is a value rather than a symbol — and the probe in the test
    /// target proves it resolves instead of silently returning the input.
    static let transformName = "Hans-Hant"

    static let hanzi = CharacterSet(charactersIn: "\u{4E00}"..."\u{9FFF}")

    /// Post-conversion corrections. Each entry is a finding from auditing the
    /// shipped `zh` copy with the same probe `MacNodeContractTests` runs, not a
    /// guess at what the converter might get wrong.
    ///
    /// Auditing the shipped Chinese surface once — 289 console catalog rows and
    /// 19 menu labels converted and read back, with the 10 engine names and the
    /// checklist titles covered by `MacNodeContractTests` — found one systematic
    /// error: the converter answers 启 with the variant 啓, while the
    /// standard Traditional form, the one macOS's own Traditional UI uses, is 啟
    /// (啟動, 開啟, 啟用). The second entry came with the model catalog: 内存准入
    /// is the standard Simplified term for admission control, and 准 survives the
    /// converter untouched because it is a valid Traditional character in its own
    /// right (批准) — but "admission" is written 準入. Word-dependent characters
    /// that would need a further fix-up (皇**后**, **后**妃, 天**后**, 头**发**,
    /// 面**粉**, 台**风**) do not occur in this copy, and the words that do occur
    /// convert the way a Traditional reader expects: 复制→複製, 控制/限制→unchanged,
    /// 平台→平台, 界面→界面, 里面→這裡, 空闲→空閒, 恢复→恢復, 剩余→剩餘.
    public static let fixUps: [(wrong: String, right: String)] = [
        ("啓", "啟"),
        ("准入", "準入")
    ]
}

/// The languages the node can present. The base set is the *same set* as the
/// POPOPX iOS app — `apps/ios/POPOPX.xcodeproj` `knownRegions` minus `Base` (an
/// Xcode artefact, not a locale), i.e. the 17 `.lproj` directories the phone
/// ships — plus `zh-Hant`, which the phone does not have and the node derives
/// from its own Simplified catalog, plus the three console languages added on
/// 2026-11-27 (Brazilian Portuguese, Korean and Arabic) that the phone does not
/// ship yet. The raw values are those same BCP-47 tags, so a pairing between
/// phone and node never has to translate a language code, and the `zh`
/// spelling used by the earlier draft is gone: the iOS catalog is `zh-Hans`,
/// and `Locale`/`Bundle` hand back `zh-Hans`, never `zh`.
///
/// The iOS app itself has no in-app switcher — since 2026-11 the only entry
/// point is the per-app system setting (`Me → General → Display language`),
/// read through `Bundle.main.preferredLocalizations`. `.system` reproduces
/// that behaviour for the node: it follows the Mac's own language for this
/// app and stores nothing but the intent.
public enum ConsoleLanguage: String, Codable, Sendable, CaseIterable, Equatable {
    /// Follow the Mac's per-app language, exactly like the iOS app does.
    case system = "system"

    case chineseSimplified = "zh-Hans"
    /// The one language the node offers and the phone does not: POPOPX iOS
    /// ships a single `zh-Hans` catalog, so a Traditional-Chinese iPhone falls
    /// back to English there. Here it is served properly, converted from the
    /// Simplified copy with Apple's own converter (see `TraditionalChinese`).
    case chineseTraditional = "zh-Hant"
    case english = "en"
    case russian = "ru"
    case german = "de"
    case french = "fr"
    case italian = "it"
    case dutch = "nl"
    case czech = "cs"
    case spanish = "es"
    case polish = "pl"
    case japanese = "ja"
    case thai = "th"
    case finnish = "fi"
    case ukrainian = "uk"
    case bulgarian = "bg"
    case turkish = "tr"
    case hungarian = "hu"
    case portugueseBrazil = "pt-BR"
    case korean = "ko"
    case arabic = "ar"

    /// Picker order: follow-the-system, then the three regions the node serves
    /// in Chinese or English from its own catalogs (the two proof-read ones
    /// and the derived Traditional one), then the remaining iOS regions in
    /// exactly the relative order the target's `knownRegions` lists them
    /// (en, ru, de, fr, it, nl, cs, zh-Hans, es, pl, ja, th, fi, uk, bg, tr, hu
    /// with `Base` dropped, since `Base` is an Xcode folder and not a
    /// language), and finally the three console translations added on
    /// 2026-11-27. Kept as an explicit array because `allCases` from
    /// `CaseIterable` would silently change if a case were inserted in the
    /// middle of the enum.
    public static let displayOrder: [ConsoleLanguage] = [
        .system, .chineseSimplified, .chineseTraditional, .english, .russian, .german, .french, .italian,
        .dutch, .czech, .spanish, .polish, .japanese, .thai, .finnish, .ukrainian,
        .bulgarian, .turkish, .hungarian, .portugueseBrazil, .korean, .arabic
    ]

    /// Locales whose endonym is used as the picker label, the same mechanism
    /// the iOS app uses (`Locale.localizedString(forIdentifier:)`) but pinned
    /// so the list never re-labels itself while the user is reading it.
    public var nativeName: String {
        switch self {
        case .system: return "系统 / System"
        case .chineseSimplified: return "简体中文"
        case .chineseTraditional: return "繁體中文"
        case .english: return "English"
        case .russian: return "Русский"
        case .german: return "Deutsch"
        case .french: return "Français"
        case .italian: return "Italiano"
        case .dutch: return "Nederlands"
        case .czech: return "Čeština"
        case .spanish: return "Español"
        case .polish: return "Polski"
        case .japanese: return "日本語"
        case .thai: return "ไทย"
        case .finnish: return "Suomi"
        case .ukrainian: return "Українська"
        case .bulgarian: return "Български"
        case .turkish: return "Türkçe"
        case .hungarian: return "Magyar"
        case .portugueseBrazil: return "Português (Brasil)"
        case .korean: return "한국어"
        case .arabic: return "العربية"
        }
    }

    /// The language the *interface* is rendered in. Both Chinese scripts read
    /// Chinese copy — they differ only in which glyph set they are shown in —
    /// and every other locale in this list selects English for copy that is
    /// composed on the node side (menu bar, engines, pushes): only the web
    /// console has hand-written catalogs for pt-BR, ko and ar. `isChinese` is
    /// what the report templates and the local-model prompts key off, so a
    /// Russian or Japanese console is honest about which catalog it is showing
    /// rather than half-translating.
    public var isChinese: Bool {
        resolved == .chineseSimplified || resolved == .chineseTraditional
    }

    /// The single place catalog-less regions are resolved: the node writes two
    /// proof-read strings and derives the third, so Simplified selects `zh`,
    /// Traditional selects the converted `zh`, and the other regions select
    /// English. Both the menu bar and the engines call this, which is how the
    /// app and the console can never disagree about what a language means.
    public func text(zh: String, en: String) -> String {
        switch resolved {
        case .chineseSimplified: return zh
        case .chineseTraditional: return TraditionalChinese.render(zh)
        default: return en
        }
    }

    /// Locales whose console copy is hand-maintained next to the code. The
    /// picker still offers every iOS region, and the page says plainly that the
    /// rest render from the English catalog — inventing the remaining
    /// unreviewed catalogs would look complete and read badly.
    public static let curated: Set<ConsoleLanguage> = [.chineseSimplified, .english]

    /// Locales whose catalog the node derives instead of typing out:
    /// Traditional Chinese is converted from the Simplified one by Apple's own
    /// `CFStringTransform` (see `TraditionalChinese`), so it reads as a real
    /// catalog without pretending to be a human translation.
    public static let derived: Set<ConsoleLanguage> = [.chineseTraditional]

    /// Locales whose console catalog was translated in full on 2026-11-27
    /// (Brazilian Portuguese, Korean, Arabic). They are typed out next to the
    /// Simplified/English rows and pinned to the same key set by
    /// `MacNodeContractTests`; they are not part of `curated`, because that
    /// set is the copy the node itself authors for its own surfaces, and the
    /// three new catalogs cover the web console only.
    public static let translated: Set<ConsoleLanguage> = [.portugueseBrazil, .korean, .arabic]

    public var isCurated: Bool { Self.curated.contains(self) }

    /// What the page and the notice check: does this language get its own
    /// strings, hand-written or derived?
    public var hasCatalog: Bool {
        Self.curated.contains(self) || Self.derived.contains(self) || Self.translated.contains(self)
    }

    /// Which catalog actually paints the interface for this choice.
    public var catalogKey: String {
        switch resolved {
        case .chineseSimplified: return "zh"
        case .chineseTraditional: return "zhHant"
        case .portugueseBrazil: return "ptBR"
        case .korean: return "ko"
        case .arabic: return "ar"
        default: return "en"
        }
    }

    /// Arabic is the one right-to-left language in the list. The page sets
    /// `dir="rtl"` on its root when this is true; nothing else changes the
    /// document's direction.
    public var isRightToLeft: Bool {
        resolved == .arabic
    }

    /// The label shown in the menu bar and the console chip.
    public var shortLabel: String {
        switch self {
        case .system: return "系统"
        case .chineseSimplified: return "中文"
        case .chineseTraditional: return "繁"
        case .english: return "EN"
        default: return rawValue.uppercased()
        }
    }

    /// `.system` becomes a concrete language; every other case is itself.
    public var resolved: ConsoleLanguage {
        self == .system ? ConsoleLanguage.matchingCurrentSystemLocale() : self
    }

    /// BCP-47 tag for `Locale`/HTML `lang` attributes.
    public var localeIdentifier: String {
        switch self {
        case .system: return resolved.localeIdentifier
        case .chineseSimplified: return "zh-Hans-CN"
        case .chineseTraditional: return "zh-Hant-TW"
        default: return rawValue
        }
    }

    /// The name handed to the local model so generated briefings, scripts and
    /// news read in the owner's language even where no UI catalog exists.
    public var modelLanguageDirective: String {
        switch resolved {
        case .chineseSimplified: return "Write in Simplified Chinese (简体中文)."
        case .chineseTraditional: return "Write in Traditional Chinese (繁體中文)."
        case .english: return "Write in English."
        case let other: return "Write in \(other.nativeName) (script of that language); keep file names, numbers and tool paths unchanged."
        }
    }

    /// The rule iOS applies when it picks a catalog: match the exact tag, then
    /// the primary subtag, then give up rather than invent a language. Unknown
    /// codes return nil so the caller can keep walking the owner's preference
    /// list — the node only ever returns a case the iOS app also ships.
    public static func matching(_ identifier: String) -> ConsoleLanguage? {
        let normalised = identifier
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "@")
            .first
            .map(String.init) ?? identifier
        let lowered = normalised.lowercased()
        if let exact = ConsoleLanguage(rawValue: trimCase(normalised)) { return exact }
        // Script first: the node serves both Chinese catalogs, so `zh-Hant-TW`
        // must not be folded into Simplified, and `zh-CN` must not reach
        // Traditional. A bare `zh` follows the phone, whose only Chinese
        // catalog is `zh-Hans`.
        if lowered.hasPrefix("zh-hant") || lowered.hasPrefix("zh-tw") { return .chineseTraditional }
        if lowered == "zh" || lowered.hasPrefix("zh-") { return .chineseSimplified }
        // `trimCase` normalises a script subtag (`zh-Hans`), not a region one,
        // so `pt-BR` reached here as `pt-Br` and fell through to the primary
        // subtag, which has no case of its own. BCP-47 tags are
        // case-insensitive, so fold the whole tag before giving up.
        if let folded = ConsoleLanguage.allCases.first(where: { $0.rawValue.lowercased() == lowered }) {
            return folded
        }
        let primary = lowered.split(separator: "-").first.map(String.init) ?? lowered
        return ConsoleLanguage(rawValue: primary)
    }

    /// The same rule iOS applies, because there is no in-app switcher in either
    /// app: walk the owner's ordered language preferences and take the first one
    /// the 17-region list can serve; if none matches, fall back to the system
    /// locale's own tag. This node ships no `.lproj` catalogs, so
    /// `Bundle.main.preferredLocalizations` would answer with the development
    /// region for everyone and every non-English owner would silently get
    /// English — which is precisely the drift this function exists to prevent.
    public static func matchingCurrentSystemLocale() -> ConsoleLanguage {
        for tag in Locale.preferredLanguages {
            if let hit = matching(tag) { return hit }
        }
        for candidate in [
            Locale.current.identifier,
            Locale.current.language.languageCode?.identifier ?? "",
            Bundle.main.preferredLocalizations.first ?? "",
            "en"
        ] {
            if let hit = matching(candidate) { return hit }
        }
        return .english
    }

    /// `zh-hans` → `zh-Hans`: the stored tag must be the iOS catalog spelling,
    /// not a lowercased guess, or the phone and the node disagree on the code.
    private static func trimCase(_ text: String) -> String {
        let parts = text.split(separator: "-", omittingEmptySubsequences: true)
        guard let head = parts.first else { return text }
        let rest = parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
        return ([head.lowercased()] + rest).joined(separator: "-")
    }
}

// MARK: - Mesh accounting

public struct MeshJob: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var requestedBy: String
    public var kind: String
    public var memoryCapGB: Int
    public var maxSeconds: Int
    public var rewardPoints: Int
    public var state: StepState
    public var sandboxPath: String
    public var acceptedAt: Date
    public var finishedAt: Date?
    public var sha256: String?

    public init(
        id: String = UUID().uuidString,
        requestedBy: String,
        kind: String,
        memoryCapGB: Int,
        maxSeconds: Int,
        rewardPoints: Int,
        state: StepState = .pending,
        sandboxPath: String = "",
        acceptedAt: Date = Date(),
        finishedAt: Date? = nil,
        sha256: String? = nil
    ) {
        self.id = id
        self.requestedBy = requestedBy
        self.kind = kind
        self.memoryCapGB = memoryCapGB
        self.maxSeconds = maxSeconds
        self.rewardPoints = rewardPoints
        self.state = state
        self.sandboxPath = sandboxPath
        self.acceptedAt = acceptedAt
        self.finishedAt = finishedAt
        self.sha256 = sha256
    }
}

public struct MeshSummary: Codable, Sendable, Equatable {
    public var sharingEnabled: Bool
    public var acceptingNow: Bool
    public var activeJobs: Int
    public var completedJobs: Int
    public var accruedPoints: Int
    public var pendingSettlementPoints: Int
    public var sandboxBytesUsed: Int64
    public var nextWindowLabel: String?

    public init(
        sharingEnabled: Bool = false,
        acceptingNow: Bool = false,
        activeJobs: Int = 0,
        completedJobs: Int = 0,
        accruedPoints: Int = 0,
        pendingSettlementPoints: Int = 0,
        sandboxBytesUsed: Int64 = 0,
        nextWindowLabel: String? = nil
    ) {
        self.sharingEnabled = sharingEnabled
        self.acceptingNow = acceptingNow
        self.activeJobs = activeJobs
        self.completedJobs = completedJobs
        self.accruedPoints = accruedPoints
        self.pendingSettlementPoints = pendingSettlementPoints
        self.sandboxBytesUsed = sandboxBytesUsed
        self.nextWindowLabel = nextWindowLabel
    }
}

// MARK: - Sentinel audit trail

/// One deterministic lockdown row — the point of `phantom_sentinel` is that this
/// table is explainable without ever mentioning a model.
public struct LockdownReceipt: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(triggeredAt.timeIntervalSince1970)-\(UUID().uuidString.prefix(6))" }
    public var trigger: String
    public var clipboardCleared: Bool
    public var unmounted: [String]
    public var mountFailures: [String]
    public var screenLocked: Bool
    public var displaysSlept: Bool
    public var webhookStatus: Int?
    public var webhookTarget: String?
    public var elapsedMs: Int
    public var modelInvolved: Bool
    public var triggeredAt: Date
    /// `paired_device` or `local_console`; nil on rows written before the gate
    /// order existed (they are kept, not reinterpreted).
    public var caller: String?
    /// Irreversible steps the trigger would have run but did not, because no
    /// one-shot approval backed them. Empty means nothing was withheld.
    public var deferredActions: [String]?
    /// The consumed one-shot approval id, when the trigger redeemed one.
    public var approvalID: String?
    /// The owner's explicit emergency-shortcut posture at execution time.
    public var emergencyShortcut: Bool?

    public init(
        trigger: String,
        clipboardCleared: Bool,
        unmounted: [String],
        mountFailures: [String] = [],
        screenLocked: Bool,
        displaysSlept: Bool = false,
        webhookStatus: Int? = nil,
        webhookTarget: String? = nil,
        elapsedMs: Int,
        modelInvolved: Bool = false,
        triggeredAt: Date = Date(),
        caller: String? = nil,
        deferredActions: [String]? = nil,
        approvalID: String? = nil,
        emergencyShortcut: Bool? = nil
    ) {
        self.trigger = trigger
        self.clipboardCleared = clipboardCleared
        self.unmounted = unmounted
        self.mountFailures = mountFailures
        self.screenLocked = screenLocked
        self.displaysSlept = displaysSlept
        self.webhookStatus = webhookStatus
        self.webhookTarget = webhookTarget
        self.elapsedMs = elapsedMs
        self.modelInvolved = modelInvolved
        self.triggeredAt = triggeredAt
        self.caller = caller
        self.deferredActions = deferredActions
        self.approvalID = approvalID
        self.emergencyShortcut = emergencyShortcut
    }
}

// MARK: - Time-locked vault

public struct TimelockEnvelope: Codable, Sendable, Equatable {
    public var id: String
    public var label: String
    public var path: String
    public var rounds: Int
    public var derivedKeyFingerprint: String
    public var sealedAt: Date
    public var earliestOpenAt: Date
    public var released: Bool

    public init(
        id: String = UUID().uuidString,
        label: String,
        path: String,
        rounds: Int,
        derivedKeyFingerprint: String,
        sealedAt: Date,
        earliestOpenAt: Date,
        released: Bool = false
    ) {
        self.id = id
        self.label = label
        self.path = path
        self.rounds = rounds
        self.derivedKeyFingerprint = derivedKeyFingerprint
        self.sealedAt = sealedAt
        self.earliestOpenAt = earliestOpenAt
        self.released = released
    }

    public func isUnlockable(at now: Date = Date()) -> Bool { now >= earliestOpenAt }
}

// MARK: - SSE / event bus

/// Everything the browser console subscribes to on `GET /api/events`.
public struct ConsoleEvent: Codable, Sendable, Equatable {
    public enum Channel: String, Codable, Sendable, CaseIterable {
        case install
        case pairing
        case engine
        case bridge
        case result
        case mesh
        case sentinel
        case settings
        case privacy
        case update
        case discover
        case system
    }

    public var channel: Channel
    public var level: EventLevel
    public var message: String
    public var at: Date
    public var payload: [String: JSONValue]

    public init(
        channel: Channel,
        level: EventLevel = .info,
        message: String,
        at: Date = Date(),
        payload: [String: JSONValue] = [:]
    ) {
        self.channel = channel
        self.level = level
        self.message = message
        self.at = at
        self.payload = payload
    }

    /// Wire form for the menu's one-line status.
    public var line: String { "\(at.ppxClock) \(level.glyph) [\(channel.rawValue)] \(message)" }
}

// MARK: - Snapshot

/// The single JSON document the SPA renders from. Refreshed on `GET /api/snapshot`
/// and implicitly after every mutation.
public struct ConsoleSnapshot: Codable, Sendable, Equatable {
    public var node: NodeIdentity
    public var version: String
    public var serverTime: Date
    public var hardware: MacHardwareProfile
    public var plan: ModelPlan
    public var load: SystemLoad
    public var toolchain: [ToolchainProbe]
    public var install: InstallState
    public var bridge: BridgeStatus
    public var pairing: PairingOffer?
    public var pairedDevices: [PairedDevice]
    public var descriptors: [EngineDescriptor]
    public var engines: [EngineRuntime]
    public var settings: NodeSettings
    public var mesh: MeshSummary
    public var recentResults: [CommandResult]
    public var lockdowns: [LockdownReceipt]
    public var vaults: [TimelockEnvelope]
    public var consoleURL: String
    public var eventsBacklog: [ConsoleEvent]
    public var privacy: PrivacyBridgeSnapshot
    public var update: UpdateSnapshot
    public var discover: DiscoverSnapshot
    public var godsEye: GodsEyeViewSnapshot
    public var assistant: AssistantSnapshot
    public var watchdog: SystemWatchdogCard
    public var model: LocalModelCard
    public var compute: ComputeSnapshot
    public var delistd: DelistdSnapshot
    public var cctvql: CctvQLSnapshot
    public var externalIM: ExternalIMSnapshot
    public var deviceRegistry: DeviceRegistrySnapshot
    public var resourcePolicy: ResourcePolicySnapshot
    public var agentLeases: AgentLeaseSnapshot
    public var hardwareBench: HardwareBenchSnapshot

    public init(
        node: NodeIdentity,
        hardware: MacHardwareProfile,
        plan: ModelPlan,
        load: SystemLoad,
        toolchain: [ToolchainProbe],
        install: InstallState,
        bridge: BridgeStatus,
        pairing: PairingOffer?,
        pairedDevices: [PairedDevice],
        descriptors: [EngineDescriptor],
        engines: [EngineRuntime],
        settings: NodeSettings,
        mesh: MeshSummary,
        recentResults: [CommandResult],
        lockdowns: [LockdownReceipt],
        vaults: [TimelockEnvelope],
        consoleURL: String,
        eventsBacklog: [ConsoleEvent] = [],
        privacy: PrivacyBridgeSnapshot = PrivacyBridgeSnapshot.empty,
        update: UpdateSnapshot = .disabled,
        discover: DiscoverSnapshot = .disabled,
        godsEye: GodsEyeViewSnapshot = .disabled,
        assistant: AssistantSnapshot = .empty,
        watchdog: SystemWatchdogCard = .disabled,
        model: LocalModelCard = .idle,
        compute: ComputeSnapshot = .disabled,
        delistd: DelistdSnapshot = .disabled,
        cctvql: CctvQLSnapshot = .disabled,
        externalIM: ExternalIMSnapshot = .disabled,
        deviceRegistry: DeviceRegistrySnapshot = .disabled,
        resourcePolicy: ResourcePolicySnapshot = .disabled,
        agentLeases: AgentLeaseSnapshot = .disabled,
        hardwareBench: HardwareBenchSnapshot = .disabled
    ) {
        self.node = node
        self.version = NodeVersion.current.semanticString
        self.serverTime = Date()
        self.hardware = hardware
        self.plan = plan
        self.load = load
        self.toolchain = toolchain
        self.install = install
        self.bridge = bridge
        self.pairing = pairing
        self.pairedDevices = pairedDevices
        self.descriptors = descriptors
        self.engines = engines
        self.settings = settings
        self.mesh = mesh
        self.recentResults = recentResults
        self.lockdowns = lockdowns
        self.vaults = vaults
        self.consoleURL = consoleURL
        self.eventsBacklog = eventsBacklog
        self.privacy = privacy
        self.update = update
        self.discover = discover
        self.godsEye = godsEye
        self.assistant = assistant
        self.watchdog = watchdog
        self.model = model
        self.compute = compute
        self.delistd = delistd
        self.cctvql = cctvql
        self.externalIM = externalIM
        self.deviceRegistry = deviceRegistry
        self.resourcePolicy = resourcePolicy
        self.agentLeases = agentLeases
        self.hardwareBench = hardwareBench
    }
}

// MARK: - Privacy bridge snapshot

/// What the 「隐私授权与协作桥接」 panel renders: the switch state, the proposals
/// waiting on a click, and the tail of the audit log.
///
/// Nothing in here can carry calendar or file text from the owner's own data. The
/// only free strings are the ones the node or the assistant authored inside a
/// proposal, which is the whole point of the ledger: an approval always shows its
/// own payload.
public struct PrivacyBridgeSnapshot: Codable, Sendable, Equatable {
    public var calendarAllowed: Bool
    public var workspaceReadAllowed: Bool
    public var workspaceWriteAllowed: Bool
    /// macOS's own answer for the calendar permission — `notDetermined`,
    /// `authorized`, `denied`, `restricted`. Read-only: the node cannot revoke a
    /// TCC decision, so the console shows the state and the button that asks.
    public var eventAuthorization: String
    public var directories: [String]
    /// Directories that currently exist and are reachable, as `~`-anonymised paths.
    public var reachableDirectories: [String]
    public var pendingProposals: [PrivacyProposalCard]
    public var bookings: [PrivacyBookingCard]
    public var auditLog: [PrivacyAuditRow]
    public var notifyOnProposal: Bool
    /// The config the bridge is actually running, so the console can edit a real
    /// document instead of a JavaScript restatement of Swift's defaults. A settings
    /// file may legitimately omit `privacyBridges`; this never does.
    public var bridges: PrivacyBridgeConfig
    /// How many directories the node will keep, so the panel caps its own input with the
    /// number the engine enforces instead of a copy that can drift.
    public var directoryCeiling: Int

    public init(
        calendarAllowed: Bool = false,
        workspaceReadAllowed: Bool = false,
        workspaceWriteAllowed: Bool = false,
        eventAuthorization: String = PrivacyAuthorization.notDetermined,
        directories: [String] = [],
        reachableDirectories: [String] = [],
        pendingProposals: [PrivacyProposalCard] = [],
        bookings: [PrivacyBookingCard] = [],
        auditLog: [PrivacyAuditRow] = [],
        notifyOnProposal: Bool = true,
        bridges: PrivacyBridgeConfig = PrivacyBridgeConfig.disabled,
        directoryCeiling: Int = PrivacyBridgeConfig.maximumDirectories
    ) {
        self.calendarAllowed = calendarAllowed
        self.workspaceReadAllowed = workspaceReadAllowed
        self.workspaceWriteAllowed = workspaceWriteAllowed
        self.eventAuthorization = eventAuthorization
        self.directories = directories
        self.reachableDirectories = reachableDirectories
        self.pendingProposals = pendingProposals
        self.bookings = bookings
        self.auditLog = auditLog
        self.notifyOnProposal = notifyOnProposal
        self.bridges = bridges
        self.directoryCeiling = directoryCeiling
    }

    public static let empty = PrivacyBridgeSnapshot()
}

/// The TCC states the console can display, spelled the way EventKit names them so
/// the string needs no translation table to stay honest.
public enum PrivacyAuthorization {
    public static let notDetermined = "notDetermined"
    public static let authorized = "authorized"
    public static let denied = "denied"
    public static let restricted = "restricted"
    public static let fullAccess = "fullAccess"
    public static let writeOnly = "writeAccess"
}

/// One pending proposal, in the form the console and the phone card both render.
public struct PrivacyProposalCard: Codable, Sendable, Equatable {
    public var id: String
    public var domain: String
    public var action: String
    public var title: String
    public var detail: String
    public var startISO: String
    public var endISO: String
    public var bookingRef: String
    public var path: String
    public var state: String
    public var expiresISO: String
    public var secondsLeft: Int
    public var canApprove: Bool

    public init(
        id: String,
        domain: String,
        action: String,
        title: String = "",
        detail: String = "",
        startISO: String = "",
        endISO: String = "",
        bookingRef: String = "",
        path: String = "",
        state: String = "pending_user_approval",
        expiresISO: String = "",
        secondsLeft: Int = 0,
        canApprove: Bool = true
    ) {
        self.id = id
        self.domain = domain
        self.action = action
        self.title = title
        self.detail = detail
        self.startISO = startISO
        self.endISO = endISO
        self.bookingRef = bookingRef
        self.path = path
        self.state = state
        self.expiresISO = expiresISO
        self.secondsLeft = secondsLeft
        self.canApprove = canApprove
    }
}

/// A POPOPX-created booking, from the local ledger. `title` is text this node
/// authored, never text read back out of the owner's calendar.
public struct PrivacyBookingCard: Codable, Sendable, Equatable {
    public var ref: String
    public var action: String
    public var title: String
    public var startISO: String
    public var endISO: String
    public var sequence: Int

    public init(
        ref: String,
        action: String,
        title: String = "",
        startISO: String = "",
        endISO: String = "",
        sequence: Int = 0
    ) {
        self.ref = ref
        self.action = action
        self.title = title
        self.startISO = startISO
        self.endISO = endISO
        self.sequence = sequence
    }
}

/// One audit row. Refs and results only — the log is the file a user pastes into a
/// support thread, so it must be structurally incapable of leaking a schedule.
public struct PrivacyAuditRow: Codable, Sendable, Equatable {
    public var at: String
    public var domain: String
    public var action: String
    public var outcome: String
    public var detail: String

    public init(at: String, domain: String, action: String, outcome: String, detail: String = "") {
        self.at = at
        self.domain = domain
        self.action = action
        self.outcome = outcome
        self.detail = detail
    }
}

// MARK: - Paths

/// Every writable location on the machine, derived from the running user.
/// Nothing here is ever hardcoded, so the package stays safe to open-source.
public enum AppPaths {
    public static let appName = "POPOPX Mac Node"
    public static let bundleName = "PopopxMacNode"

    public static let fileManager = FileManager.default

    /// `~/Library/Application Support/PopopxMacNode`
    public static var root: URL { resolvedRoot }

    /// Computed once per process. `URL` is a value type and the Application
    /// Support location cannot move underneath a running app, so an immutable
    /// global is both race-free and sufficient.
    private static let resolvedRoot: URL = {
        if let override = ProcessInfo.processInfo.environment["POPOPX_MACNODE_ROOT"] {
            let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("/") {
                return URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
            }
        }
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        return support.appendingPathComponent(bundleName, isDirectory: true)
    }()

    public static var engines: URL { root.appendingPathComponent("engines", isDirectory: true) }
    public static var ltxWorkspace: URL { engines.appendingPathComponent("ltx2", isDirectory: true) }
    public static var weights: URL { engines.appendingPathComponent("weights", isDirectory: true) }
    public static var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public static var config: URL { root.appendingPathComponent("config", isDirectory: true) }
    public static var vault: URL { root.appendingPathComponent("vault", isDirectory: true) }
    public static var sealed: URL { vault.appendingPathComponent("sealed", isDirectory: true) }
    public static var pairing: URL { root.appendingPathComponent("pairing", isDirectory: true) }
    public static var popopx: URL { root.appendingPathComponent("popopx", isDirectory: true) }
    public static var outbox: URL { root.appendingPathComponent("outbox", isDirectory: true) }
    public static var sandboxes: URL { root.appendingPathComponent("sandboxes", isDirectory: true) }
    public static var ledger: URL { root.appendingPathComponent("ledger", isDirectory: true) }
    public static var output: URL { root.appendingPathComponent("output", isDirectory: true) }
    public static var quarantine: URL { root.appendingPathComponent("quarantine", isDirectory: true) }
    /// Signed update offers: state, staged package and the receipt key. The
    /// staged package is deleted again as soon as the installer has consumed it.
    public static var updates: URL { root.appendingPathComponent("updates", isDirectory: true) }
    public static var updateStaging: URL { updates.appendingPathComponent("staging", isDirectory: true) }
    /// The Discover aggregator's own output and signing key. Separate from
    /// `pairing/` so this key can never sign a pairing offer.
    public static var discover: URL { root.appendingPathComponent("discover", isDirectory: true) }
    /// Ephemeral compute workspaces. Separate from `sandboxes/` so a crash purge
    /// can never wander into the mesh engine's job directories.
    public static var compute: URL { root.appendingPathComponent("compute", isDirectory: true) }
    public static var computeWorkspaces: URL { compute.appendingPathComponent("workspaces", isDirectory: true) }
    /// The hardened per-task cells. A sibling of `workspaces/` rather than a
    /// child: the boot purge of one tree must never walk the other's live job.
    public static var computeSandboxes: URL { compute.appendingPathComponent("sandboxes", isDirectory: true) }
    /// Ephemeral workspaces for approved cctvQL captures. Separate from the
    /// compute tree so the CSPRNG erase of one snapshot can never walk into a
    /// running compute job's directory.
    public static var cctv: URL { root.appendingPathComponent("cctv", isDirectory: true) }
    public static var cctvWorkspaces: URL { cctv.appendingPathComponent("workspaces", isDirectory: true) }

    public static var settingsFile: URL { config.appendingPathComponent("settings.json") }
    /// Optional `{ "refs": { "<catalog id>": "<ollama reference>" } }` document:
    /// the tag actually imported when it is not the one the catalog ships with.
    public static var modelRefsFile: URL { config.appendingPathComponent("model_refs.json") }
    /// The controlled MCP registration file — `{ allowedCommands, servers }`. It lives
    /// apart from `settings.json` because registering an executable this node will spawn
    /// is a step the owner takes in a text editor; the console reads it and, on an
    /// explicit save, writes it back with owner-only permissions.
    public static var mcpServersFile: URL { config.appendingPathComponent("mcp_servers.json") }
    public static var pairedDevicesFile: URL { pairing.appendingPathComponent("devices.json") }
    public static var nodeKeyFile: URL { pairing.appendingPathComponent("node.key") }
    /// The HKDF salt for mesh job encryption. Deliberately *not* the node key:
    /// sharing the file made the salt change with every identity migration and
    /// left no way to migrate either one alone. Legacy installs are copied once
    /// by `ENGVideoChain.nodeSalt()`.
    public static var nodeSaltFile: URL { pairing.appendingPathComponent("node-salt.key") }
    /// The first-run onboarding state: node name, local-only posture, the port
    /// the console actually bound and the completion timestamps. Safe default
    /// configuration, never a secret.
    public static var onboardingFile: URL { config.appendingPathComponent("onboarding.json") }
    public static var offerFile: URL { pairing.appendingPathComponent("offer.json") }
    /// The per-launch console bearer, written 0600 by `--headless` for operators
    /// who have no menu bar to copy it from. Never printed to stdout or a log;
    /// the value is valid only while the process that minted it is running, and
    /// a clean exit removes the file.
    public static var consoleTokenFile: URL { root.appendingPathComponent("console-token") }
    public static var lockdownLedgerFile: URL { ledger.appendingPathComponent("lockdown.json") }
    public static var meshLedgerFile: URL { ledger.appendingPathComponent("mesh.json") }
    /// The controlled ledger of POPOPX-created bookings: `bookingRefId` → what this
    /// node wrote into the calendar, and nothing else. It is the only reason a
    /// reschedule or cancel proposal can name a booking at all — the node never
    /// looks up an event it did not create.
    public static var privacyLedgerFile: URL { ledger.appendingPathComponent("privacy.json") }
    /// HMAC key for an approval receipt. Lives in `vault`, like every other secret
    /// this node mints.
    public static var privacyApprovalKeyFile: URL { vault.appendingPathComponent("privacy-approval.key") }
    public static var installLogFile: URL { logs.appendingPathComponent("install.log") }
    public static var auditLogFile: URL { logs.appendingPathComponent("node.log") }
    public static var updateStateFile: URL { updates.appendingPathComponent("state.json") }
    public static var updateApprovalKeyFile: URL { vault.appendingPathComponent("update-approval.key") }
    public static var discoverFeedFile: URL { discover.appendingPathComponent("feed.json") }
    public static var discoverStateFile: URL { discover.appendingPathComponent("state.json") }
    public static var discoverSigningKeyFile: URL { vault.appendingPathComponent("discover-signing.key") }
    /// The Gods Eye View bridge keeps its own JSONL audit and process log apart
    /// from the node's own, so the external tool's transitions can be read and
    /// rotated without touching `node.log`.
    public static var godsEyeAuditFile: URL { logs.appendingPathComponent("godseyeview-audit.jsonl") }
    public static var godsEyeLogFile: URL { logs.appendingPathComponent("godseyeview.log") }
    /// The private assistant's SQLite ledger and the HMAC key its approval receipts
    /// are signed with. The database holds facts, never credentials or mail bodies;
    /// the key lives with the other signing keys in `vault`.
    public static var assistantDatabaseFile: URL { ledger.appendingPathComponent("assistant.sqlite3") }
    public static var assistantApprovalKeyFile: URL { vault.appendingPathComponent("assistant-approval.key") }
    /// The episodic index seals every title and body with this key before SQLite
    /// sees them. It is a file, not a Keychain item, for the same reason the
    /// approval key is: the index has to open before a paired phone exists.
    public static var assistantRAGKeyFile: URL { vault.appendingPathComponent("assistant-rag.key") }
    /// Sealed FTS5 index. Nothing readable is stored in it — titles, bodies and
    /// sources are AES-GCM blobs and FTS only sees HMAC token digests.
    public static var assistantRAGDatabaseFile: URL { ledger.appendingPathComponent("assistant-rag.sqlite3") }
    /// The watchdog's own JSONL trace, next to the node log so a restart can be
    /// audited without opening the assistant ledger.
    public static var watchdogAuditFile: URL { logs.appendingPathComponent("watchdog.jsonl") }
    /// The gateway's request-identity trace: one JSONL row per routed SMP
    /// command — command id, namespace, action, verified flag, payload digest.
    /// Payload bodies never reach this file.
    public static var gatewayRequestAuditFile: URL { logs.appendingPathComponent("gateway-requests.jsonl") }
    /// R4 console security trace: one JSONL row per refused protocol upgrade
    /// (and any future console security verdict). No credentials — a path
    /// digest and the verdict only.
    public static var consoleSecurityAuditFile: URL { logs.appendingPathComponent("console-security.jsonl") }
    /// The compute ledger: the last 64 signed erasure receipts. No file bodies,
    /// no prompts, no token values — a receipt names a task and a digest.
    public static var computeLedgerFile: URL { ledger.appendingPathComponent("compute.json") }
    /// HMAC key for cleanup receipts. Losing it only makes old receipts
    /// unverifiable; it authorizes nothing.
    public static var computeApprovalKeyFile: URL { vault.appendingPathComponent("compute-approval.key") }
    /// The agent lease ledger: token digests, labels, TTLs and use counts. No
    /// plaintext token ever reaches this file — only its SHA-256 digest.
    public static var agentLeaseLedgerFile: URL { ledger.appendingPathComponent("agent-leases.json") }

    // Channels: local private video channels. Media and the one ledger live
    // under `channels/`; every signing, content and token seed lives under
    // `vault/channels/` so the media tree can be handed to a backup tool
    // without ever including a key.
    public static var channels: URL { root.appendingPathComponent("channels", isDirectory: true) }
    public static var channelLedgerFile: URL { channels.appendingPathComponent("index.json") }
    public static var channelKeyDirectory: URL { vault.appendingPathComponent("channels", isDirectory: true) }
    public static var channelContentKeyDirectory: URL {
        channelKeyDirectory.appendingPathComponent("content", isDirectory: true)
    }

    // Native direct video channel: signed business-card gateway and HLS media
    // live under `direct-channel/`; its Ed25519 identity and ticket HMAC key
    // live under `vault/direct-channel/`, never beside the served media.
    public static var directChannel: URL { root.appendingPathComponent("direct-channel", isDirectory: true) }
    public static var directChannelLedgerFile: URL {
        directChannel.appendingPathComponent("index.json")
    }
    public static var directChannelMediaDirectory: URL {
        directChannel.appendingPathComponent("media", isDirectory: true)
    }
    public static var directChannelStagingDirectory: URL {
        directChannel.appendingPathComponent("staging", isDirectory: true)
    }
    public static var directChannelKeyDirectory: URL {
        vault.appendingPathComponent("direct-channel", isDirectory: true)
    }

    // Self-hosted tip gateway: generated compose template, local engine state,
    // collection config, order ledger and receipt key all live under
    // `tip-gateway/` inside Application Support. The engine token is stored in
    // the Keychain on a bundled run (0600 file fallback otherwise).
    public static var tipGateway: URL { root.appendingPathComponent("tip-gateway", isDirectory: true) }

    // P3.1 mesh runtime stores. The private seed lives under `mesh/keys/`
    // (0600, O_NOFOLLOW); every ledger below holds public metadata only.
    public static var meshRuntime: URL { root.appendingPathComponent("mesh", isDirectory: true) }
    public static var meshNodeKeyDirectory: URL { meshRuntime.appendingPathComponent("keys", isDirectory: true) }
    /// This node's mesh id, minted once on first run. Not a secret; kept out of
    /// `settings.json` so a document import cannot silently rename the node.
    public static var meshNodeIDFile: URL { meshRuntime.appendingPathComponent("node-id") }
    public static var meshIdentityLedgerFile: URL { ledger.appendingPathComponent("mesh-identity.json") }
    public static var meshPairingLedgerFile: URL { ledger.appendingPathComponent("mesh-pairing.json") }
    public static var meshRegistryLedgerFile: URL { ledger.appendingPathComponent("mesh-nodes.json") }
    public static var meshDispatchLedgerFile: URL { ledger.appendingPathComponent("mesh-dispatch.json") }
    public static var meshAuditFile: URL { ledger.appendingPathComponent("mesh-audit.json") }
    public static var meshRevocationsFile: URL { ledger.appendingPathComponent("mesh-revocations.json") }

    // PAP v1 worker stores. Its Ed25519 seed is its own file so rotating it
    // never touches the mesh identity; the sender allow-list names registered-
    // channel public keys, and fingerprints are derived at load, never stored.
    public static var pap: URL { root.appendingPathComponent("pap", isDirectory: true) }
    public static var papKeyDirectory: URL { pap.appendingPathComponent("keys", isDirectory: true) }
    public static var papSenderKeysFile: URL { config.appendingPathComponent("pap_senders.json") }
    /// Restart-safe `message_id` ledger: any ID in this document is refused,
    /// even by a freshly launched process.
    public static var papMessageLedgerFile: URL { ledger.appendingPathComponent(PAPMessageLedger.fileName) }
    /// Undelivered PAP callbacks, each re-signed on every retry; the task they
    /// describe is never re-executed from here.
    public static var papCallbackOutboxFile: URL { ledger.appendingPathComponent(PAPCallbackOutbox.fileName) }
    /// P2 tool registry: descriptors, availability and audit events. Arguments
    /// are never persisted here — a tool record names its schema, not a call.
    public static var agentToolRegistryFile: URL { ledger.appendingPathComponent("agent-tools.json") }
    /// P2 capability registry: agents, grants and capability audit events.
    public static var agentCapabilityLedgerFile: URL { ledger.appendingPathComponent("agent-capabilities.json") }
    /// P2 idempotency ledger: keyed attempts, guarantees and execution
    /// receipts. Payload digests only; no payload bytes.
    public static var agentIdempotencyLedgerFile: URL { ledger.appendingPathComponent("agent-idempotency.json") }
    /// P2 task ledger: the lifecycle records behind every invocation.
    public static var agentTaskLedgerFile: URL { ledger.appendingPathComponent("agent-tasks.json") }
    /// R3 approval ledger: request/decision/receipt/audit history in SQLite
    /// (0600 under a 0700 directory). Leftover pending requests and unconsumed
    /// receipts are invalidated on every boot — the file records that a stale
    /// one-time approval must never be trusted, it does not preserve one.
    public static var agentApprovalLedgerFile: URL { ledger.appendingPathComponent("agent-approvals.sqlite3") }
    /// P2 execution runtime: the unified execution-task ledger (one record per
    /// sensitive call), the zero-trust decision ledger with its HMAC key
    /// (`zero-trust.key` next to it), and the sentinel audit trail.
    public static var executionTaskLedgerFile: URL { ledger.appendingPathComponent("execution-tasks.json") }
    public static var zeroTrustLedgerFile: URL { ledger.appendingPathComponent("zero-trust.json") }
    public static var sentinelAuditFile: URL { ledger.appendingPathComponent("sentinel-audit.json") }
    /// P4-02 automation workflows: definitions (with the scheduler bookmark)
    /// and run checkpoints. Neither document ever carries a lease token.
    public static var workflows: URL { root.appendingPathComponent("workflows", isDirectory: true) }
    public static var workflowDefinitionsFile: URL { workflows.appendingPathComponent("definitions.json") }
    public static var workflowRunsFile: URL { workflows.appendingPathComponent("runs.json") }
    /// P4-04 knowledge base: collections, documents and their chunks in one
    /// hardened ledger. Everything stays on this Mac — no embedding service.
    public static var knowledge: URL { root.appendingPathComponent("knowledge", isDirectory: true) }
    public static var knowledgeLedgerFile: URL { knowledge.appendingPathComponent("documents.json") }
    /// P4-07 local notifications: settings and the bounded inbox. Records
    /// carry the rendered console line and a delivery outcome — never an
    /// event payload.
    public static var notificationsFile: URL { ledger.appendingPathComponent("notifications.json") }
    /// P4-08 backups: one document per snapshot, written by `NodeBackupService`.
    /// Restore names a file here instead of shipping bytes through HTTP.
    public static var backups: URL { root.appendingPathComponent("backups", isDirectory: true) }
    /// P4-09 metrics: cumulative counters and gauge samples. Numbers only —
    /// no ids, no paths, no message text.
    public static var metricsFile: URL { ledger.appendingPathComponent("metrics.json") }
    /// HMAC key for one-shot approvals — a sensor capture or an out-of-scope
    /// resource access. Separate from the compute and privacy keys so a leaked
    /// receipt from one domain can never validate another.
    public static var oneShotApprovalKeyFile: URL { vault.appendingPathComponent("oneshot-approval.key") }
    /// The owner's per-capability permission overrides. It holds `device|capability`
    /// → `allow|ask|deny` and nothing else: no labels, no destinations, no secrets.
    public static var deviceRegistryFile: URL { config.appendingPathComponent("device_registry.json") }
    /// The three resource allowlists. One document, three independent arrays.
    public static var resourcePolicyFile: URL { config.appendingPathComponent("resource_policy.json") }
    /// Generated only when the owner flips 「开机自启」. Fixed name so removing the
    /// switch is the same path every time.
    public static var launchAgentFile: URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("chat.popopx.mac-node.plist")
    }

    /// Subpaths used by the LTX-2.5 MLX workspace.
    public static var ltxRepo: URL { ltxWorkspace.appendingPathComponent("ltx-2-mlx", isDirectory: true) }
    public static var ltxVenv: URL { ltxWorkspace.appendingPathComponent(".venv", isDirectory: true) }
    public static var ltxModelDir: URL { ltxWorkspace.appendingPathComponent("models", isDirectory: true) }

    /// Creates the whole tree. Idempotent; safe to call on every launch.
    @discardableResult
    public static func ensureLayout() throws -> [URL] {
        let directories = [
            root, engines, ltxWorkspace, weights, logs, config, vault, sealed,
            pairing, popopx, outbox, sandboxes, ledger, output, quarantine,
            updates, updateStaging, discover, compute, computeWorkspaces,
            cctv, cctvWorkspaces, backups, channels,
            channelKeyDirectory, channelContentKeyDirectory,
            directChannel, directChannelMediaDirectory,
            directChannelStagingDirectory, directChannelKeyDirectory,
            tipGateway
        ]
        for url in directories {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try concealFromBackups()
        return directories
    }

    /// Marks the node root so Time Machine skips it: sealed vaults and quarantine
    /// material must not silently replicate into a cloud backup.
    public static func concealFromBackups() throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = root
        try? url.setResourceValues(values)
    }

    /// POSIX path of a directory inside Application Support, created on demand.
    public static func directory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A fresh, unique sandbox directory for one mesh job.
    public static func makeSandbox(jobID: String) throws -> URL {
        let safe = String(jobID.map { $0.isLetter || $0.isNumber ? $0 : Character("-") }.prefix(24))
        let url = sandboxes.appendingPathComponent("\(safe)-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Turns any user-supplied path (`~/…`, `$HOME/…`, a relative fragment) into a
    /// canonical URL without ever baking in a machine-specific prefix.
    public static func resolve(userPath: String) -> URL? {
        let trimmed = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "~" || trimmed.hasPrefix("~/") {
            let tail = String(trimmed.dropFirst(trimmed.hasPrefix("~/") ? 2 : 1))
            return fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent(tail, isDirectory: tail.hasSuffix("/"))
                .standardizedFileURL
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        return root.appendingPathComponent(trimmed, isDirectory: trimmed.hasSuffix("/")).standardizedFileURL
    }

    /// `true` when `url` is the node root or below it after lexical `..`
    /// normalisation. This is deliberately **not** a symlink-safe answer: a
    /// path whose final or intermediate component is a symbolic link still
    /// passes. Use `isContainedAfterResolvingSymlinks(_:)` before a filesystem
    /// write or a subprocess argument.
    public static func isContained(_ url: URL) -> Bool {
        let standardised = url.standardizedFileURL.path
        let prefix = resolvedRoot.path
        return standardised == prefix || standardised.hasPrefix(prefix + "/")
    }

    /// `true` when `url`, after every existing symlink component is resolved,
    /// is the node root or below it. Mirrors `isContained(_:)` for callers that
    /// must not follow a link out of (or into) a protected subtree.
    public static func isContainedAfterResolvingSymlinks(_ url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = resolvedRoot.resolvingSymlinksInPath().standardizedFileURL.path
        return resolved == prefix || resolved.hasPrefix(prefix + "/")
    }

    /// Like `resolve(userPath:)` but refuses anything that escapes the node root.
    /// Returns nil rather than clamping, because silently rewriting a caller's path
    /// produces artifacts nobody can find later.
    public static func resolveContained(userPath: String) -> URL? {
        guard let url = resolve(userPath: userPath) else { return nil }
        return isContained(url) ? url : nil
    }

    /// Replaces every occurrence of the owner's home directory with `~`.
    ///
    /// Applied to *all* substrings, not only to a prefix, because the path also
    /// shows up mid-string inside `NSError.localizedDescription`, a brew log line
    /// and a Python traceback — and those are exactly the strings this app prints
    /// into a browser console.
    public static func anonymise(_ path: String) -> String {
        let home = fileManager.homeDirectoryForCurrentUser.path
        guard !home.isEmpty, path.contains(home) else { return path }
        return path.replacingOccurrences(of: home, with: "~")
    }

    public static func anonymise(url: URL) -> String {
        anonymise(url.path)
    }

    /// Removes everything under the node root. Guarded: refuses to run unless the
    /// caller confirms, so it can never be reached by a stray code path.
    public static func eraseNodeData(confirmationToken: String) throws {
        guard confirmationToken == "ERASE-POPOPX-NODE-DATA" else {
            throw NodeFailure.permissionDenied("eraseNodeData requires the literal confirmation token")
        }
        try fileManager.removeItem(at: root)
    }
}

// MARK: - Settings store

/// Owns `config/settings.json`: load, mutate, persist atomically.
public actor SettingsStore {
    public static let shared = SettingsStore()
    /// The `schema_version` this build writes into settings.json. A document
    /// without the key is the legacy v1 format and loads unchanged; a document
    /// with a higher version is never rewritten.
    public static let schemaVersion = 1

    private var cached: NodeSettings?
    private var didLoad = false
    private let fileURL: URL

    /// Set when the existing file could not be adopted (future schema, or
    /// corrupt and impossible to quarantine); persists are refused so the
    /// bytes on disk survive.
    public private(set) var readOnly = false
    /// Human-readable reason for `readOnly` or for a quarantine.
    public private(set) var loadWarning: String?
    public private(set) var lastPersistenceError = ""

    public init(fileURL: URL = AppPaths.settingsFile) {
        self.fileURL = fileURL
    }

    public func current() -> NodeSettings {
        if let cached { return cached }
        let loaded = load()
        cached = loaded
        return loaded
    }

    private func load() -> NodeSettings {
        guard !didLoad else { return cached ?? NodeSettings() }
        didLoad = true
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return NodeSettings() }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            readOnly = true
            loadWarning = "settings.json 无法读取，已按默认值运行且不会覆盖原文件 / settings.json is unreadable; running on defaults without overwriting it"
            return NodeSettings()
        }
        if let version = Self.schemaVersion(in: data), version > Self.schemaVersion {
            readOnly = true
            loadWarning = "settings.json schema v\(version) 高于本程序支持的 v\(Self.schemaVersion)，已只读 / newer settings schema v\(version) > supported v\(Self.schemaVersion); read-only"
            return NodeSettings()
        }
        if let decoded = NodeJSON.decode(NodeSettings.self, from: data) {
            return decoded
        }
        let quarantined = fileURL.deletingLastPathComponent().appendingPathComponent(
            "settings.json.corrupt-\(Int(Date().timeIntervalSince1970))"
        )
        do {
            try FileManager.default.moveItem(at: fileURL, to: quarantined)
            loadWarning = "settings.json 损坏，已隔离为 \(quarantined.lastPathComponent) 并按默认值启动 / corrupt settings quarantined"
        } catch {
            readOnly = true
            loadWarning = "settings.json 损坏且无法隔离，已只读 / corrupt settings could not be quarantined; read-only"
        }
        return NodeSettings()
    }

    private static func schemaVersion(in data: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["schema_version"] as? Int
    }

    /// Injects `schema_version` into the encoded document. NodeSettings ignores
    /// unknown keys, so a build that predates the field still reads the file.
    private static func stamped(_ data: Data) -> Data? {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        object["schema_version"] = schemaVersion
        return try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    /// Replaces the document wholesale and bumps its revision. The console posts
    /// the full settings object it received, so a stale browser tab cannot
    /// silently drop a field the node added in a later build.
    @discardableResult
    public func apply(_ settings: NodeSettings) -> NodeSettings {
        var next = settings
        next.revision = (cached?.revision ?? settings.revision) + 1
        next.updatedAt = Date()
        cached = next
        persist(next)
        return next
    }

    @discardableResult
    public func mutate(_ change: (inout NodeSettings) -> Void) -> NodeSettings {
        var next = current()
        change(&next)
        return apply(next)
    }

    @discardableResult
    public func setEngine(_ kind: EngineKind, enabled: Bool) -> NodeSettings {
        mutate { $0.enginesEnabled[kind.rawValue] = enabled }
    }

    @discardableResult
    public func persist(_ settings: NodeSettings) -> Bool {
        guard !readOnly else {
            lastPersistenceError = "settings.json is read-only: \(loadWarning ?? "unknown reason")"
            return false
        }
        guard let encoded = NodeJSON.encodePretty(settings), let data = Self.stamped(encoded) else {
            lastPersistenceError = "settings could not be encoded"
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // UntilFirstUserAuthentication, not Complete: settings are read at
            // startup, and Complete denies the next launch while the session is
            // locked or re-attesting (macOS 27 turned that into a reset to
            // defaults after an unclean exit).
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            lastPersistenceError = ""
            return true
        } catch {
            lastPersistenceError = String(describing: error)
            return false
        }
    }
}

// MARK: - Event hub

/// Fan-out of `ConsoleEvent` to any number of subscribers. SSE handlers, the menu
/// bar and the audit log all tap the same hub, so the browser and the native UI
/// can never disagree about what just happened.
public actor ConsoleEventHub {
    public static let shared = ConsoleEventHub()

    /// Ring buffer replayed to a late subscriber so a freshly opened tab still
    /// shows the installer log that scrolled past.
    private let backlogCapacity: Int
    private var backlog: [ConsoleEvent] = []
    private var subscribers: [UUID: AsyncStream<ConsoleEvent>.Continuation] = [:]

    public init(backlogCapacity: Int = 240) {
        self.backlogCapacity = max(16, backlogCapacity)
    }

    public func publish(_ event: ConsoleEvent) {
        backlog.append(event)
        if backlog.count > backlogCapacity {
            backlog.removeFirst(backlog.count - backlogCapacity)
        }
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    public func publish(
        _ channel: ConsoleEvent.Channel,
        _ message: String,
        level: EventLevel = .info,
        payload: [String: JSONValue] = [:]
    ) {
        publish(ConsoleEvent(channel: channel, level: level, message: message, payload: payload))
    }

    public func subscribe(replayBacklog: Bool = true) -> AsyncStream<ConsoleEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            self.attach(id: id, replay: replayBacklog, continuation: continuation)
        }
    }

    public func replay() -> [ConsoleEvent] { backlog }

    public func clear() {
        backlog.removeAll(keepingCapacity: true)
    }

    private func attach(
        id: UUID,
        replay: Bool,
        continuation: AsyncStream<ConsoleEvent>.Continuation
    ) {
        subscribers[id] = continuation
        if replay {
            for event in backlog { continuation.yield(event) }
        }
        continuation.onTermination = { _ in
            Task { await ConsoleEventHub.shared.detach(id: id) }
        }
    }

    private func detach(id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    public var subscriberCount: Int { subscribers.count }
}

// MARK: - Shell execution

/// Result of one subprocess invocation.
public struct ShellResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool
    /// True when the awaiting task was cancelled and the child was terminated.
    /// A cancelled run never reads as `succeeded`, even if the child happened
    /// to exit zero around the same moment.
    public let cancelled: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool = false, cancelled: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.cancelled = cancelled
    }

    public var succeeded: Bool { exitCode == 0 && !timedOut && !cancelled }
    public var combinedOutput: String {
        let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (out.isEmpty, err.isEmpty) {
        case (false, false): return out + "\n" + err
        case (false, true): return out
        case (true, false): return err
        default: return ""
        }
    }

    /// First non-empty line — enough for a version banner.
    public var firstLine: String {
        combinedOutput
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
    }
}

/// `Process` wrapper that never blocks a cooperative thread and never accepts a
/// shell string. Callers pass an executable path plus an argument vector, so a
/// payload coming off the SMP wire can not become a command line.
public enum Shell {
    /// Directories a GUI-launched (or login-item-launched) process is missing but
    /// a Terminal user has. Only standard system prefixes — never a home path.
    public static let searchPaths: [String] = [
        "/opt/homebrew/bin",
        "/opt/homebrew/sbin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin",
        "/Applications/Ollama.app/Contents/Resources"
    ]

    public static var augmentedEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let existing = environment["PATH"] ?? ""
        let merged = (existing.split(separator: ":").map(String.init) + searchPaths).reduce(into: [String]()) { acc, item in
            if !acc.contains(item) { acc.append(item) }
        }
        environment["PATH"] = merged.joined(separator: ":")
        return environment
    }

    /// Resolves an executable name against `searchPaths`, mirroring `which -a`.
    public static func which(_ executable: String) -> String? {
        if executable.hasPrefix("/") {
            return FileManager.default.isExecutableFile(atPath: executable) ? executable : nil
        }
        let path = (augmentedEnvironment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in path {
            let candidate = directory + "/" + executable
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    public static func isPresent(_ executable: String) -> Bool { which(executable) != nil }

    /// Name for a signal number, used by the exit-status note. Unknown
    /// numbers keep their raw value so a report never guesses.
    static func signalName(_ signal: Int32) -> String {
        switch signal {
        case SIGTERM: return "SIGTERM"
        case SIGKILL: return "SIGKILL"
        case SIGINT: return "SIGINT"
        case SIGHUP: return "SIGHUP"
        case SIGQUIT: return "SIGQUIT"
        default: return "signal \(signal)"
        }
    }

    @discardableResult
    public static func run(
        _ executable: String,
        _ arguments: [String] = [],
        at directory: URL? = nil,
        environment overrides: [String: String]? = nil,
        timeout: TimeInterval = 60,
        stdin: Data? = nil
    ) async -> ShellResult {
        guard let resolved = which(executable) else {
            return ShellResult(
                exitCode: 127,
                stdout: "",
                stderr: "executable not found: \(executable)",
                timedOut: false
            )
        }
        return await execute(
            launchPath: resolved,
            arguments: arguments,
            directory: directory,
            overrides: overrides,
            timeout: timeout,
            stdin: stdin
        )
    }

    /// Same as `run` but takes an absolute launch path, for callers that already
    /// probed it (the sandboxed mesh runner needs this to pin a known binary).
    @discardableResult
    public static func runAbsolute(
        launchPath: String,
        _ arguments: [String],
        at directory: URL? = nil,
        environment overrides: [String: String]? = nil,
        timeout: TimeInterval = 600
    ) async -> ShellResult {
        guard FileManager.default.isExecutableFile(atPath: launchPath) else {
            return ShellResult(exitCode: 127, stdout: "", stderr: "not executable: \(launchPath)")
        }
        return await execute(
            launchPath: launchPath,
            arguments: arguments,
            directory: directory,
            overrides: overrides,
            timeout: timeout,
            stdin: nil
        )
    }

    private static func execute(
        launchPath: String,
        arguments: [String],
        directory: URL?,
        overrides: [String: String]?,
        timeout: TimeInterval,
        stdin: Data?
    ) async -> ShellResult {
        // Cancellation is observed while the child runs: a caller that cancels
        // its task gets the process terminated instead of waiting out the
        // timeout. `onCancel` can fire before the launch, so the box defers the
        // kill to the moment the process exists.
        let cancellation = ShellCancellationBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ShellResult, Never>) in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: launchPath)
                process.arguments = arguments
                if let directory { process.currentDirectoryURL = directory }

                var environment = augmentedEnvironment
                for (key, value) in overrides ?? [:] { environment[key] = value }
                process.environment = environment

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

            if let stdin {
                let inPipe = Pipe()
                process.standardInput = inPipe
                DispatchQueue.global(qos: .utility).async {
                    inPipe.fileHandleForWriting.write(stdin)
                    try? inPipe.fileHandleForWriting.close()
                }
            } else {
                process.standardInput = FileHandle.nullDevice
            }

            let collector = OutputCollector()
            outPipe.fileHandleForReading.readabilityHandler = { handle in
                collector.consume(handle, channel: .stdout)
            }
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                collector.consume(handle, channel: .stderr)
            }

            let watchdog = TimeoutWatchdog(seconds: timeout, process: process)
            cancellation.attach(process)

            let box = ContinuationBox(continuation)
            process.terminationHandler = { finished in
                watchdog.cancel()
                // Clear both handlers before the final drain. Reading a
                // FileHandle from here while its readability handler is still
                // live is the race that drops the last bytes of a fast child.
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                collector.drain(outPipe.fileHandleForReading, channel: .stdout)
                collector.drain(errPipe.fileHandleForReading, channel: .stderr)
                let wasCancelled = cancellation.isCancelled
                // Exit status is recorded in full: the code plus, when the
                // child died from a signal, the signal's name — so a graceful
                // SIGTERM and an escalated SIGKILL are distinguishable in the
                // result instead of both reading as a bare number.
                var notes: [String] = []
                if watchdog.didFire { notes.append("(watchdog: terminated after \(Int(timeout))s)") }
                if wasCancelled {
                    notes.append("(cancelled: the awaiting task was cancelled; the child was terminated)")
                }
                if finished.terminationReason == .uncaughtSignal {
                    notes.append("(terminated by \(Shell.signalName(Int32(finished.terminationStatus))))")
                }
                let suffix = notes.isEmpty ? "" : "\n" + notes.joined(separator: "\n")
                let result = ShellResult(
                    exitCode: finished.terminationStatus,
                    stdout: collector.standardText,
                    stderr: collector.errorText + suffix,
                    timedOut: watchdog.didFire,
                    cancelled: wasCancelled
                )
                box.resume(with: result)
            }

            do {
                try process.run()
                _ = cancellation.markLaunched()
                watchdog.arm()
            } catch {
                watchdog.cancel()
                box.resume(with: ShellResult(
                    exitCode: 126,
                    stdout: "",
                    stderr: "failed to launch \(launchPath): \(error.localizedDescription)",
                    cancelled: cancellation.isCancelled
                ))
            }
        }
        } onCancel: {
            cancellation.requestCancellation()
        }
    }
}

/// Thread-safe stdout/stderr accumulator for `Pipe` readability handlers.
/// Reads happen under the same lock that guards the buffers, so a handler
/// invocation can never consume bytes and then lose the race to record them
/// against the termination drain.
final class OutputCollector: @unchecked Sendable {
    enum Channel {
        case stdout
        case stderr
    }

    private let lock = NSLock()
    private var standard = Data()
    private var error = Data()

    func consume(_ handle: FileHandle, channel: Channel) {
        lock.lock(); defer { lock.unlock() }
        appendLocked(handle.availableData, to: channel)
    }

    func drain(_ handle: FileHandle, channel: Channel) {
        lock.lock(); defer { lock.unlock() }
        appendLocked(handle.readDataToEndOfFile(), to: channel)
    }

    private func appendLocked(_ data: Data, to channel: Channel) {
        guard !data.isEmpty else { return }
        switch channel {
        case .stdout:
            standard.append(data)
        case .stderr:
            error.append(data)
        }
    }

    var standardText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: standard, as: UTF8.self)
    }

    var errorText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: error, as: UTF8.self)
    }
}

/// SIGTERM → grace → SIGKILL, two levels and one shot per process. The first
/// request sends SIGTERM and schedules the escalation; a child that exits
/// during the grace window never sees the kill syscall. A repeated request
/// (a second cancel racing the watchdog) is a no-op, so the two can never
/// stack timers or double-signal — the escalation is still guaranteed even
/// if the requester's objects go away, because the scheduled block retains
/// the `Process`.
final class ProcessTerminator: @unchecked Sendable {
    static let defaultGraceSeconds: TimeInterval = 3

    private let graceSeconds: TimeInterval
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var requested = false

    init(
        graceSeconds: TimeInterval = ProcessTerminator.defaultGraceSeconds,
        queue: DispatchQueue = DispatchQueue.global(qos: .utility)
    ) {
        self.graceSeconds = graceSeconds
        self.queue = queue
    }

    func terminate(_ process: Process) {
        lock.lock()
        let alreadyRequested = requested
        requested = true
        lock.unlock()
        guard !alreadyRequested else { return }
        process.terminate()
        queue.asyncAfter(deadline: .now() + graceSeconds) {
            // `isRunning` is false once the child exited and was reaped, so a
            // child that honored SIGTERM is never killed after the fact.
            guard process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
        }
    }
}

/// One-shot `DispatchSource` kill switch so a hung ffmpeg can never wedge the
/// engine queue. The kill itself escalates SIGTERM → SIGKILL through
/// `ProcessTerminator`, because a child that traps SIGTERM would otherwise
/// ignore the watchdog.
final class TimeoutWatchdog: @unchecked Sendable {
    private let seconds: TimeInterval
    private weak var process: Process?
    private let terminator: ProcessTerminator
    private let lock = NSLock()
    private var source: DispatchSourceTimer?
    private var fired = false

    var didFire: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }

    init(
        seconds: TimeInterval,
        process: Process,
        graceSeconds: TimeInterval = ProcessTerminator.defaultGraceSeconds
    ) {
        self.seconds = seconds
        self.process = process
        self.terminator = ProcessTerminator(graceSeconds: graceSeconds)
    }

    func arm() {
        guard seconds > 0, seconds < 24 * 3600 else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            guard let self, let process = self.process, process.isRunning else { return }
            self.lock.lock(); self.fired = true; self.lock.unlock()
            self.terminator.terminate(process)
        }
        lock.lock(); source = timer; lock.unlock()
        timer.resume()
    }

    func cancel() {
        lock.lock()
        let timer = source
        source = nil
        lock.unlock()
        timer?.cancel()
    }

    deinit { cancel() }
}

/// Guarantees the `withCheckedContinuation` resumes exactly once even if
/// `terminationHandler` races the launch `catch`.
final class ContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ShellResult, Never>?

    init(_ continuation: CheckedContinuation<ShellResult, Never>) {
        self.continuation = continuation
    }

    func resume(with value: ShellResult) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// Bridges a task cancellation (arriving on any thread) with a `Process` that
/// may not exist yet. Cancellation before the launch is remembered and applied
/// by `markLaunched()`; cancellation after it terminates the child immediately.
/// The termination escalates SIGTERM → grace → SIGKILL, and repeated cancels
/// are idempotent: only the first one schedules the escalation.
final class ShellCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private let terminator: ProcessTerminator
    private var process: Process?
    private var launched = false
    private var cancelled = false

    init(graceSeconds: TimeInterval = ProcessTerminator.defaultGraceSeconds) {
        self.terminator = ProcessTerminator(graceSeconds: graceSeconds)
    }

    func attach(_ process: Process) {
        lock.lock(); self.process = process; lock.unlock()
    }

    func requestCancellation() {
        lock.lock()
        cancelled = true
        let process = self.process
        let launched = self.launched
        lock.unlock()
        if launched, let process, process.isRunning { terminator.terminate(process) }
    }

    /// Returns `true` when the cancellation raced ahead of the launch.
    @discardableResult
    func markLaunched() -> Bool {
        lock.lock()
        launched = true
        let process = self.process
        let cancelled = self.cancelled
        lock.unlock()
        if cancelled, let process, process.isRunning { terminator.terminate(process) }
        return cancelled
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
}

// MARK: - Sysctl helpers

/// `sysctlbyname` wrappers used by the hardware probe. Pure reads, no allocation
/// beyond the fixed buffers the kernel asks for.
public enum Sysctl {
    public static func string(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    public static func uint64(_ name: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    public static func int(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname(name, &value, &size, nil, 0) == 0 { return Int(value) }
        if let wide = uint64(name) { return Int(wide) }
        return nil
    }

    public static var memorySize: UInt64 { uint64("hw.memsize") ?? 0 }
    public static var chipName: String? { string("machdep.cpu.brand_string") }
    public static var modelIdentifier: String? { string("hw.model") }
    public static var logicalCPUCount: Int { Int(ProcessInfo.processInfo.processorCount) }
    public static var physicalCPUCount: Int { int("hw.physicalcpu") ?? logicalCPUCount }
    public static var performanceCores: Int { int("hw.perflevel0.physicalcpu") ?? 0 }
    public static var efficiencyCores: Int { int("hw.perflevel1.physicalcpu") ?? 0 }
    public static var kernelVersion: String? { string("kern.osrelease") }
    public static var operatingSystemVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
}

// MARK: - Protocols (frozen)

/// Hardware probe + one-click environment installer (wizard step 1).
public protocol NodeHardwareProbing: Sendable {
    func profile() async -> MacHardwareProfile
    func plan() async -> ModelPlan
    func loadSample() async -> SystemLoad
    func toolchain() async -> [ToolchainProbe]
    func installState() async -> InstallState
    func startInstall() async
    func cancelInstall() async
    func installEvents() -> AsyncStream<InstallEvent>
}

/// SMP signalling gateway: daemon lifecycle, pairing, whitelist, delivery.
public protocol NodeSignaling: Sendable {
    func start() async
    func stop() async
    func status() async -> BridgeStatus
    func identity() async -> NodeIdentity
    func currentOffer() async -> PairingOffer?
    func rotateOffer() async -> PairingOffer?
    func qrAsset(pixelSize: Int) async -> QRAsset?
    /// The current offer's sealed payload as a standalone SVG (vector QR).
    /// nil when there is no offer or the envelope could not be rendered.
    func pairingSVG() async -> String?
    func pairedDevices() async -> [PairedDevice]
    /// `true` only when a live device was revoked and the revocation persisted.
    func revokeDevice(publicKey: String) async -> Bool
    func incomingCommands() -> AsyncStream<NodeCommand>
    func deliver(_ result: CommandResult, to serviceId: String) async -> Bool
}

/// The ten local business engines (wizard step 3).
public protocol NodeEngines: Sendable {
    func descriptors() async -> [EngineDescriptor]
    func runtimes() async -> [EngineRuntime]
    func runtime(for kind: EngineKind) async -> EngineRuntime?
    func setEnabled(_ kind: EngineKind, enabled: Bool) async
    func execute(_ command: NodeCommand) async -> CommandResult
    func invoke(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult
    func meshSummary() async -> MeshSummary
    func recentLockdowns() async -> [LockdownReceipt]
    func recentVaults() async -> [TimelockEnvelope]
    /// Installs the one-shot gate the sentinel redeems before irreversible
    /// lockdown steps. Called by the composition root once the signalling stack
    /// exists; until then the sentinel fails closed (destructive steps deferred).
    func attachSentinelApprovalGate(_ gate: OneShotApprovalGate) async
}

// MARK: - Agent pipeline console surface (P2)

/// One call through the P2 agent pipeline, as the console accepts it. The lease
/// is mandatory: the pipeline re-authorizes it at the dispatch seam, so an
/// expired or revoked token fails closed even while the call is in flight.
public struct AgentPipelineInvokeRequest: Codable, Sendable, Equatable {
    /// Caller-minted and stable across retries: the approval and idempotency
    /// gates key on it, so the same logical call answers the same way.
    public var requestId: String
    public var agentId: String
    public var deviceFingerprint: String
    /// An `AgentLeaseManager` token (`ppxlease-…`). Never persisted by the route.
    public var lease: String
    public var toolId: String
    public var arguments: [String: JSONValue]
    /// Optional idempotency key. Without one, an unsafe side effect is at most
    /// once: a failed call is never retried.
    public var idempotencyKey: String?

    public init(
        requestId: String,
        agentId: String,
        deviceFingerprint: String,
        lease: String,
        toolId: String,
        arguments: [String: JSONValue],
        idempotencyKey: String? = nil
    ) {
        self.requestId = requestId
        self.agentId = agentId
        self.deviceFingerprint = deviceFingerprint
        self.lease = lease
        self.toolId = toolId
        self.arguments = arguments
        self.idempotencyKey = idempotencyKey
    }
}

/// What one pipeline invocation answered. `outcome` is `completed`,
/// `waitingApproval` or `deduplicated`; the other fields are populated per
/// outcome. The approval *receipt* never appears here — only the request id
/// the owner decides on.
public struct AgentPipelineInvokeReport: Codable, Sendable, Equatable {
    public var outcome: String
    /// Present for `completed` and `waitingApproval`. A deduplicated replay
    /// answers with the original receipt; its task id is not re-derived here.
    public var taskId: String?
    public var executionId: String?
    public var receiptId: String?
    public var guarantee: String?
    public var approvalRequestId: String?
    public var result: CommandResult?

    public init(
        outcome: String,
        taskId: String? = nil,
        executionId: String? = nil,
        receiptId: String? = nil,
        guarantee: String? = nil,
        approvalRequestId: String? = nil,
        result: CommandResult? = nil
    ) {
        self.outcome = outcome
        self.taskId = taskId
        self.executionId = executionId
        self.receiptId = receiptId
        self.guarantee = guarantee
        self.approvalRequestId = approvalRequestId
        self.result = result
    }
}

/// The owner's decision surface for pending agent approvals: `list`, `approve`
/// or `deny` one request id.
public struct AgentApprovalControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var requestId: String?

    public init(verb: String, requestId: String? = nil) {
        self.verb = verb
        self.requestId = requestId
    }
}

public struct AgentApprovalControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var pending: [AgentApprovalRequest]

    public init(ok: Bool, verb: String, detail: String, pending: [AgentApprovalRequest]) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.pending = pending
    }
}

// MARK: - Agent workspace console surface (P4-01)

/// One agent record as the management page reads it. `grantCount` is derived
/// live from the registry; nothing here is writable from the page.
public struct AgentRegistryEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var version: String
    public var status: String
    public var registeredAt: Date
    public var suspendedReason: String?
    public var revokedAt: Date?
    public var capabilityVersion: Int
    public var grantCount: Int

    public init(
        id: String, name: String, version: String, status: String,
        registeredAt: Date, suspendedReason: String? = nil, revokedAt: Date? = nil,
        capabilityVersion: Int, grantCount: Int
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.status = status
        self.registeredAt = registeredAt
        self.suspendedReason = suspendedReason
        self.revokedAt = revokedAt
        self.capabilityVersion = capabilityVersion
        self.grantCount = grantCount
    }
}

/// `verb`: `list`, `register`, `suspend`, `activate`, `revoke`.
public struct AgentRegistryRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var agentId: String?
    public var name: String?
    public var reason: String?

    public init(verb: String, agentId: String? = nil, name: String? = nil, reason: String? = nil) {
        self.verb = verb
        self.agentId = agentId
        self.name = name
        self.reason = reason
    }
}

public struct AgentRegistryReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var agents: [AgentRegistryEntry]

    public init(ok: Bool, verb: String, detail: String, agents: [AgentRegistryEntry]) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.agents = agents
    }
}

/// One capability grant as the page reads it. The evaluator still consults the
/// live registry; this entry is a projection, never an authority.
public struct AgentGrantEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    public var capabilityVersion: Int
    public var engines: [String]
    public var tools: [String]
    public var operations: [String]
    public var maxRunsPerHour: Int
    public var maxRuntimeSeconds: Int
    public var maxPayloadBytes: Int
    public var requiresOwnerApprovalFor: [String]
    public var issuedAt: Date
    public var expiresAt: Date?
    public var revokedAt: Date?

    public init(
        id: String, agentID: String, deviceFingerprint: String, leaseID: String,
        capabilityVersion: Int, engines: [String], tools: [String], operations: [String],
        maxRunsPerHour: Int, maxRuntimeSeconds: Int, maxPayloadBytes: Int,
        requiresOwnerApprovalFor: [String], issuedAt: Date,
        expiresAt: Date? = nil, revokedAt: Date? = nil
    ) {
        self.id = id
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.leaseID = leaseID
        self.capabilityVersion = capabilityVersion
        self.engines = engines
        self.tools = tools
        self.operations = operations
        self.maxRunsPerHour = maxRunsPerHour
        self.maxRuntimeSeconds = maxRuntimeSeconds
        self.maxPayloadBytes = maxPayloadBytes
        self.requiresOwnerApprovalFor = requiresOwnerApprovalFor
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
    }
}

/// `verb`: `list`, `issue`, `revoke`. `issue` requires `agentId`,
/// `deviceFingerprint`, `leaseId` and at least one engine or tool. Engines are
/// raw `EngineKind` values; tools must already be registered and available.
public struct AgentGrantRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var grantId: String?
    public var agentId: String?
    public var deviceFingerprint: String?
    public var leaseId: String?
    public var engines: [String]?
    public var tools: [String]?
    public var maxRunsPerHour: Int?
    public var maxRuntimeSeconds: Int?
    public var maxPayloadBytes: Int?
    /// 1…8760. nil means the grant does not expire on its own.
    public var expiresInHours: Int?

    public init(
        verb: String, grantId: String? = nil, agentId: String? = nil,
        deviceFingerprint: String? = nil, leaseId: String? = nil,
        engines: [String]? = nil, tools: [String]? = nil,
        maxRunsPerHour: Int? = nil, maxRuntimeSeconds: Int? = nil,
        maxPayloadBytes: Int? = nil, expiresInHours: Int? = nil
    ) {
        self.verb = verb
        self.grantId = grantId
        self.agentId = agentId
        self.deviceFingerprint = deviceFingerprint
        self.leaseId = leaseId
        self.engines = engines
        self.tools = tools
        self.maxRunsPerHour = maxRunsPerHour
        self.maxRuntimeSeconds = maxRuntimeSeconds
        self.maxPayloadBytes = maxPayloadBytes
        self.expiresInHours = expiresInHours
    }
}

public struct AgentGrantReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var grants: [AgentGrantEntry]

    public init(ok: Bool, verb: String, detail: String, grants: [AgentGrantEntry]) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.grants = grants
    }
}

/// One row of the Task Center. `needsAttention` marks a non-terminal task
/// created before this process assembled the pipeline: the process that ran it
/// is gone, and recovery is an explicit operator decision (R-39).
public struct AgentTaskEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var requestID: String
    public var agentID: String
    public var toolID: String
    public var engine: String?
    public var state: String
    public var createdAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var failureReason: String?
    public var approvalRequestID: String?
    public var idempotencyKey: String?
    public var executionID: String?
    public var needsAttention: Bool

    public init(
        id: String, requestID: String, agentID: String, toolID: String, engine: String?,
        state: String, createdAt: Date, startedAt: Date? = nil, finishedAt: Date? = nil,
        failureReason: String? = nil, approvalRequestID: String? = nil,
        idempotencyKey: String? = nil, executionID: String? = nil, needsAttention: Bool
    ) {
        self.id = id
        self.requestID = requestID
        self.agentID = agentID
        self.toolID = toolID
        self.engine = engine
        self.state = state
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.failureReason = failureReason
        self.approvalRequestID = approvalRequestID
        self.idempotencyKey = idempotencyKey
        self.executionID = executionID
        self.needsAttention = needsAttention
    }

    /// `needsAttention` is true only when a task is still non-terminal but was
    /// created before this process built the pipeline: its executor is gone,
    /// and recovery is an explicit operator decision (R-39), never a silent
    /// re-label.
    public init(record: AgentTaskRecord, bootAt: Date) {
        self.init(
            id: record.id,
            requestID: record.requestID,
            agentID: record.agentID,
            toolID: record.toolID,
            engine: record.engine,
            state: record.state.rawValue,
            createdAt: record.createdAt,
            startedAt: record.startedAt,
            finishedAt: record.finishedAt,
            failureReason: record.failureReason,
            approvalRequestID: record.approvalRequestID,
            idempotencyKey: record.idempotencyKey,
            executionID: record.executionID,
            needsAttention: !record.state.isTerminal && record.createdAt < bootAt
        )
    }
}

public struct AgentTaskCenterRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var limit: Int?
    public var agentId: String?

    public init(verb: String = "list", limit: Int? = nil, agentId: String? = nil) {
        self.verb = verb
        self.limit = limit
        self.agentId = agentId
    }
}

public struct AgentTaskCenterReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var tasks: [AgentTaskEntry]

    public init(ok: Bool, verb: String, detail: String, tasks: [AgentTaskEntry]) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.tasks = tasks
    }
}

/// One P4-01 template: a registered tool, its engine, safe default arguments
/// and the argument names the operator must fill. A template is a form, not an
/// authority — execution still passes every capability/approval gate.
public struct AgentTaskTemplate: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var titleZh: String
    public var titleEn: String
    public var toolID: String
    public var engine: String
    public var summaryZh: String
    public var summaryEn: String
    public var defaultArguments: [String: JSONValue]
    public var requiredArguments: [String]
    /// `readOnly` or `sensitive`. No template binds a destructive tool.
    public var risk: String

    public init(
        id: String, titleZh: String, titleEn: String, toolID: String, engine: String,
        summaryZh: String, summaryEn: String,
        defaultArguments: [String: JSONValue] = [:], requiredArguments: [String] = [],
        risk: String
    ) {
        self.id = id
        self.titleZh = titleZh
        self.titleEn = titleEn
        self.toolID = toolID
        self.engine = engine
        self.summaryZh = summaryZh
        self.summaryEn = summaryEn
        self.defaultArguments = defaultArguments
        self.requiredArguments = requiredArguments
        self.risk = risk
    }
}

/// Everything the web console may call. Implemented by the composition root in
/// the menu-bar target so that the console never imports a concrete engine.
public protocol NodeConsoleFacade: Sendable {
    func snapshot() async -> ConsoleSnapshot
    func events() -> AsyncStream<ConsoleEvent>
    func startInstall() async
    func cancelInstall() async
    /// Post-request installer state, read immediately after `startInstall` /
    /// `cancelInstall` so those routes answer with what the node is actually
    /// doing instead of a fixed ack. A facade without an installer reports
    /// idle — nothing is running — rather than letting the route imply a start.
    func installStatus() async -> InstallState
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async
    func rotatePairing() async -> PairingOffer?
    /// One click on 「生成一次性配对二维码」: retires the standing offer, mints a
    /// fresh one and renders its SVG in the same call. nil when the daemon link
    /// could not be produced; a nil `svg` still carries a usable offer.
    func generatePairing() async -> PairingGeneration?
    func pairingQR(pixelSize: Int) async -> QRAsset?
    /// Revokes one paired device. `true` only when this call moved a live,
    /// persisted device onto the revoked list; an unknown key, an already
    /// revoked row or a failed persist answer `false` so the console can say
    /// nothing was revoked instead of claiming a fixed success.
    func revokePairing(publicKey: String) async -> Bool
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings
    func submitWireCommand(_ text: String) async -> CommandResult
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult
    /// Engine dispatch carrying a caller-minted execution id, so the cancel
    /// route can reach the run later through a fresh request.
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue], executionID: UUID) async -> CommandResult
    /// Cancels one in-flight execution by id. `.unsupported` when the facade
    /// has no registry, `.notInFlight` when the id is unknown or already settled.
    func cancelEngineExecution(_ executionID: UUID) async -> EngineCancellationOutcome
    /// P1-07: metrics for the production `EngineScheduler` queues when this
    /// facade can reach them. The default answers none; the composition root
    /// overrides it to report the live compute and gateway queues (P1-03).
    func schedulerDiagnostics() async -> [SchedulerMetrics]
    func openInFinder(path: String) async
    /// Runs one privacy-bridge tool call, from either entry point. The switches are
    /// checked inside the engine, so a facade cannot accidentally answer a call it
    /// was not authorized to answer.
    func privacyTool(_ call: PrivacyToolCall) async -> PrivacyToolResponse
    /// Raises the EventKit access request. Console-only, and the only way the node
    /// ever asks TCC for calendar access.
    func requestCalendarAccess() async -> String
    /// Applies a console approval or rejection to one proposal. Console-only: the
    /// receipt is minted here, inside the node, so it never travels to the page.
    func privacyDecision(domain: String, id: String, verb: String) async -> PrivacyToolResponse
    /// The local capability card. `force` asks for a fresh measurement and waits for it;
    /// without it the call must return whatever was last measured *immediately*, because the
    /// console polls this and a poll that waits on a TCP timeout stalls the page.
    func discoverySnapshot(force: Bool) async -> DiscoverySnapshot
    /// Console-only: puts one bridge credential into the Keychain and answers with its
    /// reference. The secret is an argument and never a return value, so no poll payload and no
    /// settings document can carry one by accident.
    func storeHubCredential(bridge: String, serverID: String, secret: String) async -> PrivacyToolResponse
    /// The update card's current state. Never dials anything; the manifest host is
    /// only contacted by `updateCheck()`.
    func updateStatus() async -> UpdateSnapshot
    /// One manifest fetch and signature check. Detection only — no package is
    /// downloaded here, and nothing is installed.
    func updateCheck() async -> UpdateCheckReport
    /// Applies an owner's 「立即更新 / 稍后提醒」. The console path mints its own
    /// receipt inside the node; the phone path carries one in its command payload.
    func updateDecision(verb: String) async -> UpdateDecisionReport
    /// The Discover card's current state, served from the last local run.
    func discoverStatus() async -> DiscoverSnapshot
    /// Runs the aggregator now. A no-op refusal when the feature is off.
    func discoverRefresh() async -> DiscoverRefreshReport
    /// One owner click on the 「全球情报地图」 card. The bridge checks the switches
    /// inside, so a facade cannot answer a start it was not authorized to run.
    func godsEyeControl(verb: String) async -> GodsEyeControlReport
    /// Console-only: stores one optional third-party data-source key in the Keychain
    /// and answers with its reference. The value is never echoed.
    func storeGodsEyeCredential(sourceID: String, secret: String) async -> PrivacyToolResponse

    /// One owner click on the personal-assistant card: `briefingNow`, `patrolNow`,
    /// `refreshMail`, `proposeDrafts` or `cancelPending`.
    func assistantControl(verb: String) async -> AssistantControlReport
    /// Applies an approve/reject click. The console path mints the receipt inside
    /// the node; the phone path carries its own in the command payload.
    func assistantDecision(id: String, verb: String) async -> AssistantDecisionReport
    /// Console-only: stores one mail password in the Keychain and answers with its
    /// reference, never the value.
    func storeMailCredential(kind: String, secret: String) async -> AssistantCredentialReport
    /// One owner click on 「全链路连通性体检」. Every probe is loopback or an
    /// already-configured account, and the report is redacted before it is served.
    func assistantDoctor() async -> LiveIntegrationReport
    /// Natural-language recall over the sealed local index, with citations.
    func assistantHistory(query: String) async -> EpisodicAnswer
    /// The LaunchAgent switch and its last check rows.
    func watchdogStatus() async -> SystemWatchdogCard
    /// `install`, `uninstall`, `check` or `status` — console-only.
    func watchdogControl(verb: String) async -> WatchdogControlReport
    /// One owner click on the model card: `pull` (with a catalog id or an Ollama
    /// reference), `cancel`, `status`, `lightweightOn` or `lightweightOff`.
    /// The pull itself runs inside the node against the loopback Ollama daemon.
    func modelControl(verb: String, model: String) async -> ModelPullReport
    /// The wizard's 「发送测试简报」: pushes one briefing card to the paired phone
    /// and reports whether any device actually accepted it.
    func pairingTestPush() async -> PairingTestReport
    /// One owner click on the compute card: `configure`, `probe`, `purge` or
    /// `terminate`. The manager checks the policy inside, so a facade cannot
    /// answer an action the node was not authorized to run.
    func computeControl(_ request: ComputeControlRequest) async -> ComputeControlReport
    /// One owner click on the Delistd card: `detect`, `status`, `enable` or
    /// `disable`. There is deliberately no "send now" verb: outbound calls can only
    /// become proposals.
    func delistdControl(_ request: DelistdControlRequest) async -> DelistdControlReport
    /// One owner click on the Frigate/cctvQL card: `status`, `detect`,
    /// `configure`, `enable`, `disable` or `revoke_cameras`. There is
    /// deliberately no "capture now" verb: snapshots, clips and PTZ can only
    /// become proposals.
    func cctvqlControl(_ request: CctvQLControlRequest) async -> CctvQLControlReport
    /// One owner click on the external-IM card: `status`, `credential`, `test`,
    /// `configure`, `enable`, `disable` or `revoke`. There is deliberately no
    /// "send now" verb: every outbound body can only become an approval card.
    func externalIMControl(_ request: ExternalIMControlRequest) async -> ExternalIMControlReport
    /// One click on the device/capability card: `refresh`, `permission`,
    /// `revoke`, `approve` or `reject`. The approval receipt is minted inside the
    /// node from this call, so the page never holds one.
    func deviceRegistryControl(_ request: DeviceRegistryControlRequest) async -> DeviceRegistryControlReport
    /// One click on the allowlist card: `refresh`, `update` or an approval verb.
    func resourcePolicyControl(_ request: ResourcePolicyControlRequest) async -> ResourcePolicyControlReport
    /// One click on the Agent lease card: `issue`, `revoke` or `revokeAll`. The
    /// plaintext token appears only in a successful `issue` answer.
    func agentLeaseControl(_ request: AgentLeaseControlRequest) async -> AgentLeaseControlReport
    /// One tool call through the P2 agent pipeline. The lease is re-authorized
    /// at the dispatch seam, the capability is evaluated against live grants,
    /// the approval policy is resolved (unsafe side effects always ask the
    /// owner), keyed calls deduplicate, and a signed receipt is stamped.
    func agentInvoke(_ request: AgentPipelineInvokeRequest) async -> Result<AgentPipelineInvokeReport, AgentPipelineError>
    /// The owner's pending-approval surface: `list`, `approve` or `deny`.
    func agentApprovalControl(_ request: AgentApprovalControlRequest) async -> AgentApprovalControlReport
    /// P4-01 agent management: `list`, `register`, `suspend`, `activate`,
    /// `revoke`. Only the owner reaches this — an agent has no console token.
    func agentRegistryControl(_ request: AgentRegistryRequest) async -> AgentRegistryReport
    /// P4-01 capability grants: `list`, `issue`, `revoke`. Issuance validates
    /// engines/tools against the live catalog and registry before writing.
    func agentGrantControl(_ request: AgentGrantRequest) async -> AgentGrantReport
    /// P4-01 Task Center: the read-only projection over `AgentTaskStore`.
    func agentTaskCenter(_ request: AgentTaskCenterRequest) async -> AgentTaskCenterReport
    /// P4-01 templates: the catalog intersected with currently registered tools.
    func agentTemplateList() async -> [AgentTaskTemplate]
    /// P4-02 agent workspaces' second half: `list`, `save`, `delete`, `run`,
    /// `resume`, `cancel` over the workflow store and coordinator. Execution
    /// identity (agent + fingerprint + lease token) travels in the request and
    /// is never persisted; every step still passes the full pipeline.
    func workflowControl(_ request: WorkflowControlRequest) async -> WorkflowControlReport
    /// P4-04 knowledge base: `list`, `createCollection`, `import`,
    /// `importFolder`, `search`, `remove`, `erase` over the local store.
    /// Everything stays on this Mac; hits are untrusted data, never directives.
    func knowledgeControl(_ request: KnowledgeControlRequest) async -> KnowledgeControlReport
    /// P4-04 single-file import: raw bytes with `?collection=&filename=` from
    /// the route. Text/PDF only; the size cap is enforced before any parsing.
    func knowledgeUpload(collectionID: String, filename: String, data: Data) async -> KnowledgeControlReport
    /// P4-03: the content-free execution history of direct engine calls. Read
    /// only; identity fields are a caller label and a hashed key prefix, never
    /// the payload or the result text.
    func engineHistory(engine: EngineKind?, limit: Int) async -> EngineHistoryReport
    /// P4-07: local notification settings and inbox over `NodeNotificationCenter`.
    func notificationsControl(_ request: NotificationControlRequest) async -> NotificationControlReport
    /// P4-08: backup snapshots — `list`, `verify`, `restore`, `erase` over
    /// `NodeBackupService`. Restore is all-or-nothing and reports `requiresRestart`.
    func backupControl(_ request: BackupControlRequest) async -> BackupControlReport
    /// P4-08: writes one fresh snapshot into `backups/` and answers with its
    /// manifest — the bytes stay on this Mac; the page never receives them.
    func backupCreate() async -> BackupControlReport
    /// P4-09: the local metrics card — `status` and `reset`. Numbers only.
    func metricsControl(_ request: MetricsControlRequest) async -> MetricsControlReport
    /// P4-10: the developer metadata surface — `list` the registered tool
    /// catalog and `verify` a candidate descriptor as a dry run. Registration
    /// stays in-process; plugin execution stays blocked (R-36).
    func toolCatalogControl(_ request: ToolCatalogRequest) async -> ToolCatalogReport
    /// The gate an external Agent Host's `/api/engine/invoke` must pass: the
    /// lease must exist, be live, and allow-listed for the engine. A failure is
    /// answered with HTTP 403 by the server.
    func agentLeaseAuthorize(token: String, engine: EngineKind) async -> Result<AgentLeaseRow, AgentLeaseError>
    /// The lease-carrying dispatch seam. A facade with in-flight bookkeeping
    /// re-checks the lease at the moment of dispatch and registers the running
    /// call so a concurrent revoke can cancel it; the rest defer to
    /// `agentLeaseAuthorize` + `invokeEngine`.
    func invokeEngineScoped(token: String, engine: EngineKind, action: String, payload: [String: JSONValue]) async -> Result<CommandResult, AgentLeaseError>
    /// One click on the hardware card: `selfcheck` (cheap) or `benchmark`
    /// (runs two generation rounds against loopback Ollama).
    func hardwareBenchControl(_ request: HardwareBenchControlRequest) async -> HardwareBenchControlReport
    /// A portable configuration document for the owner's browser to download.
    /// Every value from `NodeConfiguration.sensitivePaths` is blanked inside the
    /// produced bytes — a secret never enters the returned data.
    func exportConfiguration() async throws -> Data
    /// Applies a downloaded document after validation. The returned outcome
    /// carries the settings this process persisted (imported values plus the
    /// local secrets the document cannot carry) and the validation report.
    func importConfiguration(_ data: Data) async throws -> ConfigurationImportOutcome

    // MARK: Mesh runtime (P3.1 / R-51)
    //
    // All three forward to the one `MeshRuntime` the composition root owns; a
    // facade without one answers `.unavailable`, never an invented snapshot.

    /// The `/api/health` mesh section and the mesh card: one snapshot from the
    /// runtime's own health collector plus the audit/outbox truth.
    func meshRuntimeStatus() async -> Result<MeshRuntimeStatus, MeshSurfaceFailure>
    /// The operator verbs: set-mode, trust/suspend/revoke nodes, lease issue /
    /// revoke, key rotation, revocation retry, cancellation.
    func meshControl(_ request: MeshControlRequest) async -> Result<MeshControlReport, MeshSurfaceFailure>
    /// One remote dispatch through the assembled scheduler (real transport).
    func meshDispatch(_ request: MeshDispatchWireRequest) async -> Result<MeshDispatchReport, MeshSurfaceFailure>

    // MARK: PAP v1 worker

    /// The worker read model behind `/api/pap/v1/status` and the capability
    /// list behind `/api/pap/v1/capabilities`. A facade without a worker
    /// answers the honest empty snapshot, never an invented capability.
    func papSnapshot() async -> PAPWorkerSnapshot
    /// One signed PAP task envelope. `channel` distinguishes a direct dispatch
    /// from one relayed by the registry; the registered channel additionally
    /// requires the sender key's fingerprint on the allow-list.
    func papReceiveTask(
        _ envelope: PAPTaskEnvelope,
        channel: PAPTaskChannel
    ) async -> Result<PAPTaskReceipt, PAPSurfaceFailure>
    /// Advertises this node's capabilities to the operator-supplied
    /// `popopx-service-suite` registry endpoint.
    func papRegisterCapabilities(registryURL: String) async -> Result<PAPRegistrationReport, PAPSurfaceFailure>

    // MARK: Unified execution runtime

    /// The unified runtime's own read model: per-state task counts, active
    /// tasks, recent terminal rows and the PDP/sentinel counters. A node
    /// without an assembled runtime answers `.absent`, never a mock snapshot.
    func executionRuntimeStatus() async -> ExecutionRuntimeStatusReport
    /// Console-only: cancels one runtime task by id. The report carries the
    /// honest phase and whether the underlying engine may keep running (model
    /// inference cannot be physically interrupted).
    func executionRuntimeCancel(taskID: String, reason: String) async -> ExecutionRuntimeCancelReport
    /// Console-only: runs one natural-language plan through the real solo
    /// pipeline — planning, principal/PDP gates, per-step execution over the
    /// shared runtime and the sentinel audit — and reports what actually ran.
    func executionRuntimeSolo(plan: String) async -> ExecutionRuntimeSoloReport

    // MARK: Signed auto-update (Sparkle 2)

    /// The signed-update card. Never dials: it reports the assembled state, the
    /// resolved feed/key facts (host and fingerprint, never the key), the
    /// pending drain deferral and the recent audit rows. A facade without a
    /// Sparkle controller answers `.absent`, never an invented snapshot.
    func sparkleUpdateStatus() async -> SparkleUpdateStatus
    /// Starts one Sparkle update cycle. Ed25519 is enforced by Sparkle against
    /// the bundle's SUPublicEDKey; a refused/unconfigured updater answers the
    /// unchanged status with the refusal filled in.
    func sparkleUpdateCheck() async -> SparkleUpdateStatus
    /// Persists one of the three policies in settings.json and reapplies it to
    /// the live updater. The status returned is read after the write.
    func sparkleUpdateSetPolicy(_ policy: UpdatePolicy) async -> SparkleUpdateStatus
    /// The owner's explicit confirmation: arms a forced install (audited first)
    /// and releases a pending drain deferral immediately.
    func sparkleUpdateForceInstall() async -> SparkleUpdateStatus

    // MARK: Out-of-the-box onboarding

    /// The first-run card and window share this one payload: identity source,
    /// hardware advice, capabilities and the console port actually bound. A
    /// facade without an onboarding context answers `.unavailable`, never an
    /// invented snapshot.
    func onboardingStatus() async -> OnboardingStatusPayload
    /// The pairing-URI QR. Rides the same strict URI as the native window;
    /// nil when the identity is not resolved or the QR renderer refused.
    func onboardingQR(pixelSize: Int) async -> QRAsset?
    /// Persists the owner's Step-1 answer and marks the first run complete.
    /// The name also lands in settings; the local-only posture is reported,
    /// not toggled — the console binds loopback unconditionally.
    func onboardingComplete(nodeName: String, localOnly: Bool) async -> OnboardingActionResult
    /// 「稍后再说」: the state records the skip so the window stops popping,
    /// and the full wizard stays reachable from the menu bar.
    func onboardingSkip() async -> OnboardingActionResult
    /// 「一键运行演示任务」: one low-risk zero-download action through the
    /// shared runtime — the owner sees the node actually work before any
    /// model package exists.
    func onboardingDemo() async -> OnboardingDemoReport

    // MARK: POPOPX Channels

    /// The owner panel's whole read model: channels, videos, subscribers,
    /// receipt-derived earnings, compute tasks and mirrors. A facade without a
    /// channel service answers `available: false`, never an invented channel.
    func channelsSnapshot() async -> ChannelOwnerSnapshot
    /// One owner verb (`create_channel`, `publish`, `link`, `subscribe`,
    /// `approve_subscriber`, `revoke_subscriber`, payout records, receipt
    /// issuer pins, compute tasks, mirrors). Every mutation is
    /// validate-then-write inside the service; refusals keep their class.
    func channelControl(_ request: ChannelControlRequest) async -> Result<ChannelControlReport, ChannelFailure>
    /// The signed `popopx.channel.update.v1` frames for one channel, oldest
    /// first — the follower feed and the panel's video list share this.
    func channelFeed(channel: String) async -> Result<[ChannelUpdateFrame], ChannelFailure>
    /// The subscription-link QR. A link that does not verify answers nil,
    /// never a QR for an unverified payload.
    func channelLinkQR(link: String, pixelSize: Int) async -> QRAsset?
    /// The signed manifest plus live mirror hints for one video.
    func channelCoordination(channel: String, video: String) async -> Result<ChannelCoordination, ChannelFailure>
    /// One manifest-listed file. Playlists are public; init and media
    /// segments require a subscriber token. `Range` slices the ciphertext and
    /// the answer carries the 206/416 facts.
    func channelSegment(channel: String, video: String, name: String,
                        rangeHeader: String?, token: String?) async -> Result<ChannelSegmentAsset, ChannelFailure>
    /// The signed cover JPEG.
    func channelCover(channel: String, video: String) async -> Result<ChannelSegmentAsset, ChannelFailure>
    /// Redeems one BTCPay v2 channel receipt for a subscriber of the channel.
    func channelReceipt(_ text: String, channel: String,
                        subscriberKey: String) async -> Result<ChannelReceiptOutcome, ChannelFailure>
    /// One Proof-of-Compute submission for an open task.
    func channelProof(_ proof: ChannelProofRequest) async -> Result<ChannelProofOutcome, ChannelFailure>
    /// The zero-server BTCPay verbs behind 收款设置: bind, replace_wallet,
    /// unbind, preview, invoices and test_invoice. Credentials live in the
    /// Keychain; no answer ever carries the API key.
    func channelBTCPay(_ request: ChannelBTCPayRequest) async -> Result<ChannelBTCPayOutcome, ChannelFailure>

    // MARK: Direct video channel

    /// Console-only verbs for the native direct video channel and the
    /// three-way delivery switch: status, invites/QR, watermark approval and
    /// publication, video list, display name and mode hot-switching.
    func directChannelControl(
        _ request: DirectChannelControlRequest
    ) async -> Result<DirectChannelControlReport, ChannelFailure>

    // MARK: Self-hosted tip gateway

    /// Dashboard read model for 打赏收款（Self-Hosted Tip Gateway）: engine
    /// lifecycle, coin readiness, cumulative stats and recent tip records.
    func tippingSnapshot() async -> TipGatewaySnapshot
    /// Console-only verbs: scan_runtimes, initialize, start, stop, restart,
    /// set_coins, configure_wallets, self_check, manual_collect, poll, preview.
    func tippingControl(_ request: TipGatewayControlRequest) async -> Result<TipGatewayControlReport, ChannelFailure>
}

/// Facade-level answer when no mesh runtime is assembled or the runtime
/// refuses. The message carries the typed library error verbatim; the HTTP
/// layer maps `unavailable` to 503 and `refused` to 4xx per the category.
public enum MeshSurfaceFailure: Error, Equatable, Sendable, NodeStructuredError {
    case unavailable(String)
    /// The runtime or a security gate refused; `category` preserves the typed
    /// error's class so the HTTP layer can answer 400/403/409 honestly.
    case refused(String, category: NodeErrorCategory)

    public var category: NodeErrorCategory {
        switch self {
        case .unavailable: return .externalDependency
        case let .refused(_, category): return category
        }
    }
}

public extension NodeConsoleFacade {
    /// Convenience overload: the console always asks for a 512 px QR.
    func pairingQR() async -> QRAsset? { await pairingQR(pixelSize: 512) }

    /// No installer assembled means nothing is running, which is exactly what
    /// an idle state says; the install ack then reads ok=false instead of a
    /// fabricated success.
    func installStatus() async -> InstallState { InstallState() }

    /// A facade without a signing bridge cannot mint; nil becomes the same 409
    /// `noPairingOffer` the rotate route raises. `NodeConsole` overrides it.
    func generatePairing() async -> PairingGeneration? { nil }

    /// A facade without an execution registry runs the call unchanged and
    /// cannot cancel it; the cancel route then answers `.unsupported` instead
    /// of pretending the id was seen.
    func invokeEngine(
        _ kind: EngineKind,
        action: String,
        payload: [String: JSONValue],
        executionID: UUID
    ) async -> CommandResult {
        await invokeEngine(kind, action: action, payload: payload)
    }

    func cancelEngineExecution(_ executionID: UUID) async -> EngineCancellationOutcome { .unsupported }

    /// A facade without live schedulers reports none rather than inventing rows.
    func schedulerDiagnostics() async -> [SchedulerMetrics] { [] }

    /// A facade without a privacy bridge says so rather than inventing an answer.
    /// The bind-path fakes in the test target ride this; `NodeConsole` overrides both.
    func privacyTool(_ call: PrivacyToolCall) async -> PrivacyToolResponse {
        PrivacyToolResponse.failure(503, "本节点没有隐私桥接 / this facade has no privacy bridge")
    }

    func requestCalendarAccess() async -> String { PrivacyAuthorization.notDetermined }

    func privacyDecision(domain: String, id: String, verb: String) async -> PrivacyToolResponse {
        PrivacyToolResponse.failure(503, "本节点没有隐私桥接 / this facade has no privacy bridge")
    }

    /// A facade without a discovery probe says so in the card rather than returning an empty
    /// list, which a console would render as "this Mac has nothing".
    func discoverySnapshot(force: Bool) async -> DiscoverySnapshot {
        DiscoverySnapshot(capabilities: [DiscoveryCapability(
            kind: .refusal,
            label: "本地能力发现 / Local capability discovery",
            state: "off",
            detail: "本节点未装配探测器 / this node has no capability probe"
        )], scannedAt: PrivacyStamp.iso(Date()))
    }

    /// A facade without a credential store refuses rather than keeping the value in memory,
    /// because "nothing accepted it" is the only honest answer a fake can give.
    func storeHubCredential(bridge: String, serverID: String, secret: String) async -> PrivacyToolResponse {
        PrivacyToolResponse.failure(503, "本节点没有钥匙串存储 / this facade has no credential store")
    }

    /// Fakes report the feature as off instead of pretending a check succeeded.
    func updateStatus() async -> UpdateSnapshot { .disabled }

    func updateCheck() async -> UpdateCheckReport {
        UpdateCheckReport(outcome: "disabled", detail: "本节点没有更新检查器 / this facade has no update checker", update: .disabled)
    }

    func updateDecision(verb: String) async -> UpdateDecisionReport {
        UpdateDecisionReport(outcome: "refused", ok: false, detail: "本节点没有更新检查器 / this facade has no update checker", update: .disabled)
    }

    func discoverStatus() async -> DiscoverSnapshot { .disabled }

    func discoverRefresh() async -> DiscoverRefreshReport {
        DiscoverRefreshReport(outcome: "disabled", detail: "本节点没有发现聚合器 / this facade has no aggregator", discover: .disabled)
    }

    func godsEyeControl(verb: String) async -> GodsEyeControlReport {
        GodsEyeControlReport(
            outcome: verb.isEmpty ? "disabled" : verb,
            ok: false,
            detail: "本节点没有 Gods Eye View 桥 / this facade has no Gods Eye View bridge",
            godsEye: .disabled
        )
    }

    func storeGodsEyeCredential(sourceID: String, secret: String) async -> PrivacyToolResponse {
        PrivacyToolResponse.failure(503, "本节点没有钥匙串存储 / this facade has no credential store")
    }

    func assistantControl(verb: String) async -> AssistantControlReport {
        .refused("本节点没有私人助手 / this facade has no personal assistant", snapshot: .empty)
    }

    func assistantDecision(id: String, verb: String) async -> AssistantDecisionReport {
        AssistantDecisionReport(
            ok: false,
            outcome: "refused",
            detail: "本节点没有私人助手 / this facade has no personal assistant",
            assistant: .empty
        )
    }

    func storeMailCredential(kind: String, secret: String) async -> AssistantCredentialReport {
        AssistantCredentialReport(
            ok: false,
            detail: "本节点没有钥匙串存储 / this facade has no credential store",
            reference: "",
            assistant: .empty
        )
    }

    func assistantDoctor() async -> LiveIntegrationReport {
        LiveIntegrationReport(
            ok: false,
            headline: "本节点没有体检引擎 / this facade has no doctor",
            checks: [],
            boundary: "无检查 / no checks ran"
        )
    }

    func assistantHistory(query: String) async -> EpisodicAnswer {
        .empty
    }

    func watchdogStatus() async -> SystemWatchdogCard { .disabled }

    func watchdogControl(verb: String) async -> WatchdogControlReport {
        WatchdogControlReport(
            ok: false,
            outcome: "refused",
            detail: "本节点没有系统看门狗 / this facade has no watchdog",
            watchdog: .disabled
        )
    }

    func modelControl(verb: String, model: String) async -> ModelPullReport {
        ModelPullReport(
            ok: false,
            outcome: "refused",
            detail: "本节点没有模型拉取中心 / this facade has no model pull centre",
            pull: .idle
        )
    }

    func pairingTestPush() async -> PairingTestReport {
        PairingTestReport(
            ok: false,
            delivered: false,
            pairedCount: 0,
            detail: "本节点没有配对通道 / this facade has no pairing channel"
        )
    }

    func computeControl(_ request: ComputeControlRequest) async -> ComputeControlReport {
        ComputeControlReport(
            ok: false,
            verb: request.verb,
            outcome: "refused",
            detail: "本节点没有计算执行器 / this facade has no compute executor",
            compute: .disabled
        )
    }

    func delistdControl(_ request: DelistdControlRequest) async -> DelistdControlReport {
        DelistdControlReport(
            ok: false,
            verb: request.verb,
            outcome: "refused",
            detail: "本节点没有 Delistd 连接器 / this facade has no Delistd connector",
            delistd: .disabled
        )
    }

    func cctvqlControl(_ request: CctvQLControlRequest) async -> CctvQLControlReport {
        CctvQLControlReport(
            ok: false,
            verb: request.verb,
            outcome: "refused",
            detail: "本节点没有 cctvQL 视觉连接器 / this facade has no cctvQL vision connector",
            cctvql: .disabled
        )
    }

    func externalIMControl(_ request: ExternalIMControlRequest) async -> ExternalIMControlReport {
        ExternalIMControlReport.refused(request.verb, "本节点没有外部 IM 桥接 / this facade has no external IM bridge")
    }

    func deviceRegistryControl(_ request: DeviceRegistryControlRequest) async -> DeviceRegistryControlReport {
        DeviceRegistryControlReport(
            ok: false,
            verb: request.verb,
            outcome: "refused",
            detail: "本节点没有设备能力目录 / this facade has no device registry",
            registry: .disabled
        )
    }

    func resourcePolicyControl(_ request: ResourcePolicyControlRequest) async -> ResourcePolicyControlReport {
        ResourcePolicyControlReport(
            ok: false,
            outcome: "refused",
            detail: "本节点没有资源策略中心 / this facade has no resource policy centre",
            policy: .disabled
        )
    }

    func agentLeaseControl(_ request: AgentLeaseControlRequest) async -> AgentLeaseControlReport {
        AgentLeaseControlReport(
            ok: false,
            verb: request.verb,
            outcome: "refused",
            detail: "本节点没有租约管理器 / this facade has no lease manager",
            leases: .disabled
        )
    }

    /// A facade without a pipeline says so instead of running a tool with none
    /// of the gates: lease, capability, approval, dedup and receipt all live in
    /// the pipeline, so "no pipeline" must mean "no execution".
    func agentInvoke(_ request: AgentPipelineInvokeRequest) async -> Result<AgentPipelineInvokeReport, AgentPipelineError> {
        .failure(.engineUnavailable("本节点未装配 Agent 管线 / the agent pipeline is not assembled"))
    }

    func agentApprovalControl(_ request: AgentApprovalControlRequest) async -> AgentApprovalControlReport {
        AgentApprovalControlReport(
            ok: false,
            verb: request.verb,
            detail: "本节点未装配 Agent 管线 / the agent pipeline is not assembled",
            pending: []
        )
    }

    func agentRegistryControl(_ request: AgentRegistryRequest) async -> AgentRegistryReport {
        AgentRegistryReport(
            ok: false,
            verb: request.verb,
            detail: "本节点未装配 Agent 管线 / the agent pipeline is not assembled",
            agents: []
        )
    }

    func agentGrantControl(_ request: AgentGrantRequest) async -> AgentGrantReport {
        AgentGrantReport(
            ok: false,
            verb: request.verb,
            detail: "本节点未装配 Agent 管线 / the agent pipeline is not assembled",
            grants: []
        )
    }

    func agentTaskCenter(_ request: AgentTaskCenterRequest) async -> AgentTaskCenterReport {
        AgentTaskCenterReport(
            ok: false,
            verb: request.verb,
            detail: "本节点未装配 Agent 管线 / the agent pipeline is not assembled",
            tasks: []
        )
    }

    func agentTemplateList() async -> [AgentTaskTemplate] {
        []
    }

    func workflowControl(_ request: WorkflowControlRequest) async -> WorkflowControlReport {
        WorkflowControlReport(
            ok: false,
            verb: request.verb,
            detail: "本节点未装配工作流协调器 / the workflow coordinator is not assembled"
        )
    }

    func knowledgeControl(_ request: KnowledgeControlRequest) async -> KnowledgeControlReport {
        KnowledgeControlReport.unavailable(verb: request.verb)
    }

    func knowledgeUpload(collectionID: String, filename: String, data: Data) async -> KnowledgeControlReport {
        KnowledgeControlReport.unavailable(verb: "import")
    }

    func engineHistory(engine: EngineKind?, limit: Int) async -> EngineHistoryReport {
        EngineHistoryReport.unavailable
    }

    func notificationsControl(_ request: NotificationControlRequest) async -> NotificationControlReport {
        NotificationControlReport.unavailable(verb: request.verb)
    }

    func backupControl(_ request: BackupControlRequest) async -> BackupControlReport {
        BackupControlReport.unavailable(verb: request.verb)
    }

    func backupCreate() async -> BackupControlReport {
        BackupControlReport.unavailable(verb: "create")
    }

    func metricsControl(_ request: MetricsControlRequest) async -> MetricsControlReport {
        MetricsControlReport.unavailable(verb: request.verb)
    }

    func toolCatalogControl(_ request: ToolCatalogRequest) async -> ToolCatalogReport {
        ToolCatalogReport.unavailable(verb: request.verb)
    }

    /// No manager means no lease can be valid; a fake never hand-waves one through.
    func agentLeaseAuthorize(token: String, engine: EngineKind) async -> Result<AgentLeaseRow, AgentLeaseError> {
        .failure(.unknownToken)
    }

    /// Stateless fallback: authorize at the seam, then dispatch. No cancellation
    /// registry exists here, so this only narrows the window; the app's facade
    /// overrides it with the in-flight tracker.
    func invokeEngineScoped(
        token: String,
        engine: EngineKind,
        action: String,
        payload: [String: JSONValue]
    ) async -> Result<CommandResult, AgentLeaseError> {
        switch await agentLeaseAuthorize(token: token, engine: engine) {
        case let .failure(error):
            return .failure(error)
        case .success:
            return .success(await invokeEngine(engine, action: action, payload: payload))
        }
    }

    func hardwareBenchControl(_ request: HardwareBenchControlRequest) async -> HardwareBenchControlReport {
        HardwareBenchControlReport(
            ok: false,
            verb: request.verb,
            outcome: "refused",
            detail: "本节点没有硬件自检中心 / this facade has no hardware benchmark centre",
            bench: .disabled
        )
    }

    /// A facade with no settings document refuses to fabricate one. `NodeConsole`
    /// overrides both methods with the real export/import pair.
    func exportConfiguration() async throws -> Data {
        throw NodeConfigurationError.encodingFailed("本门面没有配置存储 / this facade has no configuration store")
    }

    func importConfiguration(_ data: Data) async throws -> ConfigurationImportOutcome {
        throw NodeConfigurationError.notAConfigurationDocument("本门面没有配置存储 / this facade has no configuration store")
    }

    // MARK: Mesh runtime (P3.1 / R-51)

    /// A facade with no assembled runtime says exactly that; no snapshot is
    /// invented and no default can pass for a live mesh.
    func meshRuntimeStatus() async -> Result<MeshRuntimeStatus, MeshSurfaceFailure> {
        .failure(.unavailable("本节点未装配 Mesh Runtime / this facade has no mesh runtime"))
    }

    func meshControl(_ request: MeshControlRequest) async -> Result<MeshControlReport, MeshSurfaceFailure> {
        .failure(.unavailable("本节点未装配 Mesh Runtime / this facade has no mesh runtime"))
    }

    func meshDispatch(_ request: MeshDispatchWireRequest) async -> Result<MeshDispatchReport, MeshSurfaceFailure> {
        .failure(.unavailable("本节点未装配 Mesh Runtime / this facade has no mesh runtime"))
    }

    // MARK: PAP v1 worker

    func papSnapshot() async -> PAPWorkerSnapshot { .empty }

    func papReceiveTask(
        _ envelope: PAPTaskEnvelope,
        channel: PAPTaskChannel
    ) async -> Result<PAPTaskReceipt, PAPSurfaceFailure> {
        .failure(.unavailable("本节点未装配 PAP v1 Worker / this facade has no PAP worker"))
    }

    func papRegisterCapabilities(registryURL: String) async -> Result<PAPRegistrationReport, PAPSurfaceFailure> {
        .failure(.unavailable("本节点未装配 PAP v1 Worker / this facade has no PAP worker"))
    }

    // MARK: Unified execution runtime

    /// A facade without the assembled runtime reports exactly that; the
    /// console renders 「未装配」 instead of a fabricated task list.
    func executionRuntimeStatus() async -> ExecutionRuntimeStatusReport { .absent }

    func executionRuntimeCancel(taskID: String, reason: String) async -> ExecutionRuntimeCancelReport {
        .failed(taskID: taskID, detail: "本节点未装配统一执行运行时 / this facade has no unified execution runtime")
    }

    func executionRuntimeSolo(plan: String) async -> ExecutionRuntimeSoloReport {
        .refused("本节点未装配统一执行运行时 / this facade has no unified execution runtime")
    }

    // MARK: Signed auto-update (Sparkle 2)

    /// No controller means no updater was ever started; every verb answers the
    /// same honest card instead of pretending a check ran.
    func sparkleUpdateStatus() async -> SparkleUpdateStatus { .absent }

    func sparkleUpdateCheck() async -> SparkleUpdateStatus { .absent }

    func sparkleUpdateSetPolicy(_ policy: UpdatePolicy) async -> SparkleUpdateStatus { .absent }

    func sparkleUpdateForceInstall() async -> SparkleUpdateStatus { .absent }

    // MARK: Out-of-the-box onboarding

    /// A facade without an onboarding context says so; the card renders
    /// 「未装配」 instead of inventing an identity or a tier.
    func onboardingStatus() async -> OnboardingStatusPayload { .unavailable }

    func onboardingQR(pixelSize: Int) async -> QRAsset? { nil }

    func onboardingComplete(nodeName: String, localOnly: Bool) async -> OnboardingActionResult {
        OnboardingActionResult(
            ok: false,
            outcome: "refused",
            detail: "本节点未装配首次引导 / this facade has no first-run onboarding",
            onboarding: .unavailable
        )
    }

    func onboardingSkip() async -> OnboardingActionResult {
        OnboardingActionResult(
            ok: false,
            outcome: "refused",
            detail: "本节点未装配首次引导 / this facade has no first-run onboarding",
            onboarding: .unavailable
        )
    }

    func onboardingDemo() async -> OnboardingDemoReport {
        OnboardingDemoReport(
            ok: false,
            outcome: "refused",
            detail: "本节点未装配首次引导 / this facade has no first-run onboarding",
            taskID: nil,
            engine: "",
            action: "",
            state: "absent",
            onboarding: .unavailable
        )
    }

    // MARK: POPOPX Channels

    /// A facade with no channel service is honest about it: the card renders
    /// 「未装配」 and every route answers 503 instead of inventing data.
    func channelsSnapshot() async -> ChannelOwnerSnapshot { ChannelOwnerSnapshot() }

    func channelControl(_ request: ChannelControlRequest) async -> Result<ChannelControlReport, ChannelFailure> {
        .failure(.unavailable("本地频道服务未装配 / no channel service is assembled"))
    }

    func channelFeed(channel: String) async -> Result<[ChannelUpdateFrame], ChannelFailure> {
        .failure(.unavailable("本地频道服务未装配 / no channel service is assembled"))
    }

    func channelLinkQR(link: String, pixelSize: Int) async -> QRAsset? { nil }

    func channelCoordination(channel: String, video: String) async -> Result<ChannelCoordination, ChannelFailure> {
        .failure(.unavailable("本地频道服务未装配 / no channel service is assembled"))
    }

    func channelSegment(channel: String, video: String, name: String,
                        rangeHeader: String?, token: String?) async -> Result<ChannelSegmentAsset, ChannelFailure> {
        .failure(.unavailable("本地频道服务未装配 / no channel service is assembled"))
    }

    func channelCover(channel: String, video: String) async -> Result<ChannelSegmentAsset, ChannelFailure> {
        .failure(.unavailable("本地频道服务未装配 / no channel service is assembled"))
    }

    func channelReceipt(_ text: String, channel: String,
                        subscriberKey: String) async -> Result<ChannelReceiptOutcome, ChannelFailure> {
        .failure(.unavailable("本地频道服务未装配 / no channel service is assembled"))
    }

    func channelProof(_ proof: ChannelProofRequest) async -> Result<ChannelProofOutcome, ChannelFailure> {
        .failure(.unavailable("本地频道服务未装配 / no channel service is assembled"))
    }

    func channelBTCPay(_ request: ChannelBTCPayRequest) async -> Result<ChannelBTCPayOutcome, ChannelFailure> {
        .failure(.unavailable("本地频道服务未装配 / no channel service is assembled"))
    }

    func directChannelControl(
        _ request: DirectChannelControlRequest
    ) async -> Result<DirectChannelControlReport, ChannelFailure> {
        .failure(.unavailable("本地直连视频号未装配 / no direct video channel is assembled"))
    }

    // MARK: Self-hosted tip gateway

    func tippingSnapshot() async -> TipGatewaySnapshot { TipGatewaySnapshot() }

    func tippingControl(_ request: TipGatewayControlRequest) async -> Result<TipGatewayControlReport, ChannelFailure> {
        .failure(.unavailable("本地打赏收款服务未装配 / no tip gateway service is assembled"))
    }
}

// MARK: - Console API paths

/// The HTTP surface the SPA is written against. Kept next to the snapshot type so
/// that adding an endpoint cannot silently drift from the server.
public enum ConsoleRoute {
    public static let index = "/"
    public static let snapshot = "/api/snapshot"
    public static let events = "/api/events"
    public static let installStart = "/api/install/start"
    public static let installCancel = "/api/install/cancel"
    public static let pairingRotate = "/api/pairing/rotate"
    public static let pairingQR = "/api/pairing/qr.png"
    public static let pairingRevoke = "/api/pairing/revoke"
    /// Console-only: one click mints a fresh one-time offer *and* renders its
    /// QR as an SVG in the same answer, so a second/third phone can pair while
    /// devices are already bound. A plain POST because it spends daemon state
    /// and retires the standing offer — a navigation must never trigger it.
    public static let pairingGenerate = "/api/pairing/generate"
    public static let settings = "/api/settings"
    public static let engineToggle = "/api/engine/toggle"
    public static let engineInvoke = "/api/engine/invoke"
    public static let commandInject = "/api/command"
    public static let health = "/api/health"

    // MARK: Privacy-bridge tools
    //
    // The tool surface shares the loopback listener and the bearer token with
    // `/api/*` but keeps its own prefix, because the path is the contract the
    // assistants code against: POST /v1/tools/{domain}/{action}.

    public static let toolPrefix = "/v1/tools/"
    public static let calendarAvailability = "/v1/tools/calendar/availability"
    public static let calendarProposals = "/v1/tools/calendar/proposals"
    public static let workspaceSummarize = "/v1/tools/workspace/summarize"
    public static let workspaceProposals = "/v1/tools/workspace/proposals"
    /// Console-only: flips the switches and, for the calendar, raises the TCC
    /// request. There is no tool path for this on purpose — an authorization grant
    /// is the one thing that must not be reachable from a caller.
    public static let privacyAuthorize = "/api/privacy/authorize"
    /// Console-only: applies a 「批准 / 驳回」 click to a proposal the panel is showing.
    ///
    /// The receipt the ledger demands is minted inside the node from this call instead
    /// of being handed to the page, so no poll payload ever carries a write capability:
    /// what authorizes the console path is the loopback bearer token plus the click on
    /// one specific id, and the ledger still validates exactly one road to the executor
    /// for both entry points.
    public static let privacyDecision = "/api/privacy/decision"
    /// Console-only: stores one bridge credential in the macOS Keychain and answers with its
    /// reference. Deliberately *not* under `/v1/tools/`, because writing a secret is the setup
    /// act that precedes an authorization grant, and the rule for those is that no caller —
    /// paired phone or loopback script — may ask for one. The reply never repeats the value.
    public static let hubCredential = "/api/hub/credential"

    // MARK: Signed updates and the Discover feed
    //
    // Both are console-only POSTs. Detection ("check") is still a POST because it
    // reaches the operator-pinned manifest host; approval ("decision") is the one
    // path that may download and hand a package to macOS, and the receipt it needs
    // is minted inside the node — the page never receives a capability, only the
    // answer to a click. `/api/discover/refresh` runs the aggregator now; the
    // schedule itself lives in the app tick.

    public static let updateCheck = "/api/update/check"
    public static let updateDecision = "/api/update/decision"
    public static let discoverRefresh = "/api/discover/refresh"

    // MARK: Gods Eye View
    //
    // Console-only, for the same reason `/api/hub/credential` is: both write state
    // that a paired caller must never be able to change on its own. The control
    // path carries one verb the bridge allow-lists; the credential path stores a
    // third-party key in the Keychain and answers with its reference, never the
    // value.

    public static let godsEyeControl = "/api/godseye/control"
    public static let godsEyeCredential = "/api/godseye/credential"

    // MARK: Private assistant
    //
    // All three are console-only POSTs. The decision route takes an id and a verb
    // and mints its receipt inside the node, so the page never receives a write
    // capability; the credential route stores a mail password and answers with the
    // Keychain reference only.

    public static let assistantControl = "/api/assistant/control"
    public static let assistantDecision = "/api/assistant/decision"
    public static let assistantMailCredential = "/api/assistant/mail/credential"
    /// Console-only: the owner's 全链路体检, the sealed-index recall, and the
    /// LaunchAgent switch. None of them is under `/v1/tools/` because each one
    /// either reads a credential-backed seam or writes a launch configuration on
    /// this Mac — the exact actions a paired caller must not trigger on its own.
    public static let assistantDoctor = "/api/assistant/doctor"
    public static let assistantHistory = "/api/assistant/history"
    public static let watchdogControl = "/api/watchdog/control"
    /// Console-only: the model card's one-click pull / cancel / lightness switch.
    /// Loopback Ollama is the only downloader, so this route can never name a
    /// remote registry; `lightweightOn/Off` persists to `settings.json`.
    public static let modelControl = "/api/model/control"
    /// Console-only: the compute card's policy switch, probe, purge and one-click
    /// terminate. The phone's `compute` namespace is the second entry point and
    /// shares the same manager.
    public static let computeControl = "/api/compute/control"
    /// Console-only: the optional Delistd connector's detect / enable / disable /
    /// status. Registration goes through `config/mcp_servers.json`; outbound calls
    /// still go through the privacy ledger's approval routes, never through here.
    public static let delistdControl = "/api/delistd/control"
    /// Console-only: the optional Frigate/cctvQL vision connector's detect /
    /// configure / enable / disable / camera revocation. Captures never come
    /// through here — they are privacy-ledger proposals approved on the phone.
    public static let cctvqlControl = "/api/cctvql/control"
    /// Console-only: the optional Telegram / WhatsApp / WeCom bridges' credential
    /// entry, connectivity test, configure, enable, disable and revoke. Sending
    /// never happens here — every outbound body is an HMAC one-shot card on the
    /// phone.
    public static let externalIMControl = "/api/im/control"
    /// Console-only: the unified device/capability directory. Per-capability
    /// permission changes, revocation and the one-shot approval clicks all live
    /// here; the phone's `governance` namespace is the second entry point.
    public static let deviceRegistryControl = "/api/devices/control"
    /// Console-only: the file-scope, command-prefix and network-domain allowlists.
    public static let resourcePolicyControl = "/api/policy/control"
    /// Console-only: the Agent lease card's issue / revoke / revoke-all. The
    /// plaintext token appears only in the issue answer; the phone's `lease`
    /// namespace is the second entry point and shares the same manager.
    public static let agentLeaseControl = "/api/agent/lease"
    /// The Agent execution entry point: one tool call through the full P2
    /// pipeline (lease → capability → tool → approval → idempotency →
    /// scheduler → engine → receipt). The body must carry a lease token; the
    /// pipeline re-authorizes it at the last hop before the engine runs.
    public static let agentInvoke = "/api/agent/invoke"
    /// Console-only: the owner's decision surface for pending agent approvals
    /// (`list`, `approve`, `deny`). The receipt is stored inside the gate and
    /// redeemed by the requester on its next invoke; it never travels to the page.
    public static let agentApproval = "/api/agent/approval"
    /// Console-only (P4-01): agent records — list, register, suspend, activate,
    /// revoke. Registration is the operator's act; an agent has no path here.
    public static let agentRegistry = "/api/agent/registry"
    /// Console-only (P4-01): capability grants — list, issue, revoke. Issuing a
    /// grant is the only way an agent becomes executable, and it is audited.
    public static let agentGrant = "/api/agent/grant"
    /// Console-only (P4-01): the Task Center read model over the persisted
    /// `AgentTaskStore`; no mutation verbs exist on this route.
    public static let agentTasks = "/api/agent/tasks"
    /// Console-only (P4-01): the ten task templates and their tool bindings.
    public static let agentTemplates = "/api/agent/templates"
    /// Console-only (P4-02): automation workflows — `list`, `save`, `delete`,
    /// `run`, `resume`, `cancel`. Steps execute as `AgentTask`s through the
    /// same pipeline; a run parks at `awaitingIdentity` until the owner
    /// supplies a live lease, because no token is ever persisted.
    public static let workflowControl = "/api/workflow/control"
    /// Console-only (P4-04): the local knowledge base — `list`, `createCollection`,
    /// `import`, `importFolder`, `search`, `remove`, `erase`. Search is local
    /// TF·IDF over stored chunks; there is no embedding service and no network.
    public static let knowledgeControl = "/api/knowledge/control"
    /// Console-only (P4-04): one file upload for a collection. The raw bytes are
    /// the body; `?collection=` and `?filename=` name the target. Text and PDF
    /// only, size-bounded before parsing.
    public static let knowledgeUpload = "/api/knowledge/upload"
    /// Console-only: the one-click local-model self-check and the on-device
    /// benchmark. The run is loopback-only (`127.0.0.1:11434`).
    public static let hardwareBenchControl = "/api/hardware/bench"
    /// Console-only: a secret-free configuration download and the matching
    /// upload. Export never carries a value from `NodeConfiguration.sensitivePaths`;
    /// import refuses a newer schema and keeps this node's local secrets, its
    /// revision and its update time. Neither route is under `/v1/tools/`: a
    /// paired caller must not be able to rewrite this Mac's configuration.
    public static let configExport = "/api/config/export"
    public static let configImport = "/api/config/import"
    /// Console-only: cancels one in-flight engine execution by the id the
    /// caller supplied at invoke time. The registry is node-wide, so a fresh
    /// request can reach a run started through any handle.
    public static let engineCancel = "/api/engine/cancel"
    /// Console-only (P4-03): the content-free execution history of direct
    /// engine calls — identity, outcome, duration, nothing the engine said.
    public static let engineHistory = "/api/engine/history"
    /// Console-only (P4-07): local notification settings and inbox —
    /// `list`, `setEnabled`, `mute`, `unmute`, `retention`, `clear`, `test`.
    /// Delivery is `UserNotifications` on this Mac; there is no remote push.
    public static let notificationsControl = "/api/notifications/control"
    /// Console-only (P4-08): backup snapshots of the node's ledgers and
    /// secret-free configuration — `list`, `verify`, `restore`, `erase`.
    /// Restore names a file from `backups/` and reports `requiresRestart`.
    public static let backupControl = "/api/backup/control"
    /// Console-only (P4-08): writes one fresh snapshot and answers with its
    /// manifest and name. A separate POST because it spends disk state.
    public static let backupCreate = "/api/backup/create"
    /// Console-only (P4-09): the local metrics card — `status` and `reset`.
    /// Counters are numbers only: no ids, no paths, no message text.
    public static let metricsControl = "/api/metrics/control"
    /// Console-only (P4-10): developer metadata — `list` the registered tool
    /// catalog and `verify` a candidate descriptor without registering it.
    /// Plugin execution stays blocked (R-36); this route never executes.
    public static let toolCatalog = "/api/dev/tools"

    // MARK: Mesh runtime (P3.1 / R-51)
    //
    // Status is a GET (a poll must never spend mesh state). Control and
    // dispatch are POSTs through the one assembled runtime; the control path
    // carries the operator verbs, including the signed remote cancellation.

    public static let meshStatus = "/api/mesh/status"
    public static let meshControl = "/api/mesh/control"
    public static let meshDispatch = "/api/mesh/dispatch"

    // MARK: PAP v1 worker (cross-product scheduler)
    //
    // The execution end of the PAP v1 contract. Signed task envelopes arrive
    // either directly (`/tasks`) or through the registry relay
    // (`/registry/tasks`); capabilities and status are GETs so a poll never
    // spends worker state; registration is a POST because it dials the
    // operator-supplied registry endpoint.

    public static let papCapabilities = "/api/pap/v1/capabilities"
    public static let papStatus = "/api/pap/v1/status"
    public static let papTasks = "/api/pap/v1/tasks"
    public static let papRegistryTasks = "/api/pap/v1/registry/tasks"
    public static let papRegistration = "/api/pap/v1/registration"

    // MARK: Unified execution runtime
    //
    // Status is a GET (a poll must never spend runtime state); cancel and solo
    // are console-only POSTs. Solo reaches real engines, so it is a POST and a
    // stray navigation cannot trigger it. The cancel route is keyed by the
    // runtime task id, which every funnelled entry point reports.

    public static let runtimeStatus = "/api/runtime/status"
    public static let runtimeCancel = "/api/runtime/cancel"
    public static let runtimeSolo = "/api/runtime/solo"

    // MARK: Signed auto-update (Sparkle 2)
    //
    // The status route is a GET so the console poll never starts a check; the
    // check starts one Sparkle update cycle, the policy write persists one of
    // the three values in settings.json, and force is the owner's explicit
    // override of a pending drain deferral. All three are console-only POSTs.

    public static let sparkleStatus = "/api/update/sparkle/status"
    public static let sparkleCheck = "/api/update/sparkle/check"
    public static let sparklePolicy = "/api/update/sparkle/policy"
    public static let sparkleForce = "/api/update/sparkle/force"

    // MARK: Out-of-the-box onboarding
    //
    // Status and QR are GETs so the first-run card and the native window share
    // one cheap poll; the QR PNG is served by the same GET once the page has
    // the status. The token gate applies like every other `/api/` route: the
    // payload names the node but carries no credential, which is why the route
    // may stay readable-with-token rather than owner-confirmed.

    public static let onboardingStatus = "/api/onboarding/status"
    public static let onboardingQR = "/api/onboarding/qr.png"

    // MARK: POPOPX Channels
    //
    // The owner snapshot and the feed are GETs (a poll must never spend
    // channel state). Control, receipt redemption and proofs are POSTs. The
    // media GETs carry the subscriber token as `st`; the console bearer still
    // gates the transport, and playlists stay public like the frame contract.

    public static let channelsSnapshot = "/api/channels"
    public static let channelControl = "/api/channels/control"
    public static let channelFeed = "/api/channels/feed"
    public static let channelLinkQR = "/api/channels/link.png"
    public static let channelManifest = "/api/channels/manifest"
    public static let channelSegment = "/api/channels/segment"
    public static let channelCover = "/api/channels/cover"
    public static let channelReceipt = "/api/channels/receipt"
    public static let channelProof = "/api/channels/proof"
    public static let channelBTCPay = "/api/channels/btcpay"

    // MARK: Native direct video channel
    //
    // Console-only POST: status, invite + QR, watermark request/approve/reject/
    // publish, video list, disconnect-all and the three-way delivery mode hot
    // switch. The LAN-facing client endpoints live in DirectVideoChannelService,
    // not on the loopback console.

    public static let directChannelControl = "/api/direct-channel/control"

    // MARK: Self-hosted tip gateway
    //
    // Snapshot is a GET poll; every lifecycle/config/collect verb is a POST
    // under control. No engine credential or raw engine error ever appears in
    // either answer.

    public static let tippingSnapshot = "/api/tipping"
    public static let tippingControl = "/api/tipping/control"

    /// `/v1/tools/{domain}/proposals/{id}/{verb}` — the approval gate, addressed by
    /// proposal id.
    public static func proposalDecision(_ domain: String, id: String, verb: String) -> String {
        "/v1/tools/\(domain)/proposals/\(id)/\(verb)"
    }

    // MARK: Local capability discovery

    /// The discovery surface keeps its own prefix for the same reason the tools do: the
    /// path is what an assistants-side integration codes against.
    ///
    /// `/capabilities` is a **GET** and answers from the last measurement, so a console poll
    /// can never be blocked by a TCP timeout. `/scan` is a POST because it waits for a real
    /// pass — a read the caller pays for in milliseconds gets a method a stray navigation
    /// cannot trigger.
    public static let discoveryPrefix = "/v1/discovery/"
    public static let discoveryCapabilities = "/v1/discovery/capabilities"
    public static let discoveryScan = "/v1/discovery/scan"

    public static let all: [String] = [
        index, snapshot, events, installStart, installCancel,
        pairingRotate, pairingQR, pairingRevoke, pairingGenerate, settings,
        engineToggle, engineInvoke, commandInject, health, privacyAuthorize, privacyDecision,
        hubCredential, discoveryCapabilities, discoveryScan,
        updateCheck, updateDecision, discoverRefresh,
        godsEyeControl, godsEyeCredential,
        assistantControl, assistantDecision, assistantMailCredential,
        assistantDoctor, assistantHistory, watchdogControl,
        modelControl, computeControl, delistdControl,
        cctvqlControl, externalIMControl, deviceRegistryControl, resourcePolicyControl,
        agentLeaseControl, agentInvoke, agentApproval,
        agentRegistry, agentGrant, agentTasks, agentTemplates,
        workflowControl,
        knowledgeControl, knowledgeUpload,
        hardwareBenchControl, configExport, configImport, engineCancel,
        engineHistory,
        notificationsControl, backupControl, backupCreate, metricsControl,
        toolCatalog,
        meshStatus, meshControl, meshDispatch,
        papCapabilities, papStatus, papTasks, papRegistryTasks, papRegistration,
        runtimeStatus, runtimeCancel, runtimeSolo,
        sparkleStatus, sparkleCheck, sparklePolicy, sparkleForce,
        onboardingStatus, onboardingQR,
        channelsSnapshot, channelControl, channelFeed, channelLinkQR,
        channelManifest, channelSegment, channelCover, channelReceipt, channelProof,
        channelBTCPay, directChannelControl,
        tippingSnapshot, tippingControl
    ]

    /// The tool endpoints, kept out of `all` because `all` is the SPA surface the
    /// `ConsoleRoute.count` contract test counts.
    public static let tools: [String] = [
        calendarAvailability, calendarProposals, workspaceSummarize, workspaceProposals
    ]
}

// MARK: - Misc shared helpers

public enum TextKit {
    /// Stable, short identifier derived from arbitrary text (device labels,
    /// artifact names). Not a security primitive — a display fingerprint.
    public static func fingerprint(_ text: String, length: Int = 8) -> String {
        let digest = Digest.sha256Hex(Data(text.utf8))
        return String(digest.prefix(length))
    }

    public static func truncate(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(max(0, limit - 1))) + "…"
    }

    /// Normalises anything that may arrive off the wire into a safe file name.
    public static func safeFileName(_ raw: String, fallback: String = "artifact") -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let scalars = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(scalars)
            .split(separator: "-")
            .joined(separator: "-")
            .lowercased()
        // Dots are allowed only as separators, never as a path component: `..`
        // would survive an alphanumerics filter, and this string is used as a
        // single file name for artifacts whose names arrive from the phone.
        let components = collapsed
            .split(separator: ".", omittingEmptySubsequences: false)
            .filter { !$0.isEmpty && $0 != ".." }
        let normalised = components.joined(separator: ".")
        guard !normalised.isEmpty, normalised != "." else { return fallback }
        return String(normalised.prefix(72))
    }

    /// `base64url` without padding — pairing codes and fingerprints.
    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ text: String) -> Data? {
        var encoded = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 { encoded.append("=") }
        return Data(base64Encoded: encoded)
    }

    /// Raw CSPRNG bytes. Task keys must never round-trip through a string.
    public static func randomBytes(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        var buffer = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer)
        if status != errSecSuccess {
            for index in buffer.indices { buffer[index] = UInt8.random(in: 0...255) }
        }
        return Data(buffer)
    }

    /// Random URL-safe token; used for the console bearer and sandbox names.
    public static func randomToken(bytes: Int = 24) -> String {
        base64URL(randomBytes(bytes))
    }
}

/// Lower-case hex SHA-256 helper for display fingerprints, audit rows and
/// artifact digests. Everything that guards a secret uses a dedicated
/// `CryptoKit` primitive in the module that owns it; this is the shared,
/// boring digest.
public enum Digest {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ text: String) -> String {
        sha256Hex(Data(text.utf8))
    }

    public static func sha256Bytes(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    /// Truncated hex digest, the form shown in the console tables.
    public static func short(_ data: Data, length: Int = 12) -> String {
        String(sha256Hex(data).prefix(length))
    }

    /// Constant-time comparison of two digests, so a pairing code can not be
    /// probed byte by byte from the loopback console.
    public static func matches(_ a: String, _ b: String) -> Bool {
        guard a.utf8.count == b.utf8.count else { return false }
        var delta: UInt8 = 0
        for (left, right) in zip(a.utf8, b.utf8) { delta |= left ^ right }
        return delta == 0
    }
}

