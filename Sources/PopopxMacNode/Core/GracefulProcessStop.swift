//
//  GracefulProcessStop.swift
//  PopopxMacNode — the daemon's shutdown contract, extracted so it can be
//  exercised without the real SMP binary: SIGTERM, a bounded grace period for
//  the runtime to flush its own state, then exactly one SIGKILL.
//

import Foundation
import Darwin

enum GracefulProcessStop {
    static let defaultGraceSeconds = 5.0

    /// Sends SIGTERM, waits up to `graceSeconds` for the process to exit, and
    /// escalates to SIGKILL once. Returns `true` when the grace period expired
    /// and SIGKILL was needed — the caller reports that honestly.
    @discardableResult
    static func terminate(_ process: Process, graceSeconds: Double = defaultGraceSeconds) async -> Bool {
        guard process.isRunning else { return false }
        process.terminate()
        let deadline = Date().addingTimeInterval(max(0, graceSeconds))
        while process.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard process.isRunning else { return false }
        kill(process.processIdentifier, SIGKILL)
        // Observe the exit before returning so a caller's teardown cannot race
        // a still-live child; SIGKILL is immediate, this is short by design.
        let killDeadline = Date().addingTimeInterval(2)
        while process.isRunning, Date() < killDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }
}
