import XCTest
@testable import PopopxMacNode

/// Phase 2: the production mapping from solo plan steps to real work. Every
/// capability reaches a real bounded effect (workspace read, engine action,
/// ffmpeg, ditto) and every missing tool or escaping path refuses instead of
/// fabricating a success.
final class SoloProductionExecutorTests: XCTestCase {
    private actor EngineLog {
        private var calls: [(action: String, payload: [String: JSONValue])] = []
        func record(_ action: String, _ payload: [String: JSONValue]) { calls.append((action, payload)) }
        func count() -> Int { calls.count }
        func first() -> (action: String, payload: [String: JSONValue])? { calls.first }
    }

    private actor ShellLog {
        private var calls: [(executable: String, arguments: [String], directory: URL, timeout: TimeInterval)] = []
        func record(_ executable: String, _ arguments: [String], _ directory: URL, _ timeout: TimeInterval) {
            calls.append((executable, arguments, directory, timeout))
        }
        func count() -> Int { calls.count }
        func first() -> (executable: String, arguments: [String], directory: URL, timeout: TimeInterval)? { calls.first }
    }

    private func makeWorkspace() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("solo-executor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeExecutor(
        workspace: URL,
        engineResult: CommandResult = CommandResult(engine: .soloAutopilot, ok: true, headline: "script ready"),
        shellResult: ShellResult = ShellResult(exitCode: 0, stdout: "", stderr: ""),
        engineLog: EngineLog,
        shellLog: ShellLog
    ) -> SoloProductionExecutor {
        SoloProductionExecutor(
            workspaceRoot: workspace,
            engineInvoker: { action, payload in
                await engineLog.record(action, payload)
                return engineResult
            },
            shellRunner: { executable, arguments, directory, timeout in
                await shellLog.record(executable, arguments, directory, timeout)
                return shellResult
            }
        )
    }

    private func step(_ capability: SoloCapability, _ resource: String) -> SoloPlanStep {
        SoloPlanStep(index: 0, capability: capability, resource: resource, note: "")
    }

    private func expectRefusal(
        _ expected: SoloExecutionRefusal,
        _ step: SoloPlanStep,
        _ executor: SoloProductionExecutor,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await executor.execute(step)
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? SoloExecutionRefusal, expected, file: file, line: line)
        }
    }

    // MARK: read_workspace_file

    func testReadsARealFileWithItsDigest() async throws {
        let workspace = try makeWorkspace()
        let data = Data("hello".utf8)
        try data.write(to: workspace.appendingPathComponent("notes.txt"))
        let executor = makeExecutor(workspace: workspace, engineLog: EngineLog(), shellLog: ShellLog())
        let note = try await executor.execute(step(.readWorkspaceFile, "notes.txt"))
        XCTAssertEqual(note, "read 5 bytes · sha256 \(String(Digest.sha256Hex(data).prefix(16)))")
    }

    func testMissingFileRefuses() async throws {
        let workspace = try makeWorkspace()
        let executor = makeExecutor(workspace: workspace, engineLog: EngineLog(), shellLog: ShellLog())
        await expectRefusal(.resourceMissing("missing.txt"), step(.readWorkspaceFile, "missing.txt"), executor)
    }

    func testOversizedFileRefuses() async throws {
        let workspace = try makeWorkspace()
        let big = Data(repeating: 0x41, count: SoloProductionExecutor.readLimitBytes + 1)
        try big.write(to: workspace.appendingPathComponent("big.bin"))
        let executor = makeExecutor(workspace: workspace, engineLog: EngineLog(), shellLog: ShellLog())
        await expectRefusal(.resourceTooLarge("big.bin"), step(.readWorkspaceFile, "big.bin"), executor)
    }

    func testEscapingPathsRefuse() async throws {
        let workspace = try makeWorkspace()
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("solo-executor-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        let secret = outside.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(
            at: workspace.appendingPathComponent("link.txt"),
            withDestinationURL: secret
        )

        let executor = makeExecutor(workspace: workspace, engineLog: EngineLog(), shellLog: ShellLog())
        await expectRefusal(.resourceMissing("../secret.txt"), step(.readWorkspaceFile, "../secret.txt"), executor)
        await expectRefusal(.resourceMissing("/etc/passwd"), step(.readWorkspaceFile, "/etc/passwd"), executor)
        await expectRefusal(.resourceMissing("~/notes.txt"), step(.readWorkspaceFile, "~/notes.txt"), executor)
        await expectRefusal(.resourceMissing("link.txt"), step(.readWorkspaceFile, "link.txt"), executor)
    }

    // MARK: engine-backed steps

    func testGenerateScriptCallsTheScriptActionWithTheTopic() async throws {
        let workspace = try makeWorkspace()
        let engineLog = EngineLog()
        let executor = makeExecutor(workspace: workspace, engineLog: engineLog, shellLog: ShellLog())
        let note = try await executor.execute(step(.generateScript, "media/clip.mp4"))
        XCTAssertEqual(note, "script ready")
        let call = await engineLog.first()
        XCTAssertEqual(call?.action, "script")
        XCTAssertEqual(call?.payload["topic"], .string("clip"))
    }

    func testRenderVideoCallsTheRunActionWithTheTopic() async throws {
        let workspace = try makeWorkspace()
        let engineLog = EngineLog()
        let executor = makeExecutor(workspace: workspace, engineLog: engineLog, shellLog: ShellLog())
        _ = try await executor.execute(step(.renderVideo, "media/launch clip.mov"))
        let call = await engineLog.first()
        XCTAssertEqual(call?.action, "run")
        XCTAssertEqual(call?.payload["topic"], .string("launch clip"))
    }

    func testEngineRefusalSurfacesTheHeadline() async throws {
        let workspace = try makeWorkspace()
        let executor = makeExecutor(
            workspace: workspace,
            engineResult: CommandResult(engine: .soloAutopilot, ok: false, headline: "no model reachable"),
            engineLog: EngineLog(),
            shellLog: ShellLog()
        )
        await expectRefusal(
            .engineRefused("no model reachable"),
            step(.renderVideo, "clip.mov"),
            executor
        )
    }

    // MARK: normalize_audio

    func testNormalizeAudioRunsFfmpegLoudnorm() async throws {
        let workspace = try makeWorkspace()
        let input = workspace.appendingPathComponent("clip.mp3")
        try Data().write(to: input)
        let shellLog = ShellLog()
        let executor = SoloProductionExecutor(
            workspaceRoot: workspace,
            engineInvoker: { _, _ in CommandResult(engine: .soloAutopilot, ok: true, headline: "") },
            shellRunner: { executable, arguments, directory, timeout in
                await shellLog.record(executable, arguments, directory, timeout)
                try? Data("normalized".utf8).write(to: URL(fileURLWithPath: arguments.last ?? ""))
                return ShellResult(exitCode: 0, stdout: "", stderr: "")
            }
        )
        let note = try await executor.execute(step(.normalizeAudio, "clip.mp3"))
        XCTAssertEqual(note, "normalized → clip-normalized.m4a")
        let call = await shellLog.first()
        XCTAssertEqual(call?.executable, "ffmpeg")
        XCTAssertTrue(call?.arguments.contains("loudnorm=I=-16:TP=-1.5:LRA=11") ?? false)
        let target = workspace.appendingPathComponent("clip-normalized.m4a")
        let partial = call?.arguments.last ?? ""
        XCTAssertEqual(
            URL(fileURLWithPath: partial).deletingLastPathComponent(), workspace)
        XCTAssertTrue(
            URL(fileURLWithPath: partial).lastPathComponent
                .hasPrefix("clip-normalized.ppx-partial-"),
            "ffmpeg must write a partial artifact, got \(partial)")
        XCTAssertEqual(
            URL(fileURLWithPath: partial).pathExtension, "m4a",
            "the partial keeps the final extension at the end for format sniffing")
        let arguments = call?.arguments ?? []
        let formatIndex = try XCTUnwrap(arguments.firstIndex(of: "-f"))
        XCTAssertEqual(arguments[formatIndex + 1], "ipod",
            "the muxer is explicit so ffmpeg never has to sniff the partial name")
        XCTAssertEqual(formatIndex + 2, arguments.count - 1,
            "the format flags belong to the final partial output path")
        XCTAssertEqual(call?.directory, workspace)
        XCTAssertEqual(call?.timeout, 300)
        XCTAssertEqual(
            try String(contentsOf: target, encoding: .utf8), "normalized",
            "the partial is moved onto the final name only after a clean exit")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: partial),
            "the partial must be moved, not copied")
    }

    func testMissingFfmpegRefusesAsToolMissing() async throws {
        let workspace = try makeWorkspace()
        try Data().write(to: workspace.appendingPathComponent("clip.mp3"))
        let executor = makeExecutor(
            workspace: workspace,
            shellResult: ShellResult(exitCode: 127, stdout: "", stderr: "ffmpeg: command not found"),
            engineLog: EngineLog(),
            shellLog: ShellLog()
        )
        await expectRefusal(.toolMissing("ffmpeg"), step(.normalizeAudio, "clip.mp3"), executor)
    }

    func testFfmpegFailureSurfacesTheOutput() async throws {
        let workspace = try makeWorkspace()
        try Data().write(to: workspace.appendingPathComponent("clip.mp3"))
        let executor = makeExecutor(
            workspace: workspace,
            shellResult: ShellResult(exitCode: 1, stdout: "", stderr: "invalid data found"),
            engineLog: EngineLog(),
            shellLog: ShellLog()
        )
        await expectRefusal(.toolFailed("invalid data found"), step(.normalizeAudio, "clip.mp3"), executor)
    }

    func testFailedToolLeavesNoPartialArtifact() async throws {
        let workspace = try makeWorkspace()
        try Data().write(to: workspace.appendingPathComponent("clip.mp3"))
        let executor = SoloProductionExecutor(
            workspaceRoot: workspace,
            engineInvoker: { _, _ in CommandResult(engine: .soloAutopilot, ok: true, headline: "") },
            shellRunner: { _, arguments, _, _ in
                try? Data("partial".utf8).write(to: URL(fileURLWithPath: arguments.last ?? ""))
                return ShellResult(exitCode: 1, stdout: "", stderr: "invalid data found")
            }
        )
        await expectRefusal(.toolFailed("invalid data found"), step(.normalizeAudio, "clip.mp3"), executor)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: workspace.path)
            .filter { $0.contains(".ppx-partial-") }
        XCTAssertTrue(leftovers.isEmpty, "a failed tool must not leave a partial artifact: \(leftovers)")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: workspace.appendingPathComponent("clip-normalized.m4a").path),
            "no final-named artifact may appear after a failed tool")
    }

    /// Real ffmpeg loudnorm through the production executor: the fixed partial
    /// naming and explicit muxer must produce a playable normalized m4a.
    func testRealFfmpegLoudnormProducesANormalizedAudioArtifact() async throws {
        let ffmpeg = try XCTUnwrap(Shell.which("ffmpeg"), "ffmpeg is required for the real normalize_audio integration test")
        let ffprobe = try XCTUnwrap(Shell.which("ffprobe"), "ffprobe is required for the real normalize_audio integration test")
        let workspace = try makeWorkspace()
        let source = workspace.appendingPathComponent("clip.wav")
        let generated = await Shell.run(
            ffmpeg,
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1",
                "-ac", "2", "-c:a", "pcm_s16le", source.path
            ],
            timeout: 60
        )
        XCTAssertTrue(generated.succeeded, generated.combinedOutput)
        let executor = SoloProductionExecutor(
            workspaceRoot: workspace,
            engineInvoker: { _, _ in CommandResult(engine: .soloAutopilot, ok: true, headline: "") },
            shellRunner: { executable, arguments, directory, timeout in
                await Shell.run(executable, arguments, at: directory, timeout: timeout)
            }
        )
        let note = try await executor.execute(step(.normalizeAudio, "clip.wav"))
        XCTAssertEqual(note, "normalized → clip-normalized.m4a")
        let output = workspace.appendingPathComponent("clip-normalized.m4a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        let size = try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int ?? 0
        XCTAssertGreaterThan(size, 1_000, "the normalized audio must contain real encoded frames")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: workspace.path)
            .filter { $0.contains(".ppx-partial-") }
        XCTAssertTrue(leftovers.isEmpty, "a clean run leaves no partial behind: \(leftovers)")

        let probe = await Shell.run(
            ffprobe,
            [
                "-v", "error", "-select_streams", "a:0",
                "-show_entries", "stream=codec_name,sample_rate,channels",
                "-of", "default=noprint_wrappers=1:nokey=0",
                output.path
            ],
            timeout: 30
        )
        XCTAssertTrue(probe.succeeded, probe.combinedOutput)
        XCTAssertTrue(probe.stdout.contains("codec_name=aac"), probe.stdout)
        XCTAssertTrue(probe.stdout.contains("sample_rate=48000"), probe.stdout)
        XCTAssertTrue(probe.stdout.contains("channels=2"), probe.stdout)
    }

    func testToolClaimingSuccessWithoutOutputRefuses() async throws {
        let workspace = try makeWorkspace()
        try Data().write(to: workspace.appendingPathComponent("clip.mp3"))
        let executor = makeExecutor(workspace: workspace, engineLog: EngineLog(), shellLog: ShellLog())
        do {
            _ = try await executor.execute(step(.normalizeAudio, "clip.mp3"))
            XCTFail("a tool that wrote nothing must not produce a success")
        } catch {
            guard case let .toolFailed(detail)? = error as? SoloExecutionRefusal else {
                return XCTFail("unexpected \(error)")
            }
            XCTAssertTrue(detail.contains("left no output"), detail)
        }
    }

    func testRecoveryReclaimsStalePartialsAndKeepsRealFiles() async throws {
        let workspace = try makeWorkspace()
        let stale = workspace.appendingPathComponent("old.m4a.ppx-partial-deadbeef")
        try Data("stale".utf8).write(to: stale)
        let keep = workspace.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: keep)
        let executor = makeExecutor(workspace: workspace, engineLog: EngineLog(), shellLog: ShellLog())
        _ = executor.makeStepExecutor()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: stale.path),
            "a partial left by a killed run must be reclaimed at the next run's start")
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
    }

    // MARK: package_clip

    func testPackageClipRunsDitto() async throws {
        let workspace = try makeWorkspace()
        let clip = workspace.appendingPathComponent("clip.mov")
        try Data("frames".utf8).write(to: clip)
        let shellLog = ShellLog()
        let executor = SoloProductionExecutor(
            workspaceRoot: workspace,
            engineInvoker: { _, _ in CommandResult(engine: .soloAutopilot, ok: true, headline: "") },
            shellRunner: { executable, arguments, directory, timeout in
                await shellLog.record(executable, arguments, directory, timeout)
                try? Data("zip".utf8).write(to: URL(fileURLWithPath: arguments.last ?? ""))
                return ShellResult(exitCode: 0, stdout: "", stderr: "")
            }
        )
        let note = try await executor.execute(step(.packageClip, "clip.mov"))
        XCTAssertEqual(note, "packaged → clip.mov.zip")
        let call = await shellLog.first()
        XCTAssertEqual(call?.executable, "ditto")
        XCTAssertEqual(call?.arguments.first, "-c")
        let target = workspace.appendingPathComponent("clip.mov.zip")
        XCTAssertEqual(
            URL(fileURLWithPath: call?.arguments.last ?? "").lastPathComponent
                .hasPrefix("clip.mov.ppx-partial-"),
            true
        )
        XCTAssertEqual(
            URL(fileURLWithPath: call?.arguments.last ?? "").pathExtension, "zip",
            "the archive partial keeps its extension at the end")
        XCTAssertEqual(call?.timeout, 120)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "zip")
    }

    func testPackageClipMissingInputRefuses() async throws {
        let workspace = try makeWorkspace()
        let executor = makeExecutor(workspace: workspace, engineLog: EngineLog(), shellLog: ShellLog())
        await expectRefusal(.resourceMissing("ghost.mov"), step(.packageClip, "ghost.mov"), executor)
    }

    // MARK: Topic

    func testTopicDerivation() {
        XCTAssertEqual(SoloProductionExecutor.topic(from: "media/My Clip.mp4"), "My Clip")
        XCTAssertEqual(SoloProductionExecutor.topic(from: "clip"), "clip")
        XCTAssertEqual(SoloProductionExecutor.topic(from: ""), "clip")
        XCTAssertEqual(SoloProductionExecutor.topic(from: "media/"), "media")
    }
}
