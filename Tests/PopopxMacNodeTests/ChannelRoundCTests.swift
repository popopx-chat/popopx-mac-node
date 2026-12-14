//
//  ChannelRoundCTests.swift
//  PopopxMacNodeTests — POPOPX Channels Round C: mobile golden encode,
//  external multi-format ingest and relay-first IP masking.
//

import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox
import CryptoKit
import AppKit
@testable import PopopxMacNode

// MARK: - Pure encode contract

final class ChannelRoundCMobileEncodeTests: XCTestCase {
    func testVideoSettingsPinH264High41GOPAndHardwarePreference() throws {
        let plan = ChannelRenditionPlan(
            id: "r720", width: 1280, height: 720,
            bandwidth: 1_800_000,
            codecs: "avc1.640029,mp4a.40.2", frameRate: 30
        )
        let settings = ChannelMobileEncode.videoSettings(for: plan)
        XCTAssertEqual(settings[AVVideoCodecKey] as? AVVideoCodecType, .h264)
        XCTAssertEqual(settings[AVVideoWidthKey] as? Int, 1280)
        XCTAssertEqual(settings[AVVideoHeightKey] as? Int, 720)

        let compression = try XCTUnwrap(settings[AVVideoCompressionPropertiesKey] as? [String: Any])
        XCTAssertEqual(compression[AVVideoAverageBitRateKey] as? Int, 1_800_000)
        XCTAssertEqual(compression[AVVideoProfileLevelKey] as? String, AVVideoProfileLevelH264High41)
        XCTAssertEqual(compression[AVVideoMaxKeyFrameIntervalKey] as? Int, 60)
        XCTAssertEqual(compression[AVVideoMaxKeyFrameIntervalDurationKey] as? Double, 2.0)
        XCTAssertEqual((compression[AVVideoAllowFrameReorderingKey] as? NSNumber)?.boolValue, false)
        XCTAssertEqual(compression[AVVideoExpectedSourceFrameRateKey] as? Int, 30)

        let hdPlan = ChannelRenditionPlan(
            id: "r1080", width: 1920, height: 1080,
            bandwidth: 4_500_000,
            codecs: "avc1.640029", frameRate: 60
        )
        let hdCompression = try XCTUnwrap(
            ChannelMobileEncode.videoSettings(for: hdPlan)[AVVideoCompressionPropertiesKey] as? [String: Any]
        )
        XCTAssertEqual(hdCompression[AVVideoMaxKeyFrameIntervalKey] as? Int, 120)
        XCTAssertEqual(hdCompression[AVVideoExpectedSourceFrameRateKey] as? Int, 60)
        XCTAssertEqual(hdCompression[AVVideoAverageBitRateKey] as? Int, 4_500_000)

        let colors = try XCTUnwrap(settings[AVVideoColorPropertiesKey] as? [String: Any])
        XCTAssertEqual(colors[AVVideoColorPrimariesKey] as? String, AVVideoColorPrimaries_ITU_R_709_2)
        XCTAssertEqual(colors[AVVideoTransferFunctionKey] as? String, AVVideoTransferFunction_ITU_R_709_2)
        XCTAssertEqual(colors[AVVideoYCbCrMatrixKey] as? String, AVVideoYCbCrMatrix_ITU_R_709_2)

        let encoder = try XCTUnwrap(settings[AVVideoEncoderSpecificationKey] as? [String: Any])
        let hwKey = kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String
        XCTAssertEqual((encoder[hwKey] as? NSNumber)?.boolValue, true)

        XCTAssertEqual(ChannelMobileEncode.h264CodecString, "avc1.640029")
        XCTAssertEqual(ChannelMobileEncode.audioCodecString, "mp4a.40.2")
        XCTAssertEqual(ChannelMobileEncode.keyFrameIntervalFrames(frameRate: 30), 60)
        XCTAssertEqual(ChannelMobileEncode.keyFrameIntervalFrames(frameRate: 60), 120)
        XCTAssertEqual(ChannelMobileEncode.keyFrameIntervalFrames(frameRate: 24), 48)
        XCTAssertEqual(ChannelMobileEncode.keyFrameIntervalFrames(frameRate: 0), 2)
    }

    func testAudioSettingsAreAACLCSt48KStereophonic128Kbps() {
        let settings = ChannelMobileEncode.audioSettings()
        XCTAssertEqual(settings[AVFormatIDKey] as? UInt32, kAudioFormatMPEG4AAC)
        XCTAssertEqual(settings[AVSampleRateKey] as? Int, 48_000)
        XCTAssertEqual(settings[AVNumberOfChannelsKey] as? Int, 2)
        XCTAssertEqual(settings[AVEncoderBitRateKey] as? Int, 128_000)
    }

    func testDualTierLadderCapsLongEdgeBitrateAndFrameRate() {
        let uhd = ChannelRenditionPlan.ladder(
            sourceWidth: 3840, sourceHeight: 2160, hasAudio: true, sourceFrameRate: 59.94
        )
        XCTAssertEqual(uhd, [
            ChannelRenditionPlan(
                id: "r720", width: 1280, height: 720,
                bandwidth: 1_800_000, codecs: "avc1.640029,mp4a.40.2", frameRate: 30
            ),
            ChannelRenditionPlan(
                id: "r1080", width: 1920, height: 1080,
                bandwidth: 4_500_000, codecs: "avc1.640029,mp4a.40.2", frameRate: 60
            )
        ])

        let uhd30 = ChannelRenditionPlan.ladder(
            sourceWidth: 3840, sourceHeight: 2160, hasAudio: false, sourceFrameRate: 30
        )
        XCTAssertEqual(uhd30.map(\.frameRate), [30, 30])
        XCTAssertEqual(uhd30.map(\.width), [1280, 1920])
        XCTAssertEqual(uhd30.map(\.height), [720, 1080])
        XCTAssertEqual(uhd30.map(\.bandwidth), [1_800_000, 4_500_000])
        XCTAssertEqual(uhd30.map(\.codecs), ["avc1.640029", "avc1.640029"])

        let portrait = ChannelRenditionPlan.ladder(
            sourceWidth: 2160, sourceHeight: 3840, hasAudio: true, sourceFrameRate: 24
        )
        XCTAssertEqual(portrait.map(\.width), [720, 1080])
        XCTAssertEqual(portrait.map(\.height), [1280, 1920])
        XCTAssertEqual(portrait.map(\.frameRate), [30, 30])
        XCTAssertEqual(portrait.map(\.id), ["r720", "r1080"])

        // At or below the standard cap: one rendition, never upscaled.
        let hd = ChannelRenditionPlan.ladder(
            sourceWidth: 1280, sourceHeight: 720, hasAudio: false, sourceFrameRate: 30
        )
        XCTAssertEqual(hd.count, 1)
        XCTAssertEqual(hd[0].id, "r720p")
        XCTAssertEqual(hd[0].width, 1280)
        XCTAssertEqual(hd[0].height, 720)
        XCTAssertEqual(hd[0].bandwidth, 1_800_000)
        XCTAssertEqual(hd[0].frameRate, 30)
        XCTAssertEqual(hd[0].codecs, "avc1.640029")

        let small = ChannelRenditionPlan.ladder(
            sourceWidth: 320, sourceHeight: 180, hasAudio: true, sourceFrameRate: 15
        )
        XCTAssertEqual(small.count, 1)
        XCTAssertEqual(small[0].id, "r180p")
        XCTAssertEqual(small[0].width, 320)
        XCTAssertEqual(small[0].height, 180)
        XCTAssertEqual(small[0].bandwidth, 230_400)
        XCTAssertEqual(small[0].frameRate, 30)
        XCTAssertEqual(small[0].codecs, "avc1.640029,mp4a.40.2")

        let odd = ChannelRenditionPlan.ladder(
            sourceWidth: 101, sourceHeight: 51, hasAudio: false, sourceFrameRate: 30
        )
        XCTAssertEqual(odd[0].width, 100)
        XCTAssertEqual(odd[0].height, 50)
        XCTAssertEqual(odd[0].id, "r50p")
        XCTAssertEqual(odd[0].bandwidth, 200_000)
    }

    func testFitLongEdgeIsEvenAndNeverUpscales() {
        XCTAssertEqual(ChannelMobileEncode.fitLongEdge(sourceWidth: 3840, sourceHeight: 2160, longEdgeCap: 1280).width, 1280)
        XCTAssertEqual(ChannelMobileEncode.fitLongEdge(sourceWidth: 3840, sourceHeight: 2160, longEdgeCap: 1280).height, 720)
        XCTAssertEqual(ChannelMobileEncode.fitLongEdge(sourceWidth: 2160, sourceHeight: 3840, longEdgeCap: 1280).width, 720)
        XCTAssertEqual(ChannelMobileEncode.fitLongEdge(sourceWidth: 2160, sourceHeight: 3840, longEdgeCap: 1280).height, 1280)
        let small = ChannelMobileEncode.fitLongEdge(sourceWidth: 640, sourceHeight: 360, longEdgeCap: 1920)
        XCTAssertEqual(small.width, 640)
        XCTAssertEqual(small.height, 360)
        let odd = ChannelMobileEncode.fitLongEdge(sourceWidth: 999, sourceHeight: 333, longEdgeCap: 500)
        XCTAssertEqual(odd.width % 2, 0)
        XCTAssertEqual(odd.height % 2, 0)
        XCTAssertLessThanOrEqual(max(odd.width, odd.height), 500)
    }

    func testHDRDetectionCoversHLGPQAndWideGamut() {
        XCTAssertTrue(ChannelMobileEncode.isHDR(
            transferFunction: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String,
            colorPrimaries: nil
        ))
        XCTAssertTrue(ChannelMobileEncode.isHDR(
            transferFunction: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String,
            colorPrimaries: nil
        ))
        XCTAssertTrue(ChannelMobileEncode.isHDR(
            transferFunction: "arib-std-b67", colorPrimaries: nil
        ))
        XCTAssertTrue(ChannelMobileEncode.isHDR(
            transferFunction: nil,
            colorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String
        ))
        XCTAssertFalse(ChannelMobileEncode.isHDR(
            transferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String,
            colorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String
        ))
        XCTAssertFalse(ChannelMobileEncode.isHDR(transferFunction: nil, colorPrimaries: nil))
    }
}

// MARK: - Container detection, strategy, path validation, bookmarks

final class ChannelRoundCIngestUnitTests: XCTestCase {
    private func ftyp(_ brand: String, extension ext: String? = nil) -> ChannelContainerFormat {
        var data = Data([0x00, 0x00, 0x00, 0x18])
        data.append(Data("ftyp".utf8))
        data.append(Data(brand.utf8))
        data.append(Data(repeating: 0, count: 16))
        return ChannelExternalIngest.detect(data: data, fileExtension: ext)
    }

    private func ebml(_ marker: String?, extension ext: String? = nil) -> ChannelContainerFormat {
        var data = Data([0x1A, 0x45, 0xDF, 0xA3])
        if let marker { data.append(Data(marker.utf8)) }
        data.append(Data(repeating: 0x22, count: 32))
        return ChannelExternalIngest.detect(data: data, fileExtension: ext)
    }

    private func avi() -> ChannelContainerFormat {
        var data = Data("RIFF".utf8)
        data.append(Data([0x10, 0x00, 0x00, 0x00]))
        data.append(Data("AVI ".utf8))
        data.append(Data(repeating: 0, count: 16))
        return ChannelExternalIngest.detect(data: data)
    }

    func testContainerDetectionIsMagicFirst() {
        XCTAssertEqual(ftyp("isom"), .mp4)
        XCTAssertEqual(ftyp("iso2"), .mp4)
        XCTAssertEqual(ftyp("mp42", extension: "mp4"), .mp4)
        XCTAssertEqual(ftyp("mp42", extension: "m4v"), .m4v)
        XCTAssertEqual(ftyp("mp42", extension: "mov"), .mp4)
        XCTAssertEqual(ftyp("qt  ", extension: "mp4"), .mov)
        XCTAssertEqual(ftyp("M4V "), .m4v)
        XCTAssertEqual(ftyp("M4VH"), .m4v)
        XCTAssertEqual(ftyp("M4VP"), .m4v)
        XCTAssertEqual(ebml("webm", extension: "mkv"), .webm)
        XCTAssertEqual(ebml("matroska", extension: "webm"), .mkv)
        XCTAssertEqual(ebml(nil, extension: "webm"), .webm)
        XCTAssertEqual(ebml(nil, extension: "mkv"), .mkv)
        XCTAssertEqual(ebml(nil), .mkv)
        XCTAssertEqual(avi(), .avi)
        XCTAssertEqual(ChannelExternalIngest.detect(data: Data("not a video".utf8)), .unknown)
        XCTAssertEqual(ChannelExternalIngest.detect(data: Data()), .unknown)
    }

    func testStrategyDecisionTable() {
        XCTAssertEqual(
            ChannelExternalIngest.decide(
                container: .mp4, videoCodec: .h264, audioCodec: nil, hasAudio: false
            ),
            .fastRemux
        )
        XCTAssertEqual(
            ChannelExternalIngest.decide(
                container: .mov, videoCodec: .hevc, audioCodec: .aac, hasAudio: true
            ),
            .fastRemux
        )
        XCTAssertEqual(
            ChannelExternalIngest.decide(
                container: .m4v, videoCodec: .h264, audioCodec: .aac, hasAudio: true
            ),
            .fastRemux
        )
        XCTAssertEqual(
            ChannelExternalIngest.decide(
                container: .mp4, videoCodec: .h264, audioCodec: .other, hasAudio: true
            ),
            .transcode
        )
        XCTAssertEqual(
            ChannelExternalIngest.decide(
                container: .mp4, videoCodec: .h264, audioCodec: nil, hasAudio: true
            ),
            .transcode
        )
        XCTAssertEqual(
            ChannelExternalIngest.decide(
                container: .mp4, videoCodec: .other, audioCodec: .aac, hasAudio: true
            ),
            .transcode
        )
        for container in [ChannelContainerFormat.mkv, .webm, .avi, .unknown] {
            XCTAssertEqual(
                ChannelExternalIngest.decide(
                    container: container, videoCodec: .h264, audioCodec: .aac, hasAudio: true
                ),
                .transcode,
                "\(container.rawValue) needs the transcode pipeline"
            )
        }
        let probe = ChannelSourceProbe(
            container: .mp4, videoCodec: .h264, audioCodec: .aac, hasAudio: true,
            width: 1920, height: 1080, durationMs: 2000, frameRate: 30, isHDR: false
        )
        XCTAssertEqual(ChannelExternalIngest.decide(probe: probe), .fastRemux)
        XCTAssertTrue(ChannelExternalIngest.isStandardContainer(.m4v))
        XCTAssertFalse(ChannelExternalIngest.isStandardContainer(.mkv))
        XCTAssertEqual(
            ChannelExternalIngest.allowedExtensions,
            ["mp4", "mov", "m4v", "mkv", "webm", "avi"]
        )
    }

    func testH264CodecStringReadsSPSBytes() {
        XCTAssertEqual(
            ChannelExternalIngest.h264CodecString(sps: Data([0x67, 0x64, 0x00, 0x29, 0xAC])),
            "avc1.640029"
        )
        XCTAssertEqual(
            ChannelExternalIngest.h264CodecString(sps: Data([0x67, 0x42, 0xC0, 0x1F])),
            "avc1.42c01f"
        )
        XCTAssertEqual(
            ChannelExternalIngest.h264CodecString(sps: Data([0x67])),
            ChannelMobileEncode.h264CodecString
        )
        XCTAssertEqual(
            ChannelExternalIngest.h264CodecString(sps: Data()),
            ChannelMobileEncode.h264CodecString
        )
    }

    func testSourceDisplayNameGrammar() throws {
        XCTAssertEqual(try ChannelSourcePath.displayName("clip.mp4"), "clip.mp4")
        XCTAssertEqual(try ChannelSourcePath.displayName("A B.MOV"), "A B.MOV")
        let rejected: [String] = [
            "", ".hidden.mp4", "dir/clip.mp4", "dir\\clip.mp4", "vol:clip.mp4",
            "tab\tclip.mp4", "notes.txt", "clip.mp4 ", ".mp4", String(repeating: "a", count: 201) + ".mp4"
        ]
        for raw in rejected {
            XCTAssertThrowsError(try ChannelSourcePath.displayName(raw), "accepted \(raw)") { error in
                guard case ChannelMediaError.refused = error else {
                    XCTFail("unexpected error for \(raw): \(error)")
                    return
                }
            }
        }
    }

    func testSourcePathValidationRejectsSymlinksTraversalAndEscapes() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-roundc-path-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let real = root.appendingPathComponent("clip.mp4")
        try Data("video-bytes".utf8).write(to: real)
        let canonical = try ChannelSourcePath.validate(real, containedIn: root)
        XCTAssertEqual(canonical.path, real.resolvingSymlinksInPath().standardizedFileURL.path)
        XCTAssertEqual(try ChannelSourcePath.validate(real).path, canonical.path)

        func expectRefused(_ url: URL, _ root: URL? = nil, _ label: String,
                           file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(
                try ChannelSourcePath.validate(url, containedIn: root), label, file: file, line: line
            ) { error in
                guard case ChannelMediaError.refused = error else {
                    XCTFail("\(label) got \(error)", file: file, line: line)
                    return
                }
            }
        }

        // Non-file URL.
        expectRefused(try XCTUnwrap(URL(string: "https://example.com/clip.mp4")), nil, "remote URL")
        // Traversal spelling.
        let dotted = URL(fileURLWithPath: root.path + "/sub/../clip.mp4")
        expectRefused(dotted, root, "dot-dot path")
        // Directory leaf with an allowed extension.
        let folderClip = root.appendingPathComponent("folder.mp4", isDirectory: true)
        try FileManager.default.createDirectory(at: folderClip, withIntermediateDirectories: true)
        expectRefused(folderClip, root, "directory leaf")
        // Symlink leaf.
        let link = root.appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        expectRefused(link, root, "symlink leaf")
        // Empty file.
        let empty = root.appendingPathComponent("empty.mp4")
        try Data().write(to: empty)
        expectRefused(empty, root, "empty file")
        // Disallowed extension.
        let notes = root.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: notes)
        expectRefused(notes, root, "unsupported extension")
        // Missing file.
        expectRefused(root.appendingPathComponent("ghost.mp4"), root, "missing file")
        // Outside the containment root.
        let outsideFile = outside.appendingPathComponent("other.mp4")
        try Data("outside".utf8).write(to: outsideFile)
        expectRefused(outsideFile, root, "outside root")
        // A symlinked parent that escapes the root must not smuggle a file in.
        let escapeDir = root.appendingPathComponent("escape", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: escapeDir, withDestinationURL: outside)
        expectRefused(escapeDir.appendingPathComponent("other.mp4"), root, "symlinked parent escape")
    }

    func testWatchedBookmarkRoundTripsAndRejectsMalformedBlobs() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-roundc-bookmark-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let encoded = try ChannelWatchedBookmark.make(for: base)
        XCTAssertFalse(encoded.isEmpty)
        let resolved = try ChannelWatchedBookmark.resolve(encoded)
        XCTAssertEqual(
            resolved.url.resolvingSymlinksInPath().standardizedFileURL.path,
            base.resolvingSymlinksInPath().standardizedFileURL.path
        )
        XCTAssertFalse(resolved.stale)
        XCTAssertFalse(resolved.url.path.isEmpty)

        for bad in ["not base64 !!", Data([1, 2, 3, 4]).base64EncodedString(), ""] {
            XCTAssertThrowsError(try ChannelWatchedBookmark.resolve(bad), "resolved \(bad)") { error in
                guard case ChannelMediaError.refused = error else {
                    XCTFail("unexpected error: \(error)")
                    return
                }
            }
        }
    }
}

// MARK: - Endpoint policy and relay cache

final class ChannelRoundCRelayPolicyTests: XCTestCase {
    func testEndpointClassificationMasksPublicDirectByDefault() {
        let lanSamples = [
            "http://192.168.1.9:9000", "http://10.0.0.2/x", "http://172.16.5.4:8080",
            "http://172.31.255.1", "http://127.0.0.1:9000", "http://169.254.1.2",
            "http://localhost:8080", "http://[::1]:8080", "http://[fd00::1]:9000",
            "http://[fe80::1]:9000", "http://printer.local:80"
        ]
        for sample in lanSamples {
            XCTAssertEqual(ChannelEndpointPolicy.classify(sample), .cabinLAN, sample)
            XCTAssertFalse(
                ChannelEndpointPolicy.isPublicLiteralIP(host: ChannelEndpointPolicy.host(of: sample) ?? ""),
                sample
            )
        }
        let relaySamples = [
            "https://relay.popopx.im", "https://eu.relay.popopx.im/segments",
            "http://RELAY.POPOPX.IM:8080/x"
        ]
        for sample in relaySamples {
            XCTAssertEqual(ChannelEndpointPolicy.classify(sample), .relay, sample)
        }
        let directSamples = [
            "https://mirror.example.com", "http://8.8.8.8:9000", "http://172.32.0.1",
            "https://evilrelay.popopx.im", "https://relay.popopx.im.evil.com",
            "http://[2001:4860::8888]:9000"
        ]
        for sample in directSamples {
            XCTAssertEqual(ChannelEndpointPolicy.classify(sample), .publicDirect, sample)
        }
        XCTAssertTrue(ChannelEndpointPolicy.isPublicLiteralIP(host: "8.8.8.8"))
        XCTAssertTrue(ChannelEndpointPolicy.isPublicLiteralIP(host: "2001:4860::8888"))
        XCTAssertTrue(ChannelEndpointPolicy.isPublicLiteralIP(host: "[2001:4860::8888]"))
        XCTAssertFalse(ChannelEndpointPolicy.isPublicLiteralIP(host: "mirror.example.com"))
        XCTAssertFalse(ChannelEndpointPolicy.isPublicLiteralIP(host: "192.168.1.2"))
        XCTAssertFalse(ChannelEndpointPolicy.isPublicLiteralIP(host: "::1"))
        XCTAssertFalse(ChannelEndpointPolicy.isPublicLiteralIP(host: "fd00::1"))

        let refused = [
            "", "not a url", "ftp://relay.popopx.im", "https://user:pass@relay.popopx.im",
            "https://relay.popopx.im:bad", "http://"
        ]
        for sample in refused {
            XCTAssertEqual(ChannelEndpointPolicy.classify(sample), .refused, sample)
        }

        // Selection order: LAN → relay → direct only on explicit opt-in.
        let pickedDefault = ChannelEndpointPolicy.selectEndpoint(
            from: ["https://mirror.example.com", "https://relay.popopx.im", "http://192.168.1.9:9000"],
            allowPublicDirect: false
        )
        XCTAssertEqual(pickedDefault?.endpoint, "http://192.168.1.9:9000")
        XCTAssertEqual(pickedDefault?.transport, "lan")

        let relayOnly = ChannelEndpointPolicy.selectEndpoint(
            from: ["https://mirror.example.com", "https://relay.popopx.im"],
            allowPublicDirect: false
        )
        XCTAssertEqual(relayOnly?.endpoint, "https://relay.popopx.im")
        XCTAssertEqual(relayOnly?.transport, "relay")

        XCTAssertNil(ChannelEndpointPolicy.selectEndpoint(
            from: ["https://mirror.example.com"], allowPublicDirect: false
        ))
        XCTAssertNil(ChannelEndpointPolicy.selectEndpoint(
            from: ["ftp://bad", "not a url"], allowPublicDirect: true
        ))
        let direct = ChannelEndpointPolicy.selectEndpoint(
            from: ["https://mirror.example.com"], allowPublicDirect: true
        )
        XCTAssertEqual(direct?.endpoint, "https://mirror.example.com")
        XCTAssertEqual(direct?.transport, "direct")
    }
}

private final class RelayRoundClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ date: Date) { self.value = date }

    var date: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}

final class ChannelRoundCRelayCacheTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-roundc-relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func expectFailure(_ operation: () async throws -> Void, _ check: (ChannelFailure) -> Bool,
                               _ label: String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("expected a failure: \(label)", file: file, line: line)
        } catch let failure as ChannelFailure {
            XCTAssertTrue(check(failure), "\(label) got \(failure)", file: file, line: line)
        } catch {
            XCTFail("\(label) got \(error)", file: file, line: line)
        }
    }

    private func isRefused(_ failure: ChannelFailure) -> Bool {
        if case .refused = failure { return true }
        return false
    }

    private func isInvalid(_ failure: ChannelFailure) -> Bool {
        if case .invalid = failure { return true }
        return false
    }

    private func isTooLarge(_ failure: ChannelFailure) -> Bool {
        if case .tooLarge = failure { return true }
        return false
    }

    func testStoreVerifiesDigestSizeAndDropsTamperedFiles() async throws {
        let cache = ChannelRelayCache(root: directory, maxBytes: 200, ttlSeconds: 3600)
        let payload = Data(repeating: 0x5A, count: 80)
        let key = Digest.sha256Hex(payload)

        try await cache.store(key: key, data: payload)
        var stats = await cache.stats()
        XCTAssertEqual(stats.entries, 1)
        XCTAssertEqual(stats.bytes, 80)
        let fetched = await cache.fetch(key: key)
        XCTAssertEqual(fetched, payload)
        stats = await cache.stats()
        XCTAssertEqual(stats.hits, 1)
        XCTAssertEqual(stats.misses, 0)

        // File permissions stay 0600 for the index and each cached segment.
        for url in [directory.appendingPathComponent("index.json"),
                    directory.appendingPathComponent("\(key).bin")] {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
            XCTAssertEqual(perms & 0o777, 0o600, url.lastPathComponent)
        }

        // Digest mismatch, empty payload, malformed key and oversize payload.
        let otherKey = Digest.sha256Hex(Data("something else".utf8))
        await expectFailure({ try await cache.store(key: otherKey, data: payload) },
                            isRefused, "digest mismatch")
        await expectFailure({ try await cache.store(key: Digest.sha256Hex(Data()), data: Data()) },
                            isRefused, "empty payload")
        await expectFailure({ try await cache.store(key: "abc", data: payload) },
                            isInvalid, "malformed key")
        await expectFailure({ try await cache.store(key: String(repeating: "A", count: 64), data: payload) },
                            isInvalid, "uppercase key")
        let big = Data(repeating: 0x7A, count: 300)
        await expectFailure({ try await cache.store(key: Digest.sha256Hex(big), data: big) },
                            isTooLarge, "payload over cap")

        // Tampering flips a byte; fetch drops the entry and counts a miss.
        let fileURL = directory.appendingPathComponent("\(key).bin")
        var tampered = try Data(contentsOf: fileURL)
        tampered[0] ^= 0xFF
        try tampered.write(to: fileURL)
        let dropped = await cache.fetch(key: key)
        XCTAssertNil(dropped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        stats = await cache.stats()
        XCTAssertEqual(stats.entries, 0)
        XCTAssertEqual(stats.misses, 1)
    }

    func testLRUEvictsTheLeastRecentlyUsedEntry() async throws {
        let payloadA = Data(repeating: 0x41, count: 80)
        let payloadB = Data(repeating: 0x42, count: 80)
        let payloadC = Data(repeating: 0x43, count: 80)
        let keyA = Digest.sha256Hex(payloadA)
        let keyB = Digest.sha256Hex(payloadB)
        let keyC = Digest.sha256Hex(payloadC)
        let cache = ChannelRelayCache(root: directory, maxBytes: 200, ttlSeconds: 3600)

        try await cache.store(key: keyA, data: payloadA)
        try await cache.store(key: keyB, data: payloadB)
        let touchingA = await cache.fetch(key: keyA)
        XCTAssertEqual(touchingA, payloadA)
        try await cache.store(key: keyC, data: payloadC)

        let stats = await cache.stats()
        XCTAssertEqual(stats.entries, 2)
        XCTAssertEqual(stats.bytes, 160)
        XCTAssertEqual(stats.evictions, 1)
        let evictedB = await cache.fetch(key: keyB)
        XCTAssertNil(evictedB)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(keyB).bin").path))
        let keptA = await cache.fetch(key: keyA)
        XCTAssertEqual(keptA, payloadA)
        let keptC = await cache.fetch(key: keyC)
        XCTAssertEqual(keptC, payloadC)
    }

    func testTTLExpiryRunsOnSweepAndFetch() async throws {
        let clock = RelayRoundClock(Date(timeIntervalSince1970: 1_800_000_000))
        let cache = ChannelRelayCache(
            root: directory, maxBytes: 1024, ttlSeconds: 60, now: { clock.date }
        )
        let payloadA = Data(repeating: 0x61, count: 32)
        let payloadB = Data(repeating: 0x62, count: 32)
        let keyA = Digest.sha256Hex(payloadA)
        let keyB = Digest.sha256Hex(payloadB)

        try await cache.store(key: keyA, data: payloadA)
        clock.advance(30)
        try await cache.store(key: keyB, data: payloadB)
        clock.advance(31)
        let swept = await cache.sweep()
        XCTAssertEqual(swept, 1)
        var stats = await cache.stats()
        XCTAssertEqual(stats.entries, 1)
        XCTAssertEqual(stats.expired, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(keyA).bin").path))
        let goneA = await cache.fetch(key: keyA)
        XCTAssertNil(goneA)
        let liveB = await cache.fetch(key: keyB)
        XCTAssertEqual(liveB, payloadB)

        clock.advance(30)
        let expiredB = await cache.fetch(key: keyB)
        XCTAssertNil(expiredB)
        stats = await cache.stats()
        XCTAssertEqual(stats.entries, 0)
        XCTAssertEqual(stats.expired, 2)
    }

    func testIndexPersistsAcrossCacheInstances() async throws {
        let payload = Data(repeating: 0x33, count: 48)
        let key = Digest.sha256Hex(payload)
        let first = ChannelRelayCache(root: directory, maxBytes: 1024, ttlSeconds: 3600)
        try await first.store(key: key, data: payload)

        let second = ChannelRelayCache(root: directory, maxBytes: 1024, ttlSeconds: 3600)
        let stats = await second.stats()
        XCTAssertEqual(stats.entries, 1)
        XCTAssertEqual(stats.bytes, 48)
        let fetched = await second.fetch(key: key)
        XCTAssertEqual(fetched, payload)
    }
}

// MARK: - Service-level ingest, watched folder, relay and mirror assist

final class ChannelRoundCServiceTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private var directory: URL!
    private var clock: ChannelTestClock!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-roundc-service-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = ChannelTestClock(fixedNow)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var root: URL { directory.appendingPathComponent("channels", isDirectory: true) }

    private func makeService(relayCache: ChannelRelayCache? = nil) -> ChannelService {
        let clock = self.clock!
        return ChannelService(
            root: root,
            ledgerURL: root.appendingPathComponent("index.json"),
            keyDirectory: directory.appendingPathComponent("vault/channels", isDirectory: true),
            contentKeyDirectory: directory.appendingPathComponent("vault/channels/content", isDirectory: true),
            segmentSeconds: 1,
            sink: nil,
            nodeID: "test-node",
            verifyWorkspace: directory.appendingPathComponent("sandboxes", isDirectory: true),
            relayCache: relayCache,
            now: { clock.date }
        )
    }

    private func request(_ verb: String,
                         _ build: (inout ChannelControlRequest) -> Void = { _ in }) -> ChannelControlRequest {
        var request = ChannelControlRequest(verb: verb)
        build(&request)
        return request
    }

    private func writeSourceMovie(to url: URL, seconds: Int = 2, fps: Int32 = 15,
                                  fileType: AVFileType = .mp4) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 180
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 180
            ]
        )
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let pool = adaptor.pixelBufferPool
        XCTAssertNotNil(pool)
        let frames = seconds * Int(fps)
        for frame in 0..<frames {
            let deadline = Date().addingTimeInterval(10)
            while !input.isReadyForMoreMediaData && Date() < deadline {
                usleep(2_000)
            }
            var buffer: CVPixelBuffer?
            guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer else {
                XCTFail("could not allocate a fixture pixel buffer")
                return
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                let height = CVPixelBufferGetHeight(buffer)
                let width = CVPixelBufferGetWidth(buffer)
                let pointer = base.assumingMemoryBound(to: UInt8.self)
                for row in 0..<height {
                    for column in 0..<width {
                        let offset = row * bytesPerRow + column * 4
                        pointer[offset] = UInt8((column + frame * 5) % 256)
                        pointer[offset + 1] = UInt8((row + frame * 3) % 256)
                        pointer[offset + 2] = UInt8((frame * 11) % 256)
                        pointer[offset + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let time = CMTime(value: CMTimeValue(frame), timescale: fps)
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: time))
        }
        input.markAsFinished()
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        XCTAssertEqual(finished.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
    }

    private func stageInboxVideo(channel: String, name: String = "clip.mp4",
                                 seconds: Int = 2) throws {
        let inbox = root.appendingPathComponent(channel, isDirectory: true)
            .appendingPathComponent("inbox", isDirectory: true)
        try writeSourceMovie(to: inbox.appendingPathComponent(name), seconds: seconds)
    }

    private struct Follower {
        let signing = Curve25519.Signing.PrivateKey()
        let sealing = Curve25519.KeyAgreement.PrivateKey()

        var signingText: String { MeshCrypto.base64URL(signing.publicKey.rawRepresentation) }
        var sealingText: String { MeshCrypto.base64URL(sealing.publicKey.rawRepresentation) }
    }

    private func follow(_ service: ChannelService, channel: String,
                        follower: Follower) async throws -> ChannelControlReport {
        let linkReport = try await service.control(request("link") { $0.channel = channel })
        let link = try XCTUnwrap(linkReport.link)
        var follow = ChannelFollowRequest(
            link: link, displayName: "Fan",
            signingKey: follower.signingText, sealingKey: follower.sealingText,
            nonce: MeshCrypto.randomToken(12),
            issuedAt: clock.date.ppxISO8601, signature: ""
        )
        follow.signature = try MeshCrypto.sign(
            body: ChannelCrypto.followSigningBody(follow), key: follower.signing
        )
        return try await service.control(request("subscribe") {
            $0.channel = channel
            $0.link = link
            $0.displayName = "Fan"
            $0.signingKey = follower.signingText
            $0.sealingKey = follower.sealingText
            $0.nonce = follow.nonce
            $0.issuedAt = follow.issuedAt
            $0.signature = follow.signature
        })
    }

    private func manifest(channel: String, video: String) throws -> ChannelManifest {
        let url = videoDirectory(channel: channel, video: video).appendingPathComponent("manifest.json")
        return try XCTUnwrap(NodeJSON.decode(ChannelManifest.self, from: Data(contentsOf: url)))
    }

    private func videoDirectory(channel: String, video: String) -> URL {
        root.appendingPathComponent(channel, isDirectory: true)
            .appendingPathComponent("videos", isDirectory: true)
            .appendingPathComponent(video, isDirectory: true)
    }

    private func contentKey(channel: String, video: String) -> Data {
        (try? Data(contentsOf: directory
            .appendingPathComponent("vault/channels/content", isDirectory: true)
            .appendingPathComponent("\(channel)--\(video).key"))) ?? Data()
    }

    private func ledger() throws -> ChannelLedgerState {
        let data = try Data(contentsOf: root.appendingPathComponent("index.json"))
        struct Envelope: Decodable { let payload: ChannelLedgerState }
        return try XCTUnwrap(NodeJSON.decode(Envelope.self, from: data)?.payload)
    }

    private func awaitChannelFailure(
        _ operation: () async throws -> Void,
        _ check: (ChannelFailure) -> Bool,
        _ label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("expected a ChannelFailure: \(label)", file: file, line: line)
        } catch let failure as ChannelFailure {
            XCTAssertTrue(check(failure), "\(label) got \(failure)", file: file, line: line)
        } catch {
            XCTFail("\(label) got a non-channel error: \(error)", file: file, line: line)
        }
    }

    private func isRefused(_ failure: ChannelFailure) -> Bool {
        if case .refused = failure { return true }
        return false
    }

    private func isNotFound(_ failure: ChannelFailure) -> Bool {
        if case .notFound = failure { return true }
        return false
    }

    private func isInvalid(_ failure: ChannelFailure) -> Bool {
        if case .invalid = failure { return true }
        return false
    }

    private func isTooLarge(_ failure: ChannelFailure) -> Bool {
        if case .tooLarge = failure { return true }
        return false
    }

    private func isFailed(_ failure: ChannelFailure) -> Bool {
        if case .failed = failure { return true }
        return false
    }

    private func verifyManifestSignature(_ manifest: ChannelManifest,
                                         channel: String, service: ChannelService) async throws {
        let snapshot = await service.snapshot()
        let publicKey = try XCTUnwrap(snapshot.channels.first(where: { $0.id == channel })?.publicKey)
        XCTAssertTrue(ChannelCrypto.verify(
            body: ChannelCrypto.manifestSigningBody(manifest),
            signature: manifest.signature, publicKey: publicKey
        ))
    }

    // MARK: Publish uses the golden encode and compressed cover

    func testPublishUsesMobileGoldenEncodeAndCompressedCover() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        try stageInboxVideo(channel: "demo")
        let report = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "clip.mp4"
            $0.coverAt = 1.2
        })
        XCTAssertEqual(report.status, "published")
        XCTAssertTrue(report.detail.contains("via transcode"))

        let manifest = try manifest(channel: "demo", video: "clip")
        try await verifyManifestSignature(manifest, channel: "demo", service: service)
        XCTAssertEqual(manifest.renditions.count, 1)
        let rendition = try XCTUnwrap(manifest.renditions.first)
        XCTAssertEqual(rendition.id, "r180p")
        XCTAssertEqual(rendition.width, 320)
        XCTAssertEqual(rendition.height, 180)
        XCTAssertEqual(rendition.bandwidth, 230_400)
        XCTAssertEqual(rendition.codecs, "avc1.640029")

        let coverURL = videoDirectory(channel: "demo", video: "clip").appendingPathComponent("cover.jpg")
        let coverData = try Data(contentsOf: coverURL)
        XCTAssertEqual(Array(coverData.prefix(2)), [0xFF, 0xD8])
        XCTAssertLessThanOrEqual(coverData.count, ChannelLimits.maximumCoverBytes)
        XCTAssertLessThanOrEqual(coverData.count, 80 * 1024)
        XCTAssertEqual(manifest.cover.bytes, coverData.count)
        XCTAssertEqual(manifest.cover.sha256, Digest.sha256Hex(coverData))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: coverData))
        XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        XCTAssertLessThanOrEqual(max(bitmap.pixelsWide, bitmap.pixelsHigh), 720)

        // Cover framing honours atSecond and the long-edge cap.
        let source = directory.appendingPathComponent("cover-source.mp4")
        try writeSourceMovie(to: source, seconds: 2)
        let earlyCover = try await ChannelTranscoder.coverJPEG(sourceURL: source, atSecond: 0)
        let lateCover = try await ChannelTranscoder.coverJPEG(sourceURL: source, atSecond: 1.5)
        let thumbCover = try await ChannelTranscoder.coverJPEG(
            sourceURL: source, maximumLongEdge: 120, atSecond: 0.5
        )
        let firstFrame = try XCTUnwrap(earlyCover)
        let lateFrame = try XCTUnwrap(lateCover)
        XCTAssertNotEqual(firstFrame, lateFrame)
        let thumb = try XCTUnwrap(thumbCover)
        let thumbBitmap = try XCTUnwrap(NSBitmapImageRep(data: thumb))
        XCTAssertLessThanOrEqual(max(thumbBitmap.pixelsWide, thumbBitmap.pixelsHigh), 120)
        XCTAssertLessThanOrEqual(thumb.count, ChannelLimits.maximumCoverBytes)
    }

    // MARK: External chunked ingest

    func testChunkedExternalIngestFastRemuxesConformingMP4() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        let fixture = directory.appendingPathComponent("fixture-fast.mp4")
        try writeSourceMovie(to: fixture, seconds: 2, fps: 15)
        let bytes = try Data(contentsOf: fixture)
        let uploadId = "fastremux12345"
        let chunkSize = max(1, bytes.count / 4)
        var offset = 0
        var stagingReports = 0
        var lastReport: ChannelControlReport?
        while offset < bytes.count {
            let end = min(bytes.count, offset + chunkSize)
            let slice = Data(bytes[offset..<end])
            let report = try await service.control(request("ingest_chunk") {
                $0.channel = "demo"
                $0.name = "clip.mp4"
                $0.uploadId = uploadId
                $0.uploadOffset = offset
                $0.uploadTotal = bytes.count
                $0.uploadData = slice.base64EncodedString()
                $0.title = "External Clip"
                $0.coverAt = 1.0
            })
            if end < bytes.count {
                XCTAssertEqual(report.ok, true)
                XCTAssertEqual(report.status, "staging")
                XCTAssertEqual(report.verb, "ingest_chunk")
                XCTAssertEqual(report.detail, "staged \(end) of \(bytes.count) bytes")
                stagingReports += 1
            }
            lastReport = report
            offset = end
        }
        XCTAssertGreaterThanOrEqual(stagingReports, 2)
        let report = try XCTUnwrap(lastReport)
        XCTAssertEqual(report.ok, true)
        XCTAssertEqual(report.verb, "ingest_chunk")
        XCTAssertEqual(report.status, "published")
        XCTAssertEqual(report.video, "external-clip")
        XCTAssertTrue(report.detail.contains("via fast_remux"), report.detail)
        XCTAssertTrue(report.detail.contains("the manifest is signed"), report.detail)

        let manifest = try manifest(channel: "demo", video: "external-clip")
        try await verifyManifestSignature(manifest, channel: "demo", service: service)
        XCTAssertEqual(manifest.title, "External Clip")
        XCTAssertEqual(manifest.renditions.count, 1)
        let rendition = try XCTUnwrap(manifest.renditions.first)
        XCTAssertEqual(rendition.id, "r180p")
        XCTAssertEqual(rendition.width, 320)
        XCTAssertEqual(rendition.height, 180)
        XCTAssertTrue(rendition.codecs.hasPrefix("avc1."), rendition.codecs)
        XCTAssertFalse(rendition.codecs.contains("mp4a.40.2"))
        XCTAssertFalse(rendition.segments.isEmpty)
        XCTAssertEqual(rendition.playlist, "r180p/media.m3u8")

        let folder = videoDirectory(channel: "demo", video: "external-clip")
        let key = contentKey(channel: "demo", video: "external-clip")
        XCTAssertEqual(key.count, 32)
        let firstSegment = try XCTUnwrap(rendition.segments.first)
        let segmentData = try Data(contentsOf: folder.appendingPathComponent(firstSegment.name))
        XCTAssertEqual(Digest.sha256Hex(segmentData), firstSegment.sha256)
        let plaintext = try ChannelCrypto.openSegment(segmentData, contentKey: key)
        XCTAssertFalse(plaintext.isEmpty)
        XCTAssertNotEqual(plaintext, segmentData)

        let initData = try Data(contentsOf: folder.appendingPathComponent(rendition.`init`.name))
        XCTAssertEqual(Digest.sha256Hex(initData), rendition.`init`.sha256)

        let coverData = try Data(contentsOf: folder.appendingPathComponent("cover.jpg"))
        XCTAssertEqual(Array(coverData.prefix(2)), [0xFF, 0xD8])
        XCTAssertLessThanOrEqual(coverData.count, ChannelLimits.maximumCoverBytes)

        let snapshot = await service.snapshot()
        let card = try XCTUnwrap(snapshot.videos.first(where: { $0.id == "external-clip" }))
        XCTAssertEqual(card.sourceName, "clip.mp4")
        XCTAssertGreaterThan(card.segmentCount, 0)

        // Staged files and metadata are gone after the final chunk.
        let ingestDir = root.appendingPathComponent("demo/ingest", isDirectory: true)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: ingestDir.path)) ?? []
        XCTAssertTrue(
            leftovers.filter { $0.hasPrefix(".upload-") || $0.hasPrefix("upload-") }.isEmpty,
            "leftover staging files: \(leftovers)"
        )
    }

    func testChunkedIngestRefusesBadUploadsAndCleansStaging() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        let tiny = Data("abc".utf8).base64EncodedString()

        func ingest(channel: String = "demo", name: String = "clip.mp4",
                    uploadId: String = "upload12345", offset: Int = 0,
                    total: Int = 3, data: String? = nil,
                    title: String? = nil, coverAt: Double? = nil) -> ChannelControlRequest {
            request("ingest_chunk") {
                $0.channel = channel
                $0.name = name
                $0.uploadId = uploadId
                $0.uploadOffset = offset
                $0.uploadTotal = total
                $0.uploadData = data ?? tiny
                $0.title = title
                $0.coverAt = coverAt
            }
        }

        await awaitChannelFailure({
            _ = try await service.control(request("ingest_chunk"))
        }, isInvalid, "missing fields")

        await awaitChannelFailure({
            _ = try await service.control(ingest(uploadId: "short"))
        }, isInvalid, "short uploadId")
        await awaitChannelFailure({
            _ = try await service.control(ingest(uploadId: "bad id with space"))
        }, isInvalid, "uploadId space")
        await awaitChannelFailure({
            _ = try await service.control(ingest(name: "../escape.mp4", data: nil))
        }, isRefused, "traversal name")
        await awaitChannelFailure({
            _ = try await service.control(ingest(name: "notes.txt"))
        }, isRefused, "unsupported extension")
        await awaitChannelFailure({
            _ = try await service.control(ingest(total: 0))
        }, isTooLarge, "zero total")
        await awaitChannelFailure({
            _ = try await service.control(ingest(total: ChannelLimits.maximumIngestBytes + 1))
        }, isTooLarge, "total over ingest cap")
        await awaitChannelFailure({
            _ = try await service.control(ingest(offset: -1))
        }, isInvalid, "negative offset")
        await awaitChannelFailure({
            _ = try await service.control(ingest(offset: 3))
        }, isInvalid, "offset at total")
        await awaitChannelFailure({
            _ = try await service.control(ingest(data: "!!!not-base64!!!"))
        }, isInvalid, "malformed base64")
        await awaitChannelFailure({
            _ = try await service.control(ingest(data: ""))
        }, isInvalid, "empty data")
        await awaitChannelFailure({
            _ = try await service.control(ingest(total: 2))
        }, isInvalid, "chunk past total")

        let oversize = Data(repeating: 0x11, count: ChannelLimits.maximumIngestChunkBytes + 1)
        await awaitChannelFailure({
            _ = try await service.control(ingest(
                uploadId: "oversize12345", total: oversize.count,
                data: oversize.base64EncodedString()
            ))
        }, isTooLarge, "chunk over per-request cap")

        await awaitChannelFailure({
            _ = try await service.control(ingest(channel: "ghost"))
        }, isNotFound, "unknown channel")

        // No staged metadata for a non-zero offset upload.
        await awaitChannelFailure({
            _ = try await service.control(ingest(
                uploadId: "nometa12345", offset: 1, total: 3,
                data: Data("bc".utf8).base64EncodedString()
            ))
        }, isInvalid, "missing staged upload")

        // Staged chunk bookkeeping: first chunk accepted, then mismatches.
        let first = try await service.control(ingest(
            uploadId: "stage12345", offset: 0, total: 10,
            data: Data("abcd".utf8).base64EncodedString()
        ))
        XCTAssertEqual(first.status, "staging")
        XCTAssertEqual(first.detail, "staged 4 of 10 bytes")
        await awaitChannelFailure({
            _ = try await service.control(ingest(
                uploadId: "stage12345", offset: 5, total: 10,
                data: Data("efg".utf8).base64EncodedString()
            ))
        }, isRefused, "offset mismatch")
        await awaitChannelFailure({
            _ = try await service.control(ingest(
                name: "other.mp4", uploadId: "stage12345", offset: 4, total: 10,
                data: Data("efghij".utf8).base64EncodedString()
            ))
        }, isRefused, "name mismatch")
        // Completing with garbage bytes fails at probe time and cleans staging.
        await awaitChannelFailure({
            _ = try await service.control(ingest(
                uploadId: "stage12345", offset: 4, total: 10,
                data: Data("efghij".utf8).base64EncodedString()
            ))
        }, isInvalid, "garbage upload")

        // Non-standard containers are recognised but honestly refused: no demuxer.
        var mkv = Data([0x1A, 0x45, 0xDF, 0xA3])
        mkv.append(Data("matroska".utf8))
        mkv.append(Data(repeating: 0x22, count: 64))
        await awaitChannelFailure({
            _ = try await service.control(request("ingest_chunk") {
                $0.channel = "demo"
                $0.name = "movie.mkv"
                $0.uploadId = "mkvstage12345"
                $0.uploadOffset = 0
                $0.uploadTotal = mkv.count
                $0.uploadData = mkv.base64EncodedString()
            })
        }, { failure in
            guard case let .invalid(detail) = failure else { return false }
            return detail.contains("mkv container needs a demuxer this node does not bundle")
        }, "mkv honest refusal")

        let ingestDir = root.appendingPathComponent("demo/ingest", isDirectory: true)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: ingestDir.path)) ?? []
        XCTAssertTrue(
            leftovers.filter { $0.hasPrefix(".upload-") || $0.hasPrefix("upload-") }.isEmpty,
            "leftover staging files: \(leftovers)"
        )
    }

    // MARK: Watched folder zero-copy import

    func testWatchedFolderImportsInPlaceAndDedupes() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        let fixture = directory.appendingPathComponent("watched-fixture.mp4")
        try writeSourceMovie(to: fixture, seconds: 2)
        let external = directory.appendingPathComponent("external-clips", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let alpha = external.appendingPathComponent("alpha.mp4")
        try FileManager.default.copyItem(at: fixture, to: alpha)

        let linked = try await service.control(request("set_watched_folder") {
            $0.channel = "demo"
            $0.path = external.path
        })
        XCTAssertEqual(linked.ok, true)
        XCTAssertEqual(linked.status, "linked")
        XCTAssertTrue(linked.detail.contains("watched folder 'external-clips' linked"))
        XCTAssertFalse(linked.detail.contains(external.path))
        let booked = await service.snapshot()
        XCTAssertEqual(booked.channels.first?.watchedFolderName, "external-clips")

        let first = try await service.control(request("scan_watched_folder") { $0.channel = "demo" })
        XCTAssertEqual(first.status, "scanned")
        XCTAssertEqual(first.issued, 1)
        XCTAssertTrue(first.detail.contains("imported 1 file(s) from the watched folder in place"), first.detail)

        // Zero-copy: the external source stays put and nothing enters the inbox.
        XCTAssertTrue(FileManager.default.fileExists(atPath: alpha.path))
        let inbox = root.appendingPathComponent("demo/inbox", isDirectory: true)
        let inboxEntries = (try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []
        XCTAssertTrue(inboxEntries.isEmpty)

        let alphaManifest = try manifest(channel: "demo", video: "alpha")
        try await verifyManifestSignature(alphaManifest, channel: "demo", service: service)
        XCTAssertEqual(alphaManifest.title, "alpha")

        let state = try ledger()
        let folder = try XCTUnwrap(state.channels.first(where: { $0.id == "demo" })?.watchedFolder)
        XCTAssertEqual(folder.displayName, "external-clips")
        XCTAssertFalse(folder.bookmark.isEmpty)
        XCTAssertNotEqual(folder.bookmark, external.path)
        XCTAssertEqual(folder.imported.map(\.name), ["alpha.mp4"])
        XCTAssertEqual(folder.imported.first?.video, "alpha")
        XCTAssertEqual(folder.imported.first?.size, ChannelSourcePath.size(of: alpha))
        XCTAssertNotNil(folder.lastScanAt)
        XCTAssertTrue(state.audit.contains(where: {
            $0.channel == "demo" && $0.action == "scan_watched_folder" && $0.outcome == "imported 1"
        }))

        let ledgerAttrs = try FileManager.default.attributesOfItem(
            atPath: root.appendingPathComponent("index.json").path
        )
        let ledgerPerms = (ledgerAttrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        XCTAssertEqual(ledgerPerms & 0o777, 0o600)

        // Second scan finds nothing new; no duplicate publication.
        let second = try await service.control(request("scan_watched_folder") { $0.channel = "demo" })
        XCTAssertEqual(second.status, "scanned")
        XCTAssertEqual(second.issued, 0)
        XCTAssertEqual(second.detail, "no new files in the watched folder")
        var snapshot = await service.snapshot()
        XCTAssertEqual(snapshot.videos.filter { $0.channel == "demo" }.count, 1)

        // A new .mov dropped in the folder is imported on the next scan.
        let beta = external.appendingPathComponent("beta.mov")
        try writeSourceMovie(to: beta, seconds: 2, fileType: .mov)
        let third = try await service.control(request("scan_watched_folder") { $0.channel = "demo" })
        XCTAssertEqual(third.issued, 1)
        snapshot = await service.snapshot()
        XCTAssertEqual(snapshot.videos.filter { $0.channel == "demo" }.count, 2)
        XCTAssertEqual(try ledger().channels.first?.watchedFolder?.imported.map(\.name), ["alpha.mp4", "beta.mov"])

        // A symlink in the folder is skipped; unsupported files are ignored.
        let sneaky = external.appendingPathComponent("sneaky.mp4")
        try FileManager.default.createSymbolicLink(at: sneaky, withDestinationURL: alpha)
        try Data("notes".utf8).write(to: external.appendingPathComponent("notes.txt"))
        await awaitChannelFailure({
            _ = try await service.control(request("scan_watched_folder") { $0.channel = "demo" })
        }, { failure in
            guard case let .failed(detail) = failure else { return false }
            return detail.contains("skipped sneaky.mp4") && !detail.contains(external.path)
        }, "symlink skipped without path leak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: alpha.path))

        // Clearing unlinks the folder; published videos stay available.
        let cleared = try await service.control(request("clear_watched_folder") { $0.channel = "demo" })
        XCTAssertEqual(cleared.status, "unlinked")
        let afterClear = await service.snapshot()
        XCTAssertNil(afterClear.channels.first?.watchedFolderName)
        XCTAssertEqual(afterClear.videos.filter { $0.channel == "demo" }.count, 2)
        await awaitChannelFailure({
            _ = try await service.control(request("scan_watched_folder") { $0.channel = "demo" })
        }, isInvalid, "scan without watched folder")

        await awaitChannelFailure({
            _ = try await service.control(request("set_watched_folder") {
                $0.channel = "demo"
                $0.path = "relative/folder"
            })
        }, isInvalid, "relative watched path")
        await awaitChannelFailure({
            _ = try await service.control(request("set_watched_folder") {
                $0.channel = "demo"
                $0.path = directory.appendingPathComponent("does-not-exist").path
            })
        }, isNotFound, "missing watched folder")
        let plainFile = directory.appendingPathComponent("plain.txt")
        try Data("x".utf8).write(to: plainFile)
        await awaitChannelFailure({
            _ = try await service.control(request("set_watched_folder") {
                $0.channel = "demo"
                $0.path = plainFile.path
            })
        }, isNotFound, "file is not a folder")
        await awaitChannelFailure({
            _ = try await service.control(request("clear_watched_folder") { $0.channel = "ghost" })
        }, isNotFound, "clear unknown channel")
    }

    // MARK: Relay-first coordination and mirror assistance

    private func announce(
        _ service: ChannelService, channel: String, video: String,
        key: Curve25519.Signing.PrivateKey, endpoints: [String], segmentsDigest: String
    ) async throws -> ChannelControlReport {
        let publicKey = MeshCrypto.base64URL(key.publicKey.rawRepresentation)
        let issued = clock.date
        let expires = issued.addingTimeInterval(600)
        var announcement = ChannelMirrorAnnouncement(
            mirror: MeshCrypto.fingerprint(publicKeyBase64URL: publicKey),
            channel: channel, video: video, segmentsDigest: segmentsDigest,
            endpointsDigest: Digest.sha256Hex(Data(endpoints.joined(separator: ",").utf8)),
            endpoints: endpoints, issuedAt: issued.ppxISO8601,
            expiresAt: expires.ppxISO8601, publicKey: publicKey, signature: ""
        )
        announcement.signature = try MeshCrypto.sign(
            body: ChannelCrypto.mirrorSigningBody(announcement), key: key
        )
        return try await service.control(request("announce_mirror") {
            $0.channel = channel
            $0.video = video
            $0.publicKey = publicKey
            $0.endpoints = endpoints
            $0.segmentsDigest = segmentsDigest
            $0.issuedAt = announcement.issuedAt
            $0.expiresAt = announcement.expiresAt
            $0.signature = announcement.signature
        })
    }

    private func trust(_ service: ChannelService, key: Curve25519.Signing.PrivateKey,
                       displayName: String) async throws {
        _ = try await service.control(request("trust_mirror") {
            $0.publicKey = MeshCrypto.base64URL(key.publicKey.rawRepresentation)
            $0.displayName = displayName
        })
    }

    func testRelayFirstCoordinationOrdersLANRelayDirectAndMasksByDefault() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        try stageInboxVideo(channel: "demo")
        _ = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "clip.mp4"
        })
        let manifest = try manifest(channel: "demo", video: "clip")
        let lanKey = Curve25519.Signing.PrivateKey()
        let relayKey = Curve25519.Signing.PrivateKey()
        let directKey = Curve25519.Signing.PrivateKey()
        try await trust(service, key: lanKey, displayName: "LAN mirror")
        try await trust(service, key: relayKey, displayName: "Relay mirror")
        try await trust(service, key: directKey, displayName: "Direct mirror")

        _ = try await announce(
            service, channel: "demo", video: "clip", key: directKey,
            endpoints: ["https://mirror.example.com"], segmentsDigest: manifest.merkleRoot
        )
        _ = try await announce(
            service, channel: "demo", video: "clip", key: relayKey,
            endpoints: ["https://relay.popopx.im"], segmentsDigest: manifest.merkleRoot
        )
        _ = try await announce(
            service, channel: "demo", video: "clip", key: lanKey,
            endpoints: ["http://192.168.1.9:9000"], segmentsDigest: manifest.merkleRoot
        )

        // Default: relay-first masking keeps public direct out of coordination.
        let masked = try await service.coordination(channel: "demo", video: "clip")
        XCTAssertEqual(masked.mirrors.map(\.endpoint), [
            "http://192.168.1.9:9000", "https://relay.popopx.im"
        ])
        XCTAssertEqual(masked.mirrors.compactMap(\.transport), ["lan", "relay"])
        let defaultSnapshot = await service.snapshot()
        XCTAssertEqual(defaultSnapshot.channels.first?.allowPublicDirect, false)
        XCTAssertEqual(defaultSnapshot.mirrors.count, 3)
        XCTAssertEqual(defaultSnapshot.mirrors.compactMap(\.announcements).reduce(0, +), 3)

        // Explicit opt-in lists public direct last.
        let enabled = try await service.control(request("set_direct_connect") {
            $0.channel = "demo"
            $0.enabled = true
        })
        XCTAssertEqual(enabled.status, "on")
        let unmasked = try await service.coordination(channel: "demo", video: "clip")
        XCTAssertEqual(unmasked.mirrors.map(\.endpoint), [
            "http://192.168.1.9:9000", "https://relay.popopx.im", "https://mirror.example.com"
        ])
        XCTAssertEqual(unmasked.mirrors.compactMap(\.transport), ["lan", "relay", "direct"])

        // Turning it back off restores masking.
        let disabled = try await service.control(request("set_direct_connect") {
            $0.channel = "demo"
            $0.enabled = false
        })
        XCTAssertEqual(disabled.status, "off")
        let remasked = try await service.coordination(channel: "demo", video: "clip")
        XCTAssertEqual(remasked.mirrors.count, 2)
        XCTAssertTrue(remasked.mirrors.allSatisfy { $0.transport != "direct" })
        let state = try ledger()
        XCTAssertEqual(
            state.audit.filter { $0.action == "set_direct_connect" }.map(\.outcome),
            ["on", "off"]
        )

        // Mirror announcements carrying a public literal IP are refused.
        await awaitChannelFailure({
            _ = try await announce(
                service, channel: "demo", video: "clip", key: directKey,
                endpoints: ["http://8.8.8.8:9000"], segmentsDigest: manifest.merkleRoot
            )
        }, { failure in
            guard case let .refused(detail) = failure else { return false }
            return detail.contains("must not publish a public literal IP address")
        }, "public IPv4 literal in announcement")
        await awaitChannelFailure({
            _ = try await announce(
                service, channel: "demo", video: "clip", key: directKey,
                endpoints: ["http://[2001:4860::8888]:9000"], segmentsDigest: manifest.merkleRoot
            )
        }, isRefused, "public IPv6 literal in announcement")
        // The previous signed direct announcement survives the refused update.
        let stillThree = try await service.coordination(channel: "demo", video: "clip")
        XCTAssertEqual(stillThree.mirrors.count, 2, "masked default after refused updates")
    }

    func testMirrorAssistOnlyReleasesToActiveFollowersOfTheChannel() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        _ = try await service.control(request("create_channel") { $0.channel = "other" })
        try stageInboxVideo(channel: "demo")
        _ = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "clip.mp4"
        })
        try stageInboxVideo(channel: "other")
        _ = try await service.control(request("publish") {
            $0.channel = "other"
            $0.name = "clip.mp4"
        })
        let demoManifest = try manifest(channel: "demo", video: "clip")
        let otherManifest = try manifest(channel: "other", video: "clip")

        let demoMirror = Curve25519.Signing.PrivateKey()
        let otherMirror = Curve25519.Signing.PrivateKey()
        try await trust(service, key: demoMirror, displayName: "Demo LAN")
        try await trust(service, key: otherMirror, displayName: "Other LAN")
        _ = try await announce(
            service, channel: "demo", video: "clip", key: demoMirror,
            endpoints: ["http://192.168.1.9:9000"], segmentsDigest: demoManifest.merkleRoot
        )
        _ = try await announce(
            service, channel: "other", video: "clip", key: otherMirror,
            endpoints: ["http://192.168.1.77:9000"], segmentsDigest: otherManifest.merkleRoot
        )

        let follower = Follower()
        let followed = try await follow(service, channel: "demo", follower: follower)
        let token = try XCTUnwrap(followed.token)

        let assist = try await service.mirrorAssist(
            channel: "demo", video: "clip", token: token
        )
        XCTAssertEqual(assist.schema, "popopx.channel.mirror.assist.v1")
        XCTAssertEqual(assist.channel, "demo")
        XCTAssertEqual(assist.video, "clip")
        XCTAssertEqual(assist.audience, "channel-followers")
        XCTAssertEqual(assist.mirrors.map(\.endpoint), ["http://192.168.1.9:9000"])
        let demoCoordination = try await service.coordination(channel: "demo", video: "clip")
        XCTAssertEqual(assist.mirrors, demoCoordination.mirrors)

        // No subscriber list or cross-channel endpoint can appear in the payload.
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: NodeJSON.encoder().encode(assist)) as? [String: Any]
        )
        XCTAssertEqual(
            Set(json.keys),
            ["schema", "channel", "video", "audience", "mirrors", "servedAt"]
        )
        let raw = String(decoding: try NodeJSON.encoder().encode(assist), as: UTF8.self)
        XCTAssertFalse(raw.contains("192.168.1.77"))
        XCTAssertFalse(raw.contains("subscribers"))
        XCTAssertFalse(raw.contains(follower.signingText))

        await awaitChannelFailure({
            _ = try await service.mirrorAssist(channel: "other", video: "clip", token: token)
        }, isRefused, "cross-channel token")
        await awaitChannelFailure({
            _ = try await service.mirrorAssist(channel: "demo", video: "clip", token: "")
        }, isRefused, "empty token")
        await awaitChannelFailure({
            _ = try await service.mirrorAssist(channel: "demo", video: "clip", token: "not-a-token")
        }, isRefused, "malformed token")
        await awaitChannelFailure({
            _ = try await service.mirrorAssist(channel: "demo", video: "ghost", token: token)
        }, isNotFound, "unknown video")

        _ = try await service.control(request("revoke_subscriber") {
            $0.channel = "demo"
            $0.publicKey = follower.signingText
        })
        await awaitChannelFailure({
            _ = try await service.mirrorAssist(channel: "demo", video: "clip", token: token)
        }, isRefused, "revoked follower token")
    }

    // MARK: Verified relay proof feeds the ciphertext cache

    func testVerifiedRelayProofIsCachedAsCiphertextOnlyWhenVerified() async throws {
        let cacheRoot = directory.appendingPathComponent("relay-cache", isDirectory: true)
        let cache = ChannelRelayCache(
            root: cacheRoot,
            maxBytes: ChannelLimits.relayCacheMaxBytes,
            ttlSeconds: ChannelLimits.relayCacheTTLSeconds
        )
        let service = makeService(relayCache: cache)
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        try stageInboxVideo(channel: "demo")
        _ = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "clip.mp4"
        })
        let manifest = try manifest(channel: "demo", video: "clip")
        let segment = try XCTUnwrap(manifest.renditions.first?.segments.first)
        let follower = Follower()
        _ = try await follow(service, channel: "demo", follower: follower)
        _ = try await service.control(request("set_compute_tipping") {
            $0.channel = "demo"
            $0.enabled = true
        })
        let taskReport = try await service.control(request("publish_task") {
            $0.channel = "demo"
            $0.video = "clip"
            $0.kind = "relay_segment"
            $0.segment = segment.name
            $0.reward = "Thanks badge"
            $0.rewardDays = 30
        })
        let taskID = try XCTUnwrap(taskReport.status)

        let ciphertext = try Data(contentsOf: videoDirectory(channel: "demo", video: "clip")
            .appendingPathComponent(segment.name))
        var proof = ChannelProofRequest(
            task: taskID, channel: "demo", worker: follower.signingText,
            outputSha256: Digest.sha256Hex(ciphertext), outputBytes: ciphertext.count,
            at: clock.date.ppxISO8601,
            outputBase64: MeshCrypto.base64URL(ciphertext), signature: ""
        )
        proof.signature = try MeshCrypto.sign(
            body: ChannelCrypto.proofSigningBody(proof), key: follower.signing
        )
        let outcome = try await service.submitProof(proof)
        XCTAssertTrue(outcome.ok)
        XCTAssertEqual(outcome.status, "verified")

        let key = Digest.sha256Hex(ciphertext)
        let cached = await cache.fetch(key: key)
        XCTAssertEqual(cached, ciphertext, "the relay cache stores the exact sealed ciphertext")
        var stats = await cache.stats()
        XCTAssertEqual(stats.entries, 1)
        XCTAssertEqual(stats.bytes, ciphertext.count)
        XCTAssertEqual(stats.hits, 1)
        XCTAssertEqual(stats.misses, 0)

        // A rejected tampered proof never enters the cache.
        let second = try await service.control(request("publish_task") {
            $0.channel = "demo"
            $0.video = "clip"
            $0.kind = "relay_segment"
            $0.segment = segment.name
            $0.reward = "Retry"
        })
        let secondID = try XCTUnwrap(second.status)
        let tampered = ciphertext + Data([0x00])
        var badProof = ChannelProofRequest(
            task: secondID, channel: "demo", worker: follower.signingText,
            outputSha256: Digest.sha256Hex(tampered), outputBytes: tampered.count,
            at: clock.date.ppxISO8601,
            outputBase64: MeshCrypto.base64URL(tampered), signature: ""
        )
        badProof.signature = try MeshCrypto.sign(
            body: ChannelCrypto.proofSigningBody(badProof), key: follower.signing
        )
        let rejected = try await service.submitProof(badProof)
        XCTAssertFalse(rejected.ok)
        XCTAssertEqual(rejected.status, "rejected")
        let missing = await cache.fetch(key: Digest.sha256Hex(tampered))
        XCTAssertNil(missing)
        stats = await cache.stats()
        XCTAssertEqual(stats.entries, 1)
        XCTAssertEqual(stats.misses, 1)
    }
}
