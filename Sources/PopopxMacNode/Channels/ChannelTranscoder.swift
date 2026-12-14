//
//  ChannelTranscoder.swift
//  PopopxMacNode — POPOPX Channels: local HLS fMP4 packaging and cover frames.
//
//  No external binary: AVAssetWriter's segment delegate emits the same
//  initialisation + media segment layout an HLS fMP4 packager produces, and
//  AVAssetReader feeds decoded samples. One writer per rendition; each writer
//  owns its own reader, so renditions cannot interleave timestamps.
//

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif

public struct ChannelRenditionPlan: Sendable, Equatable {
    public var id: String
    public var width: Int
    public var height: Int
    public var bandwidth: Int
    public var codecs: String

    public init(id: String, width: Int, height: Int, bandwidth: Int, codecs: String) {
        self.id = id
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.codecs = codecs
    }

    /// Standard adaptive ladder, capped by the source. Each tier is chosen by
    /// height and its width is derived from the source's own aspect ratio, so a
    /// portrait or ultrawide source is never squashed into 16:9. A source below
    /// 480p yields exactly one rendition at its own size — never an upscale.
    public static func ladder(sourceWidth: Int, sourceHeight: Int, hasAudio: Bool) -> [ChannelRenditionPlan] {
        let audio = hasAudio ? ",mp4a.40.2" : ""
        let aspect = sourceHeight > 0 ? Double(sourceWidth) / Double(sourceHeight) : 16.0 / 9.0
        let tiers: [(String, Int, Int)] = [
            ("r1080", 1080, 5_000_000),
            ("r720", 720, 2_800_000),
            ("r480", 480, 1_200_000)
        ]
        var plans: [ChannelRenditionPlan] = []
        for (id, targetHeight, bandwidth) in tiers {
            guard sourceHeight >= targetHeight else { continue }
            let height = targetHeight - targetHeight % 2
            var width = Int((Double(height) * aspect).rounded())
            width = min(width, sourceWidth - sourceWidth % 2)
            width -= width % 2
            guard width >= 16, height >= 16 else { continue }
            let codecs = (id == "r1080" ? "avc1.64001f" : "avc1.4d401f") + audio
            plans.append(ChannelRenditionPlan(id: id, width: width, height: height,
                                              bandwidth: bandwidth, codecs: codecs))
        }
        if plans.isEmpty {
            // One rendition at the source's own even dimensions.
            let width = max(2, sourceWidth - sourceWidth % 2)
            let height = max(2, sourceHeight - sourceHeight % 2)
            let bandwidth = max(200_000, min(5_000_000, width * height * 4))
            plans = [ChannelRenditionPlan(id: "r\(height)p", width: width, height: height,
                                          bandwidth: bandwidth,
                                          codecs: "avc1.4d401f" + audio)]
        }
        return plans
    }
}

public struct ChannelTranscodedSegment: Sendable, Equatable {
    public var name: String
    public var url: URL
    public var durationMs: Int
}

public struct ChannelTranscodedRendition: Sendable, Equatable {
    public var plan: ChannelRenditionPlan
    public var initURL: URL
    public var playlistURL: URL
    public var segments: [ChannelTranscodedSegment]
}

public struct ChannelTranscodeOutput: Sendable, Equatable {
    public var durationMs: Int
    public var renditions: [ChannelTranscodedRendition]
    public var hasAudio: Bool
}

public enum ChannelMediaError: Error, Sendable, Equatable, NodeStructuredError, CustomStringConvertible {
    case unreadable(String)
    case refused(String)
    case writer(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unreadable: return .userInput
        case .refused: return .securityViolation
        case .writer: return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case let .unreadable(detail): return "channel media: unreadable: \(detail)"
        case let .refused(detail): return "channel media: refused: \(detail)"
        case let .writer(detail): return "channel media: writer failed: \(detail)"
        }
    }
}

public actor ChannelTranscoder {
    public static let maximumSourceSeconds: Double = 4 * 60 * 60
    private let segmentSeconds: Double

    public init(segmentSeconds: Double = 4) {
        self.segmentSeconds = min(max(segmentSeconds, 1), 10)
    }

    public func probe(sourceURL: URL) async throws -> (durationMs: Int, width: Int, height: Int, hasAudio: Bool) {
        let asset = AVURLAsset(url: sourceURL)
        let duration: CMTime
        do {
            duration = try await asset.load(.duration)
        } catch {
            throw ChannelMediaError.unreadable("the source has no readable duration")
        }
        let seconds = duration.seconds
        guard seconds.isFinite, seconds > 0, seconds <= Self.maximumSourceSeconds else {
            throw ChannelMediaError.unreadable("the source duration is outside 0–4h")
        }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ChannelMediaError.unreadable("the source has no video track")
        }
        let size = try await Self.displaySize(of: track)
        let audio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
        return (Int((seconds * 1000).rounded()), Int(size.width), Int(size.height), audio)
    }

    /// Packages one source into `<directory>/<rendition>/…` (plaintext). The
    /// caller encrypts the segment files afterwards; playlists reference names,
    /// so they stay valid after encryption.
    public func transcode(
        sourceURL: URL,
        into directory: URL,
        renditionOverride: ChannelRenditionPlan? = nil
    ) async throws -> ChannelTranscodeOutput {
        let asset = AVURLAsset(url: sourceURL)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0, seconds <= Self.maximumSourceSeconds else {
            throw ChannelMediaError.unreadable("the source duration is outside 0–4h")
        }
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ChannelMediaError.unreadable("the source has no video track")
        }
        let sourceSize = try await Self.displaySize(of: videoTrack)
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let plans = renditionOverride.map { [$0] }
            ?? ChannelRenditionPlan.ladder(
                sourceWidth: Int(sourceSize.width), sourceHeight: Int(sourceSize.height),
                hasAudio: audioTrack != nil
            )
        var outputs: [ChannelTranscodedRendition] = []
        for plan in plans {
            let renditionDirectory = directory.appendingPathComponent(plan.id, isDirectory: true)
            try FileManager.default.createDirectory(
                at: renditionDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let output = try await transcodeRendition(
                asset: asset, videoTrack: videoTrack, audioTrack: audioTrack,
                plan: plan, directory: renditionDirectory
            )
            outputs.append(output)
        }
        return ChannelTranscodeOutput(
            durationMs: Int((seconds * 1000).rounded()),
            renditions: outputs, hasAudio: audioTrack != nil
        )
    }

    private func transcodeRendition(
        asset: AVURLAsset,
        videoTrack: AVAssetTrack,
        audioTrack: AVAssetTrack?,
        plan: ChannelRenditionPlan,
        directory: URL
    ) async throws -> ChannelTranscodedRendition {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw ChannelMediaError.unreadable("AVAssetReader could not open the source")
        }
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw ChannelMediaError.unreadable("the video track cannot be decoded")
        }
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderTrackOutput?
        if let audioTrack {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM
            ])
            if reader.canAdd(output) {
                reader.add(output)
                audioOutput = output
            }
        }

        let writer = AVAssetWriter(contentType: UTType.mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: segmentSeconds, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero

        let collector = ChannelSegmentCollector(directory: directory)
        writer.delegate = collector

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: plan.width,
            AVVideoHeightKey: plan.height
        ])
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw ChannelMediaError.writer("the H.264 video input was refused")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ])
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard writer.startWriting() else {
            throw ChannelMediaError.writer("the writer refused to start: \(writer.error?.localizedDescription ?? "unknown")")
        }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            writer.cancelWriting()
            throw ChannelMediaError.unreadable("the reader refused to start")
        }

        while reader.status == .reading {
            let appendedVideo = append(from: videoOutput, to: videoInput)
            let appendedAudio = audioInput.map { append(from: audioOutput!, to: $0) } ?? true
            if !appendedVideo && !appendedAudio && !videoInput.isReadyForMoreMediaData && !(audioInput?.isReadyForMoreMediaData ?? true) {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            if reader.status != .reading { break }
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()

        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw ChannelMediaError.unreadable("reading the source failed")
        }
        guard writer.status == .completed else {
            throw ChannelMediaError.writer("writing the rendition failed: \(writer.error?.localizedDescription ?? "unknown")")
        }
        let collected = collector.finish()
        guard !collected.initData.isEmpty, collected.segments > 0 else {
            throw ChannelMediaError.writer("the writer produced no HLS segments")
        }
        let durations = collected.durationsMs
        let maximum = durations.max() ?? Int(segmentSeconds * 1000)
        var playlist = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-TARGETDURATION:\(max(1, (maximum + 999) / 1000))
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-MAP:URI="init.mp4"

        """
        for (index, duration) in durations.enumerated() {
            playlist += String(format: "#EXTINF:%.3f,\nseg_%05d.m4s\n", Double(duration) / 1000, index)
        }
        playlist += "#EXT-X-ENDLIST\n"
        let playlistURL = directory.appendingPathComponent("media.m3u8")
        try Data(playlist.utf8).write(to: playlistURL, options: [.atomic])

        let initURL = directory.appendingPathComponent("init.mp4")
        let segments = durations.enumerated().map { index, duration in
            ChannelTranscodedSegment(
                name: String(format: "seg_%05d.m4s", index),
                url: directory.appendingPathComponent(String(format: "seg_%05d.m4s", index)),
                durationMs: duration
            )
        }
        return ChannelTranscodedRendition(
            plan: plan, initURL: initURL, playlistURL: playlistURL, segments: segments
        )
    }

    private func append(from output: AVAssetReaderTrackOutput,
                        to input: AVAssetWriterInput) -> Bool {
        guard input.isReadyForMoreMediaData else { return false }
        guard let sample = output.copyNextSampleBuffer() else { return false }
        return input.append(sample)
    }

    static func displaySize(of track: AVAssetTrack) async throws -> CGSize {
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let transformed = size.applying(transform)
        return CGSize(width: abs(transformed.width), height: abs(transformed.height))
    }

    // MARK: Cover

    public static func coverJPEG(sourceURL: URL, maximumDimension: CGFloat = 640) async throws -> Data? {
        #if canImport(AppKit)
        let asset = AVURLAsset(url: sourceURL)
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumDimension, height: maximumDimension)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let time = CMTime(seconds: max(0, min(seconds * 0.1, 5)), preferredTimescale: 600)
        guard let image = try? await generator.image(at: time).image else { return nil }
        let representation = NSBitmapImageRep(cgImage: image)
        for quality in [0.8, 0.55, 0.35] {
            if let data = representation.representation(
                using: .jpeg, properties: [.compressionFactor: quality]
            ), data.count <= ChannelLimits.maximumCoverBytes {
                return data
            }
        }
        return nil
        #else
        return nil
        #endif
    }
}

/// Receives segment callbacks and writes them immediately, so a long video
/// never accumulates in memory. `finish()` is called only after the writer's
/// completion handler has run; the serial internal queue makes that safe.
final class ChannelSegmentCollector: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let directory: URL
    private let queue = DispatchQueue(label: "popopx.channel.segments")
    private var segmentCount = 0
    private var durations: [Int] = []
    private var initBytes = 0
    private var failure: String?

    init(directory: URL) {
        self.directory = directory
        super.init()
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data,
                     segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        queue.sync {
            switch segmentType {
            case .initialization:
                let url = directory.appendingPathComponent("init.mp4")
                do {
                    try segmentData.write(to: url, options: [.atomic])
                    initBytes = segmentData.count
                } catch {
                    failure = "could not write the init segment"
                }
            case .separable:
                let name = String(format: "seg_%05d.m4s", segmentCount)
                let url = directory.appendingPathComponent(name)
                do {
                    try segmentData.write(to: url, options: [.atomic])
                } catch {
                    failure = "could not write a media segment"
                    return
                }
                let duration: Double
                if let report = segmentReport,
                   let video = report.trackReports.first(where: { $0.mediaType == .video }) {
                    duration = video.duration.seconds
                } else {
                    duration = 0
                }
                durations.append(Int((max(duration, 0.001) * 1000).rounded()))
                segmentCount += 1
            default:
                break
            }
        }
    }

    func finish() -> (initData: Data, segments: Int, durationsMs: [Int]) {
        queue.sync {
            let initData = failure == nil && initBytes > 0
                ? (try? Data(contentsOf: directory.appendingPathComponent("init.mp4"))) ?? Data()
                : Data()
            return (initData, segmentCount, durations)
        }
    }
}

/// Decode-based verification for a transcode Proof-of-Compute. H.264 output is
/// not byte-deterministic across machines, so the check is what a player would
/// experience: the bytes must be a playable MP4 whose video track matches the
/// promised resolution and whose duration is within tolerance.
public enum ChannelMediaVerifier {
    public static func renditionProblem(
        data: Data,
        spec: ChannelRenditionSpec,
        expectedDurationMs: Int,
        workspace: URL
    ) async -> String? {
        guard data.count <= ChannelLimits.maximumTaskOutputBytes, !data.isEmpty else {
            return "the rendition is empty or exceeds the task output cap"
        }
        let directory = workspace.appendingPathComponent("verify-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return "the verification workspace is unavailable"
        }
        let url = directory.appendingPathComponent("proof.mp4")
        do {
            try data.write(to: url, options: [.atomic])
        } catch {
            return "the rendition could not be staged"
        }
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        let duration: CMTime
        do {
            tracks = try await asset.loadTracks(withMediaType: .video)
            duration = try await asset.load(.duration)
        } catch {
            return "the rendition is not a readable MP4"
        }
        guard let track = tracks.first else { return "the rendition has no video track" }
        if let format = try? await track.load(.formatDescriptions).first {
            let subtype = CMFormatDescriptionGetMediaSubType(format)
            if subtype != kCMVideoCodecType_H264 {
                return "the rendition video codec is not H.264"
            }
        }
        let size = (try? await ChannelTranscoder.displaySize(of: track)) ?? .zero
        guard Int(size.width) == spec.width, Int(size.height) == spec.height else {
            return "the rendition is \(Int(size.width))×\(Int(size.height)), not \(spec.width)×\(spec.height)"
        }
        let seconds = duration.seconds
        guard seconds.isFinite, seconds > 0 else { return "the rendition has no duration" }
        let expected = Double(expectedDurationMs) / 1000
        guard abs(seconds - expected) <= max(0.2 * expected, 1.0) else {
            return "the rendition duration is not within 20% of the video"
        }
        return nil
    }
}
