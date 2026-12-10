//
//  PAPCapabilityExecutors.swift
//  PopopxMacNode — the three PAP v1 capability executors.
//
//  Each executor answers one advertised capability and returns a
//  `PAPExecutionOutput`: digest, counts and metadata only. Raw inputs and raw
//  outputs die inside the executor — the callback contract never sees them.
//

import Foundation
import ImageIO

// MARK: - Protocol

public protocol PAPCapabilityExecuting: Sendable {
    var capability: PAPCapability { get }
    var isAvailable: Bool { get }
    var availabilityDetail: String { get }
    func execute(_ payload: PAPTaskPayload) async throws -> PAPExecutionOutput
}

// MARK: - Local LLM inference

/// One generation against the node's loopback model transport (the same
/// `ComputeModelGenerating` seam the ephemeral compute worker uses). The
/// answer is hashed and dropped: only its digest, byte and character counts
/// leave the executor.
public struct PAPLLMExecutor: PAPCapabilityExecuting {
    private let transport: any ComputeModelGenerating
    private let defaultModel: String

    public init(
        transport: any ComputeModelGenerating,
        defaultModel: String = LocalModelComputeWorker.defaultModel
    ) {
        self.transport = transport
        self.defaultModel = defaultModel
    }

    public var capability: PAPCapability { .localLLM }

    public var isAvailable: Bool { true }

    public var availabilityDetail: String { "loopback local model transport" }

    public func execute(_ payload: PAPTaskPayload) async throws -> PAPExecutionOutput {
        let prompt = payload.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw PAPExecutionError.invalidPayload("prompt is empty")
        }
        guard prompt.count <= PAPProtocol.maximumTextCharacters else {
            throw PAPExecutionError.invalidPayload("prompt exceeds \(PAPProtocol.maximumTextCharacters) characters")
        }
        let requested = payload.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = requested.isEmpty ? defaultModel : requested
        let answer: String
        do {
            answer = try await transport.generate(model: model, prompt: prompt, timeout: 120)
        } catch let error as PAPExecutionError {
            throw error
        } catch {
            throw PAPExecutionError.generationFailed("the local model call failed")
        }
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw PAPExecutionError.generationFailed("the local model returned an empty reply")
        }
        let data = Data(text.utf8)
        return PAPExecutionOutput(
            outputSHA256: Digest.sha256Hex(data),
            outputBytes: data.count,
            outputCharacters: text.count,
            fields: ["model": .string(model)]
        )
    }
}

// MARK: - Extractive summarisation

/// Deterministic, network-free extractive summary: the first sentences, capped
/// at five. The same input always yields the same digest, which makes it the
/// worker the probe can trust without a model being pulled.
public struct PAPSummarizerExecutor: PAPCapabilityExecuting {
    public static let maximumSentences = 5

    public init() {}

    public var capability: PAPCapability { .summarization }

    public var isAvailable: Bool { true }

    public var availabilityDetail: String { "deterministic extractive summary (local, no model)" }

    public func execute(_ payload: PAPTaskPayload) async throws -> PAPExecutionOutput {
        let text = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw PAPExecutionError.invalidPayload("text is empty")
        }
        guard text.count <= PAPProtocol.maximumTextCharacters else {
            throw PAPExecutionError.invalidPayload("text exceeds \(PAPProtocol.maximumTextCharacters) characters")
        }
        let summary = Self.summarize(text)
        let data = Data(summary.summary.utf8)
        return PAPExecutionOutput(
            outputSHA256: Digest.sha256Hex(data),
            outputBytes: data.count,
            outputCharacters: summary.summary.count,
            fields: [
                "input_characters": .int(text.count),
                "summary_sentences": .int(summary.sentences)
            ]
        )
    }

    /// Splits on `. ! ? 。 ！ ？` and newlines, keeps the first five non-empty
    /// sentences and joins them with one space.
    static func summarize(_ text: String) -> (summary: String, sentences: Int) {
        var sentences: [String] = []
        var current = ""
        let terminators: Set<Character> = [".", "!", "?", "。", "！", "？", "\n"]
        for character in text {
            current.append(character)
            if terminators.contains(character) {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { sentences.append(trimmed) }
                current = ""
                if sentences.count == Self.maximumSentences { break }
            }
        }
        if sentences.count < Self.maximumSentences {
            let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { sentences.append(tail) }
        }
        let kept = Array(sentences.prefix(Self.maximumSentences))
        return (kept.joined(separator: " "), kept.count)
    }
}

// MARK: - Media metadata

/// Image metadata extraction: format, pixel width/height and byte count. The
/// bytes themselves are hashed and dropped; a non-image blob still yields a
/// digest and `format: "unrecognized"`, never its content.
public struct PAPMediaExecutor: PAPCapabilityExecuting {
    public static let maximumMediaBytes = 8_388_608

    public init() {}

    public var capability: PAPCapability { .mediaProcessing }

    public var isAvailable: Bool { true }

    public var availabilityDetail: String { "image metadata only (no bytes leave the node)" }

    public func execute(_ payload: PAPTaskPayload) async throws -> PAPExecutionOutput {
        let encoded = payload.mediaBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !encoded.isEmpty else {
            throw PAPExecutionError.mediaInvalid("media_base64 is empty")
        }
        guard let data = Data(base64Encoded: encoded) else {
            throw PAPExecutionError.mediaInvalid("media_base64 is not valid base64")
        }
        guard data.count <= Self.maximumMediaBytes else {
            throw PAPExecutionError.mediaInvalid("media exceeds \(Self.maximumMediaBytes) bytes")
        }
        var fields: [String: JSONValue] = [
            "media_bytes": .int(data.count),
            "format": .string("unrecognized")
        ]
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            if let type = CGImageSourceGetType(source) {
                fields["format"] = .string(type as String)
            }
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                if let width = properties[kCGImagePropertyPixelWidth] as? Int {
                    fields["width"] = .int(width)
                }
                if let height = properties[kCGImagePropertyPixelHeight] as? Int {
                    fields["height"] = .int(height)
                }
            }
        }
        return PAPExecutionOutput(
            outputSHA256: Digest.sha256Hex(data),
            outputBytes: data.count,
            outputCharacters: 0,
            fields: fields
        )
    }
}
