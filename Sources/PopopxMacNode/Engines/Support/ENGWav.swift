//
//  ENGWav.swift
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

// MARK: - Waveform synthesiser

/// Pure-math binaural / isochronic tone generator writing a 16-bit stereo PCM
/// WAV by hand. No audio framework, no asset, no network: the numbers are the
/// product, and the file is 44 lines of header plus interleaved samples.
///
/// Binaural beats are a *perceptual* artefact of two slightly different
/// frequencies, one per ear — the two channels must stay hard-panned, which is
/// why this writes real stereo frames instead of a summed mono track.
public enum ENGWav {
    public struct Params: Sendable {
        public let sampleRateHz: Int
        public let carrierHz: Double
        public let beatHz: Double
        public let seconds: Int
        public let rampSeconds: Double
        public let isochronic: Bool
        public let peakLevel: Double
        public let channels: Int
        public let bitsPerSample: Int

        public init(
            sampleRateHz: Int,
            carrierHz: Double,
            beatHz: Double,
            seconds: Int,
            rampSeconds: Double,
            isochronic: Bool,
            peakLevel: Double = 0.82
        ) {
            self.sampleRateHz = min(max(sampleRateHz, 8_000), 192_000)
            self.carrierHz = min(max(carrierHz, 60), 1_200)
            self.beatHz = min(max(beatHz, 0.5), 40)
            self.seconds = min(max(seconds, 10), 7_200)
            self.rampSeconds = min(max(rampSeconds, 0.5), Double(self.seconds) / 4)
            self.isochronic = isochronic
            self.peakLevel = min(max(peakLevel, 0.05), 0.95)
            self.channels = 2
            self.bitsPerSample = 16
        }
    }

    /// Raised-cosine (Hann-shaped) fade in and out. A linear ramp leaves an
    /// audible kink in the amplitude derivative at the seam.
    /// Conventional brainwave band label for a beat frequency, so the console can
    /// say "delta" instead of "2.5 Hz". The bands are folklore-adjacent; the
    /// arithmetic is what this node guarantees.
    public static func bandName(beat: Double) -> String {
        switch beat {
        case ..<4: return "delta"
        case ..<8: return "theta"
        case ..<12: return "alpha"
        case ..<30: return "beta"
        default: return "gamma"
        }
    }

    public static func envelope(t: Double, ramp: Double, total: Double) -> Double {
        guard ramp > 0 else { return 1 }
        if t < ramp { return 0.5 * (1 - cos(.pi * t / ramp)) }
        if t > total - ramp { return 0.5 * (1 + cos(.pi * (t - (total - ramp)) / ramp)) }
        return 1
    }

    /// One block of interleaved 16-bit little-endian samples. Generated in
    /// blocks rather than all at once: the brief caps a tone at two hours, and
    /// 48 kHz × 2 ch × 2 h is 1.38 GB of RAM if the whole file is built in one
    /// buffer — exactly the kind of allocation the render gate exists to stop.
    public static func block(
        from firstFrame: Int,
        frames: Int,
        _ parameters: Params
    ) -> Data {
        let count = max(0, frames)
        var output = Data(count: count * 4)
        guard count > 0 else { return output }
        let twoPi = 2.0 * Double.pi
        let gateRate = parameters.isochronic ? parameters.beatHz : 0
        output.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: Int16.self).baseAddress else { return }
            for offset in 0..<count {
                let index = firstFrame + offset
                let time = Double(index) / Double(parameters.sampleRateHz)
                let fade = envelope(t: time, ramp: parameters.rampSeconds, total: Double(parameters.seconds))
                let gate = parameters.isochronic
                    ? 0.5 * (1 + cos(twoPi * gateRate * time))
                    : 1.0
                let rightFrequency = parameters.isochronic
                    ? parameters.carrierHz
                    : parameters.carrierHz + parameters.beatHz
                base[offset * 2] = clampInt16(sin(twoPi * parameters.carrierHz * time) * fade * gate * parameters.peakLevel)
                base[offset * 2 + 1] = clampInt16(sin(twoPi * rightFrequency * time) * fade * gate * parameters.peakLevel)
            }
        }
        return output
    }

    /// Streams a complete WAV to `url`, yielding between blocks so a two-hour
    /// tone does not monopolise a cooperative thread. Returns the byte count.
    public static func write(
        to url: URL,
        parameters: Params,
        blockSeconds: Int = 2
    ) async throws -> Int64 {
        let totalFrames = parameters.sampleRateHz * parameters.seconds
        let header = header(forFrames: totalFrames, parameters: parameters)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(0))
        try handle.write(contentsOf: header)
        var written = Int64(header.count)
        var frame = 0
        let blockFrames = max(parameters.sampleRateHz, 1) * max(1, blockSeconds)
        while frame < totalFrames {
            let frames = min(blockFrames, totalFrames - frame)
            try handle.write(contentsOf: block(from: frame, frames: frames, parameters))
            written += Int64(frames * 4)
            frame += frames
            await Task.yield()
        }
        try handle.synchronize()
        return written
    }

    public static func header(forFrames frames: Int, parameters: Params) -> Data {
        let pcmBytes = frames * parameters.channels * parameters.bitsPerSample / 8
        return wrap(pcm: Data(), sampleRateHz: parameters.sampleRateHz, channels: parameters.channels,
                    bitsPerSample: parameters.bitsPerSample, pcmByteCount: pcmBytes)
    }

    public static func clampInt16(_ value: Double) -> Int16 {
        let scaled = value * 32_767
        guard scaled.isFinite else { return 0 }
        return Int16(max(-32_768, min(32_767, scaled.rounded())))
    }

    /// RIFF/WAVE container for integer PCM, little-endian. The `data` chunk size
    /// is passed in because `write` knows the length before it generates audio.
    public static func wrap(
        pcm: Data,
        sampleRateHz: Int,
        channels: Int,
        bitsPerSample: Int,
        pcmByteCount: Int? = nil
    ) -> Data {
        let payload = pcmByteCount ?? pcm.count
        let byteRate = sampleRateHz * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8
        var data = Data()
        func ascii(_ text: String) -> Data { Data(text.utf8) }
        func u32(_ value: Int) -> Data {
            var little = UInt32(truncatingIfNeeded: value).littleEndian
            return Data(bytes: &little, count: 4)
        }
        func u16(_ value: Int) -> Data {
            var little = UInt16(truncatingIfNeeded: value).littleEndian
            return Data(bytes: &little, count: 2)
        }
        data.append(ascii("RIFF"))
        data.append(u32(36 + payload))
        data.append(ascii("WAVE"))
        data.append(ascii("fmt "))
        data.append(u32(16))
        data.append(u16(1))
        data.append(u16(channels))
        data.append(u32(sampleRateHz))
        data.append(u32(byteRate))
        data.append(u16(blockAlign))
        data.append(u16(bitsPerSample))
        data.append(ascii("data"))
        data.append(u32(payload))
        data.append(pcm)
        return data
    }
}
