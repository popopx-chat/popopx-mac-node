//
//  ComputeWorker.swift
//  PopopxMacNode — the three things a compute task is allowed to be.
//
//    fileTask    deterministic file work inside the workspace
//    localModel  one loopback Ollama generation
//    automation  one MCP tool call, read-only, pre-checked before it is invoked
//
//  There is deliberately no shell/Process worker. A worker receives the
//  workspace and the capability token; it never receives a path outside the
//  workspace and never receives the settings document.
//

import Foundation

// MARK: - Payload

public struct ComputeSeedFile: Codable, Sendable, Equatable {
    public var name: String
    public var text: String

    public init(name: String, text: String) {
        self.name = name
        self.text = text
    }
}

public struct ComputeJobPayload: Codable, Sendable, Equatable {
    public var prompt: String
    public var model: String
    public var files: [ComputeSeedFile]
    public var automationServer: String
    public var automationTool: String
    public var automationArguments: [String: JSONValue]

    public init(
        prompt: String = "",
        model: String = "",
        files: [ComputeSeedFile] = [],
        automationServer: String = "",
        automationTool: String = "",
        automationArguments: [String: JSONValue] = [:]
    ) {
        self.prompt = prompt
        self.model = model
        self.files = files
        self.automationServer = automationServer
        self.automationTool = automationTool
        self.automationArguments = automationArguments
    }
}

public struct ComputeJobRequest: Codable, Sendable, Equatable {
    public var taskID: String
    public var worker: ComputeWorkerKind
    public var retention: ComputeRetentionMode
    public var permissions: ComputePermissions
    public var payload: ComputeJobPayload

    public init(
        taskID: String,
        worker: ComputeWorkerKind,
        retention: ComputeRetentionMode,
        permissions: ComputePermissions = .readWrite,
        payload: ComputeJobPayload = ComputeJobPayload()
    ) {
        self.taskID = taskID
        self.worker = worker
        self.retention = retention
        self.permissions = permissions
        self.payload = payload
    }
}

public struct ComputeWorkerOutcome: Sendable, Equatable {
    public var headline: String
    public var detail: String
    public var outputs: [String]

    public init(headline: String, detail: String = "", outputs: [String] = []) {
        self.headline = headline
        self.detail = detail
        self.outputs = outputs
    }
}

// MARK: - Protocol

public protocol ComputeWorker: Sendable {
    var kind: ComputeWorkerKind { get }
    func run(
        payload: ComputeJobPayload,
        workspace: ExecutionWorkspace,
        token: String
    ) async throws -> ComputeWorkerOutcome
}

// MARK: - File task

/// Deterministic, no model. It hashes every seeded input and writes the answer
/// the caller supplied, which makes it the worker the probe can trust: the same
/// input always yields the same digest.
public struct FileTaskComputeWorker: ComputeWorker {
    public init() {}

    public var kind: ComputeWorkerKind { .fileTask }

    public func run(
        payload: ComputeJobPayload,
        workspace: ExecutionWorkspace,
        token: String
    ) async throws -> ComputeWorkerOutcome {
        let files = try await workspace.list(token: token)
        let names = files.keys
            .filter { $0 != "manifest.txt" && $0 != "answer.txt" }
            .sorted()
        var rows: [String] = ["name\tbytes\tsha256"]
        for name in names {
            let text = try await workspace.read(name, token: token)
            rows.append("\(name)\t\(text.utf8.count)\t\(Digest.sha256Hex(text))")
        }
        let manifest = rows.joined(separator: "\n") + "\n"
        var outputs: [String] = []
        if workspace.permissions.write {
            try await workspace.write("manifest.txt", text: manifest, token: token)
            try await workspace.write(
                "answer.txt",
                text: (payload.prompt.isEmpty ? "(no prompt)" : payload.prompt) + "\n",
                token: token
            )
            outputs = ["answer.txt", "manifest.txt"]
        }
        return ComputeWorkerOutcome(
            headline: "文件任务完成 · \(names.count) 个输入 / file task completed",
            detail: manifest,
            outputs: outputs
        )
    }
}

// MARK: - Local model

public protocol ComputeModelGenerating: Sendable {
    func generate(model: String, prompt: String, timeout: TimeInterval) async throws -> String
}

/// The real transport. `ENGOllama` has the loopback host as a literal, so this
/// worker cannot be pointed at a hosted endpoint even by a malformed payload.
public struct LoopbackComputeModel: ComputeModelGenerating {
    public init() {}

    public func generate(model: String, prompt: String, timeout: TimeInterval) async throws -> String {
        do {
            let reply = try await ENGOllama.generate(
                model: model,
                prompt: prompt,
                system: "You are a local compute worker. Answer in the language of the prompt.",
                temperature: 0.2,
                contextTokens: 4096,
                timeout: timeout
            )
            return reply.text
        } catch let failure as NodeFailure {
            throw ComputeError.runtimeFailure(failure.errorDescription ?? "local model failed")
        } catch {
            throw ComputeError.runtimeFailure(String(describing: error))
        }
    }
}

public struct LocalModelComputeWorker: ComputeWorker {
    public static let defaultModel = "inkling-2-mini"

    private let transport: any ComputeModelGenerating

    public init(transport: any ComputeModelGenerating) {
        self.transport = transport
    }

    public var kind: ComputeWorkerKind { .localModel }

    public func run(
        payload: ComputeJobPayload,
        workspace: ExecutionWorkspace,
        token: String
    ) async throws -> ComputeWorkerOutcome {
        let prompt = payload.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw ComputeError.runtimeFailure("空提示词 / the prompt is empty")
        }
        let model = payload.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = try await transport.generate(
            model: model.isEmpty ? Self.defaultModel : model,
            prompt: prompt,
            timeout: 120
        )
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw ComputeError.runtimeFailure("模型返回为空 / the model returned an empty reply")
        }
        let capped = String(text.prefix(64_000))
        var outputs: [String] = []
        if workspace.permissions.write {
            try await workspace.write("answer.txt", text: capped + "\n", token: token)
            outputs = ["answer.txt"]
        }
        return ComputeWorkerOutcome(
            headline: "本地模型完成 · \(capped.count) 字符 / local model completed",
            detail: String(capped.prefix(400)),
            outputs: outputs
        )
    }
}

// MARK: - Automation

public protocol ComputeAutomationExecuting: Sendable {
    /// True only when the bridge would execute this tool as a read. A mutating
    /// tool, an unregistered server, a disabled entry or a tool outside the
    /// allow-list all answer false, and the worker then invokes nothing.
    func isReadOnly(server: String, tool: String) async -> Bool
    func execute(server: String, tool: String, arguments: [String: JSONValue]) async throws -> String
}

public struct AutomationComputeWorker: ComputeWorker {
    private let executor: any ComputeAutomationExecuting

    public init(executor: any ComputeAutomationExecuting) {
        self.executor = executor
    }

    public var kind: ComputeWorkerKind { .automation }

    public func run(
        payload: ComputeJobPayload,
        workspace: ExecutionWorkspace,
        token: String
    ) async throws -> ComputeWorkerOutcome {
        let server = payload.automationServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let tool = payload.automationTool.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !server.isEmpty, !tool.isEmpty else { throw ComputeError.automationToolMissing }
        guard await executor.isReadOnly(server: server, tool: tool) else {
            throw ComputeError.automationWriteRefused
        }
        let text: String
        do {
            text = try await executor.execute(
                server: server, tool: tool, arguments: payload.automationArguments
            )
        } catch let error as ComputeError {
            throw error
        } catch {
            throw ComputeError.runtimeFailure(String(describing: error))
        }
        let capped = String(text.prefix(32_000))
        var outputs: [String] = []
        if workspace.permissions.write {
            try await workspace.write("automation.txt", text: capped + "\n", token: token)
            outputs = ["automation.txt"]
        }
        return ComputeWorkerOutcome(
            headline: "只读自动化完成 · \(server)/\(tool) / read-only automation completed",
            detail: String(capped.prefix(400)),
            outputs: outputs
        )
    }
}

/// Adapts the hub's MCP bridge to the worker. The provider is a closure because
/// the privacy stack can be rebuilt on a settings save; resolving it per call
/// means this worker follows the bridge that is actually serving.
public struct MCPComputeAutomation: ComputeAutomationExecuting {
    private let bridgeProvider: @Sendable () async -> MCPBridge?

    public init(bridgeProvider: @escaping @Sendable () async -> MCPBridge?) {
        self.bridgeProvider = bridgeProvider
    }

    public func isReadOnly(server: String, tool: String) async -> Bool {
        guard let bridge = await bridgeProvider() else { return false }
        return await bridge.toolSafety(serverID: server, toolName: tool) == .readOnly
    }

    public func execute(server: String, tool: String, arguments: [String: JSONValue]) async throws -> String {
        guard let bridge = await bridgeProvider() else {
            throw ComputeError.workerUnavailable("mcp")
        }
        switch await bridge.invoke(serverID: server, toolName: tool, arguments: arguments, source: "compute") {
        case let .executed(text, _):
            return text
        case .proposed:
            throw ComputeError.automationWriteRefused
        case let .refused(reason):
            throw ComputeError.runtimeFailure(reason)
        }
    }
}
