import XCTest
@testable import PopopxMacNode

/// Packet-table parsing and the real ffprobe keyframe path used by the
/// watermark planner. The regression this guards: plain `-of csv` rows carry a
/// leading `packet,` section column, and reading flags from field 1 returned
/// zero keyframes on real output.
final class ENGFFmpegTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("eng-ffmpeg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testParsePacketTableReadsPlainCsvRows() {
        let csv = """
        0.000000,K__
        0.033367,__
        0.066733,__
        1.000000,K__
        1.033367,__
        """
        XCTAssertEqual(ENGFFmpeg.parsePacketTable(csv), [0.0, 1.0])
    }

    func testParsePacketTableToleratesTheLegacyLeadingPacketColumn() {
        let csv = """
        packet,0.000000,K__
        packet,0.033367,__
        packet,0.066733,__
        packet,1.000000,K__
        packet,1.033367,__
        """
        XCTAssertEqual(
            ENGFFmpeg.parsePacketTable(csv), [0.0, 1.0],
            "ffprobe's `-of csv` prefixes rows with the `packet` section column")
    }

    func testParsePacketTableSortsRowsAndDropsMalformedOnes() {
        let csv = """
        packet,2.000000,K__
        0.500000,K__
        packet,1.000000,K__
        packet,N/A,K__
        packet,not-a-number,K__
        gossip,0.250000,K__
        0.250000,__
        """
        XCTAssertEqual(ENGFFmpeg.parsePacketTable(csv), [0.5, 1.0, 2.0])
    }

    func testParsePacketTableEmptyAndNonKeyframeOnlyRows() {
        XCTAssertEqual(ENGFFmpeg.parsePacketTable(""), [])
        XCTAssertEqual(
            ENGFFmpeg.parsePacketTable("0.000000,__\npacket,0.033367,__\n"),
            []
        )
    }

    /// Real ffprobe integration: generate a clip with a known GOP, ask ffprobe
    /// for the packet table, and require every keyframe to come back — both
    /// from `-of csv=p=0` and from the legacy `packet,` prefixed rows.
    func testRealFFprobeKeyframeTimesExtractsEveryKeyframe() async throws {
        let ffmpeg = try XCTUnwrap(
            Shell.which("ffmpeg"),
            "ffmpeg is required for the real keyframe integration test")
        let ffprobe = try XCTUnwrap(
            Shell.which("ffprobe"),
            "ffprobe is required for the real keyframe integration test")
        let directory = try makeDirectory()
        let input = directory.appendingPathComponent("keyframes.mp4")
        let generated = await Shell.run(
            ffmpeg,
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-f", "lavfi", "-i", "testsrc=duration=2:size=160x90:rate=10",
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                "-g", "10", "-keyint_min", "10", "-sc_threshold", "0",
                input.path
            ],
            timeout: 60
        )
        XCTAssertTrue(generated.succeeded, generated.combinedOutput)

        let (times, error) = await ENGFFmpeg.keyframeTimes(ffprobe: ffprobe, input: input)
        XCTAssertEqual(error, "")
        XCTAssertGreaterThanOrEqual(times.count, 2, "expected keyframes at 0s and 1s, got \(times)")
        XCTAssertEqual(times, times.sorted(), "keyframe times must be ordered")
        XCTAssertEqual(times.first ?? -1, 0.0, accuracy: 0.05)
        XCTAssertTrue(times.contains { abs($0 - 1.0) < 0.05 }, "expected a keyframe near 1.0s: \(times)")
        for time in times {
            XCTAssertTrue(time.isFinite)
            XCTAssertGreaterThanOrEqual(time, 0)
        }

        // The legacy plain `-of csv` form really does carry the section prefix.
        let legacy = await Shell.run(
            ffprobe,
            [
                "-v", "error", "-select_streams", "v",
                "-show_entries", "packet=pts_time,flags",
                "-of", "csv", input.path
            ],
            timeout: 30
        )
        XCTAssertTrue(legacy.succeeded, legacy.combinedOutput)
        XCTAssertTrue(
            legacy.stdout.split(separator: "\n").contains { $0.hasPrefix("packet,") },
            "fixture must exercise the legacy prefixed rows: \(legacy.stdout.prefix(200))")
        XCTAssertEqual(
            ENGFFmpeg.parsePacketTable(legacy.stdout), times,
            "both CSV shapes must produce the same keyframe schedule")

        let plain = await Shell.run(
            ffprobe,
            [
                "-v", "error", "-select_streams", "v",
                "-show_entries", "packet=pts_time,flags",
                "-of", "csv=p=0", input.path
            ],
            timeout: 30
        )
        XCTAssertTrue(plain.succeeded, plain.combinedOutput)
        XCTAssertFalse(
            plain.stdout.split(separator: "\n").contains { $0.hasPrefix("packet,") },
            "`-of csv=p=0` must not emit the section column")
        XCTAssertEqual(ENGFFmpeg.parsePacketTable(plain.stdout), times)
    }
}
