//
//  ENGFFmpeg.swift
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

// MARK: - FFmpeg layer

/// Argument-vector builders for ffmpeg/ffprobe. Nothing here ever assembles a
/// shell string, so a filename off the SMP wire cannot become a command line.
public enum ENGFFmpeg {
    public struct Capability: Sendable {
        public let ffmpeg: String?
        public let ffprobe: String?
        public let versionLine: String
        public let encoders: [String]

        public var isUsable: Bool { ffmpeg != nil && ffprobe != nil }
        public func encoder(_ name: String) -> Bool { encoders.contains { $0 == name } }
        public var hasLibmp3lame: Bool { encoder("libmp3lame") || encoder("aac") }
        public var hasLibx264: Bool { encoder("libx264") }
        public var hasAssBurnIn: Bool { encoder("ass") || encoder("libass") }
    }

    public static func probe() async -> Capability {
        let ffmpeg = Shell.which("ffmpeg")
        let ffprobe = Shell.which("ffprobe")
        var version = ""
        var encoders: [String] = []
        if let ffmpeg {
            let result = await Shell.run(ffmpeg, ["-hide_banner", "-version"], timeout: 10)
            version = result.succeeded ? result.firstLine : ""
            let listing = await Shell.run(ffmpeg, ["-hide_banner", "-encoders"], timeout: 20)
            if listing.succeeded {
                // `-encoders` rows look like ` V. ..... libx264  H.264 …`; the
                // identifier is the third whitespace-separated column.
                encoders = listing.stdout
                    .split(separator: "\n")
                    .compactMap { line -> String? in
                        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                        guard parts.count >= 3 else { return nil }
                        return String(parts[2])
                    }
            }
        }
        return Capability(ffmpeg: ffmpeg, ffprobe: ffprobe, versionLine: version, encoders: encoders)
    }

    public static func outputURL(_ name: String, fileExtension: String, in directory: URL = AppPaths.output) -> URL {
        let safe = TextKit.safeFileName(name, fallback: "artifact")
        return directory.appendingPathComponent("\(safe).\(fileExtension)")
    }

    /// `-show_entries packet=pts_time,flags -of csv=p=0` — the packet table the
    /// watermark extractor reads. Keyframe rows carry a `K` in the flags field.
    /// `parsePacketTable` also tolerates the legacy `packet,` row prefix.
    public static func keyframeTimes(
        ffprobe: String,
        input: URL,
        timeout: TimeInterval = 8
    ) async -> ([Double], String) {
        let arguments = [
            "-v", "error",
            "-select_streams", "v",
            "-show_entries", "packet=pts_time,flags",
            "-of", "csv=p=0",
            input.path
        ]
        let result = await Shell.run(ffprobe, arguments, timeout: timeout)
        guard result.succeeded else { return ([], result.combinedOutput) }
        return (parsePacketTable(result.stdout), "")
    }

    /// Parses `pts_time,flags` rows, keeping only keyframes, in ascending order.
    /// Rows may optionally start with the `packet` section column emitted by
    /// ffprobe's plain `-of csv` (`packet,0.000000,K__`).
    public static func parsePacketTable(_ csv: String) -> [Double] {
        var times: [Double] = []
        times.reserveCapacity(256)
        for rawLine in csv.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let fields = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let hasLeadingPacket = fields.count >= 3 && fields[0] == "packet"
            let timeIndex = hasLeadingPacket ? 1 : 0
            let flagsIndex = hasLeadingPacket ? 2 : 1
            guard fields.count > flagsIndex, fields[flagsIndex].contains("K") else { continue }
            guard let value = Double(fields[timeIndex].replacingOccurrences(of: "N/A", with: "")) else { continue }
            if value.isFinite { times.append(value) }
        }
        return times.sorted()
    }

    public static func duration(ffprobe: String, input: URL, timeout: TimeInterval = 8) async -> Double? {
        let result = await Shell.run(
            ffprobe,
            ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", input.path],
            timeout: timeout
        )
        guard result.succeeded, let value = Double(result.firstLine) else { return nil }
        return value > 0 ? value : nil
    }

    /// Stream-copies `[start, end)` out of a source. `start` must be a keyframe
    /// timestamp, which is exactly what the watermark planner supplies: with
    /// `-c copy` ffmpeg lands on the keyframe at or before the requested seek
    /// point, so asking for a known keyframe time is a pixel-free exact cut.
    public static func copySlice(
        ffmpeg: String,
        input: URL,
        start: Double,
        end: Double,
        output: URL,
        timeout: TimeInterval = 120
    ) async -> ShellResult {
        await Shell.run(
            ffmpeg,
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-ss", String(format: "%.6f", max(0, start)),
                "-to", String(format: "%.6f", max(0, end)),
                "-i", input.path,
                "-map", "0:v", "-map", "0:a?",
                "-c", "copy",
                "-avoid_negative_ts", "make_zero",
                "-fflags", "+genpts",
                "-movflags", "+faststart",
                output.path
            ],
            timeout: timeout
        )
    }

    /// Lossless concat of the slices back into the fingerprinted copy.
    public static func concat(
        ffmpeg: String,
        listFile: URL,
        output: URL,
        timeout: TimeInterval = 180
    ) async -> ShellResult {
        await Shell.run(
            ffmpeg,
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-f", "concat", "-safe", "0", "-i", listFile.path,
                "-map_metadata", "-1",
                "-c", "copy",
                "-movflags", "+faststart",
                output.path
            ],
            timeout: timeout
        )
    }

    /// The brief's de-identification command, verbatim in argv form.
    public static func stripMetadata(
        ffmpeg: String,
        input: URL,
        output: URL,
        timeout: TimeInterval = 180
    ) async -> ShellResult {
        await Shell.run(
            ffmpeg,
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-i", input.path,
                "-map_metadata", "-1",
                "-fflags", "+bitexact",
                "-map", "0:v", "-map", "0:a?",
                "-c", "copy",
                "-movflags", "+faststart",
                output.path
            ],
            timeout: timeout
        )
    }

    /// `-c copy` refuses some containers/codecs (a ProRes MOV with a metadata
    /// atom ffmpeg will not drop, for instance). Falling back to a re-encode is
    /// the only way to guarantee the fingerprint is gone, at the cost of a
    /// generation loss that the result card discloses.
    public static func stripMetadataReencode(
        ffmpeg: String,
        input: URL,
        output: URL,
        sampleRateHz: Int,
        preferX264: Bool,
        timeout: TimeInterval = 600
    ) async -> ShellResult {
        var arguments = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-i", input.path,
            "-map_metadata", "-1",
            "-fflags", "+bitexact",
            "-map", "0:v", "-map", "0:a?",
            "-ar", String(max(8_000, sampleRateHz)),
            "-ac", "2"
        ]
        arguments += preferX264
            ? ["-c:v", "libx264", "-preset", "veryfast", "-crf", "22", "-pix_fmt", "yuv420p"]
            : ["-c:v", "mpeg4", "-q:v", "4"]
        arguments += ["-c:a", "aac", "-b:a", "160k"]
        arguments += ["-movflags", "+faststart", output.path]
        return await Shell.run(ffmpeg, arguments, timeout: timeout)
    }

    /// Loudness-neutral final pass used by the render pipelines; pins the
    /// container audio rate to the plan's `audioSampleRateHz` (48 kHz) and adds
    /// a silent stereo track when there is no narration, so iOS players never
    /// demote the clip to a still image.
    public static func normalise(
        ffmpeg: String,
        input: URL,
        output: URL,
        audioTrack: URL?,
        sampleRateHz: Int,
        width: Int?,
        timeout: TimeInterval = 900
    ) async -> ShellResult {
        var arguments = ["-y", "-hide_banner", "-loglevel", "error"]
        arguments += ["-i", input.path]
        if let audioTrack {
            arguments += ["-i", audioTrack.path, "-map", "0:v", "-map", "1:a"]
        } else {
            arguments += [
                "-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=\(max(8_000, sampleRateHz))",
                "-map", "0:v", "-map", "1:a"
            ]
        }
        arguments += [
            "-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", "192k", "-ar", String(max(8_000, sampleRateHz)), "-ac", "2",
            "-shortest"
        ]
        if let width, width > 0 {
            arguments += ["-vf", "scale='min(\(width),iw)':-2:flags=bicubic"]
        }
        arguments += ["-movflags", "+faststart", output.path]
        return await Shell.run(ffmpeg, arguments, timeout: timeout)
    }

    /// Solid colour plate used as the anchor-clip background. Generated locally,
    /// so a briefing video never needs a studio and never needs a cloud render.
    public static func colorPlate(
        ffmpeg: String,
        output: URL,
        seconds: Double,
        size: String,
        color: String,
        frameRate: Int,
        timeout: TimeInterval = 300
    ) async -> ShellResult {
        await Shell.run(
            ffmpeg,
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-f", "lavfi",
                "-i", "color=c=\(color):s=\(size):r=\(max(12, min(60, frameRate)))",
                "-t", String(format: "%.3f", max(0.5, seconds)),
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "24", "-pix_fmt", "yuv420p",
                output.path
            ],
            timeout: timeout
        )
    }

    /// Burns a caption file. The text travels as a `textfile=` path, never as a
    /// literal inside the filter string: an unescaped `'` or `:` in report or
    /// feed text would otherwise terminate the `text` property and let the
    /// payload append more filters to the graph.
    public static func burnText(
        ffmpeg: String,
        input: URL,
        captionFile: URL,
        output: URL,
        fontPath: String?,
        fontSize: Int,
        sampleRateHz: Int,
        seconds: Double,
        timeout: TimeInterval = 600
    ) async -> ShellResult {
        let fontPart = fontPath.map { ",fontfile=\(escapeFilterPath($0))" } ?? ""
        let filter = "drawtext=textfile=\(escapeFilterPath(captionFile.path))"
            + fontPart
            + ":fontsize=\(max(18, fontSize)):fontcolor=white:box=1:boxcolor=black@0.55"
            + ":boxborderw=18:x=(w-text_w)/2:y=h-text_h-96"
        var arguments = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-i", input.path,
            "-f", "lavfi",
            "-i", "anullsrc=channel_layout=stereo:sample_rate=\(max(8_000, sampleRateHz))",
            "-vf", filter,
            "-map", "0:v", "-map", "1:a",
            "-c:v", "libx264", "-preset", "veryfast", "-crf", "22", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest",
            "-movflags", "+faststart",
            output.path
        ]
        if seconds > 0 {
            arguments.insert(contentsOf: ["-t", String(format: "%.3f", max(0.5, seconds))], at: arguments.count - 1)
        }
        return await Shell.run(ffmpeg, arguments, timeout: timeout)
    }

    /// ASS/SSA burn-in when the build carries libass; better word wrapping than
    /// drawtext for multi-line briefing scripts.
    public static func burnAss(
        ffmpeg: String,
        input: URL,
        assFile: URL,
        output: URL,
        sampleRateHz: Int,
        timeout: TimeInterval = 600
    ) async -> ShellResult {
        let arguments = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-i", input.path,
            "-f", "lavfi",
            "-i", "anullsrc=channel_layout=stereo:sample_rate=\(max(8_000, sampleRateHz))",
            "-vf", "ass=\(escapeFilterPath(assFile.path))",
            "-map", "0:v", "-map", "1:a",
            "-c:v", "libx264", "-preset", "veryfast", "-crf", "22", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest",
            "-movflags", "+faststart",
            output.path
        ]
        return await Shell.run(ffmpeg, arguments, timeout: timeout)
    }

    public static func convert(
        ffmpeg: String,
        input: URL,
        output: URL,
        extraArguments: [String],
        timeout: TimeInterval = 180
    ) async -> ShellResult {
        await Shell.run(
            ffmpeg,
            ["-y", "-hide_banner", "-loglevel", "error", "-i", input.path] + extraArguments + [output.path],
            timeout: timeout
        )
    }

    /// Frame grab for the OCR stage: `interval` seconds between sampled frames.
    /// PNG is deliberate — a lossy JPEG would eat the small glyph strokes a
    /// report table is made of.
    public static func sampleFrames(
        ffmpeg: String,
        input: URL,
        into directory: URL,
        prefix: String,
        maximum: Int,
        intervalSeconds: Double,
        width: Int = 1600,
        timeout: TimeInterval = 120
    ) async -> [URL] {
        let cap = max(1, min(64, maximum))
        let pattern = directory.appendingPathComponent("\(prefix)-%03d.png")
        let result = await Shell.run(
            ffmpeg,
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-i", input.path,
                "-vf", "fps=1/\(String(format: "%.2f", max(0.5, intervalSeconds))),scale=\(width):-2:flags=bicubic",
                "-frames:v", String(cap),
                pattern.path
            ],
            timeout: timeout
        )
        guard result.succeeded else { return [] }
        let files = ((try? ENGFiles.manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? [])
            .filter { $0.pathExtension.lowercased() == "png" && $0.lastPathComponent.hasPrefix(prefix) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return Array(files.prefix(cap))
    }

    /// Escapes a path for a filtergraph property: only `:`, `\` and `%` are
    /// special inside a filter argument.
    public static func escapeFilterPath(_ path: String) -> String {
        var output = ""
        for scalar in path.unicodeScalars {
            if scalar == ":" || scalar == "\\" || scalar == "%" {
                output += "\\\\" + String(scalar)
            } else if CharacterSet.controlCharacters.contains(scalar) {
                output += " "
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    /// Escapes literal text for a filter property. Kept for the title-card path
    /// where a textfile would be overkill; control characters are dropped first
    /// because a newline inside `text=` terminates the filter.
    public static func escapeFilterText(_ raw: String) -> String {
        let flattened = raw
            .split(whereSeparator: { $0.isNewline || $0.isWhitespace })
            .joined(separator: " ")
        var output = ""
        for scalar in String(flattened.prefix(400)).unicodeScalars {
            switch scalar {
            case "\\", "'", ":", ",", "[", "]": output += "\\\\\\" + String(scalar)
            case "%": output += "\\%"
            default:
                if !CharacterSet.controlCharacters.contains(scalar) { output.unicodeScalars.append(scalar) }
            }
        }
        return output
    }

    /// A CJK-capable system font for burn-in, or `nil` to let ffmpeg pick from
    /// fontconfig. macOS ships PingFang; a Latin-only face would silently render
    /// Chinese briefings as tofu.
    public static func captionFont() -> String? {
        let candidates = [
            "/System/Library/Fonts/PingFang.ttc",
            "/System/Library/Fonts/Hiragino Sans GB.ttc",
            "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
            "/System/Library/Fonts/Helvetica.ttc"
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }
}
