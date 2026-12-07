//
//  ENGHashChain.swift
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

// MARK: - Hash chain

/// The `chrono_ark` key-derivation cost function: `key = SHA256^rounds(seed)`.
///
/// A serial hash chain is chosen because there is no known way to compute the
/// n-th SHA-256 iteration without doing all n-1 before it, so the *minimum*
/// work is fixed. What it is NOT is a secret: `seed` sits in the envelope file
/// because any verifier must be able to redo the chain. Consequently the chain
/// throttles an attacker who is willing to spend CPU, and a determined attacker
/// with a GPU farm can run the same chain hundreds of times in parallel and
/// finish early — the honest framing in the product copy is "buys time, not
/// certainty", and the wall-clock `earliestOpenAt` gate on top of it is policy
/// enforced by this process, not mathematics.
///
/// `rounds` is therefore calibrated from a live throughput measurement of *this*
/// machine and capped, so a one-year lock cannot claim to require a year of
/// work that would take a decade to actually verify. The capped remainder is
/// enforced by the deadline alone and the result card says so.
public enum ENGHashChain {
    public struct Rate: Sendable {
        public let roundsPerSecond: Double
        public let measuredAt: Date
    }

    /// Rounds a single core can hash in the calibration burst. `SHA256.hash`
    /// over a 32-byte digest is the exact loop the unlock performs, so the
    /// measurement transfers directly.
    public static func calibrate(burstSeconds: Double = 0.12) async -> Rate {
        await Task.detached(priority: .userInitiated) { () -> Rate in
            var digest = Data(Digest.sha256Bytes(Data("ppx-ark-calibration".utf8)))
            var rounds = 0
            let started = Date()
            let limit = max(0.02, burstSeconds)
            while Date().timeIntervalSince(started) < limit {
                digest = Data(SHA256.hash(data: digest))
                rounds += 1
            }
            let elapsed = max(0.001, Date().timeIntervalSince(started))
            return Rate(roundsPerSecond: Double(rounds) / elapsed, measuredAt: Date())
        }.value
    }

    /// Runs the chain in one detached task, in slices, so a long unlock can
    /// report progress and cannot wedge the actor that serves the console.
    /// `onSlice` fires between slices from a background thread — callers pass a
    /// closure that only touches Sendable values.
    public static func derive(
        seed: Data,
        rounds: Int,
        sliceRounds: Int = 65_536,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async -> Data {
        await Task.detached(priority: .userInitiated) { () -> Data in
            var digest = seed
            let total = max(1, rounds)
            let slice = max(1_024, sliceRounds)
            var index = 0
            while index < total {
                let upper = min(index + slice, total)
                while index < upper {
                    digest = Data(SHA256.hash(data: digest))
                    index += 1
                }
                onProgress(Double(index) / Double(total))
            }
            return digest
        }.value
    }

    /// `rounds` for a requested delay, clamped so verification stays runnable.
    public static func rounds(seconds: Double, rate: Rate, capSeconds: Double) -> Int {
        let bounded = min(max(60, seconds), max(60, capSeconds))
        return max(100_000, Int(rate.roundsPerSecond * bounded))
    }

    /// Wall time the chain actually represents on the measured machine.
    public static func representedSeconds(rounds: Int, rate: Rate) -> Double {
        Double(rounds) / max(1, rate.roundsPerSecond)
    }
}
