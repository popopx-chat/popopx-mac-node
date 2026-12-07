//
//  ENGOllama.swift
//  PopopxMacNode — shared engine support, extracted from
//  TenBusinessEngines.swift (P1-01). Behaviour is unchanged.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

// MARK: - Local model client

/// Loopback-only Ollama client. `stream = false` keeps the whole reply in one
/// JSON document, which is what an SMP card needs; nothing here can reach a
/// hosted inference API because the host literal is `127.0.0.1`.
public enum ENGOllama {
    public struct Reply: Sendable {
        public let text: String
        public let model: String
        public let promptTokens: Int
        public let generatedTokens: Int
        public let evalDurationMs: Int

        public var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public static var host: String { "127.0.0.1:\(NodeWire.ollamaPort)" }
    public static var baseURL: URL { URL(string: "http://\(host)")! }

    public static func session(timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }

    /// Cheap liveness probe used before a pipeline spends minutes loading a
    /// model that is not running.
    public static func isReachable() async -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/tags"))
        request.httpMethod = "GET"
        request.timeoutInterval = 2
        guard let (data, response) = try? await session(timeout: 2).data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let root = NodeJSON.decode(JSONValue.self, from: data) else { return false }
        return root["error"]?.isEmptyValue ?? true
    }

    public static func installedModels() async -> [String] {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/tags"))
        request.httpMethod = "GET"
        request.timeoutInterval = 3
        guard let (data, _) = try? await session(timeout: 3).data(for: request),
              let root = NodeJSON.decode(JSONValue.self, from: data),
              let models = root["models"]?.arrayValue else { return [] }
        return models.compactMap { $0["name"]?.stringValue }
    }

    /// The `/api/generate` payload, assembled in one place so the document the
    /// unit tests serialise is the one that goes on the wire. `stream = false`
    /// keeps the reply in a single JSON object, which is what an SMP card needs.
    public static func requestBody(
        model: String,
        prompt: String,
        system: String = "",
        temperature: Double = 0.35,
        contextTokens: Int = 4096
    ) -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(model),
            "prompt": .string(prompt),
            "stream": .bool(false),
            "options": .object([
                "temperature": .double(temperature),
                "num_ctx": .int(max(512, contextTokens)),
                "num_predict": .int(-1)
            ])
        ]
        if !system.isEmpty { body["system"] = .string(system) }
        return .object(body)
    }

    /// POSTs `/api/generate`. Throws `NodeFailure` so callers surface a readable
    /// refusal instead of an empty card.
    public static func generate(
        model: String,
        prompt: String,
        system: String = "",
        temperature: Double = 0.35,
        contextTokens: Int = 4096,
        timeout: TimeInterval = 180
    ) async throws -> Reply {
        guard !model.isEmpty else { throw NodeFailure.invalidPayload("empty model reference") }

        var request = URLRequest(url: baseURL.appendingPathComponent("api/generate"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpBody = Data(requestBody(
            model: model,
            prompt: prompt,
            system: system,
            temperature: temperature,
            contextTokens: contextTokens
        ).serialized().utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session(timeout: timeout).data(for: request)
        } catch let error as URLError {
            if error.code == .timedOut { throw NodeFailure.timedOut("ollama generate") }
            throw NodeFailure.networkUnavailable(host)
        } catch {
            throw NodeFailure.networkUnavailable(host)
        }
        guard let http = response as? HTTPURLResponse else { throw NodeFailure.networkUnavailable(host) }
        guard (200..<300).contains(http.statusCode) else {
            let detail = String(decoding: data.prefix(400), as: UTF8.self)
            throw NodeFailure.networkUnavailable("ollama HTTP \(http.statusCode): \(detail.prefix(160))")
        }
        guard let root = NodeJSON.decode(JSONValue.self, from: data) else {
            throw NodeFailure.invalidPayload("ollama reply is not JSON")
        }
        let text = root["response"]?.stringValue
            ?? root["message"]?.arrayValue?.last?["content"]?.stringValue
            ?? ""
        let metrics = root["metrics"]
        return Reply(
            text: text,
            model: root["model"]?.stringValue ?? model,
            promptTokens: metrics?["prompt_eval_count"]?.intValue ?? 0,
            generatedTokens: metrics?["eval_count"]?.intValue ?? 0,
            evalDurationMs: metrics?["eval_duration"]?.intValue ?? 0
        )
    }

    /// Respects `NodeSettings.llmModelOverride` when the owner pinned a model in
    /// the console, otherwise the hardware-derived ladder from `ModelPlan` — then
    /// remaps whichever reference through `config/model_refs.json` or
    /// `POPOPX_OLLAMA_REF_*`, because the tag that exists locally is not always the
    /// one the catalog ships.
    ///
    /// `overrides`/`environment` are injectable so a test can pin a reference
    /// without reading this machine's `config/model_refs.json`.
    public static func resolvedModel(settings: NodeSettings, plan: ModelPlan, overrides: ModelRefOverrides? = nil, environment: [String: String]? = nil) -> String {
        let override = settings.llmModelOverride.trimmedWireReference
        let chosen = override.isEmpty ? plan.llmRef : override
        guard let option = ModelCatalog.option(matching: chosen) else { return chosen }
        return ModelRefOverrides.resolve(option: option, submitted: chosen, environment: environment, file: overrides)
    }
}
