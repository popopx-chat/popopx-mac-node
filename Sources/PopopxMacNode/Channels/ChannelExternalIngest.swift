//
//  ChannelExternalIngest.swift
//  PopopxMacNode — POPOPX Channels: external video import.
//
//  Recognises the common external container families from file magic (not the
//  file name alone), inspects the video/audio codecs through AVFoundation,
//  decides between a lossless fast remux and a hardware transcode, and holds
//  the path-validation and Security-Scoped Bookmark helpers the watched-folder
//  import rides on. No error raised here ever includes a filesystem path.
//

import Foundation
import AVFoundation
import CoreMedia

public enum ChannelContainerFormat: String, Codable, Sendable, CaseIterable {
    case mp4
    case mov
    case m4v
    case mkv
    case webm
    case avi
    case unknown
}

public enum ChannelVideoCodec: String, Codable, Sendable, Equatable {
    case h264
    case hevc
    case other
}

public enum ChannelAudioCodec: String, Codable, Sendable, Equatable {
    case aac
    case other
}

public enum ChannelIngestStrategy: String, Codable, Sendable, Equatable {
    case fastRemux = "fast_remux"
    case transcode
}

public struct ChannelSourceProbe: Sendable, Equatable {
    public var container: ChannelContainerFormat
    public var videoCodec: ChannelVideoCodec
    public var audioCodec: ChannelAudioCodec?
    public var hasAudio: Bool
    public var width: Int
    public var height: Int
    public var durationMs: Int
    public var frameRate: Double
    public var isHDR: Bool

    public init(
        container: ChannelContainerFormat, videoCodec: ChannelVideoCodec,
        audioCodec: ChannelAudioCodec?, hasAudio: Bool, width: Int, height: Int,
        durationMs: Int, frameRate: Double, isHDR: Bool
    ) {
        self.container = container
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.hasAudio = hasAudio
        self.width = width
        self.height = height
        self.durationMs = durationMs
        self.frameRate = frameRate
        self.isHDR = isHDR
    }
}

public enum ChannelExternalIngest {
    public static let allowedExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi"
    ]
    public static let hevcCodecString = "hvc1.1.6.L93.B0"

    /// Magic-first container family detection. Extension is only a tie-breaker
    /// inside one unambiguous family (EBML → webm vs matroska, ISO BMFF brand).
    public static func detect(data: Data, fileExtension: String? = nil) -> ChannelContainerFormat {
        let bytes = [UInt8](data.prefix(128))
        let ext = (fileExtension ?? "").lowercased()
        func ascii(_ range: Range<Int>) -> String? {
            guard bytes.count >= range.upperBound else { return nil }
            return String(bytes: bytes[range], encoding: .ascii)
        }
        if bytes.count >= 12, ascii(4..<8) == "ftyp" {
            let brand = ascii(8..<12) ?? ""
            if brand == "qt  " { return .mov }
            if brand == "M4V " || brand == "M4VH" || brand == "M4VP" || brand == "M4B " {
                return .m4v
            }
            if brand == "isom" || brand == "iso2" || brand == "iso5" || brand == "iso6"
                || brand == "mp41" || brand == "mp42" || brand == "avc1" || brand == "dash"
                || brand == "MSNV" || brand == "NDAS" || brand == "f4v " {
                return ext == "m4v" ? .m4v : .mp4
            }
            return ext == "mov" ? .mov : (ext == "m4v" ? .m4v : .mp4)
        }
        if bytes.count >= 4, bytes[0] == 0x1A, bytes[1] == 0x45, bytes[2] == 0xDF, bytes[3] == 0xA3 {
            let text = String(bytes: bytes, encoding: .isoLatin1)?.lowercased() ?? ""
            if text.contains("webm") { return .webm }
            if text.contains("matroska") { return .mkv }
            return ext == "webm" ? .webm : .mkv
        }
        if bytes.count >= 12, ascii(0..<4) == "RIFF", ascii(8..<12) == "AVI " {
            return .avi
        }
        return .unknown
    }

    public static func isStandardContainer(_ format: ChannelContainerFormat) -> Bool {
        format == .mp4 || format == .mov || format == .m4v
    }

    /// Fast remux only when AVFoundation can pass the compressed tracks
    /// straight through: an MP4-family container whose video is already
    /// H.264/HEVC and whose audio (if any) is already AAC-LC.
    public static func decide(
        container: ChannelContainerFormat, videoCodec: ChannelVideoCodec,
        audioCodec: ChannelAudioCodec?, hasAudio: Bool
    ) -> ChannelIngestStrategy {
        guard isStandardContainer(container) else { return .transcode }
        guard videoCodec == .h264 || videoCodec == .hevc else { return .transcode }
        if hasAudio, audioCodec != .aac { return .transcode }
        return .fastRemux
    }

    public static func decide(probe: ChannelSourceProbe) -> ChannelIngestStrategy {
        decide(container: probe.container, videoCodec: probe.videoCodec,
               audioCodec: probe.audioCodec, hasAudio: probe.hasAudio)
    }

    public static func probe(url: URL) async throws -> ChannelSourceProbe {
        let prefix: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            prefix = try handle.read(upToCount: 128) ?? Data()
        } catch {
            throw ChannelMediaError.unreadable("the source file could not be read")
        }
        let container = detect(data: prefix, fileExtension: url.pathExtension.lowercased())
        guard isStandardContainer(container) else {
            throw ChannelMediaError.unreadable(
                "the \(container.rawValue) container needs a demuxer this node does not bundle"
            )
        }
        let asset = AVURLAsset(url: url)
        let seconds: Double
        let videoTracks: [AVAssetTrack]
        do {
            seconds = try await asset.load(.duration).seconds
            videoTracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw ChannelMediaError.unreadable("the source has no readable duration or video track")
        }
        guard seconds.isFinite, seconds > 0, seconds <= ChannelTranscoder.maximumSourceSeconds else {
            throw ChannelMediaError.unreadable("the source duration is outside 0–4h")
        }
        guard let videoTrack = videoTracks.first else {
            throw ChannelMediaError.unreadable("the source has no video track")
        }
        let size = try await ChannelTranscoder.displaySize(of: videoTrack)
        let nominalFPS = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
        var videoCodec = ChannelVideoCodec.other
        var isHDR = false
        if let format = try? await videoTrack.load(.formatDescriptions).first {
            let subtype = CMFormatDescriptionGetMediaSubType(format)
            if subtype == kCMVideoCodecType_H264 { videoCodec = .h264 }
            else if subtype == kCMVideoCodecType_HEVC { videoCodec = .hevc }
            isHDR = ChannelMobileEncode.isHDR(format: format)
        }
        var audioCodec: ChannelAudioCodec?
        let hasAudio = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
        if hasAudio, let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first {
            audioCodec = .other
            if let format = try? await audioTrack.load(.formatDescriptions).first,
               CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC {
                audioCodec = .aac
            }
        }
        let probe = ChannelSourceProbe(
            container: container, videoCodec: videoCodec, audioCodec: audioCodec,
            hasAudio: hasAudio, width: Int(size.width), height: Int(size.height),
            durationMs: Int((seconds * 1000).rounded()),
            frameRate: Double(nominalFPS) > 0.5 ? Double(nominalFPS) : 30,
            isHDR: isHDR
        )
        return probe
    }

    // MARK: Codec strings

    public static func h264CodecString(from format: CMFormatDescription) -> String {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        var count = 0
        var nalHeaderLength: Int32 = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: &pointer,
            parameterSetSizeOut: &size, parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: &nalHeaderLength
        )
        guard status == noErr, let pointer, size >= 4 else {
            return ChannelMobileEncode.h264CodecString
        }
        return h264CodecString(sps: Data(bytes: pointer, count: size))
    }

    /// Reads profile_idc / constraint flags / level_idc right after the SPS NAL
    /// header byte and renders `avc1.PPCCLL`.
    public static func h264CodecString(sps: Data) -> String {
        let bytes = [UInt8](sps)
        guard bytes.count >= 4 else { return ChannelMobileEncode.h264CodecString }
        return String(format: "avc1.%02x%02x%02x", bytes[1], bytes[2], bytes[3])
    }
}

/// Path validation for every external source that enters the ingest pipeline.
/// The leaf must be a real regular file (never a symlink or directory), the
/// extension must be one of the six allowed video families, the size must fit
/// the ingest cap, and when a root is supplied the canonicalised path must
/// stay inside it.
public enum ChannelSourcePath {
    public static func displayName(_ raw: String) throws -> String {
        guard !raw.isEmpty, raw.count <= 200,
              !raw.hasPrefix("."), !raw.hasPrefix("/"),
              !raw.contains("/"), !raw.contains("\\"), !raw.contains(":"),
              raw.range(of: "^[^\\x00-\\x1f]+$", options: .regularExpression) != nil else {
            throw ChannelMediaError.refused("the source name must be a single plain file name")
        }
        let ext = (raw as NSString).pathExtension.lowercased()
        guard ChannelExternalIngest.allowedExtensions.contains(ext) else {
            throw ChannelMediaError.refused("the source extension is not an allowed video format")
        }
        let stem = (raw as NSString).deletingPathExtension
        guard !stem.isEmpty else {
            throw ChannelMediaError.refused("the source name has no stem")
        }
        return raw
    }

    public static func validate(_ url: URL, containedIn root: URL? = nil) throws -> URL {
        guard url.isFileURL else {
            throw ChannelMediaError.refused("a video source must be a local file URL")
        }
        guard !url.pathComponents.contains("..") else {
            throw ChannelMediaError.refused("the source path must not traverse directories")
        }
        _ = try displayName(url.lastPathComponent)
        guard url.pathExtension.lowercased() != "" else {
            throw ChannelMediaError.refused("the source has no extension")
        }
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let candidate = parent.appendingPathComponent(url.lastPathComponent).standardizedFileURL
        try regularFile(candidate, refusedMessage: "the source is not a regular file")
        var info = stat()
        guard candidate.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0 else {
            throw ChannelMediaError.unreadable("the source file is unavailable")
        }
        guard info.st_size > 0 else {
            throw ChannelMediaError.refused("the source file is empty")
        }
        guard Int64(info.st_size) <= Int64(ChannelLimits.maximumIngestBytes) else {
            throw ChannelMediaError.refused("the source exceeds the ingest size cap")
        }
        if let root {
            let rootResolved = root.resolvingSymlinksInPath().standardizedFileURL
            let rootPath = rootResolved.path.hasSuffix("/")
                ? rootResolved.path : rootResolved.path + "/"
            guard candidate.path.hasPrefix(rootPath) else {
                throw ChannelMediaError.refused("the source is outside the selected folder")
            }
        }
        return candidate
    }

    static func regularFile(_ url: URL, refusedMessage: String) throws {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            throw ChannelMediaError.refused(refusedMessage)
        }
    }

    public static func size(of url: URL) -> Int64 {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0 else { return 0 }
        return Int64(info.st_size)
    }

    public static func modifiedAtMs(_ url: URL) -> Int64 {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0 else { return 0 }
        return Int64(info.st_mtimespec.tv_sec) * 1000
            + Int64(info.st_mtimespec.tv_nsec) / 1_000_000
    }
}

/// Security-Scoped Bookmark helpers for the watched-folder import. Creation
/// asks for the security scope first and falls back to a plain bookmark when
/// the platform refuses (unsandboxed test processes); resolution accepts both
/// encodings. The bookmark blob stays node-local in the 0600 ledger; only the
/// folder's display name is ever shown in the console.
public enum ChannelWatchedBookmark {
    public static func make(for url: URL) throws -> String {
        do {
            let data = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil, relativeTo: nil
            )
            return data.base64EncodedString()
        } catch {
            do {
                let data = try url.bookmarkData(
                    options: [], includingResourceValuesForKeys: nil, relativeTo: nil
                )
                return data.base64EncodedString()
            } catch {
                throw ChannelMediaError.refused("the watched folder cannot be bookmarked")
            }
        }
    }

    public static func resolve(_ encoded: String) throws -> (url: URL, stale: Bool) {
        guard let data = Data(base64Encoded: encoded), !data.isEmpty else {
            throw ChannelMediaError.refused("the watched-folder bookmark is malformed")
        }
        var stale = false
        do {
            let url = try URL(
                resolvingBookmarkData: data, options: [.withSecurityScope],
                relativeTo: nil, bookmarkDataIsStale: &stale
            )
            return (url, stale)
        } catch {
            var plainStale = false
            do {
                let url = try URL(
                    resolvingBookmarkData: data, options: [],
                    relativeTo: nil, bookmarkDataIsStale: &plainStale
                )
                return (url, plainStale)
            } catch {
                throw ChannelMediaError.refused("the watched-folder bookmark cannot be resolved")
            }
        }
    }
}
