//
//  TipDependencyInstaller.swift
//  PopopxMacNode — silent, zero-choice preparation of the local secure payment
//  environment. The user only clicks one button: this pipeline detects a ready
//  runtime, silently installs Homebrew and the lightweight OrbStack runtime
//  when missing, launches it in the background and waits until it answers.
//
//  Raw installer output is never surfaced; failures become fixed, plain
//  commercial messages. All commands run through the injectable runner with
//  fixed executable paths and argument vectors (no shell interpolation of
//  user input).
//

import Foundation

public struct TipDependencyInstaller: Sendable {
    public static let homebrewInstallScript =
        "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

    private let runner: any TipCommandRunning
    private let readinessAttempts: Int
    private let readinessDelayNanoseconds: UInt64

    public init(runner: any TipCommandRunning,
                readinessAttempts: Int = 30,
                readinessDelayNanoseconds: UInt64 = 2_000_000_000) {
        self.runner = runner
        self.readinessAttempts = max(1, readinessAttempts)
        self.readinessDelayNanoseconds = readinessDelayNanoseconds
    }

    /// Installing on a machine that has neither a ready runtime nor OrbStack
    /// triggers the macOS administrator authorization dialog.
    public static func requiresAdminAuthorization(scan: TipRuntimeScan) -> Bool {
        scan.selected == nil && !(scan.candidate(for: .orbStack)?.installed ?? false)
    }

    public func prepare() async throws -> TipRuntimeKind {
        let probe = TipRuntimeProbe(runner: runner)
        let initial = await probe.scan()
        if let selected = initial.selected { return selected }

        let orbInstalled = initial.candidate(for: .orbStack)?.installed ?? false
        if !orbInstalled {
            try await installHomebrewIfNeeded()
            try await installOrbStack()
        }
        await launchOrbStack()
        if let ready = await waitForRuntime(probe: probe) { return ready }
        throw TipGatewayFailure.unavailable(
            "安全收款环境暂时未能就绪，请稍后重试 / the secure payment environment is not ready yet. Please try again.")
    }

    private func installHomebrewIfNeeded() async throws {
        let existing = await runner.run(TipCommand(executable: "brew", arguments: ["--version"], timeout: 30))
        if existing.ok { return }
        let install = await runner.run(TipCommand(
            executable: "/bin/bash",
            arguments: ["-c", Self.homebrewInstallScript],
            environment: [
                "NONINTERACTIVE": "1",
                "CI": "1",
                "HOMEBREW_NO_AUTO_UPDATE": "1",
                "HOMEBREW_NO_ANALYTICS": "1"
            ],
            timeout: 1800
        ))
        guard install.ok else {
            throw TipGatewayFailure.unavailable(
                "安全收款环境暂时未能安装，请检查网络后重试 / the secure payment environment could not be installed. Please check your connection and try again.")
        }
        let verified = await runner.run(TipCommand(executable: "brew", arguments: ["--version"], timeout: 30))
        guard verified.ok else {
            throw TipGatewayFailure.unavailable(
                "安全收款环境暂时未能安装，请检查网络后重试 / the secure payment environment could not be installed. Please check your connection and try again.")
        }
    }

    private func installOrbStack() async throws {
        let install = await runner.run(TipCommand(
            executable: "brew",
            arguments: ["install", "--cask", "orbstack"],
            environment: [
                "HOMEBREW_NO_AUTO_UPDATE": "1",
                "HOMEBREW_NO_ANALYTICS": "1",
                "HOMEBREW_NO_INSTALL_CLEANUP": "1",
                "NONINTERACTIVE": "1"
            ],
            timeout: 1200
        ))
        guard install.ok else {
            throw TipGatewayFailure.unavailable(
                "安全收款环境暂时未能安装，请检查网络后重试 / the secure payment environment could not be installed. Please check your connection and try again.")
        }
    }

    private func launchOrbStack() async {
        _ = await runner.run(TipCommand(executable: "/usr/bin/open", arguments: ["-g", "-a", "OrbStack"], timeout: 60))
        _ = await runner.run(TipCommand(executable: "orbctl", arguments: ["start"], timeout: 180))
    }

    private func waitForRuntime(probe: TipRuntimeProbe) async -> TipRuntimeKind? {
        for attempt in 0..<readinessAttempts {
            let scan = await probe.scan()
            if let selected = scan.selected { return selected }
            if attempt + 1 < readinessAttempts, readinessDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: readinessDelayNanoseconds)
            }
        }
        return nil
    }
}
