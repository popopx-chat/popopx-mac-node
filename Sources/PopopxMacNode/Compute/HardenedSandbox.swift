//
//  HardenedSandbox.swift
//  PopopxMacNode — the per-task cell an Edge Compute Mesh job runs inside.
//
//  `ExecutionWorkspace` already jails a task's file verbs. This file adds the
//  three properties the roadmap names for `edge_compute_mesh` v1.2:
//
//    · one throwaway directory per task under a 0700 root, extra environment
//      sanitised by allow-list so a task never inherits a host secret
//    · a memory ceiling and a runtime ceiling bound to the same descriptor the
//      manager enforces, so a job cannot widen them by arriving from the phone
//    · one ephemeral 256-bit key per task, living only in this process: task
//      output leaves through AES-256-GCM under that key, and the terminal path
//      zeroizes the key, CSPRNG-wipes the directory and mints a signed proof
//      that both happened.
//
//  The proof is evidence, not an authority — nothing in the node accepts it to
//  start or widen a job. It is signed with the compute receipt key under its own
//  `sandbox.v1` domain so a cleanup receipt can never be replayed as a sandbox
//  proof or the other way around.
//

import Foundation
import CryptoKit
import Security
import Darwin

public enum HardenedSandboxError: Error, Equatable, Sendable {
    case invalidTaskID
    case invalidKeyMaterial(String)
    case memoryCeilingExceeded(requiredBytes: Int64, availableBytes: Int64)
    case directoryCreationFailed(String)
    case unknownTask
    case sealFailed(String)
    case keyZeroized

    public var message: String {
        switch self {
        case .invalidTaskID:
            return "任务 ID 不合法 / the task id is not a safe identifier"
        case let .invalidKeyMaterial(detail):
            return "任务密钥材质不合法 / the key material is invalid: \(detail)"
        case let .memoryCeilingExceeded(required, available):
            return "内存熔断：任务上限 \(required) 字节，可用 \(available) 字节 / memory ceiling exceeded: \(required) needed, \(available) available"
        case let .directoryCreationFailed(detail):
            return "沙箱目录创建失败 / the sandbox directory could not be created: \(detail)"
        case .unknownTask:
            return "沙箱不存在 / no hardened sandbox is open for this task"
        case let .sealFailed(detail):
            return "任务输出封装失败 / sealing the task output failed: \(detail)"
        case .keyZeroized:
            return "任务密钥已清零 / the ephemeral task key was already zeroized"
        }
    }
}

// MARK: - Environment sanitiser

/// The host environment a task may see. This is an allow-list, not a deny-list:
/// a variable added to the owner's shell tomorrow is not forwarded just because
/// nobody thought to block it. `deniedPrefixes`/`deniedExact` are the second
/// lock, so even a key that slipped into `allowedExact` by mistake cannot carry
/// a credential.
public enum HostEnvironmentSanitiser {
    public static let allowedExact: Set<String> = [
        "PATH", "LANG", "LC_ALL", "LC_CTYPE", "TZ", "TERM", "TMPDIR"
    ]

    public static let deniedExact: Set<String> = [
        "HOME", "USER", "LOGNAME", "SHELL", "SSH_AUTH_SOCK", "SSH_AGENT_PID",
        "KUBECONFIG", "NODE_OPTIONS", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH",
        "BASH_ENV", "ENV", "PYTHONPATH", "PYTHONSTARTUP", "PERL5OPT", "RUBYOPT",
        "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM"
    ]

    public static let deniedPrefixes: [String] = [
        "PPX_", "POPOPX_", "AWS_", "AZURE_", "GOOGLE_", "GCP_", "OPENAI_",
        "ANTHROPIC_", "HUGGINGFACE_", "HF_", "SSH_", "GPG_", "DOCKER_", "KUBE",
        "GITHUB_", "GH_", "NPM_", "SLACK_", "TELEGRAM_", "TWILIO_", "STRIPE_",
        "SMTP_", "IMAP_", "MAIL_", "DATABASE_", "REDIS_", "MONGO_", "APPLE_"
    ]

    public static func sanitised(_ host: [String: String]) -> [String: String] {
        var clean: [String: String] = [:]
        for (key, value) in host where allowedExact.contains(key) {
            let upper = key.uppercased()
            guard !deniedExact.contains(upper),
                  !deniedPrefixes.contains(where: { upper.hasPrefix($0) }) else { continue }
            clean[key] = value
        }
        return clean
    }

    /// The names a task never sees, for the console's boundary note and tests.
    public static func strippedKeys(in host: [String: String]) -> [String] {
        host.keys.filter { sanitised([$0: ""])[$0] == nil }.sorted()
    }
}

// MARK: - Ephemeral key

public struct EphemeralSealedEnvelope: Codable, Sendable, Equatable {
    public static let algorithm = "AES.GCM.256"

    public var algorithmName: String
    public var nonce: Data
    public var combined: Data
    public var plaintextBytes: Int

    public init(algorithmName: String = EphemeralSealedEnvelope.algorithm, nonce: Data, combined: Data, plaintextBytes: Int) {
        self.algorithmName = algorithmName
        self.nonce = nonce
        self.combined = combined
        self.plaintextBytes = plaintextBytes
    }

    public var sealedBytes: Int { combined.count }

    /// A digest names the ciphertext; the key never enters it.
    public var digest: String { Digest.sha256Hex(combined) }

    enum CodingKeys: String, CodingKey {
        case algorithmName = "algorithm"
        case nonce, combined
        case plaintextBytes = "plaintext_bytes"
    }
}

/// One 256-bit key per task, allocated outside the Swift heap so it can be
/// overwritten with `memset_s` and released without a copy lingering in a
/// managed buffer. The default path fills the raw allocation straight from
/// `SecRandomCopyBytes` and never builds a `Data` seed; cipher operations read
/// the key through an `UnsafeRawBufferPointer`, so no CoW buffer of key material
/// is ever created. `seal` is the only way plaintext leaves a task; `zeroize` is
/// idempotent and is also the deinit road, so a dropped key never survives.
public final class EphemeralTaskKey: @unchecked Sendable {
    public static let keyByteCount = 32

    private let lock = NSLock()
    private var storage: UnsafeMutableRawPointer?
    private var zeroizedFlag = false

    /// `random` is injectable so a test can pin the material; a real task always
    /// gets `SecRandomCopyBytes` straight into the allocation. An injected seed
    /// is copied in and then scrubbed, so the caller's buffer is the only one
    /// left holding it.
    public init(random: Data? = nil) throws {
        let pointer = UnsafeMutableRawPointer.allocate(
            byteCount: Self.keyByteCount,
            alignment: MemoryLayout<UInt64>.alignment
        )
        if var seed = random {
            guard seed.count == Self.keyByteCount else {
                pointer.deallocate()
                throw HardenedSandboxError.invalidKeyMaterial("expected \(Self.keyByteCount) bytes, got \(seed.count)")
            }
            seed.withUnsafeBytes { source in
                if let base = source.baseAddress {
                    pointer.copyMemory(from: base, byteCount: Self.keyByteCount)
                }
            }
            Self.scrub(&seed)
        } else if SecRandomCopyBytes(kSecRandomDefault, Self.keyByteCount, pointer) != errSecSuccess {
            // Same semantics as `TextKit.randomBytes`: an OS failure falls back
            // to the system generator, and the staging buffer is scrubbed.
            var fallback = [UInt8](repeating: 0, count: Self.keyByteCount)
            for index in fallback.indices { fallback[index] = UInt8.random(in: 0...255) }
            fallback.withUnsafeBytes { source in
                if let base = source.baseAddress {
                    pointer.copyMemory(from: base, byteCount: Self.keyByteCount)
                }
            }
            for index in fallback.indices { fallback[index] = 0 }
        }
        storage = pointer
    }

    deinit {
        _ = zeroize()
    }

    public var isZeroized: Bool {
        lock.lock()
        defer { lock.unlock() }
        return zeroizedFlag
    }

    /// Display fingerprint: SHA-256 of the key, truncated. A digest of a random
    /// 256-bit value reveals nothing the proof needs to hide. Hashed straight
    /// from the allocation, never from a managed copy.
    public var fingerprint: String {
        lock.lock()
        defer { lock.unlock() }
        guard let storage else { return "" }
        let material = UnsafeRawBufferPointer(start: storage, count: Self.keyByteCount)
        let digest = SHA256.hash(data: material)
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    public func seal(_ plaintext: Data, aad: Data = Data()) throws -> EphemeralSealedEnvelope {
        lock.lock()
        defer { lock.unlock() }
        guard let storage else { throw HardenedSandboxError.keyZeroized }
        let key = Self.symmetricKey(from: storage)
        do {
            let box = try AES.GCM.seal(plaintext, using: key, nonce: nil, authenticating: aad)
            return EphemeralSealedEnvelope(
                nonce: Data(box.nonce),
                combined: box.ciphertext + box.tag,
                plaintextBytes: plaintext.count
            )
        } catch {
            throw HardenedSandboxError.sealFailed(String(describing: error))
        }
    }

    public func open(_ envelope: EphemeralSealedEnvelope, aad: Data = Data()) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard let storage else { throw HardenedSandboxError.keyZeroized }
        guard envelope.algorithmName == EphemeralSealedEnvelope.algorithm else {
            throw HardenedSandboxError.sealFailed("unsupported algorithm \(envelope.algorithmName)")
        }
        let key = Self.symmetricKey(from: storage)
        let tagLength = 16
        guard envelope.combined.count > tagLength else {
            throw HardenedSandboxError.sealFailed("ciphertext is shorter than its tag")
        }
        let ciphertext = envelope.combined.prefix(envelope.combined.count - tagLength)
        let tag = envelope.combined.suffix(tagLength)
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: envelope.nonce),
                ciphertext: ciphertext,
                tag: tag
            )
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw HardenedSandboxError.sealFailed(String(describing: error))
        }
    }

    @discardableResult
    public func zeroize() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let storage else { return true }
        let cleared = memset_s(storage, Self.keyByteCount, 0, Self.keyByteCount) == 0
        storage.deallocate()
        self.storage = nil
        zeroizedFlag = cleared
        return cleared
    }

    /// `SymmetricKey` copies into its own locked storage, which zeroes on
    /// deallocation; passing the raw buffer avoids an intermediate `Data`.
    private static func symmetricKey(from storage: UnsafeMutableRawPointer) -> SymmetricKey {
        SymmetricKey(data: UnsafeRawBufferPointer(start: storage, count: keyByteCount))
    }

    private static func scrub(_ data: inout Data) {
        data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return }
            _ = memset_s(base, buffer.count, 0, buffer.count)
        }
    }
}

// MARK: - Proof

/// What the terminal path leaves behind once the key and the directory are gone.
/// `directoryRemoved` is only true after the absence re-check inside
/// `SecureCleanup`; a signed `false` is an honest failure, not a success.
public struct ZeroResidueProof: Codable, Sendable, Equatable {
    public static let schema = "popopx.sandbox.zero-residue.v1"

    public var schema: String
    public var taskID: String
    public var files: Int
    public var bytes: Int64
    public var manifestDigest: String
    public var keyFingerprint: String
    public var keyZeroized: Bool
    public var directoryRemoved: Bool
    public var issuedAt: Date
    public var proof: String

    public init(
        schema: String = ZeroResidueProof.schema,
        taskID: String,
        files: Int,
        bytes: Int64,
        manifestDigest: String,
        keyFingerprint: String,
        keyZeroized: Bool,
        directoryRemoved: Bool,
        issuedAt: Date,
        proof: String = ""
    ) {
        self.schema = schema
        self.taskID = taskID
        self.files = files
        self.bytes = bytes
        self.manifestDigest = manifestDigest
        self.keyFingerprint = keyFingerprint
        self.keyZeroized = keyZeroized
        self.directoryRemoved = directoryRemoved
        self.issuedAt = issuedAt
        self.proof = proof
    }

    enum CodingKeys: String, CodingKey {
        case schema, files, bytes, proof
        case taskID = "task_id"
        case manifestDigest = "manifest_digest"
        case keyFingerprint = "key_fingerprint"
        case keyZeroized = "key_zeroized"
        case directoryRemoved = "directory_removed"
        case issuedAt = "issued_at"
    }

    public func verify(with signer: ZeroResidueProofSigner) -> Bool {
        signer.validate(proof, for: self)
    }
}

///   proof = HMAC-SHA256(key, "sandbox.v1|taskID|files|bytes|manifest|keyFingerprint|keyZeroized|directoryRemoved|issuedAt")
public struct ZeroResidueProofSigner: Sendable {
    public static let proofLength = 40

    public let key: Data

    public init(key: Data) {
        self.key = key
    }

    public func proof(for value: ZeroResidueProof) -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message(for: value).utf8),
            using: SymmetricKey(data: key)
        )
        return String(TextKit.base64URL(Data(mac)).prefix(Self.proofLength))
    }

    public func validate(_ candidate: String, for value: ZeroResidueProof) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return Digest.matches(trimmed, proof(for: value))
    }

    private func message(for value: ZeroResidueProof) -> String {
        "sandbox.v1|\(value.taskID)|\(value.files)|\(value.bytes)|\(value.manifestDigest)"
            + "|\(value.keyFingerprint)|\(value.keyZeroized ? "1" : "0")"
            + "|\(value.directoryRemoved ? "1" : "0")|\(Int(value.issuedAt.timeIntervalSince1970))"
    }
}

// MARK: - Limits and descriptor

public struct HardenedSandboxLimits: Codable, Sendable, Equatable {
    public var memoryLimitBytes: Int64
    public var runtimeLimitSeconds: Int

    public init(memoryLimitBytes: Int64, runtimeLimitSeconds: Int) {
        self.memoryLimitBytes = memoryLimitBytes
        self.runtimeLimitSeconds = runtimeLimitSeconds
    }

    /// Policy, not a measurement. The ceiling is the sandbox's own overhead; the
    /// Ollama daemon runs outside the task and is bounded by the admission gate.
    public static func forProfile(_ profile: ComputeProfile) -> HardenedSandboxLimits {
        switch profile {
        case .personalNode:
            return HardenedSandboxLimits(memoryLimitBytes: 2 * 1_073_741_824, runtimeLimitSeconds: profile.runtimeLimitSeconds)
        case .dedicatedWorker:
            return HardenedSandboxLimits(memoryLimitBytes: 8 * 1_073_741_824, runtimeLimitSeconds: profile.runtimeLimitSeconds)
        }
    }
}

public struct HardenedTaskSandboxDescriptor: Codable, Sendable, Equatable {
    public var taskID: String
    public var directoryName: String
    public var environment: [String: String]
    public var memoryLimitBytes: Int64
    public var runtimeLimitSeconds: Int
    public var keyFingerprint: String
    public var keyBits: Int
    public var algorithm: String
    public var openedAt: Date

    public init(
        taskID: String,
        directoryName: String,
        environment: [String: String],
        memoryLimitBytes: Int64,
        runtimeLimitSeconds: Int,
        keyFingerprint: String,
        keyBits: Int = EphemeralTaskKey.keyByteCount * 8,
        algorithm: String = EphemeralSealedEnvelope.algorithm,
        openedAt: Date
    ) {
        self.taskID = taskID
        self.directoryName = directoryName
        self.environment = environment
        self.memoryLimitBytes = memoryLimitBytes
        self.runtimeLimitSeconds = runtimeLimitSeconds
        self.keyFingerprint = keyFingerprint
        self.keyBits = keyBits
        self.algorithm = algorithm
        self.openedAt = openedAt
    }
}

// MARK: - Sandbox

public actor HardenedSandbox {
    public static let boundary =
        "每个任务独立 0700 沙箱 · 环境变量白名单净化 · 内存与运行时限熔断 · 一次性 256-bit 密钥仅驻留内存 · 结束后 CSPRNG 覆写并输出 HMAC 零残留证明 / one 0700 sandbox per task · allow-listed environment · memory and runtime circuit breakers · a one-shot 256-bit key held in memory only · CSPRNG wipe and an HMAC zero-residue proof on the terminal path"

    public static let proofLimit = 32
    private static let systemFloorFraction = 0.10

    public nonisolated let root: URL
    private let signer: ZeroResidueProofSigner
    private let totalMemoryBytes: Int64
    private let clock: @Sendable () -> Date
    private let fileManager = FileManager.default

    private struct Entry {
        var directory: URL
        var key: EphemeralTaskKey
        var keyFingerprint: String
        var descriptor: HardenedTaskSandboxDescriptor
    }

    private var entries: [String: Entry] = [:]
    private var proofs: [ZeroResidueProof] = []

    /// `totalMemoryBytes` is injectable so a test can prove the circuit breaker
    /// without depending on the build machine's RAM; a real node passes
    /// `Sysctl.memorySize`.
    public init(
        root: URL,
        signer: ZeroResidueProofSigner,
        totalMemoryBytes: Int64? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        self.signer = signer
        self.totalMemoryBytes = totalMemoryBytes ?? Int64(clamping: Sysctl.memorySize)
        self.clock = clock
    }

    public var proofLog: [ZeroResidueProof] { proofs }

    /// Creates the task cell. Refuses an id the workspace would refuse, refuses
    /// when the sandbox ceiling does not fit in the machine's headroom, and
    /// replaces (after erasing) a leftover cell for the same id.
    public func open(
        taskID: String,
        profile: ComputeProfile,
        hostEnvironment: [String: String]? = nil,
        memoryUsedBytes: Int64 = 0,
        now: Date? = nil
    ) throws -> HardenedTaskSandboxDescriptor {
        guard ComputeIdentifiers.isSafeTaskID(taskID) else { throw HardenedSandboxError.invalidTaskID }
        let limits = HardenedSandboxLimits.forProfile(profile)
        if totalMemoryBytes > 0 {
            let floor = Int64(Double(totalMemoryBytes) * Self.systemFloorFraction)
            let available = max(0, totalMemoryBytes - memoryUsedBytes - floor)
            guard limits.memoryLimitBytes <= available else {
                throw HardenedSandboxError.memoryCeilingExceeded(
                    requiredBytes: limits.memoryLimitBytes,
                    availableBytes: available
                )
            }
        }
        if entries[taskID] != nil {
            _ = close(taskID: taskID)
        }
        let environment = HostEnvironmentSanitiser.sanitised(
            hostEnvironment ?? ProcessInfo.processInfo.environment
        )
        let directoryName = "\(TextKit.safeFileName(taskID))-\(TextKit.randomToken(bytes: 8))"
        let directory = root.appendingPathComponent(directoryName, isDirectory: true)
        do {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw HardenedSandboxError.directoryCreationFailed(String(describing: error))
        }
        let key: EphemeralTaskKey
        do {
            key = try EphemeralTaskKey()
        } catch {
            // No key means no entry; the cell created a moment ago is residue.
            _ = SecureCleanup.eraseDirectory(at: directory)
            throw error
        }
        let moment = now ?? clock()
        let descriptor = HardenedTaskSandboxDescriptor(
            taskID: taskID,
            directoryName: directoryName,
            environment: environment,
            memoryLimitBytes: limits.memoryLimitBytes,
            runtimeLimitSeconds: limits.runtimeLimitSeconds,
            keyFingerprint: key.fingerprint,
            openedAt: moment
        )
        entries[taskID] = Entry(
            directory: directory,
            key: key,
            keyFingerprint: descriptor.keyFingerprint,
            descriptor: descriptor
        )
        return descriptor
    }

    public func directory(taskID: String) -> URL? {
        entries[taskID]?.directory
    }

    public func descriptor(taskID: String) -> HardenedTaskSandboxDescriptor? {
        entries[taskID]?.descriptor
    }

    /// Seals task output under the task's own key. This is the only road a
    /// result takes out of the cell.
    public func seal(taskID: String, plaintext: Data, aad: Data = Data()) throws -> EphemeralSealedEnvelope {
        guard let entry = entries[taskID] else { throw HardenedSandboxError.unknownTask }
        return try entry.key.seal(plaintext, aad: aad)
    }

    public func sealOutput(taskID: String, text: String, aad: Data = Data()) throws -> EphemeralSealedEnvelope {
        try seal(taskID: taskID, plaintext: Data(text.utf8), aad: aad)
    }

    /// The terminal path: wipe the directory with the CSPRNG pass, zeroize the
    /// key, re-measure absence, and mint the signed proof. Idempotent via `nil`.
    @discardableResult
    public func close(taskID: String, now: Date? = nil) -> ZeroResidueProof? {
        guard let entry = entries.removeValue(forKey: taskID) else { return nil }
        let cleaned = SecureCleanup.eraseDirectory(at: entry.directory)
        let zeroized = entry.key.zeroize()
        var record = ZeroResidueProof(
            taskID: taskID,
            files: cleaned.files,
            bytes: cleaned.bytes,
            manifestDigest: cleaned.digest,
            keyFingerprint: entry.keyFingerprint,
            keyZeroized: zeroized,
            directoryRemoved: cleaned.removed && !SecureCleanup.pathExists(entry.directory),
            issuedAt: now ?? clock()
        )
        record.proof = signer.proof(for: record)
        proofs.append(record)
        if proofs.count > Self.proofLimit {
            proofs.removeFirst(proofs.count - Self.proofLimit)
        }
        return record
    }

    /// Crash recovery: every cell still on disk belongs to a process that is
    /// gone, so it is erased at boot exactly like a leftover workspace. Keys
    /// cannot be recovered after a restart, so the proofs minted here carry an
    /// empty fingerprint — the honest statement for a key that never survived.
    public func purgeOrphans(now: Date? = nil) -> [ZeroResidueProof] {
        purgeInternal(now: now ?? clock())
    }

    /// Why the last orphan listing failed, or nil when it succeeded. The boot
    /// wipe discards the proof list, so without this a failed listing would be
    /// indistinguishable from "no orphans" — an empty result would read as a
    /// clean sweep instead of a skipped one.
    public private(set) var lastPurgeListingFailure: String?

    private func purgeInternal(now: Date) -> [ZeroResidueProof] {
        // A root that does not exist yet holds no orphans: that is a completed
        // sweep, not a skipped one.
        guard fileManager.fileExists(atPath: root.path) else {
            lastPurgeListingFailure = nil
            return []
        }
        // Hidden entries are included: the root holds only cells this type
        // minted, and a dot-named leftover must not evade the boot wipe.
        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            )
            lastPurgeListingFailure = nil
        } catch {
            lastPurgeListingFailure = String(describing: error)
            return []
        }
        let live = Set(entries.values.map { $0.directory.standardizedFileURL.path })
        var minted: [ZeroResidueProof] = []
        for child in children where !live.contains(child.standardizedFileURL.path) {
            let cleaned = SecureCleanup.eraseDirectory(at: child)
            var record = ZeroResidueProof(
                taskID: "orphan-\(TextKit.fingerprint(child.lastPathComponent, length: 8))",
                files: cleaned.files,
                bytes: cleaned.bytes,
                manifestDigest: cleaned.digest,
                keyFingerprint: "",
                keyZeroized: true,
                directoryRemoved: cleaned.removed,
                issuedAt: now
            )
            record.proof = signer.proof(for: record)
            proofs.append(record)
            minted.append(record)
        }
        if proofs.count > Self.proofLimit {
            proofs.removeFirst(proofs.count - Self.proofLimit)
        }
        return minted
    }
}
