//
//  ChannelMobileEncode.swift
//  PopopxMacNode — POPOPX Channels: the mobile "golden encode" contract.
//
//  Every transcoded rendition targets the intersection of what iOS AVPlayer
//  and Android ExoPlayer hardware decoders accept without falling back to
//  software: H.264 High Profile @ Level 4.1, 8-bit yuv420p (420v 8-bit sample
//  buffers), fixed 2-second GOP (one IDR every 60 frames at 30 fps), AAC-LC
//  stereo 48 kHz 128 kbps, and faststart packaging.
//

import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox

public enum ChannelMobileEncode {
    /// `avc1.640029` — High Profile (0x64), constraint flags 0x00, Level 4.1 (0x29).
    public static let h264CodecString = "avc1.640029"
    public static let videoCodec: AVVideoCodecType = .h264
    /// `mp4a.40.2` — MPEG-4 Audio, Audio Object Type 2 (AAC-LC).
    public static let audioCodecString = "mp4a.40.2"
    public static let gopSeconds: Double = 2.0
    public static let audioSampleRate = 48_000
    public static let audioChannels = 2
    public static let audioBitRate = 128_000
    /// Standard data-saver tier: 720p class, long edge capped at 1280 px.
    public static let standardLongEdge = 1280
    public static let standardBitRateCap = 1_800_000
    public static let standardFrameRate = 30
    /// HD adaptive tier: 1080p class, long edge capped at 1920 px, 30/60 fps.
    public static let hdLongEdge = 1920
    public static let hdBitRateCap = 4_500_000
    public static let hdHighFrameRate = 60
    public static let coverLongEdge = 720

    public static func keyFrameIntervalFrames(frameRate: Int) -> Int {
        max(1, Int((gopSeconds * Double(max(1, frameRate))).rounded()))
    }

    /// Source aspect fitted into a long-edge cap; never upscales, always even.
    public static func fitLongEdge(
        sourceWidth: Int, sourceHeight: Int, longEdgeCap: Int
    ) -> (width: Int, height: Int) {
        let width = max(2, sourceWidth)
        let height = max(2, sourceHeight)
        let longEdge = max(width, height)
        let cap = max(2, longEdgeCap - longEdgeCap % 2)
        let (rawWidth, rawHeight): (Int, Int)
        if longEdge <= cap {
            (rawWidth, rawHeight) = (width, height)
        } else {
            let scale = Double(cap) / Double(longEdge)
            if width >= height {
                rawWidth = cap
                rawHeight = max(2, Int((Double(height) * scale).rounded()))
            } else {
                rawHeight = cap
                rawWidth = max(2, Int((Double(width) * scale).rounded()))
            }
        }
        return (max(2, rawWidth - rawWidth % 2), max(2, rawHeight - rawHeight % 2))
    }

    /// Encoder settings for one rendition: H.264 High@4.1, 8-bit yuv420p,
    /// capped bitrate, fixed 2 s closed GOP, no frame reordering, BT.709 SDR
    /// colour tags (the composition already renders HDR sources into this
    /// space), and a VideoToolbox hardware encoder preference.
    public static func videoSettings(for plan: ChannelRenditionPlan) -> [String: Any] {
        let frameRate = max(1, plan.frameRate)
        return [
            AVVideoCodecKey: videoCodec,
            AVVideoWidthKey: plan.width,
            AVVideoHeightKey: plan.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: plan.bandwidth,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264High41,
                AVVideoMaxKeyFrameIntervalKey: keyFrameIntervalFrames(frameRate: frameRate),
                AVVideoMaxKeyFrameIntervalDurationKey: gopSeconds,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoExpectedSourceFrameRateKey: frameRate
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoEncoderSpecificationKey: [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
            ]
        ]
    }

    /// AAC-LC stereo at 48 kHz / 128 kbps — plays everywhere without extra
    /// audio decoders (no AC-3, DTS or raw PCM in the output).
    public static func audioSettings() -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: audioSampleRate,
            AVNumberOfChannelsKey: audioChannels,
            AVEncoderBitRateKey: audioBitRate
        ]
    }

    /// HDR transfer functions / wide-gamut primaries that must be tone-mapped
    /// down to SDR BT.709 before encoding.
    public static func isHDR(transferFunction: String?, colorPrimaries: String?) -> Bool {
        let hdrTransfers: Set<String> = [
            kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String,
            kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String,
            "arib-std-b67"
        ]
        if let transferFunction, hdrTransfers.contains(transferFunction) { return true }
        if let colorPrimaries,
           colorPrimaries == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String) {
            return true
        }
        return false
    }

    public static func isHDR(format: CMFormatDescription) -> Bool {
        let transfer = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_TransferFunction
        ) as? String
        let primaries = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries
        ) as? String
        return isHDR(transferFunction: transfer, colorPrimaries: primaries)
    }
}
