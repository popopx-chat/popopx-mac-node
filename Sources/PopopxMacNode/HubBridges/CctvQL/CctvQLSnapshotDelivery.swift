//
//  CctvQLSnapshotDelivery.swift
//  PopopxMacNode — the encrypted-return half of an approved cctvQL capture.
//
//  An approved `latest_snapshot` or `read_clip` answers with bytes (a data URL,
//  an absolute file path, or a JSON object naming one). Those bytes are the one
//  thing in this feature that must not sit in a log, an audit row or the chat
//  transcript. So the bridge's approved-result hook hands every result here
//  first:
//
//      extract bytes → write into a fresh 0700 workspace → DeliverablePublisher
//      seals them (AES-GCM, fresh key per file) → the sealed files ride the
//      existing phone file frames → SecureCleanup erases the plaintext with a
//      CSPRNG overwrite → the model/console sees a path-free summary instead
//
//  If extraction fails, the hook returns nil and the bridge leaves the result
//  untouched; a text answer that merely *names* a snapshot is still sanitised
//  like every other tool output.
//

import Foundation

public struct CctvQLSnapshotDelivery: Sendable {
    public static let maximumBytes = DeliverablePublisher.maximumArtifactBytes

    private let publisher: DeliverablePublisher
    private let workspaceRoot: URL

    public init(publisher: DeliverablePublisher, workspaceRoot: URL) {
        self.publisher = publisher
        self.workspaceRoot = workspaceRoot
    }

    /// Called by `MCPBridge` only on the approved path, only for this
    /// connector's capture tools. Returns nil when the result carries no bytes
    /// this pipeline understands.
    public func transform(payload: HubCallPayload, result: MCPToolResult) async -> MCPToolResult? {
        guard payload.serverID == CctvQLPolicy.connectorID,
              CctvQLPolicy.snapshotTools.contains(payload.target.lowercased()),
              !result.isError,
              let extracted = extract(from: result.text) else { return nil }
        return await deliver(extracted, payload: payload)
    }

    // MARK: Extraction

    struct Extracted: Sendable {
        var data: Data
        var ext: String
    }

    func extract(from text: String) -> Extracted? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = media(from: trimmed) { return direct }
        let json = JSONValue.parse(trimmed)
        if let nested = extract(from: json) { return nested }
        return nil
    }

    private func extract(from value: JSONValue) -> Extracted? {
        switch value {
        case .string(let text):
            return media(from: text)
        case .object(let object):
            for key in ["data", "data_url", "image", "snapshot", "content", "clip", "video"] {
                if case .string(let text)? = object[key], let found = media(from: text, mimeHint: key) {
                    return found
                }
            }
            for key in ["path", "file", "image_path", "snapshot_path", "clip_path", "video_path"] {
                if case .string(let path)? = object[key], let found = media(at: path) {
                    return found
                }
            }
            for key in ["result", "data", "payload"] {
                if case .object(let nested)? = object[key], let found = extract(from: .object(nested)) {
                    return found
                }
            }
            return nil
        default:
            return nil
        }
    }

    private func media(from text: String, mimeHint: String = "") -> Extracted? {
        if text.hasPrefix("/") { return media(at: text) }
        if text.hasPrefix("data:"), let comma = text.firstIndex(of: ",") {
            let header = text[text.startIndex..<comma].lowercased()
            let payload = String(text[text.index(after: comma)...])
            guard header.contains(";base64"), let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) else {
                return nil
            }
            let mime = header
                .replacingOccurrences(of: "data:", with: "")
                .components(separatedBy: ";").first ?? ""
            guard let ext = extensionFor(mime: mime) ?? sniffExtension(data) else { return nil }
            return validated(data: data, ext: ext)
        }
        // A bare base64 body is only trusted when it is long enough to be media
        // and its magic bytes name a format this pipeline ships.
        let compact = text.filter { !$0.isWhitespace }
        if compact.count >= 128,
           compact.range(of: #"^[A-Za-z0-9+/=]+$"#, options: .regularExpression) != nil,
           let data = Data(base64Encoded: compact, options: .ignoreUnknownCharacters),
           let ext = sniffExtension(data) {
            return validated(data: data, ext: ext)
        }
        return nil
    }

    private func media(at path: String) -> Extracted? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return nil
        }
        // A symlink could point at anything; only a regular file is a capture.
        if let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey]),
           values.isSymbolicLink == true {
            return nil
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber,
              size.intValue > 0, size.intValue <= Self.maximumBytes,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let ext = extensionFor(path: path) ?? sniffExtension(data) else {
            return nil
        }
        return validated(data: data, ext: ext)
    }

    private func validated(data: Data, ext: String) -> Extracted? {
        guard !data.isEmpty, data.count <= Self.maximumBytes else { return nil }
        return Extracted(data: data, ext: ext)
    }

    private func extensionFor(mime: String) -> String? {
        switch mime {
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/png": return "png"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        default: return nil
        }
    }

    private func extensionFor(path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "mp4", "mov"].contains(ext) ? (ext == "jpeg" ? "jpg" : ext) : nil
    }

    /// Magic-byte sniffing, so a mislabelled data URL cannot smuggle a format
    /// past `DeliverablePublisher.allowedExtensions`.
    func sniffExtension(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(16))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return "jpg" }
        if bytes.count >= 8, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return "png" }
        if bytes.count >= 12, bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
            let brand = String(bytes: bytes[8..<12], encoding: .ascii) ?? ""
            return brand.hasPrefix("qt") ? "mov" : "mp4"
        }
        return nil
    }

    // MARK: Delivery

    private func deliver(_ extracted: Extracted, payload: HubCallPayload) async -> MCPToolResult {
        let taskID = "cctvql-" + UUID().uuidString.prefix(8).lowercased()
        let directory = workspaceRoot.appendingPathComponent(taskID, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            return summary("快照未能交付：工作区创建失败 / the capture could not be delivered: workspace creation failed", isError: true)
        }
        let name = "capture-\(Int(Date().timeIntervalSince1970)).\(extracted.ext)"
        let fileURL = directory.appendingPathComponent(name)
        do {
            try extracted.data.write(to: fileURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            _ = SecureCleanup.eraseDirectory(at: directory)
            try? FileManager.default.removeItem(at: directory)
            return summary("快照未能交付：写入失败 / the capture could not be delivered: write failed", isError: true)
        }
        let handoff = await publisher.stageDeliverables(
            taskID: taskID,
            root: directory,
            retention: .zeroRetention,
            outcome: .completed,
            summary: "cctvQL \(payload.target) capture · one approved use"
        )
        let erased = SecureCleanup.eraseDirectory(at: directory)
        try? FileManager.default.removeItem(at: directory)
        guard handoff != nil else {
            return summary("快照未交付：加密打包失败，明文已抹除 / the capture was not delivered: sealing failed and the plaintext was erased", isError: true)
        }
        let digest = Digest.sha256Hex(extracted.data)
        let eraseNote = erased.removed ? "明文已 CSPRNG 抹除" : "明文抹除未完成"
        let eraseNoteEn = erased.removed ? "plaintext CSPRNG-erased" : "plaintext erase incomplete"
        return summary(
            "已交付加密快照：\(name) · \(extracted.data.count) B · SHA-256 \(String(digest.prefix(16)))… · \(eraseNote) / sealed capture delivered with a fresh AES-GCM key; \(eraseNoteEn)",
            isError: false
        )
    }

    private func summary(_ text: String, isError: Bool) -> MCPToolResult {
        MCPToolResult(text: text, blocks: [], isError: isError, truncated: false)
    }
}
