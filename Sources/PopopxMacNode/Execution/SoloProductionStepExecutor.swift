//
//  SoloProductionStepExecutor.swift
//  PopopxMacNode — the production mapping from a solo plan step to real work.
//
//  The pipeline's step executor is an injection seam; this is the concrete
//  mapping the composition root installs:
//
//  * read_workspace_file  — real, bounded workspace read (digest in the note);
//  * generate_script      — `solo_autopilot::script` through the engine;
//  * render_video         — `solo_autopilot::run` through the engine;
//  * normalize_audio      — real ffmpeg loudnorm on a workspace file;
//  * package_clip         — real `ditto -c -k` archive in the workspace.
//
//  Engine calls go through the injected invoker (the real engine handle in
//  production). Tools that the machine lacks refuse explicitly — the executor
//  never fabricates a success. Effects are workspace-contained; the planner
//  has already refused escapes, and every path is re-resolved here.
//

import Foundation

public enum SoloExecutionRefusal: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case resourceMissing(String)
    case resourceTooLarge(String)
    case toolMissing(String)
    case toolFailed(String)
    case engineRefused(String)
    case noExecutor(String)

    public var category: NodeErrorCategory {
        switch self {
        case .resourceMissing, .noExecutor: return .userInput
        case .resourceTooLarge: return .resourceExhausted
        case .toolMissing, .toolFailed: return .externalDependency
        case .engineRefused: return .externalDependency
        }
    }

    public var description: String {
        switch self {
        case let .resourceMissing(resource): return "solo executor: resource missing (\(resource))"
        case let .resourceTooLarge(resource): return "solo executor: resource too large (\(resource))"
        case let .toolMissing(tool): return "solo executor: tool missing (\(tool))"
        case let .toolFailed(detail): return "solo executor: tool failed (\(detail))"
        case let .engineRefused(detail): return "solo executor: engine refused (\(detail))"
        case let .noExecutor(capability): return "solo executor: no production executor for \(capability)"
        }
    }
}

public struct SoloProductionExecutor: Sendable {
    public static let readLimitBytes = 1_024 * 1_024

    public var workspaceRoot: URL
    /// Dispatches a real engine action. Production wires the node's engine
    /// handle; tests inject a recording fake.
    public var engineInvoker: @Sendable (_ action: String, _ payload: [String: JSONValue]) async -> CommandResult
    /// Runs one external tool. Production uses `Shell`; tests inject fakes.
    public var shellRunner: @Sendable (_ executable: String, _ arguments: [String], _ directory: URL, _ timeout: TimeInterval) async -> ShellResult
    public var fileSize: @Sendable (URL) -> Int?

    public init(
        workspaceRoot: URL,
        engineInvoker: @escaping @Sendable (String, [String: JSONValue]) async -> CommandResult,
        shellRunner: @escaping @Sendable (String, [String], URL, TimeInterval) async -> ShellResult,
        fileSize: @escaping @Sendable (URL) -> Int? = { url in
            (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        }
    ) {
        self.workspaceRoot = workspaceRoot
        self.engineInvoker = engineInvoker
        self.shellRunner = shellRunner
        self.fileSize = fileSize
    }

    public func makeStepExecutor() -> SoloStepExecutor {
        // A previous run may have been killed between its tool's last write and
        // the finalize move; reclaim those bytes before this plan starts.
        recoverInterruptedArtifacts()
        let executor = self
        return { step in
            try await executor.execute(step)
        }
    }

    /// Removes partial artifacts left behind by a run that was killed between
    /// its tool's last write and the finalize move. Called at the start of
    /// every solo run so a crashed plan cannot leave stale bytes behind
    /// forever.
    public func recoverInterruptedArtifacts() {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: workspaceRoot,
            includingPropertiesForKeys: nil
        ) else { return }
        for entry in entries where entry.lastPathComponent.contains(".ppx-partial-") {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    public func execute(_ step: SoloPlanStep) async throws -> String {
        switch step.capability {
        case .readWorkspaceFile:
            return try readWorkspaceFile(step.resource)
        case .generateScript:
            return try await invokeEngine(action: "script", step: step)
        case .renderVideo:
            return try await invokeEngine(action: "run", step: step)
        case .normalizeAudio:
            return try await normalizeAudio(step.resource)
        case .packageClip:
            return try await packageClip(step.resource)
        }
    }

    // MARK: Steps

    private func readWorkspaceFile(_ resource: String) throws -> String {
        let url = try resolve(resource)
        guard let size = fileSize(url) else {
            throw SoloExecutionRefusal.resourceMissing(resource)
        }
        guard size <= Self.readLimitBytes else {
            throw SoloExecutionRefusal.resourceTooLarge(resource)
        }
        guard let data = try? Data(contentsOf: url) else {
            throw SoloExecutionRefusal.resourceMissing(resource)
        }
        return "read \(data.count) bytes · sha256 \(String(Digest.sha256Hex(data).prefix(16)))"
    }

    private func invokeEngine(action: String, step: SoloPlanStep) async throws -> String {
        let topic = Self.topic(from: step.resource)
        let result = await engineInvoker(action, ["topic": .string(topic), "brief": .string(topic)])
        guard result.ok else {
            throw SoloExecutionRefusal.engineRefused(result.headline)
        }
        return TextKit.truncate(result.headline, to: 120)
    }

    private func normalizeAudio(_ resource: String) async throws -> String {
        let input = try resolve(resource)
        guard fileSize(input) != nil else {
            throw SoloExecutionRefusal.resourceMissing(resource)
        }
        let base = input.deletingPathExtension().lastPathComponent
        let output = workspaceRoot.appendingPathComponent("\(base)-normalized.m4a")
        // The tool writes a partial name and the executor moves it into place
        // only after a clean exit: a killed ffmpeg leaves `.ppx-partial-*`
        // bytes that the next solo run reclaims, never a final-named file that
        // reads like a finished artifact.
        let partial = Self.partialURL(for: output)
        let result = await shellRunner(
            "ffmpeg",
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-i", input.path,
                "-af", "loudnorm=I=-16:TP=-1.5:LRA=11",
                "-ar", "48000", "-c:a", "aac", "-b:a", "192k",
                "-f", "ipod",
                partial.path
            ],
            workspaceRoot,
            300
        )
        if result.exitCode == 127 {
            try? FileManager.default.removeItem(at: partial)
            throw SoloExecutionRefusal.toolMissing("ffmpeg")
        }
        guard result.succeeded else {
            try? FileManager.default.removeItem(at: partial)
            throw SoloExecutionRefusal.toolFailed(TextKit.truncate(result.combinedOutput, to: 160))
        }
        return "normalized → \(try finalize(partial, at: output))"
    }

    private func packageClip(_ resource: String) async throws -> String {
        let input = try resolve(resource)
        guard fileSize(input) != nil || FileManager.default.fileExists(atPath: input.path) else {
            throw SoloExecutionRefusal.resourceMissing(resource)
        }
        let base = input.lastPathComponent
        let output = workspaceRoot.appendingPathComponent("\(base).zip")
        let partial = Self.partialURL(for: output)
        let result = await shellRunner(
            "ditto",
            ["-c", "-k", "--sequesterRsrc", input.path, partial.path],
            workspaceRoot,
            120
        )
        if result.exitCode == 127 {
            try? FileManager.default.removeItem(at: partial)
            throw SoloExecutionRefusal.toolMissing("ditto")
        }
        guard result.succeeded else {
            try? FileManager.default.removeItem(at: partial)
            throw SoloExecutionRefusal.toolFailed(TextKit.truncate(result.combinedOutput, to: 160))
        }
        return "packaged → \(try finalize(partial, at: output))"
    }

    /// The partial path a tool writes before the executor moves it into place.
    /// It keeps the final extension at the end so format sniffing still works,
    /// and carries the `.ppx-partial-` marker the recovery sweep looks for.
    static func partialURL(for output: URL) -> URL {
        let suffix = UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
            .prefix(8)
        let ext = output.pathExtension
        let stem = output.deletingPathExtension().lastPathComponent
        let name = ext.isEmpty
            ? "\(stem).ppx-partial-\(suffix)"
            : "\(stem).ppx-partial-\(suffix).\(ext)"
        return output.deletingLastPathComponent()
            .appendingPathComponent(name)
    }

    /// Moves a tool's partial output onto its final name. A tool that reports
    /// success but wrote nothing refuses — the executor never fabricates an
    /// artifact — and a failed move cleans the partial before throwing.
    private func finalize(_ partial: URL, at output: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: partial.path) else {
            throw SoloExecutionRefusal.toolFailed(
                "reported success but left no output (\(partial.lastPathComponent))")
        }
        do {
            if FileManager.default.fileExists(atPath: output.path) {
                try FileManager.default.removeItem(at: output)
            }
            try FileManager.default.moveItem(at: partial, to: output)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw SoloExecutionRefusal.toolFailed(
                "could not finalize \(output.lastPathComponent): \(error)")
        }
        return output.lastPathComponent
    }

    // MARK: Paths

    /// Re-resolves the planner-validated relative resource and refuses
    /// anything that leaves the workspace after symlink resolution.
    func resolve(_ resource: String) throws -> URL {
        guard !resource.isEmpty, !resource.hasPrefix("/"), !resource.hasPrefix("~") else {
            throw SoloExecutionRefusal.resourceMissing(resource)
        }
        let candidate = workspaceRoot.appendingPathComponent(resource).standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath()
        let root = workspaceRoot.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path == root.path || resolved.path.hasPrefix(root.path + "/") else {
            throw SoloExecutionRefusal.resourceMissing(resource)
        }
        return resolved
    }

    static func topic(from resource: String) -> String {
        let name = (resource as NSString).lastPathComponent
        let base = (name as NSString).deletingPathExtension
        return base.isEmpty ? "clip" : base
    }
}
