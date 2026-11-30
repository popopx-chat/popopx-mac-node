//
//  DeliverablePublisher.swift
//  PopopxMacNode — turning finished compute files into an encrypted, addressed
//  delivery instead of leaving them in a directory.
//
//  A task that produces `.md/.csv/.json/.pdf/.txt` files has a result the owner
//  wants on the phone, and `zero_retention` has a promise that the plaintext does
//  not outlive the task. Both are satisfied in one pass, before cleanup:
//
//      scan workspace → SHA-256 + byte count → AES-GCM seal with a fresh key
//      → publish `popopx.agent.task.v1` result frame + attachment instructions
//      → ComputeManager erases the workspace (CSPRNG overwrite)
//      → publish a cleanup frame wrapping the HMAC-signed erasure receipt
//
//  The AES key and nonce travel inside the result frame on the paired session;
//  the sealed bytes travel as a file message. Nothing writes the key to disk, so
//  a retained workspace left behind holds ciphertext without its key.
//

import Foundation
import CryptoKit

public struct DeliverableArtifact: Codable, Sendable, Equatable {
    public var name: String
    public var bytes: Int
    public var sha256: String
    public var type: String

    public init(name: String, bytes: Int, sha256: String, type: String) {
        self.name = name
        self.bytes = bytes
        self.sha256 = sha256
        self.type = type
    }
}

/// How the phone decrypts and reassembles one attachment. `key` and `nonce` are
/// base64url; the sealed file is `AES.GCM.combined`, so the nonce is also inside
/// the bytes and the explicit field exists for clients that prefer it.
public struct DeliverableAttachmentInstruction: Codable, Sendable, Equatable {
    public var name: String
    public var bytes: Int
    public var sha256: String
    public var plaintextSHA256: String
    public var algorithm: String
    public var key: String
    public var nonce: String

    public init(
        name: String,
        bytes: Int,
        sha256: String,
        plaintextSHA256: String,
        algorithm: String = "AES.GCM.combined.256",
        key: String,
        nonce: String
    ) {
        self.name = name
        self.bytes = bytes
        self.sha256 = sha256
        self.plaintextSHA256 = plaintextSHA256
        self.algorithm = algorithm
        self.key = key
        self.nonce = nonce
    }
}

public struct AgentTaskResultFrame: Codable, Sendable, Equatable {
    public static let schema = "popopx.agent.task.v1"

    public var schema: String
    public var type: String
    public var taskID: String
    public var status: String
    public var summary: String
    public var retention: String
    public var zeroRetention: Bool
    public var generatedAt: String
    public var deliverables: [DeliverableArtifact]
    public var delivery: [DeliverableAttachmentInstruction]

    public init(
        schema: String = AgentTaskResultFrame.schema,
        type: String = "result",
        taskID: String,
        status: String,
        summary: String,
        retention: String,
        zeroRetention: Bool,
        generatedAt: String,
        deliverables: [DeliverableArtifact],
        delivery: [DeliverableAttachmentInstruction]
    ) {
        self.schema = schema
        self.type = type
        self.taskID = taskID
        self.status = status
        self.summary = summary
        self.retention = retention
        self.zeroRetention = zeroRetention
        self.generatedAt = generatedAt
        self.deliverables = deliverables
        self.delivery = delivery
    }

    enum CodingKeys: String, CodingKey {
        case schema, type, status, summary, retention, generatedAt, deliverables, delivery
        case taskID = "task_id"
        case zeroRetention = "zero_retention"
    }
}

public struct AgentTaskCleanupFrame: Codable, Sendable, Equatable {
    public static let schema = "popopx.agent.task.v1"

    public var schema: String
    public var type: String
    public var taskID: String
    public var mode: String
    public var files: Int
    public var bytes: Int64
    public var digest: String
    public var erased: Bool
    public var method: String
    public var issuedAt: String
    /// The node's HMAC-SHA256 erasure receipt (`compute.v1|...`). Included rather
    /// than recomputed so the phone verifies the same signature the vault holds.
    public var receipt: String
    public var detail: String

    public init(
        schema: String = AgentTaskCleanupFrame.schema,
        type: String = "cleanup",
        taskID: String,
        mode: String,
        files: Int,
        bytes: Int64,
        digest: String,
        erased: Bool,
        method: String,
        issuedAt: String,
        receipt: String,
        detail: String
    ) {
        self.schema = schema
        self.type = type
        self.taskID = taskID
        self.mode = mode
        self.files = files
        self.bytes = bytes
        self.digest = digest
        self.erased = erased
        self.method = method
        self.issuedAt = issuedAt
        self.receipt = receipt
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case schema, type, mode, files, bytes, digest, erased, method, issuedAt, receipt, detail
        case taskID = "task_id"
    }
}

public struct DeliverableAttachment: Sendable, Equatable {
    public var name: String
    /// Local sealed file path, inside the workspace. Valid until cleanup runs.
    public var path: String
    public var bytes: Int
    public var sha256: String

    public init(name: String, path: String, bytes: Int, sha256: String) {
        self.name = name
        self.path = path
        self.bytes = bytes
        self.sha256 = sha256
    }
}

public struct DeliverableHandoff: Sendable, Equatable {
    public var taskID: String
    public var artifacts: Int
    public var sealedBytes: Int
    public var zeroRetention: Bool

    public init(taskID: String, artifacts: Int, sealedBytes: Int, zeroRetention: Bool) {
        self.taskID = taskID
        self.artifacts = artifacts
        self.sealedBytes = sealedBytes
        self.zeroRetention = zeroRetention
    }
}

public protocol DeliverableFrameSink: Sendable {
    func deliverResultFrame(_ frame: AgentTaskResultFrame, attachments: [DeliverableAttachment]) async
    func deliverCleanupFrame(_ frame: AgentTaskCleanupFrame) async
}

/// The seam `ComputeManager` sees. Keeping it a protocol lets the manager ship
/// without a publisher (tests, headless cleanup) and lets the app inject the
/// phone-facing sink.
public protocol ComputeDeliverablePublishing: Sendable {
    func stageDeliverables(
        taskID: String,
        root: URL,
        retention: ComputeRetentionMode,
        outcome: ComputeJobStatus,
        summary: String
    ) async -> DeliverableHandoff?

    func publishCleanup(handoff: DeliverableHandoff?, receipt: ComputeErasureReceipt) async
}

public actor DeliverablePublisher: ComputeDeliverablePublishing {
    public static let stagingDirectoryName = ".ppx-delivery"
    /// The capture formats are here for the approved cctvQL path, which stages
    /// one snapshot or clip through this same publisher so the key handling and
    /// the zero-retention erase stay in one place.
    public static let allowedExtensions: Set<String> = [
        "md", "csv", "json", "pdf", "txt", "jpg", "jpeg", "png", "mp4", "mov"
    ]
    public static let maximumArtifacts = 8
    public static let maximumArtifactBytes = 8 * 1_024 * 1_024
    public static let maximumTotalBytes = 16 * 1_024 * 1_024

    private let sink: any DeliverableFrameSink
    private let clock: AssistantClock
    private let fileManager = FileManager.default

    public init(sink: any DeliverableFrameSink, clock: AssistantClock = SystemAssistantClock()) {
        self.sink = sink
        self.clock = clock
    }

    public func stageDeliverables(
        taskID: String,
        root: URL,
        retention: ComputeRetentionMode,
        outcome: ComputeJobStatus,
        summary: String
    ) async -> DeliverableHandoff? {
        guard outcome == .completed else { return nil }
        let plaintexts = collect(in: root)
        guard !plaintexts.isEmpty else { return nil }

        let staging = root.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
        try? fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path)

        var artifacts: [DeliverableArtifact] = []
        var instructions: [DeliverableAttachmentInstruction] = []
        var attachments: [DeliverableAttachment] = []
        var sealedBytes = 0

        for plain in plaintexts {
            // The walk's lstat is not a lock: open with O_NOFOLLOW so a link
            // swapped in after it is refused instead of read through.
            guard let data = SecureCleanup.readRegularFile(
                at: plain.url,
                maxBytes: Self.maximumArtifactBytes
            ) else { continue }
            guard sealedBytes + data.count <= Self.maximumTotalBytes else { break }
            guard let sealed = seal(data) else { continue }
            let sealedName = TextKit.safeFileName(plain.name) + ".sealed"
            let sealedURL = staging.appendingPathComponent(sealedName)
            do {
                try sealed.combined.write(to: sealedURL, options: .atomic)
            } catch {
                continue
            }
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sealedURL.path)
            let sealedBytesCount = sealed.combined.count
            sealedBytes += sealedBytesCount
            let plaintextDigest = Digest.sha256Hex(data)
            let sealedDigest = Digest.sha256Hex(sealed.combined)
            artifacts.append(DeliverableArtifact(
                name: plain.name,
                bytes: data.count,
                sha256: plaintextDigest,
                type: Self.contentType(for: plain.name)
            ))
            instructions.append(DeliverableAttachmentInstruction(
                name: sealedName,
                bytes: sealedBytesCount,
                sha256: sealedDigest,
                plaintextSHA256: plaintextDigest,
                key: TextKit.base64URL(sealed.key),
                nonce: TextKit.base64URL(sealed.nonce)
            ))
            attachments.append(DeliverableAttachment(
                name: sealedName,
                path: sealedURL.path,
                bytes: sealedBytesCount,
                sha256: sealedDigest
            ))
        }

        guard !artifacts.isEmpty else { return nil }
        let frame = AgentTaskResultFrame(
            taskID: taskID,
            status: outcome.rawValue,
            summary: TextKit.truncate(summary, to: 240),
            retention: retention.rawValue,
            zeroRetention: retention.isZeroRetention,
            generatedAt: PrivacyStamp.iso(clock.now),
            deliverables: artifacts,
            delivery: instructions
        )
        await sink.deliverResultFrame(frame, attachments: attachments)
        return DeliverableHandoff(
            taskID: taskID,
            artifacts: artifacts.count,
            sealedBytes: sealedBytes,
            zeroRetention: retention.isZeroRetention
        )
    }

    /// The cleanup frame is the second half of `zero_retention`: the result frame
    /// said where the bytes went, this one says the plaintext and the sealed
    /// staging copy are gone, and carries the node's HMAC receipt for it.
    public func publishCleanup(handoff: DeliverableHandoff?, receipt: ComputeErasureReceipt) async {
        guard receipt.mode == .zeroRetention else { return }
        let frame = AgentTaskCleanupFrame(
            taskID: receipt.taskID,
            mode: receipt.mode.rawValue,
            files: receipt.files,
            bytes: receipt.bytes,
            digest: receipt.digest,
            erased: receipt.removed,
            method: "csprng-overwrite+unlink",
            issuedAt: PrivacyStamp.iso(receipt.issuedAt),
            receipt: receipt.receipt,
            detail: receipt.detail
        )
        await sink.deliverCleanupFrame(frame)
    }

    // MARK: - Scanning and sealing

    private struct Plaintext {
        var url: URL
        var name: String
    }

    private func collect(in root: URL) -> [Plaintext] {
        var found: [Plaintext] = []
        var stack: [(URL, Int)] = [(root, 0)]
        while let (dir, depth) = stack.popLast(), found.count < Self.maximumArtifacts, depth <= 6 {
            guard let children = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for child in children {
                if child.lastPathComponent == Self.stagingDirectoryName { continue }
                guard let values = try? child.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]),
                      values.isSymbolicLink != true
                else { continue }
                if values.isDirectory == true {
                    stack.append((child, depth + 1))
                    continue
                }
                guard values.isRegularFile == true,
                      let size = values.fileSize, size > 0, size <= Self.maximumArtifactBytes,
                      Self.allowedExtensions.contains(child.pathExtension.lowercased())
                else { continue }
                found.append(Plaintext(url: child, name: child.lastPathComponent))
            }
        }
        return found.sorted { $0.name < $1.name }
    }

    private struct Sealed {
        var combined: Data
        var key: Data
        var nonce: Data
    }

    private func seal(_ data: Data) -> Sealed? {
        let key = SymmetricKey(size: .bits256)
        guard let sealed = try? AES.GCM.seal(data, using: key), let combined = sealed.combined else {
            return nil
        }
        return Sealed(
            combined: combined,
            key: key.withUnsafeBytes { Data($0) },
            nonce: Data(sealed.nonce)
        )
    }

    static func contentType(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "md": return "text/markdown"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "pdf": return "application/pdf"
        case "txt": return "text/plain"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        default: return "application/octet-stream"
        }
    }
}
