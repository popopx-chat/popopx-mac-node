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
    /// Output frame rate; drives the 2-second GOP frame count and the
    /// composition cadence (30 for the standard tier, 30/60 for HD).
    public var frameRate: Int

    public init(id: String, width: Int, height: Int, bandwidth: Int, codecs: String,
                frameRate: Int = 30) {
        self.id = id
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.codecs = codecs
        self.frameRate = frameRate
    }

    /// Dual-tier adaptive ladder for mobile playback. A source with a long
    /// edge above 1280 px yields two renditions — standard data-saver (long
    /// edge ≤ 1280 px, ≤ 1.8 Mbps, 30 fps) and HD adaptive (long edge ≤ 1920 px,
    /// ≤ 4.5 Mbps, 30/60 fps) — with the source aspect preserved and never
    /// upscaled. Anything at or below the standard cap yields one rendition at
    /// the source's own even dimensions. Every tier declares `avc1.640029`
    /// (H.264 High@4.1) plus `mp4a.40.2` when audio is present.
    public static func ladder(
        sourceWidth: Int, sourceHeight: Int, hasAudio: Bool,
        sourceFrameRate: Double = 30
    ) -> [ChannelRenditionPlan] {
        let audio = hasAudio ? ",\(ChannelMobileEncode.audioCodecString)" : ""
        let codecs = ChannelMobileEncode.h264CodecString + audio
        let width = max(2, sourceWidth)
        let height = max(2, sourceHeight)
        let longEdge = max(width, height)
        if longEdge > ChannelMobileEncode.standardLongEdge {
            let standard = ChannelMobileEncode.fitLongEdge(
                sourceWidth: width, sourceHeight: height,
                longEdgeCap: ChannelMobileEncode.standardLongEdge
            )
            let hd = ChannelMobileEncode.fitLongEdge(
                sourceWidth: width, sourceHeight: height,
                longEdgeCap: ChannelMobileEncode.hdLongEdge
            )
            let hdFPS = sourceFrameRate >= 50
                ? ChannelMobileEncode.hdHighFrameRate
                : ChannelMobileEncode.standardFrameRate
            return [
                ChannelRenditionPlan(
                    id: "r720", width: standard.width, height: standard.height,
                    bandwidth: ChannelMobileEncode.standardBitRateCap, codecs: codecs,
                    frameRate: ChannelMobileEncode.standardFrameRate
                ),
                ChannelRenditionPlan(
                    id: "r1080", width: hd.width, height: hd.height,
                    bandwidth: ChannelMobileEncode.hdBitRateCap, codecs: codecs,
                    frameRate: hdFPS
                )
            ]
        }
        let evenWidth = max(2, width - width % 2)
        let evenHeight = max(2, height - height % 2)
        let bandwidth = min(
            ChannelMobileEncode.standardBitRateCap,
            max(200_000, evenWidth * evenHeight * 4)
        )
        return [ChannelRenditionPlan(
            id: "r\(evenHeight)p", width: evenWidth, height: evenHeight,
            bandwidth: bandwidth, codecs: codecs,
            frameRate: ChannelMobileEncode.standardFrameRate
        )]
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
        let nominalFPS = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
        let sourceFPS = Double(nominalFPS) > 0.5 ? Double(nominalFPS) : 30
        let plans = renditionOverride.map { [$0] }
            ?? ChannelRenditionPlan.ladder(
                sourceWidth: Int(sourceSize.width), sourceHeight: Int(sourceSize.height),
                hasAudio: audioTrack != nil, sourceFrameRate: sourceFPS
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
        let videoOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [videoTrack],
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
        )
        videoOutput.videoComposition = try await Self.videoComposition(
            for: asset, videoTrack: videoTrack, plan: plan
        )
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
        writer.shouldOptimizeForNetworkUse = true
        writer.preferredOutputSegmentInterval = CMTime(seconds: segmentSeconds, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero

        let collector = ChannelSegmentCollector(directory: directory)
        writer.delegate = collector

        let videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: ChannelMobileEncode.videoSettings(for: plan)
        )
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw ChannelMediaError.writer("the H.264 video input was refused")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(
                mediaType: .audio, outputSettings: ChannelMobileEncode.audioSettings()
            )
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
        return try Self.finishRendition(
            plan: plan, directory: directory, collected: collected
        )
    }

    /// One composed SDR BT.709 frame stream at the plan's exact size and
    /// cadence: the layer transform normalises the source's preferred
    /// orientation and scales it into the rendition box, the 8-bit 420v output
    /// format guarantees yuv420p, and the composition's BT.709 colour tags make
    /// VideoToolbox tone-map HDR sources instead of clipping them.
    private static func videoComposition(
        for asset: AVURLAsset, videoTrack: AVAssetTrack, plan: ChannelRenditionPlan
    ) async throws -> AVMutableVideoComposition {
        let naturalSize: CGSize
        let preferred: CGAffineTransform
        let duration: CMTime
        do {
            naturalSize = try await videoTrack.load(.naturalSize)
            preferred = try await videoTrack.load(.preferredTransform)
            duration = try await asset.load(.duration)
        } catch {
            throw ChannelMediaError.unreadable("the source track geometry could not be read")
        }
        let oriented = CGRect(origin: .zero, size: naturalSize).applying(preferred)
        let sourceWidth = max(abs(oriented.width), 1)
        let sourceHeight = max(abs(oriented.height), 1)
        let scaleX = CGFloat(plan.width) / sourceWidth
        let scaleY = CGFloat(plan.height) / sourceHeight
        let transform = preferred
            .concatenating(CGAffineTransform(translationX: -oriented.origin.x,
                                             y: -oriented.origin.y))
            .concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        layer.setTransform(transform, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: plan.width, height: plan.height)
        composition.frameDuration = CMTime(
            value: 1, timescale: CMTimeScale(max(1, plan.frameRate))
        )
        composition.instructions = [instruction]
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        return composition
    }

    private static func finishRendition(
        plan: ChannelRenditionPlan, directory: URL,
        collected: (initData: Data, segments: Int, durationsMs: [Int])
    ) throws -> ChannelTranscodedRendition {
        let durations = collected.durationsMs
        let maximum = durations.max() ?? 1000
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

    // MARK: Fast remux

    /// Fast path for sources that already carry H.264/HEVC video (and AAC
    /// audio) in an MP4-family container. A video-only source is remuxed
    /// packet-for-packet into the fMP4 HLS layout; with an audio track
    /// AVAssetWriter's HLS profile refuses dual passthrough, so both tracks
    /// are encoded through the mobile golden settings instead.
    public func remux(
        sourceURL: URL,
        into directory: URL
    ) async throws -> ChannelTranscodeOutput {
        let asset = AVURLAsset(url: sourceURL)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0, seconds <= Self.maximumSourceSeconds else {
            throw ChannelMediaError.unreadable("the source duration is outside 0–4h")
        }
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ChannelMediaError.unreadable("the source has no video track")
        }
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let sourceSize = try await Self.displaySize(of: videoTrack)
        let width = max(2, Int(sourceSize.width) - Int(sourceSize.width) % 2)
        let height = max(2, Int(sourceSize.height) - Int(sourceSize.height) % 2)
        let videoCodec = try await Self.videoCodecString(of: videoTrack)
        let codecs = videoCodec + (audioTrack != nil ? ",\(ChannelMobileEncode.audioCodecString)" : "")
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? Int) ?? 0
        let estimatedBandwidth = max(
            200_000, min(ChannelMobileEncode.hdBitRateCap,
                         (fileSize * 8) / max(1, Int(seconds.rounded())))
        )
        let nominalFPS = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
        let sourceFPS = Double(nominalFPS) > 0.5 ? Double(nominalFPS) : 30
        let plan: ChannelRenditionPlan
        if audioTrack != nil {
            plan = ChannelRenditionPlan(
                id: "r\(height)p", width: width, height: height,
                bandwidth: estimatedBandwidth,
                codecs: ChannelMobileEncode.h264CodecString
                    + ",\(ChannelMobileEncode.audioCodecString)",
                frameRate: max(1, Int(sourceFPS.rounded()))
            )
        } else {
            plan = ChannelRenditionPlan(
                id: "r\(height)p", width: width, height: height,
                bandwidth: estimatedBandwidth, codecs: codecs,
                frameRate: ChannelMobileEncode.standardFrameRate
            )
        }
        let renditionDirectory = directory.appendingPathComponent(plan.id, isDirectory: true)
        try FileManager.default.createDirectory(
            at: renditionDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let rendition: ChannelTranscodedRendition
        if audioTrack != nil {
            rendition = try await transcodeRendition(
                asset: asset, videoTrack: videoTrack, audioTrack: audioTrack,
                plan: plan, directory: renditionDirectory
            )
        } else {
            rendition = try await remuxRendition(
                asset: asset, videoTrack: videoTrack, audioTrack: audioTrack,
                plan: plan, directory: renditionDirectory
            )
        }
        return ChannelTranscodeOutput(
            durationMs: Int((seconds * 1000).rounded()),
            renditions: [rendition], hasAudio: audioTrack != nil
        )
    }

    private func remuxRendition(
        asset: AVURLAsset, videoTrack: AVAssetTrack, audioTrack: AVAssetTrack?,
        plan: ChannelRenditionPlan, directory: URL
    ) async throws -> ChannelTranscodedRendition {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw ChannelMediaError.unreadable("AVAssetReader could not open the source")
        }
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw ChannelMediaError.unreadable("the video track cannot be passed through")
        }
        reader.add(videoOutput)
        var audioOutput: AVAssetReaderTrackOutput?
        if let audioTrack {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            if reader.canAdd(output) {
                reader.add(output)
                audioOutput = output
            }
        }

        let writer = AVAssetWriter(contentType: UTType.mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.shouldOptimizeForNetworkUse = true
        writer.preferredOutputSegmentInterval = CMTime(seconds: segmentSeconds, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        let collector = ChannelSegmentCollector(directory: directory)
        writer.delegate = collector

        let videoFormat = try? await videoTrack.load(.formatDescriptions).first
        var audioFormat: CMFormatDescription?
        if let audioTrack {
            audioFormat = try? await audioTrack.load(.formatDescriptions).first
        }
        let videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat
        )
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw ChannelMediaError.writer("the passthrough video input was refused")
        }
        writer.add(videoInput)
        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(
                mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormat
            )
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }
        guard writer.startWriting() else {
            throw ChannelMediaError.writer("the remux writer refused to start: \(writer.error?.localizedDescription ?? "unknown")")
        }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            writer.cancelWriting()
            throw ChannelMediaError.unreadable("the remux reader refused to start")
        }
        while reader.status == .reading {
            let appendedVideo = append(from: videoOutput, to: videoInput)
            let appendedAudio = audioInput.map { append(from: audioOutput!, to: $0) } ?? true
            if !appendedVideo && !appendedAudio && !videoInput.isReadyForMoreMediaData
                && !(audioInput?.isReadyForMoreMediaData ?? true) {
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
            throw ChannelMediaError.writer("remuxing failed: \(writer.error?.localizedDescription ?? "unknown")")
        }
        let collected = collector.finish()
        guard !collected.initData.isEmpty, collected.segments > 0 else {
            throw ChannelMediaError.writer("the remux produced no HLS segments")
        }
        return try Self.finishRendition(
            plan: plan, directory: directory, collected: collected
        )
    }

    static func videoCodecString(of track: AVAssetTrack) async throws -> String {
        guard let format = try? await track.load(.formatDescriptions).first else {
            return ChannelMobileEncode.h264CodecString
        }
        let subtype = CMFormatDescriptionGetMediaSubType(format)
        if subtype == kCMVideoCodecType_H264 {
            return ChannelExternalIngest.h264CodecString(from: format)
        }
        if subtype == kCMVideoCodecType_HEVC {
            return ChannelExternalIngest.hevcCodecString
        }
        return ChannelMobileEncode.h264CodecString
    }

    private func append(from output: AVAssetReaderOutput,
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

    /// Compressed cover at the 720 px long edge (portrait and landscape both
    /// fit inside 720×720), at `atSecond` when given or ten percent into the
    /// video, stepped down in JPEG quality until it fits the 80 KB cap.
    public static func coverJPEG(
        sourceURL: URL,
        maximumLongEdge: CGFloat = CGFloat(ChannelMobileEncode.coverLongEdge),
        atSecond: Double? = nil
    ) async throws -> Data? {
        #if canImport(AppKit)
        let asset = AVURLAsset(url: sourceURL)
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumLongEdge, height: maximumLongEdge)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let requested: Double
        if let atSecond, atSecond.isFinite {
            requested = max(0, min(atSecond, max(0, seconds - 0.1)))
        } else {
            requested = max(0, min(seconds * 0.1, 5))
        }
        let time = CMTime(seconds: requested, preferredTimescale: 600)
        guard let image = try? await generator.image(at: time).image else { return nil }
        let representation = NSBitmapImageRep(cgImage: image)
        for quality in [0.82, 0.65, 0.5, 0.38, 0.28, 0.2, 0.12] {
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
