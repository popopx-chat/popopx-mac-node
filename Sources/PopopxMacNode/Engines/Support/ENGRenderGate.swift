//
//  ENGRenderGate.swift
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

// MARK: - Render scheduler

/// Serial/graded admission control for everything that may allocate a model or
/// an encoder: 并发锁防爆内存.
///
/// Rules, in order:
/// 1. a `heavy` render is admitted only when no other heavy render is resident;
/// 2. `light` work has its own small concurrency allowance so text/OCR jobs keep
///    flowing while a video renders;
/// 3. both weights re-check *projected* free memory (live figure minus the
///    reservations already held) before admission;
/// 4. the waiter queue is strict FIFO, so a queued heavy render is never
///    starved by a stream of light jobs.
///
/// Releases always happen in a `defer` on the calling path, so a throwing or
/// watchdog-killed job cannot leak a reservation and wedge the queue.
public actor ENGRenderGate {
    public enum Weight: String, Codable, Sendable, CaseIterable {
        /// Text, OCR, network, muxing — cheap, several may overlap.
        case light
        /// Video render or encode — one at a time, memory-checked.
        case heavy
    }

    private struct Holder {
        let token: String
        let weight: Weight
        let memoryGB: Int
        let startedAt: Date
    }

    private struct Waiter {
        let token: String
        let weight: Weight
        let memoryGB: Int
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var holders: [String: Holder] = [:]
    private var waiters: [Waiter] = []
    private let maxLightConcurrent: Int
    private let totalMemoryGB: @Sendable () -> Int
    private let freeMemoryGB: @Sendable () -> Int
    private var totalAdmitted = 0
    private var totalRefusedImpossible = 0
    private var peakResidentGB = 0

    public init(
        maxLightConcurrent: Int = 2,
        totalMemoryGB: @escaping @Sendable () -> Int = { ENGSysMemory.totalGB },
        freeMemoryGB: @escaping @Sendable () -> Int = { ENGSysMemory.freeGB() }
    ) {
        self.maxLightConcurrent = max(1, maxLightConcurrent)
        self.totalMemoryGB = totalMemoryGB
        self.freeMemoryGB = freeMemoryGB
    }

    /// Suspends until admitted. `nil` means "this machine can never satisfy the
    /// request" (or the caller asked for more than the node is allowed to hold),
    /// which lets the engine fail fast with an honest message instead of
    /// parking a job in the queue forever.
    public func reserve(weight: ENGRenderGate.Weight, memoryGB: Int) async -> String? {
        let requirement = max(1, memoryGB)
        let token = "slot-\(TextKit.fingerprint(UUID().uuidString, length: 12))"
        if requirement > max(1, totalMemoryGB()) {
            totalRefusedImpossible += 1
            return nil
        }
        if admit(token: token, weight: weight, memoryGB: requirement) != nil {
            return token
        }
        let granted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            waiters.append(Waiter(token: token, weight: weight, memoryGB: requirement, continuation: continuation))
            // An empty holder set means nobody can make room: `pump` wakes the
            // impossible waiter with `false` immediately instead of parking it
            // forever without a release ever arriving.
            pump()
        }
        return granted ? token : nil
    }

    public func release(_ token: String) {
        guard holders.removeValue(forKey: token) != nil else { return }
        pump()
    }

    /// Everything the console and the per-engine metrics report.
    public func state() -> [String: JSONValue] {
        let reserved = holders.values.reduce(0) { $0 + $1.memoryGB }
        return [
            "heavyActive": .bool(holders.values.contains(where: { $0.weight == .heavy })),
            "lightActive": .int(holders.values.filter { $0.weight == .light }.count),
            "maxLightConcurrent": .int(maxLightConcurrent),
            "queued": .int(waiters.count),
            "reservedGB": .int(reserved),
            "freeGB": .int(freeMemoryGB()),
            "totalAdmitted": .int(totalAdmitted),
            "refusedImpossible": .int(totalRefusedImpossible),
            "peakResidentGB": .int(peakResidentGB)
        ]
    }

    // MARK: Admission

    /// Attempts to admit exactly one slot. Returns `nil` when the head of the
    /// queue must keep waiting; a waiter whose requirement exceeds an empty
    /// machine is woken with `false` so the queue cannot deadlock.
    @discardableResult
    private func admit(token: String, weight: ENGRenderGate.Weight, memoryGB: Int) -> String? {
        let heavyActive = holders.values.contains(where: { $0.weight == .heavy })
        let lightActive = holders.values.filter { $0.weight == .light }.count
        if weight == .heavy && heavyActive { return nil }
        if weight == .light && lightActive >= maxLightConcurrent { return nil }

        let reserved = holders.values.reduce(0) { $0 + $1.memoryGB }
        let projectedFree = freeMemoryGB() - reserved
        if projectedFree < memoryGB {
            if holders.isEmpty {
                // Nobody is holding memory and the job still does not fit: the
                // request is impossible here, not merely contended. `pump` turns
                // this into a `false` wake-up so the waiter cannot park forever.
                totalRefusedImpossible += 1
            }
            return nil
        }

        holders[token] = Holder(token: token, weight: weight, memoryGB: memoryGB, startedAt: Date())
        totalAdmitted += 1
        peakResidentGB = max(peakResidentGB, reserved + memoryGB)
        return token
    }

    /// Re-runs admission after a release, strictly from the head of the queue.
    private func pump() {
        while let next = waiters.first {
            if admit(token: next.token, weight: next.weight, memoryGB: next.memoryGB) != nil {
                waiters.removeFirst()
                next.continuation.resume(returning: true)
                continue
            }
            if holders.isEmpty {
                // Impossible requirement — fail the head instead of wedging it.
                waiters.removeFirst()
                next.continuation.resume(returning: false)
                continue
            }
            break
        }
    }
}
