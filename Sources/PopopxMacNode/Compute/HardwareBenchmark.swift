//
//  HardwareBenchmark.swift
//  PopopxMacNode — one-click local-model self-check and a benchmark measured on
//  this machine.
//
//  Two claims must never blur in this file:
//
//    · a measurement — a wall-clock latency, a token count the daemon reported,
//      a model size `/api/ps` listed. Stamped `measured_on_device: true`.
//    · an engineering estimate — the `ModelPlan` ladder's expected resident
//      size and tier advice. Stamped as an estimate and never mixed into the
//      measured fields.
//
//  The transport is a protocol so the unit tests drive a deterministic fake;
//  the live implementation is the existing loopback `ENGOllama` client and the
//  daemon's own `/api/ps`, so nothing here can reach a hosted inference API.
//

import Foundation
import Dispatch

// MARK: - Transport

public struct OllamaRunReply: Sendable, Equatable {
    public let text: String
    public let promptTokens: Int
    public let generatedTokens: Int

    public init(text: String, promptTokens: Int, generatedTokens: Int) {
        self.text = text
        self.promptTokens = promptTokens
        self.generatedTokens = generatedTokens
    }
}

public struct OllamaLoadedModel: Sendable, Equatable {
    public let name: String
    public let sizeBytes: Int64?

    public init(name: String, sizeBytes: Int64?) {
        self.name = name
        self.sizeBytes = sizeBytes
    }
}

public protocol HardwareBenchmarkTransport: Sendable {
    func reachable() async -> Bool
    func installedModels() async -> [String]
    func generate(model: String, prompt: String) async throws -> OllamaRunReply
    func loadedModels() async -> [OllamaLoadedModel]
}

/// The live road, through the existing loopback client. `/api/ps` reports the
/// daemon's own resident model size, which is a real measurement of this
/// machine; when the daemon lists nothing the report says so instead of
/// guessing.
public struct LiveOllamaBenchmarkTransport: HardwareBenchmarkTransport {
    public init() {}

    public func reachable() async -> Bool {
        await ENGOllama.isReachable()
    }

    public func installedModels() async -> [String] {
        await ENGOllama.installedModels()
    }

    public func generate(model: String, prompt: String) async throws -> OllamaRunReply {
        let reply = try await ENGOllama.generate(model: model, prompt: prompt, timeout: 120)
        return OllamaRunReply(
            text: reply.text,
            promptTokens: reply.promptTokens,
            generatedTokens: reply.generatedTokens
        )
    }

    public func loadedModels() async -> [OllamaLoadedModel] {
        var request = URLRequest(url: ENGOllama.baseURL.appendingPathComponent("api/ps"))
        request.httpMethod = "GET"
        request.timeoutInterval = 3
        guard let (data, response) = try? await ENGOllama.session(timeout: 3).data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let root = NodeJSON.decode(JSONValue.self, from: data),
              let models = root["models"]?.arrayValue else { return [] }
        return models.compactMap { entry in
            guard let name = entry["name"]?.stringValue ?? entry["model"]?.stringValue else { return nil }
            let size = entry["size"]?.intValue ?? entry["size_vram"]?.intValue
            return OllamaLoadedModel(name: name, sizeBytes: size.map(Int64.init))
        }
    }
}

// MARK: - Report

public struct BenchmarkMeasurement: Codable, Sendable, Equatable {
    public var name: String
    public var promptCharacters: Int
    public var latencyMs: Int
    public var promptTokens: Int
    public var generatedTokens: Int
    public var generatedCharacters: Int
    /// `nil` when the daemon did not report a token count; a zero would look
    /// like a measurement of zero speed.
    public var tokensPerSecond: Double?

    public init(
        name: String,
        promptCharacters: Int,
        latencyMs: Int,
        promptTokens: Int,
        generatedTokens: Int,
        generatedCharacters: Int,
        tokensPerSecond: Double?
    ) {
        self.name = name
        self.promptCharacters = promptCharacters
        self.latencyMs = latencyMs
        self.promptTokens = promptTokens
        self.generatedTokens = generatedTokens
        self.generatedCharacters = generatedCharacters
        self.tokensPerSecond = tokensPerSecond
    }

    enum CodingKeys: String, CodingKey {
        case name
        case promptCharacters = "prompt_characters"
        case latencyMs = "latency_ms"
        case promptTokens = "prompt_tokens"
        case generatedTokens = "generated_tokens"
        case generatedCharacters = "generated_characters"
        case tokensPerSecond = "tokens_per_second"
    }
}

public struct HardwareBenchReport: Codable, Sendable, Equatable {
    public static let schema = "popopx.hardware.benchmark.v1"

    public var schema: String
    /// The whole reason this document exists: every number below was produced
    /// on this machine, not copied from a spec sheet.
    public var measuredOnDevice: Bool
    public var generatedAt: Date

    public var chipName: String
    public var modelIdentifier: String
    public var cpuArchitecture: String
    public var logicalCPUCount: Int
    public var memoryBytes: Int64
    public var memoryGiB: Int
    public var operatingSystem: String

    public var ollamaEndpoint: String
    public var ollamaReachable: Bool
    public var configuredModel: String
    public var modelAvailable: Bool
    public var installedModels: [String]

    public var recommendedTier: String
    public var recommendedModel: String
    public var suggestion: String
    /// The ladder is the engineering estimate; this note keeps it out of the
    /// measured columns.
    public var estimateNote: String

    public var measurements: [BenchmarkMeasurement]
    public var memoryFootprintBytes: Int64?
    public var memoryFootprintSource: String
    /// Rendered once at construction so the console and the exported JSON carry
    /// the same text. Optional only so a decoded report from an older shape
    /// still parses.
    public var markdown: String?

    public init(
        schema: String = HardwareBenchReport.schema,
        measuredOnDevice: Bool = true,
        generatedAt: Date,
        chipName: String,
        modelIdentifier: String,
        cpuArchitecture: String,
        logicalCPUCount: Int,
        memoryBytes: Int64,
        memoryGiB: Int,
        operatingSystem: String,
        ollamaEndpoint: String,
        ollamaReachable: Bool,
        configuredModel: String,
        modelAvailable: Bool,
        installedModels: [String],
        recommendedTier: String,
        recommendedModel: String,
        suggestion: String,
        estimateNote: String = HardwareBenchReport.defaultEstimateNote,
        measurements: [BenchmarkMeasurement],
        memoryFootprintBytes: Int64?,
        memoryFootprintSource: String
    ) {
        self.schema = schema
        self.measuredOnDevice = measuredOnDevice
        self.generatedAt = generatedAt
        self.chipName = chipName
        self.modelIdentifier = modelIdentifier
        self.cpuArchitecture = cpuArchitecture
        self.logicalCPUCount = logicalCPUCount
        self.memoryBytes = memoryBytes
        self.memoryGiB = memoryGiB
        self.operatingSystem = operatingSystem
        self.ollamaEndpoint = ollamaEndpoint
        self.ollamaReachable = ollamaReachable
        self.configuredModel = configuredModel
        self.modelAvailable = modelAvailable
        self.installedModels = installedModels
        self.recommendedTier = recommendedTier
        self.recommendedModel = recommendedModel
        self.suggestion = suggestion
        self.estimateNote = estimateNote
        self.measurements = measurements
        self.memoryFootprintBytes = memoryFootprintBytes
        self.memoryFootprintSource = memoryFootprintSource
        self.markdown = nil
        self.markdown = renderedMarkdown()
    }

    public static let defaultEstimateNote =
        "推荐档位与常驻内存为工程估算（来自 ModelPlan 阶梯），与实测列严格区分 / the tier advice and expected resident size are engineering estimates from the ModelPlan ladder; they are never mixed into the measured columns"

    enum CodingKeys: String, CodingKey {
        case schema, suggestion, measurements
        case chipName = "chip_name"
        case modelIdentifier = "model_identifier"
        case cpuArchitecture = "cpu_architecture"
        case logicalCPUCount = "logical_cpu_count"
        case memoryBytes = "memory_bytes"
        case memoryGiB = "memory_gib"
        case operatingSystem = "operating_system"
        case ollamaEndpoint = "ollama_endpoint"
        case ollamaReachable = "ollama_reachable"
        case configuredModel = "configured_model"
        case modelAvailable = "model_available"
        case installedModels = "installed_models"
        case recommendedTier = "recommended_tier"
        case recommendedModel = "recommended_model"
        case estimateNote = "estimate_note"
        case memoryFootprintBytes = "memory_footprint_bytes"
        case memoryFootprintSource = "memory_footprint_source"
        case generatedAt = "generated_at"
        case measuredOnDevice = "measured_on_device"
        case markdown
    }

    public var jsonText: String {
        NodeJSON.encodePretty(self).flatMap { String(data: $0, encoding: .utf8) }
            ?? "{\"measured_on_device\": \(measuredOnDevice)}"
    }

    public func renderedMarkdown() -> String {
        var lines: [String] = []
        lines.append("# 本机实测基准报告 / On-device benchmark report")
        lines.append("")
        lines.append("- `measured_on_device: \(measuredOnDevice)`")
        lines.append("- 生成于 / generated at: \(generatedAt.formatted(.iso8601))")
        lines.append("- 芯片 / chip: \(chipName)")
        lines.append("- 机型 / model: \(modelIdentifier) (\(cpuArchitecture), \(logicalCPUCount) cores)")
        lines.append("- 统一内存 / unified memory: \(memoryGiB) GiB (\(memoryBytes) bytes)")
        lines.append("- 系统 / OS: \(operatingSystem)")
        lines.append("")
        lines.append("## 本机模型自检 / Local model self-check")
        lines.append("")
        lines.append("- Ollama 端点 / endpoint: `\(ollamaEndpoint)` — \(ollamaReachable ? "可达 / reachable" : "不可达 / unreachable")")
        lines.append("- 配置模型 / configured model: `\(configuredModel)` — \(modelAvailable ? "已安装 / installed" : "未找到 / not installed")")
        if !installedModels.isEmpty {
            lines.append("- 已安装 / installed: \(installedModels.map { "`\($0)`" }.joined(separator: ", "))")
        }
        lines.append("- 推荐档位 / recommended tier (estimate): \(recommendedTier) → `\(recommendedModel)`")
        lines.append("- 建议 / suggestion: \(suggestion)")
        lines.append("")
        lines.append("## 实测 / Measured")
        lines.append("")
        if measurements.isEmpty {
            lines.append("- 本次未执行生成基准 / no generation benchmark was run")
        } else {
            lines.append("| 轮次 / round | 延迟 ms / latency | prompt tokens | generated tokens | tok/s | 字符 / chars |")
            lines.append("| --- | --- | --- | --- | --- | --- |")
            for item in measurements {
                let tps = item.tokensPerSecond.map { String(format: "%.2f", $0) } ?? "—"
                lines.append("| \(item.name) | \(item.latencyMs) | \(item.promptTokens) | \(item.generatedTokens) | \(tps) | \(item.generatedCharacters) |")
            }
        }
        lines.append("")
        if let footprint = memoryFootprintBytes {
            lines.append("- 模型常驻内存 / resident model memory: \(ByteCount(footprint).humanized) (\(footprint) bytes) — 来源 / source: \(memoryFootprintSource)")
        } else {
            lines.append("- 模型常驻内存 / resident model memory: 未测得 / not measured (\(memoryFootprintSource))")
        }
        lines.append("")
        lines.append("> \(estimateNote)")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Runner

public actor HardwareBenchmarkRunner {
    public static let endpoint = "127.0.0.1:\(NodeWire.ollamaPort)"

    private struct Round {
        var name: String
        var prompt: String
    }

    private static let rounds = [
        Round(name: "short", prompt: "用一句话说明你正在本机运行。"),
        Round(name: "steady", prompt: "用两句话介绍你自己，并说明你运行在哪台机器上。")
    ]

    private let transport: any HardwareBenchmarkTransport
    private let profileProvider: @Sendable () async -> MacHardwareProfile
    private let clock: @Sendable () -> Date

    public init(
        transport: any HardwareBenchmarkTransport,
        profileProvider: @escaping @Sendable () async -> MacHardwareProfile,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.profileProvider = profileProvider
        self.clock = clock
    }

    /// `includeBenchmark` false runs only the self-check — the cheap button.
    public func run(configuredModel rawModel: String, includeBenchmark: Bool) async -> HardwareBenchReport {
        let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = await profileProvider()
        let plan = ModelPlan.recommend(for: profile)
        let reachable = await transport.reachable()
        let installed = reachable ? await transport.installedModels() : []
        let available = Self.isAvailable(model: model, installed: installed)

        var measurements: [BenchmarkMeasurement] = []
        if includeBenchmark, reachable, available {
            for round in Self.rounds {
                if let measurement = await measure(round: round, model: model) {
                    measurements.append(measurement)
                }
            }
        }

        var footprint: Int64?
        var footprintSource = "ollama /api/ps"
        if reachable, let loaded = await transport.loadedModels().first(where: { Self.matches(model: model, candidate: $0.name) }) {
            footprint = loaded.sizeBytes
        }
        if footprint == nil {
            footprintSource = reachable
                ? "ollama /api/ps 未列出该模型 / the daemon did not list the model"
                : "ollama 不可达 / the daemon is unreachable"
        }

        return HardwareBenchReport(
            generatedAt: clock(),
            chipName: profile.chipName,
            modelIdentifier: profile.modelIdentifier,
            cpuArchitecture: profile.cpuArchitecture,
            logicalCPUCount: profile.logicalCPUCount,
            memoryBytes: profile.memoryTotal.bytes,
            memoryGiB: profile.memoryGB,
            operatingSystem: profile.operatingSystem,
            ollamaEndpoint: Self.endpoint,
            ollamaReachable: reachable,
            configuredModel: model,
            modelAvailable: available,
            installedModels: installed,
            recommendedTier: plan.tier.rawValue,
            recommendedModel: plan.llmRef,
            suggestion: Self.suggestion(
                model: model,
                available: available,
                reachable: reachable,
                plan: plan,
                includeBenchmark: includeBenchmark
            ),
            measurements: measurements,
            memoryFootprintBytes: footprint,
            memoryFootprintSource: footprintSource
        )
    }

    private func measure(round: Round, model: String) async -> BenchmarkMeasurement? {
        let started = DispatchTime.now().uptimeNanoseconds
        do {
            let reply = try await transport.generate(model: model, prompt: round.prompt)
            let elapsed = DispatchTime.now().uptimeNanoseconds &- started
            let latencyMs = Int(elapsed / 1_000_000)
            let seconds = Double(elapsed) / 1_000_000_000
            let throughput: Double? = reply.generatedTokens > 0 && seconds > 0
                ? Double(reply.generatedTokens) / seconds
                : nil
            return BenchmarkMeasurement(
                name: round.name,
                promptCharacters: round.prompt.count,
                latencyMs: latencyMs,
                promptTokens: reply.promptTokens,
                generatedTokens: reply.generatedTokens,
                generatedCharacters: reply.text.count,
                tokensPerSecond: throughput
            )
        } catch {
            return nil
        }
    }

    static func isAvailable(model: String, installed: [String]) -> Bool {
        !model.isEmpty && installed.contains { matches(model: model, candidate: $0) }
    }

    /// `qwen3.8` and `qwen3.8:latest` are the same tag for availability; the
    /// daemon always reports the fully-qualified name.
    static func matches(model: String, candidate: String) -> Bool {
        guard !model.isEmpty, !candidate.isEmpty else { return false }
        if model == candidate { return true }
        if !model.contains(":") { return candidate == model + ":latest" }
        return false
    }

    static func suggestion(
        model: String,
        available: Bool,
        reachable: Bool,
        plan: ModelPlan,
        includeBenchmark: Bool
    ) -> String {
        if !reachable {
            return "Ollama 未在 \(endpoint) 响应；启动 Ollama 后重试自检 / Ollama did not answer on \(endpoint); start it and re-run the self-check"
        }
        if !available {
            let missing = model.isEmpty ? "（未配置模型 / no model configured）" : "`\(model)`"
            return "配置模型 \(missing) 不在本机已安装列表；按推荐档位执行 `\(plan.ollamaModelPull)` / the configured model is not installed locally; pull `\(plan.ollamaModelPull)` for the recommended tier"
        }
        if model != plan.llmRef {
            return "本机模型 `\(model)` 可用；工程估算的推荐档位为 `\(plan.llmRef)`，实测数据以本报告为准 / `\(model)` is usable; the estimate recommends `\(plan.llmRef)`, and this report's measured columns take precedence"
        }
        if !includeBenchmark {
            return "自检通过；点击实测跑分生成带 `measured_on_device: true` 的报告 / self-check passed; run the benchmark for a report stamped `measured_on_device: true`"
        }
        return "自检通过，且本报告已含实测列 / self-check passed and this report contains measured columns"
    }
}

// MARK: - Console surface

public struct HardwareBenchSnapshot: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var running: Bool
    public var report: HardwareBenchReport?
    public var boundary: String

    public init(enabled: Bool, running: Bool, report: HardwareBenchReport?, boundary: String) {
        self.enabled = enabled
        self.running = running
        self.report = report
        self.boundary = boundary
    }

    public static let boundary =
        "仅探测 127.0.0.1:\(NodeWire.ollamaPort) · 实测列来自真机运行，估算列来自 ModelPlan 阶梯，两者不混用 / probes 127.0.0.1:\(NodeWire.ollamaPort) only · measured columns come from real runs on this machine, estimate columns from the ModelPlan ladder, and the two are never mixed"

    public static let disabled = HardwareBenchSnapshot(enabled: false, running: false, report: nil, boundary: boundary)
}

public struct HardwareBenchControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var model: String?
    public var includeBenchmark: Bool?

    public init(verb: String, model: String? = nil, includeBenchmark: Bool? = nil) {
        self.verb = verb
        self.model = model
        self.includeBenchmark = includeBenchmark
    }
}

public struct HardwareBenchControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var outcome: String
    public var detail: String
    public var bench: HardwareBenchSnapshot

    public init(ok: Bool, verb: String, outcome: String, detail: String, bench: HardwareBenchSnapshot) {
        self.ok = ok
        self.verb = verb
        self.outcome = outcome
        self.detail = detail
        self.bench = bench
    }
}

/// Keeps the last report and serialises runs so two console clicks cannot drag
/// two generation rounds out of the same daemon at once.
public actor HardwareBenchmarkCenter {
    private let runner: HardwareBenchmarkRunner
    private var lastReport: HardwareBenchReport?
    private var running = false

    public init(runner: HardwareBenchmarkRunner) {
        self.runner = runner
    }

    public func snapshot() -> HardwareBenchSnapshot {
        HardwareBenchSnapshot(
            enabled: true,
            running: running,
            report: lastReport,
            boundary: HardwareBenchSnapshot.boundary
        )
    }

    /// `fallbackModel` is what the node is configured to use; a request may
    /// name another installed tag for a one-off comparison.
    public func control(_ request: HardwareBenchControlRequest, fallbackModel: String) async -> HardwareBenchControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch verb {
        case "selfcheck", "check", "bench", "benchmark", "run":
            guard !running else {
                return HardwareBenchControlReport(
                    ok: false,
                    verb: verb,
                    outcome: "busy",
                    detail: "已有一次自检/跑分在执行 / a check or benchmark is already running",
                    bench: snapshot()
                )
            }
            running = true
            defer { running = false }
            let model = (request.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            let chosen = model.isEmpty ? fallbackModel : model
            let includeBenchmark = request.includeBenchmark ?? (verb != "selfcheck" && verb != "check")
            let report = await runner.run(configuredModel: chosen, includeBenchmark: includeBenchmark)
            lastReport = report
            let ok = report.ollamaReachable
            let outcome = ok ? (includeBenchmark ? "measured" : "checked") : "unreachable"
            let detail: String
            if !ok {
                detail = "Ollama 未在 \(HardwareBenchmarkRunner.endpoint) 响应 / Ollama did not answer on \(HardwareBenchmarkRunner.endpoint)"
            } else if includeBenchmark {
                let count = report.measurements.count
                detail = count > 0
                    ? "已完成 \(count) 轮实测 / \(count) measured rounds"
                    : "模型未安装，仅完成自检 / the model is not installed; only the self-check ran"
            } else {
                detail = report.modelAvailable
                    ? "自检通过 / the self-check passed"
                    : "配置模型不在已安装列表 / the configured model is not installed"
            }
            return HardwareBenchControlReport(ok: ok, verb: verb, outcome: outcome, detail: detail, bench: snapshot())
        default:
            return HardwareBenchControlReport(
                ok: false,
                verb: verb,
                outcome: "refused",
                detail: "未知操作 / unknown verb: \(TextKit.truncate(verb, to: 24))",
                bench: snapshot()
            )
        }
    }
}
