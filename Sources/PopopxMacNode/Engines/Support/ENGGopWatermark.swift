//
//  ENGGopWatermark.swift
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

// MARK: - Gop watermark maths

/// Pure math for the A/B GOP-slice blind watermark: bit expansion, the
/// anti-collusion distance table, cut planning and the blind decoder.
///
/// Why this shape is defensible rather than hand-waved
/// ---------------------------------------------------
/// Each payload bit selects one of two *deterministic* GOP alignments for its
/// segment: bit 0 opens the segment at the first keyframe at/after the window
/// edge, bit 1 opens it at the first keyframe at/after the edge plus half the
/// median GOP length. Both are pure stream copies, so no pixel is re-encoded.
///
/// With `payloadBits = 16` and one slot per bit the codebook is the whole
/// 16-bit hyper-cube, whose minimum pairwise Hamming distance is **1**. That
/// means one flipped slot silently decodes to a *different valid* queue id.
/// Setting `WarroomConfig.segmentsPerVideo` above `payloadBits` makes every bit
/// occupy `repeats = slots / payloadBits` slots: the minimum distance becomes
/// `repeats`, majority decoding corrects `repeats/2` flips per bit, and the
/// surplus slots carry a checksum word so tampering and tail-truncation are
/// detected instead of silently mistraced. That lever is free — the media cost
/// is unchanged — which is the honest answer to 抗合谋 rather than a claim of
/// unbreakability.
///
/// Known loss modes, disclosed in the result body rather than hidden:
/// * any transcode by the leaker destroys the pattern entirely (the watermark
///   lives in the GOP *schedule*, not in the pixels);
/// * cropping the first or last second drops the outermost slots;
/// * a source whose GOP is longer than the window cannot encode a late boundary,
///   which the planner records as a hole and the decoder reports as reduced
///   confidence.
public enum ENGGopWatermark {
    public struct Plan: Sendable {
        public let queue: String
        public let queueID: Int
        public let payloadBits: Int
        public let slots: Int
        public let repeats: Int
        public let slotBits: [Bool]
        public let boundaries: [Double]
        public let holes: [Int]
        public let medianGap: Double
        public let duration: Double

        /// Slots that actually carry the payload (as opposed to the checksum).
        public var payloadSlotCount: Int { payloadBits * repeats }
    }

    public struct Decode: Sendable {
        public let slotBits: [Bool]
        public let resolved: [Bool]
        public let margins: [Double]
        public let medianGap: Double
        public let duration: Double
    }

    /// MSB-first expansion, so a trimmed file loses its *least* significant bits
    /// and the recovered prefix still narrows the suspect set.
    public static func bits(from id: Int, payloadBits: Int) -> [Bool] {
        let width = min(max(payloadBits, 8), 32)
        let mask = UInt64(bitPattern: Int64(-1)) >> (64 - width)
        let value = UInt64(truncatingIfNeeded: max(0, id)) & mask
        return (0..<width).map { shift in
            ((value >> UInt64(width - 1 - shift)) & 1) == 1
        }
    }

    public static func id(from bits: [Bool]) -> Int {
        var value = 0
        for bit in bits { value = (value << 1) | (bit ? 1 : 0) }
        return value
    }

    /// Cheap integrity word for the surplus slots: the queue id hashed and
    /// truncated. Not a MAC — nobody but the node knows which id was embedded,
    /// and the check only has to distinguish "pattern intact" from "pattern
    /// damaged".
    public static func checksum(for id: Int, payloadBits: Int) -> Int {
        let width = min(max(payloadBits, 8), 32)
        let digest = Digest.sha256Bytes(Data("ppx-warroom-\(id)".utf8))
        var accumulator = 0
        for byte in digest.prefix(4) { accumulator = (accumulator << 8) | Int(byte) }
        let mask = (1 << width) - 1
        return accumulator & mask
    }

    public static func repeats(slots: Int, payloadBits: Int) -> Int {
        max(1, slots / max(1, payloadBits))
    }

    /// Minimum pairwise Hamming distance of the codebook actually in use.
    public static func minimumDistance(payloadBits: Int, repeats: Int) -> Int {
        min(payloadBits, repeats) * 1 + (repeats > 1 ? repeats - 1 : 0)
    }

    public static func hamming(_ a: [Bool], _ b: [Bool]) -> Int {
        zip(a, b).reduce(0) { total, pair in total + (pair.0 == pair.1 ? 0 : 1) }
    }

    public static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }

    public static func differences(_ values: [Double]) -> [Double] {
        guard values.count > 1 else { return [] }
        return (1..<values.count).map { values[$0] - values[$0 - 1] }.filter { $0 > 0.001 }
    }

    /// Chooses the keyframe that opens every slot.
    ///
    /// Returns the ascending boundary list plus the slot indexes that could not
    /// be resolved to a distinct early/late keyframe (`holes`).
    public static func plan(
        queue: String,
        queueID: Int,
        duration: Double,
        keyframes: [Double],
        payloadBits: Int,
        slots requestedSlots: Int
    ) -> Plan {
        let slots = min(max(requestedSlots, 8), 64)
        let width = min(max(payloadBits, 8), 32)
        let repeats = self.repeats(slots: slots, payloadBits: width)
        let payload = bits(from: queueID, payloadBits: width)
        let checksumBits = bits(from: checksum(for: queueID, payloadBits: width), payloadBits: width)

        var slotBits: [Bool] = []
        slotBits.reserveCapacity(slots)
        for slot in 0..<slots {
            if slot < width * repeats {
                slotBits.append(payload[slot / max(1, repeats)])
            } else {
                slotBits.append(checksumBits[(slot - width * repeats) % max(1, width)])
            }
        }

        let gaps = differences(keyframes)
        let medianGap = median(gaps.isEmpty ? [max(0.5, duration / 12)] : gaps)
        let window = duration / Double(max(1, slots))
        var boundaries: [Double] = []
        var holes: [Int] = []
        boundaries.reserveCapacity(slots)

        for slot in 0..<slots {
            let edge = Double(slot) * window
            let early = keyframes.first { $0 >= edge - min(0.25, medianGap * 0.2) }
            let lateTarget = edge + medianGap / 2
            var late = keyframes.first { $0 >= lateTarget }
            if let earlyValue = early, let lateValue = late, abs(lateValue - earlyValue) < medianGap * 0.2 {
                late = keyframes.first { $0 > lateTarget + medianGap * 0.2 }
            }
            let chosen = slotBits[slot] ? (late ?? early) : early
            if let value = chosen {
                let offset = max(0, value - edge)
                if slotBits[slot] && offset < medianGap * 0.4 { holes.append(slot) }
                if !slotBits[slot] && offset > medianGap * 0.8 { holes.append(slot) }
                boundaries.append(min(value, max(0, duration - 0.05)))
            } else {
                holes.append(slot)
                boundaries.append(min(edge, max(0, duration - 0.05)))
            }
        }

        return Plan(
            queue: queue,
            queueID: queueID,
            payloadBits: width,
            slots: slots,
            repeats: repeats,
            slotBits: slotBits,
            boundaries: uniqueAscending(boundaries),
            holes: holes,
            medianGap: medianGap,
            duration: duration
        )
    }

    public static func uniqueAscending(_ values: [Double]) -> [Double] {
        var output: [Double] = []
        for value in values.sorted() where output.isEmpty || value - (output.last ?? 0) > 0.02 {
            output.append(value)
        }
        return output
    }

    /// Blind decode: given only the leaked file's keyframe times, decide for
    /// each window whether the opening GOP sits early (bit 0) or late (bit 1).
    ///
    /// The window grid is reconstructed from the file's own duration — the
    /// embed changes *where* GOPs start but not how long the video is — so the
    /// decoder needs no registry, which is what makes a dragged-in leaked copy
    /// traceable in about a second.
    public static func decode(
        keyframes: [Double],
        duration: Double,
        payloadBits: Int,
        slots requestedSlots: Int
    ) -> Decode {
        let slots = min(max(requestedSlots, 8), 64)
        let window = duration / Double(max(1, slots))
        let gaps = differences(keyframes)
        let medianGap = median(gaps.isEmpty ? [max(0.5, duration / 12)] : gaps)
        let threshold = medianGap * 0.45

        var slotBits: [Bool] = []
        var resolved: [Bool] = []
        var margins: [Double] = []
        slotBits.reserveCapacity(slots)

        for slot in 0..<slots {
            let edge = Double(slot) * window
            guard let opening = keyframes.first(where: { $0 >= edge - max(0.08, window * 0.02) }) else {
                slotBits.append(false)
                resolved.append(false)
                margins.append(0)
                continue
            }
            let offset = max(0, opening - edge)
            let bit = offset >= threshold
            slotBits.append(bit)
            resolved.append(abs(offset - threshold) > medianGap * 0.12)
            margins.append(medianGap > 0 ? offset / medianGap : 0)
        }

        return Decode(slotBits: slotBits, resolved: resolved, margins: margins, medianGap: medianGap, duration: duration)
    }

    /// Majority vote across the redundant copies of one payload bit.
    public static func majority(_ values: [Bool]) -> (bit: Bool, agreement: Double) {
        guard !values.isEmpty else { return (false, 0) }
        let ones = values.filter { $0 }.count
        let winner = ones * 2 >= values.count
        let matching = winner ? ones : values.count - ones
        return (winner, Double(matching) / Double(values.count))
    }

    public static func fingerprint(queue: String, queueID: Int) -> String {
        TextKit.fingerprint("\(queue)|\(queueID)", length: 8)
    }
}
