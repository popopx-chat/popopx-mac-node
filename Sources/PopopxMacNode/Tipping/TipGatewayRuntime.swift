//
//  TipGatewayRuntime.swift
//  PopopxMacNode — local container runtime detection (Docker Desktop,
//  OrbStack, Colima) behind an injectable command runner.
//
//  The probe never invokes a shell: each command is an executable plus an
//  argument vector. Reports carry a sanitised version string and a fixed
//  state, never raw stderr or environment contents.
//

import Foundation

public struct TipCommand: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]
    public var timeout: TimeInterval

    public init(executable: String, arguments: [String] = [], environment: [String: String] = [:], timeout: TimeInterval = 30) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.timeout = timeout
    }
}

public struct TipCommandOutcome: Sendable, Equatable {
    public var launched: Bool
    public var exitCode: Int32
    public var standardOutput: String
    public var standardError: String
    public var timedOut: Bool

    public init(launched: Bool, exitCode: Int32, standardOutput: String = "", standardError: String = "", timedOut: Bool = false) {
        self.launched = launched
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.timedOut = timedOut
    }

    public var ok: Bool { launched && !timedOut && exitCode == 0 }

    public static let notLaunched = TipCommandOutcome(launched: false, exitCode: -1)
    public static func success(_ output: String = "") -> TipCommandOutcome {
        TipCommandOutcome(launched: true, exitCode: 0, standardOutput: output)
    }
    public static func failure(_ code: Int32 = 1, output: String = "", error: String = "") -> TipCommandOutcome {
        TipCommandOutcome(launched: true, exitCode: code, standardOutput: output, standardError: error)
    }
}

public protocol TipCommandRunning: Sendable {
    func run(_ command: TipCommand) async -> TipCommandOutcome
}

/// Real runner: resolves the executable from fixed local prefixes and runs it
/// with an explicit environment. Credentials ride only in `command.environment`
/// so they never appear in an argument list or process title.
public struct TipProcessCommandRunner: TipCommandRunning, Sendable {
    public init() {}

    public func run(_ command: TipCommand) async -> TipCommandOutcome {
        guard let executableURL = Self.resolve(command.executable) else {
            return .notLaunched
        }
        let timeout = max(1, command.timeout)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = executableURL
                process.arguments = command.arguments
                var environment = ProcessInfo.processInfo.environment
                for (key, value) in command.environment { environment[key] = value }
                process.environment = environment
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                let exited = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in exited.signal() }
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: .notLaunched)
                    return
                }
                var timedOut = false
                if exited.wait(timeout: .now() + timeout) == .timedOut {
                    timedOut = true
                    process.terminate()
                    _ = exited.wait(timeout: .now() + 2)
                }
                let output = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errorOutput = errPipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: TipCommandOutcome(
                    launched: true,
                    exitCode: process.terminationStatus,
                    standardOutput: String(data: output, encoding: .utf8) ?? "",
                    standardError: String(data: errorOutput, encoding: .utf8) ?? "",
                    timedOut: timedOut
                ))
            }
        }
    }

    static func resolve(_ executable: String) -> URL? {
        let manager = FileManager.default
        if executable.contains("/") {
            return manager.isExecutableFile(atPath: executable) ? URL(fileURLWithPath: executable) : nil
        }
        let home = manager.homeDirectoryForCurrentUser
        let directories = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            home.appendingPathComponent(".orbstack/bin", isDirectory: true).path,
            home.appendingPathComponent(".local/bin", isDirectory: true).path,
            home.appendingPathComponent(".colima/bin", isDirectory: true).path
        ]
        for directory in directories {
            let candidate = directory + "/" + executable
            if manager.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }
}

public enum TipRuntimeKind: String, Codable, Sendable, CaseIterable {
    case dockerDesktop = "docker-desktop"
    case orbStack = "orbstack"
    case colima = "colima"

    public var displayName: String {
        switch self {
        case .dockerDesktop: return "Docker Desktop"
        case .orbStack: return "OrbStack"
        case .colima: return "Colima"
        }
    }
}

public struct TipRuntimeCandidate: Codable, Sendable, Equatable {
    public var kind: TipRuntimeKind
    public var installed: Bool
    public var running: Bool
    public var version: String
    public var detail: String

    public init(kind: TipRuntimeKind, installed: Bool, running: Bool, version: String = "", detail: String = "") {
        self.kind = kind
        self.installed = installed
        self.running = running
        self.version = version
        self.detail = detail
    }
}

public struct TipRuntimeScan: Codable, Sendable, Equatable {
    public var candidates: [TipRuntimeCandidate]
    public var selected: TipRuntimeKind?
    public var scannedAt: Date

    public init(candidates: [TipRuntimeCandidate], selected: TipRuntimeKind?, scannedAt: Date = Date()) {
        self.candidates = candidates
        self.selected = selected
        self.scannedAt = scannedAt
    }

    public var available: Bool { selected != nil }

    public func candidate(for kind: TipRuntimeKind) -> TipRuntimeCandidate? {
        candidates.first { $0.kind == kind }
    }
}

public enum TipSanitize {
    public static func version(_ raw: String) -> String {
        let line = raw.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-+ ")
        let scalars = line.unicodeScalars.filter { allowed.contains($0) }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: { $0 == " " }).joined(separator: " ")
        return String(cleaned.prefix(48))
    }

    public static func contextName(_ raw: String) -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return String(clean.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }.prefix(32))
    }
}

public struct TipRuntimeProbe: Sendable {
    private let runner: any TipCommandRunning

    public init(runner: any TipCommandRunning) {
        self.runner = runner
    }

    public func scan(now: Date = Date()) async -> TipRuntimeScan {
        let dockerVersion = await runner.run(TipCommand(executable: "docker", arguments: ["--version"]))
        let dockerServer = await runner.run(TipCommand(executable: "docker", arguments: ["version", "--format", "{{.Server.Version}}"]))
        let dockerContext = await runner.run(TipCommand(executable: "docker", arguments: ["context", "show"]))
        let orbStatus = await runner.run(TipCommand(executable: "orbctl", arguments: ["status"]))
        let orbVersion = await runner.run(TipCommand(executable: "orbctl", arguments: ["version"]))
        let colimaStatus = await runner.run(TipCommand(executable: "colima", arguments: ["status"]))
        let colimaVersion = await runner.run(TipCommand(executable: "colima", arguments: ["version"]))

        let dockerInstalled = dockerVersion.ok
        let serverVersion = TipSanitize.version(dockerServer.standardOutput)
        let dockerRunning = dockerServer.ok && !serverVersion.isEmpty
        let context = TipSanitize.contextName(dockerContext.standardOutput)

        var orbInstalled = orbStatus.launched || orbVersion.ok
        var orbRunning = orbStatus.ok
        var colimaInstalled = colimaStatus.launched || colimaVersion.ok
        var colimaRunning = colimaStatus.ok

        if dockerRunning && context == "orbstack" {
            orbInstalled = true
            orbRunning = true
        }
        if dockerRunning && context == "colima" {
            colimaInstalled = true
            colimaRunning = true
        }
        var dockerDesktopInstalled = (dockerInstalled && !orbInstalled && !colimaInstalled) || context == "desktop-linux"
        let dockerDesktopRunning = dockerRunning && context != "orbstack" && context != "colima"
            && !orbRunning && !colimaRunning
        if dockerDesktopRunning { dockerDesktopInstalled = true }

        func label(installed: Bool, running: Bool) -> String {
            if running { return "运行中 / running" }
            if installed { return "已安装未运行 / installed, not running" }
            return "未检测到 / not found"
        }

        let dockerVersionText = dockerRunning ? serverVersion : TipSanitize.version(dockerVersion.standardOutput)
        let orbVersionText = TipSanitize.version(orbVersion.standardOutput)
        let colimaVersionText = TipSanitize.version(colimaVersion.standardOutput)

        let candidates = [
            TipRuntimeCandidate(kind: .orbStack, installed: orbInstalled, running: orbRunning,
                                version: orbVersionText, detail: label(installed: orbInstalled, running: orbRunning)),
            TipRuntimeCandidate(kind: .colima, installed: colimaInstalled, running: colimaRunning,
                                version: colimaVersionText, detail: label(installed: colimaInstalled, running: colimaRunning)),
            TipRuntimeCandidate(kind: .dockerDesktop, installed: dockerDesktopInstalled, running: dockerDesktopRunning,
                                version: dockerVersionText, detail: label(installed: dockerDesktopInstalled, running: dockerDesktopRunning))
        ]
        let selected: TipRuntimeKind? = orbRunning ? .orbStack
            : colimaRunning ? .colima
            : dockerDesktopRunning ? .dockerDesktop
            : nil
        return TipRuntimeScan(candidates: candidates, selected: selected, scannedAt: now)
    }
}
