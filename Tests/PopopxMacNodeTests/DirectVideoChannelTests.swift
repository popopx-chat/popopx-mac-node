//
//  DirectVideoChannelTests.swift
//  PopopxMacNodeTests — native direct video channel contract.
//
//  These tests exercise the real DirectVideoChannelService actor through its
//  HTTP-shaped `handle(...)` entry point, the watermark approval workflow, the
//  ChannelService publication bridge and the POSIX DirectVideoChannelServer.
//

import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
import CryptoKit
import Darwin
@testable import PopopxMacNode

private final class DirectChannelTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) {
        self.current = date
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    var ms: Int {
        Int(now.timeIntervalSince1970 * 1_000)
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }

    func set(_ date: Date) {
        lock.lock()
        current = date
        lock.unlock()
    }
}

private enum DirectFixture {
    static let serviceId = "svc-direct-01"
    static let displayName = "客厅频道"
    static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    static let fixedMs = 1_800_000_000_000
    static let publishedMs = 1_800_000_000_123
    static let defaultManifest = String(repeating: "a", count: 64)

    static let initData = Data("init-segment-bytes-0001".utf8)
    static let segment0Data = Data(repeating: 0x11, count: 120)
    static let segment1Data = Data(repeating: 0x22, count: 96)
    static let coverData = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0x7A, count: 32)

    static let playlist = [
        "#EXTM3U",
        "#EXT-X-VERSION:7",
        "#EXT-X-TARGETDURATION:2",
        "#EXT-X-MEDIA-SEQUENCE:0",
        "#EXT-X-MAP:URI=\"init.mp4\"",
        "#EXTINF:2.000,",
        "seg0.m4s",
        "#EXTINF:2.000,",
        "seg1.m4s",
        "#EXT-X-ENDLIST"
    ].joined(separator: "\n")

    static func rendition(
        id: String = "r720",
        initName: String = "init.mp4",
        segmentNames: [String] = ["seg0.m4s", "seg1.m4s"]
    ) -> DirectChannelRenditionRegistration {
        DirectChannelRenditionRegistration(
            id: id,
            width: 1280,
            height: 720,
            bandwidth: 2_400_000,
            codecs: "avc1.64001f,mp4a.40.2",
            frameRate: 30,
            initName: initName,
            segmentNames: segmentNames,
            segmentDurationMs: 2_000
        )
    }

    static func registration(
        videoID: String,
        title: String = "示例视频",
        description: String = "",
        channelID: String = "direct",
        durationMs: Int = 4_000,
        hasAudio: Bool = true,
        watermark: DirectChannelWatermarkInfo? = nil,
        manifestSha256: String? = DirectFixture.defaultManifest,
        publishedAtMs: Int? = nil,
        renditions: [DirectChannelRenditionRegistration]? = nil
    ) -> DirectChannelVideoRegistration {
        DirectChannelVideoRegistration(
            videoID: videoID,
            channelID: channelID,
            title: title,
            description: description,
            durationMs: durationMs,
            hasAudio: hasAudio,
            renditions: renditions ?? [DirectFixture.rendition()],
            watermark: watermark,
            manifestSha256: manifestSha256,
            publishedAtMs: publishedAtMs
        )
    }

    static func writeSampleMedia(to directory: URL, includeCover: Bool = true) throws {
        let renditionDirectory = directory.appendingPathComponent("r720", isDirectory: true)
        try FileManager.default.createDirectory(at: renditionDirectory, withIntermediateDirectories: true)
        try Data(playlist.utf8).write(to: renditionDirectory.appendingPathComponent("media.m3u8"))
        try initData.write(to: renditionDirectory.appendingPathComponent("init.mp4"))
        try segment0Data.write(to: renditionDirectory.appendingPathComponent("seg0.m4s"))
        try segment1Data.write(to: renditionDirectory.appendingPathComponent("seg1.m4s"))
        if includeCover {
            try coverData.write(to: directory.appendingPathComponent("cover.jpg"))
        }
    }

    static func registerSampleVideo(
        on service: DirectVideoChannelService,
        videoID: String,
        title: String,
        description: String = "",
        channelID: String = "direct",
        durationMs: Int = 4_000,
        hasAudio: Bool = true,
        watermark: DirectChannelWatermarkInfo? = nil,
        manifestSha256: String? = DirectFixture.defaultManifest,
        publishedAtMs: Int? = nil
    ) async throws -> DirectChannelVideoSummary {
        let staging = try await service.beginStaging(videoID: videoID)
        do {
            try writeSampleMedia(to: staging)
            let registration = DirectFixture.registration(
                videoID: videoID,
                title: title,
                description: description,
                channelID: channelID,
                durationMs: durationMs,
                hasAudio: hasAudio,
                watermark: watermark,
                manifestSha256: manifestSha256,
                publishedAtMs: publishedAtMs
            )
            return try await service.commitStaging(
                registration: registration, stagingDirectory: staging
            )
        } catch {
            await service.discardStaging(staging)
            throw error
        }
    }
}

private final class DirectWorkflowRecorder: @unchecked Sendable {
    enum EmbedMode {
        case writeFiles
        case fail
        case missingFiles
    }

    struct PublishCall {
        let sourceName: String
        let channelID: String
        let title: String
        let description: String
        let requestedVideo: String?
        let watermark: DirectChannelWatermarkInfo
    }

    static let traceData = Data("{\"trace\":\"ok\"}\n".utf8)
    static let publishDetail = "published watermarked video"
    static let publishManifest = String(repeating: "c", count: 64)

    private let outputDirectory: URL
    private let direct: DirectVideoChannelService?
    private let lock = NSLock()
    private var mode: EmbedMode = .writeFiles
    private var payloads: [[String: JSONValue]] = []
    private var embeds = 0
    private var publishes: [PublishCall] = []

    init(outputDirectory: URL, direct: DirectVideoChannelService?) {
        self.outputDirectory = outputDirectory
        self.direct = direct
    }

    func setMode(_ mode: EmbedMode) {
        lock.lock()
        self.mode = mode
        lock.unlock()
    }

    func embedCallCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return embeds
    }

    func recordedPayloads() -> [[String: JSONValue]] {
        lock.lock()
        defer { lock.unlock() }
        return payloads
    }

    func publishCalls() -> [PublishCall] {
        lock.lock()
        defer { lock.unlock() }
        return publishes
    }

    func runEmbed(_ payload: [String: JSONValue]) -> CommandResult {
        lock.lock()
        let mode = self.mode
        embeds += 1
        payloads.append(payload)
        lock.unlock()

        let queueID = payload["id"]?.intValue ?? 0
        switch mode {
        case .fail:
            return CommandResult(
                engine: .zeroTrustWarroom,
                ok: false,
                headline: "watermark embed failed",
                body: "simulated embed failure"
            )
        case .missingFiles:
            return CommandResult(
                engine: .zeroTrustWarroom,
                ok: true,
                headline: "missing output",
                artifacts: [],
                metrics: ["id": .int(queueID)]
            )
        case .writeFiles:
            let inputPath = payload["input"]?.stringValue ?? ""
            let sourceURL = URL(fileURLWithPath: inputPath)
            let stem = (sourceURL.lastPathComponent as NSString).deletingPathExtension
            let fingerprint = ENGGopWatermark.fingerprint(queue: "", queueID: queueID)
            let mp4URL = outputDirectory.appendingPathComponent("\(stem)-\(fingerprint).mp4")
            let traceURL = mp4URL.deletingPathExtension().appendingPathExtension("trace.json")
            try? FileManager.default.createDirectory(
                at: outputDirectory, withIntermediateDirectories: true
            )
            try? Data("watermarked-video".utf8).write(to: mp4URL)
            try? Self.traceData.write(to: traceURL)
            return CommandResult(
                engine: .zeroTrustWarroom,
                ok: true,
                headline: "watermarked",
                artifacts: [mp4URL.path, traceURL.path],
                metrics: [
                    "id": .int(queueID),
                    "payloadBits": .int(64),
                    "slots": .int(16),
                    "repeats": .int(2),
                    "holes": .int(1)
                ]
            )
        }
    }

    private func recordPublish(_ call: PublishCall) {
        lock.lock()
        publishes.append(call)
        lock.unlock()
    }

    func publish(
        sourceURL: URL,
        channelID: String,
        title: String,
        description: String,
        requestedVideo: String?,
        watermark: DirectChannelWatermarkInfo
    ) async throws -> ChannelControlReport {
        let call = PublishCall(
            sourceName: sourceURL.lastPathComponent,
            channelID: channelID,
            title: title,
            description: description,
            requestedVideo: requestedVideo,
            watermark: watermark
        )
        recordPublish(call)

        let videoID = requestedVideo ?? "watermarked"
        if let direct {
            _ = try await DirectFixture.registerSampleVideo(
                on: direct,
                videoID: videoID,
                title: title,
                description: description,
                channelID: channelID,
                durationMs: 5_000,
                hasAudio: true,
                watermark: watermark,
                manifestSha256: Self.publishManifest,
                publishedAtMs: DirectFixture.publishedMs
            )
        }
        return ChannelControlReport(
            ok: true,
            verb: "publish_external",
            detail: Self.publishDetail,
            channel: channelID,
            video: videoID,
            status: "published",
            manifestDigest: Self.publishManifest,
            merkleRoot: "merkle-root"
        )
    }
}

final class DirectVideoChannelTests: XCTestCase {
    private var base: URL!
    private var clock: DirectChannelTestClock!

    override func setUpWithError() throws {
        let root = URL(
            fileURLWithPath: "/tmp/popopx-macnode-direct-channel/tests/\(UUID().uuidString)",
            isDirectory: true
        ).standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        base = root
        clock = DirectChannelTestClock(DirectFixture.fixedNow)
    }

    override func tearDownWithError() throws {
        if let base {
            try? FileManager.default.removeItem(at: base)
        }
        base = nil
        clock = nil
    }

    // MARK: Fixtures and helpers

    private func makeService(
        rootName: String,
        serviceId: String? = DirectFixture.serviceId,
        displayName: String? = DirectFixture.displayName,
        enabled: Bool = true,
        ticketTTLSeconds: Int = 300,
        sessionTTLSeconds: Int = 30 * 24 * 60 * 60,
        keyDirectoryOverride: URL? = nil
    ) -> DirectVideoChannelService {
        let root = base.appendingPathComponent(rootName, isDirectory: true)
        let clock = self.clock!
        return DirectVideoChannelService(
            root: root,
            ledgerURL: root.appendingPathComponent("index.json"),
            keyDirectory: keyDirectoryOverride ?? root.appendingPathComponent("keys", isDirectory: true),
            mediaDirectory: root.appendingPathComponent("media", isDirectory: true),
            stagingDirectory: root.appendingPathComponent("staging", isDirectory: true),
            serviceId: serviceId,
            displayName: displayName,
            enabled: enabled,
            ticketTTLSeconds: ticketTTLSeconds,
            sessionTTLSeconds: sessionTTLSeconds,
            now: { clock.now }
        )
    }

    private func jsonObject(data: Data) -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("expected a JSON object; got \(String(data: data, encoding: .utf8) ?? "<binary>")")
            return [:]
        }
        return object
    }

    private func jsonObject(_ reply: DirectHTTPReply) -> [String: Any] {
        jsonObject(data: reply.body)
    }

    private func assertError(
        _ reply: DirectHTTPReply,
        status: Int,
        code: String,
        detail: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(reply.status, status, file: file, line: line)
        guard let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any] else {
            XCTFail(
                "expected JSON error object; got \(String(data: reply.body, encoding: .utf8) ?? "<binary>")",
                file: file, line: line
            )
            return
        }
        XCTAssertEqual(object["ok"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(object["error"] as? String, code, file: file, line: line)
        if let detail {
            XCTAssertEqual(object["detail"] as? String, detail, file: file, line: line)
        }
    }

    private func channelFailure<T>(
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> T
    ) async -> ChannelFailure? {
        do {
            _ = try await operation()
            XCTFail("expected \(label) to throw ChannelFailure", file: file, line: line)
            return nil
        } catch let failure as ChannelFailure {
            return failure
        } catch {
            XCTFail("expected \(label) to throw ChannelFailure, got \(error)", file: file, line: line)
            return nil
        }
    }

    private func signedIdentityObject(_ summary: DirectChannelIdentitySummary) -> [String: Any] {
        [
            "service_id": summary.serviceId,
            "service_name": summary.displayName,
            "public_key": summary.publicKey,
            "fingerprint": summary.fingerprint,
            "trust_badge": summary.trustBadge,
            "trust_level": summary.trustBadge,
            "lifecycle_state": "active",
            "capabilities": summary.capabilities,
            "signature": summary.signature
        ]
    }

    private func isValidSignature(_ object: [String: Any], publicKey: String) -> Bool {
        var unsigned = object
        guard let signatureText = unsigned.removeValue(forKey: "signature") as? String,
              let signature = MeshCrypto.base64URLDecode(signatureText),
              let keyData = MeshCrypto.base64URLDecode(publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let canonical = try? JSONSerialization.data(
                  withJSONObject: unsigned,
                  options: [.sortedKeys, .withoutEscapingSlashes]
              ) else {
            return false
        }
        return key.isValidSignature(signature, for: canonical)
    }

    private func authHeaders(
        pairwise: String,
        session: String,
        merchant: String = DirectFixture.serviceId,
        host: String = "node.local:18920"
    ) -> [String: String] {
        [
            "Host": host,
            "X-Business-Pairwise": pairwise,
            "X-Business-Session": session,
            "X-Business-Merchant": merchant
        ]
    }

    private func redeem(
        _ service: DirectVideoChannelService,
        token: String,
        nonce: String
    ) async throws -> DirectHTTPReply {
        let body = try JSONSerialization.data(withJSONObject: [
            "token": token,
            "client_nonce": nonce
        ])
        return await service.handle(
            method: "POST",
            target: "/api/v1/business/connect/redeem",
            headers: ["Host": "node.local:18920"],
            body: body
        )
    }

    private func issueSession(
        _ service: DirectVideoChannelService,
        token: String,
        nonce: String
    ) async throws -> (pair: String, session: String, body: [String: Any]) {
        let reply = try await redeem(service, token: token, nonce: nonce)
        XCTAssertEqual(
            reply.status, 200,
            "redeem failed: \(String(data: reply.body, encoding: .utf8) ?? "<binary>")"
        )
        let object = jsonObject(reply)
        let pair = try XCTUnwrap(object["pairwise_connection_id"] as? String)
        let session = try XCTUnwrap(object["session_token"] as? String)
        return (pair, session, object)
    }

    private func queryValue(_ urlString: String, name: String) -> String? {
        guard let components = URLComponents(string: urlString) else { return nil }
        return components.queryItems?.first(where: { $0.name == name })?.value
    }

    private func requestTarget(_ urlString: String) -> String {
        guard let components = URLComponents(string: urlString) else {
            XCTFail("invalid url \(urlString)")
            return "/"
        }
        let path = components.percentEncodedPath
        if let query = components.percentEncodedQuery, !query.isEmpty {
            return path + "?" + query
        }
        return path
    }

    private struct RawReply {
        let status: Int
        let headers: [String: String]
        let body: Data
        let head: String
    }

    private func rawConnect(port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < raw.count {
                let count = send(fd, base.advanced(by: written), raw.count - written, 0)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if count == 0 { return false }
                written += count
            }
            return true
        }
    }

    private func rawExchange(port: UInt16, request: Data) -> Data {
        let fd = rawConnect(port: port)
        guard fd >= 0 else {
            XCTFail("could not connect to 127.0.0.1:\(port) (errno \(errno))")
            return Data()
        }
        defer { close(fd) }
        guard sendAll(fd, request) else {
            XCTFail("send failed (errno \(errno))")
            return Data()
        }
        shutdown(fd, SHUT_WR)
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        return response
    }

    private func rawHTTP(
        port: UInt16,
        method: String,
        target: String,
        headers: [String: String] = [:],
        body: Data = Data()
    ) -> Data {
        var merged = headers
        let lowerNames = Set(merged.keys.map { $0.lowercased() })
        if !lowerNames.contains("host") { merged["Host"] = "node.local:18920" }
        if !lowerNames.contains("content-length") { merged["Content-Length"] = "\(body.count)" }
        if !lowerNames.contains("connection") { merged["Connection"] = "close" }
        var head = "\(method) \(target) HTTP/1.1\r\n"
        for key in merged.keys.sorted() {
            head += "\(key): \(merged[key] ?? "")\r\n"
        }
        head += "\r\n"
        var request = Data(head.utf8)
        request.append(body)
        return rawExchange(port: port, request: request)
    }

    private func parseRawReply(_ data: Data) -> RawReply {
        let marker = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: marker) else {
            XCTFail("malformed raw HTTP reply: \(String(data: data, encoding: .utf8) ?? "<binary>")")
            return RawReply(status: -1, headers: [:], body: Data(), head: "")
        }
        let head = String(data: data.subdata(in: 0..<range.lowerBound), encoding: .utf8) ?? ""
        let body = data.subdata(in: range.upperBound..<data.count)
        let lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.first ?? ""
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        let status = parts.count >= 2 ? (Int(parts[1]) ?? -1) : -1
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }
        return RawReply(status: status, headers: headers, body: body, head: head)
    }

    private func writeSourceMovie(to url: URL, seconds: Int = 2, fps: Int32 = 15) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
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

    // MARK: 1. Identity

    func testIdentityIsSignedAndVerifiable() async throws {
        let service = makeService(rootName: "identity")
        let target = "/api/v1/suite/identity/services/\(DirectFixture.serviceId)"
        let reply = await service.handle(method: "GET", target: target)
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.headers["Content-Type"], "application/json; charset=utf-8")
        XCTAssertEqual(reply.headers["X-Content-Type-Options"], "nosniff")
        XCTAssertEqual(reply.headers["Cache-Control"], "private, no-store")

        let body = jsonObject(reply)
        XCTAssertEqual(Set(body.keys), ["ok", "service"])
        XCTAssertEqual(body["ok"] as? Bool, true)
        let serviceObject = try XCTUnwrap(body["service"] as? [String: Any])
        XCTAssertEqual(Set(serviceObject.keys), [
            "service_id", "service_name", "public_key", "fingerprint",
            "trust_badge", "trust_level", "lifecycle_state", "capabilities", "signature"
        ])
        XCTAssertEqual(serviceObject["service_id"] as? String, DirectFixture.serviceId)
        XCTAssertEqual(serviceObject["service_name"] as? String, DirectFixture.displayName)
        XCTAssertEqual(serviceObject["trust_badge"] as? String, "self_hosted")
        XCTAssertEqual(serviceObject["trust_level"] as? String, "self_hosted")
        XCTAssertEqual(serviceObject["lifecycle_state"] as? String, "active")
        XCTAssertEqual(serviceObject["capabilities"] as? [String], ["video_channel"])

        let publicKey = try XCTUnwrap(serviceObject["public_key"] as? String)
        let rawKey = try XCTUnwrap(MeshCrypto.base64URLDecode(publicKey))
        XCTAssertEqual(rawKey.count, 32)
        XCTAssertEqual(serviceObject["fingerprint"] as? String, Digest.sha256Hex(rawKey))
        XCTAssertTrue(isValidSignature(serviceObject, publicKey: publicKey))

        var tampered = serviceObject
        tampered["service_name"] = "Evil Channel"
        XCTAssertFalse(isValidSignature(tampered, publicKey: publicKey))

        let summary = try await service.identity()
        XCTAssertEqual(summary.serviceId, DirectFixture.serviceId)
        XCTAssertEqual(summary.displayName, DirectFixture.displayName)
        XCTAssertEqual(summary.publicKey, publicKey)
        XCTAssertEqual(summary.fingerprint, serviceObject["fingerprint"] as? String)
        XCTAssertEqual(summary.trustBadge, "self_hosted")
        XCTAssertEqual(summary.capabilities, ["video_channel"])
        XCTAssertFalse(summary.signature.isEmpty)
        XCTAssertTrue(isValidSignature(signedIdentityObject(summary), publicKey: publicKey))

        let status = await service.status()
        XCTAssertEqual(status.ok, true)
        XCTAssertEqual(status.verb, "status")
        XCTAssertEqual(status.serviceId, DirectFixture.serviceId)
        XCTAssertEqual(status.fingerprint, summary.fingerprint)
        XCTAssertEqual(status.displayName, DirectFixture.displayName)
        XCTAssertEqual(status.enabled, true)
        XCTAssertEqual(status.status, "active")
        XCTAssertNil(status.gatewayOrigin)
        XCTAssertEqual(status.videos?.isEmpty, true)
        XCTAssertEqual(status.invites?.isEmpty, true)
        let statusIdentity = try XCTUnwrap(status.identity)
        XCTAssertEqual(statusIdentity.serviceId, summary.serviceId)
        XCTAssertEqual(statusIdentity.displayName, summary.displayName)
        XCTAssertEqual(statusIdentity.publicKey, summary.publicKey)
        XCTAssertEqual(statusIdentity.fingerprint, summary.fingerprint)
        XCTAssertEqual(statusIdentity.trustBadge, summary.trustBadge)
        XCTAssertEqual(statusIdentity.capabilities, summary.capabilities)
        XCTAssertTrue(
            isValidSignature(signedIdentityObject(statusIdentity), publicKey: publicKey)
        )

        let wrongId = await service.handle(
            method: "GET", target: "/api/v1/suite/identity/services/other"
        )
        assertError(
            wrongId, status: 404, code: "service_not_found",
            detail: "this node hosts a different service id"
        )
        let missingId = await service.handle(
            method: "GET", target: "/api/v1/suite/identity/services"
        )
        assertError(missingId, status: 404, code: "service_not_found", detail: "missing service id")
        let postIdentity = await service.handle(method: "POST", target: target)
        assertError(postIdentity, status: 405, code: "method_not_allowed")
        XCTAssertEqual(postIdentity.headers["Allow"], "GET, HEAD")
        let unknownRoute = await service.handle(method: "GET", target: "/api/v1/unknown")
        assertError(unknownRoute, status: 404, code: "not_found")
        let headIdentity = await service.handle(method: "HEAD", target: target)
        XCTAssertEqual(headIdentity.status, 200)
    }

    // MARK: 2. Invite link, gateway normalization and QR

    func testInviteLinkGatewayNormalizationAndQR() async throws {
        let bare = makeService(rootName: "bare")
        let bareInvite = try await bare.createInvite()
        XCTAssertTrue(bareInvite.ok)
        XCTAssertEqual(bareInvite.verb, "invite_create")
        XCTAssertNil(bareInvite.link)
        XCTAssertNil(bareInvite.gatewayOrigin)
        let bareToken = try XCTUnwrap(bareInvite.token)
        XCTAssertTrue(bareToken.hasPrefix("bct_"))
        XCTAssertTrue(try XCTUnwrap(bareInvite.inviteId).hasPrefix("inv_"))
        let bareURI = await bare.connectionURI(token: bareToken)
        XCTAssertNil(bareURI)

        let service = makeService(rootName: "invites")
        let invite = try await service.createInvite(
            singleUse: true,
            ttlSeconds: 600,
            label: "  客厅 iPad  ",
            gatewayOrigin: "http://192.168.1.20:18920/"
        )
        XCTAssertTrue(invite.ok)
        XCTAssertEqual(invite.verb, "invite_create")
        XCTAssertEqual(invite.detail, "")
        XCTAssertEqual(invite.serviceId, DirectFixture.serviceId)
        XCTAssertEqual(invite.displayName, DirectFixture.displayName)
        XCTAssertEqual(invite.enabled, true)
        XCTAssertEqual(invite.singleUse, true)
        XCTAssertEqual(invite.status, "active")
        XCTAssertEqual(invite.gatewayOrigin, "http://192.168.1.20:18920")
        let token = try XCTUnwrap(invite.token)
        let inviteID = try XCTUnwrap(invite.inviteId)
        XCTAssertTrue(token.hasPrefix("bct_"))
        let identity = try await service.identity()
        let expectedLink = "popopx://service/\(DirectFixture.serviceId)?fp=\(identity.fingerprint)&channel=\(token)&gateway=http%3A%2F%2F192.168.1.20%3A18920"
        XCTAssertEqual(invite.link, expectedLink)
        let expiresAt = try XCTUnwrap(invite.expiresAt)
        XCTAssertEqual(expiresAt, DirectChannelWire.iso(DirectFixture.fixedMs + 600_000))

        let listed = try await service.listInvites()
        XCTAssertEqual(listed.ok, true)
        XCTAssertEqual(listed.verb, "invites")
        let invites = try XCTUnwrap(listed.invites)
        XCTAssertEqual(invites.count, 1)
        let summary = try XCTUnwrap(invites.first)
        XCTAssertEqual(summary.inviteId, inviteID)
        XCTAssertEqual(summary.label, "客厅 iPad")
        XCTAssertEqual(summary.singleUse, true)
        XCTAssertEqual(summary.createdAtMs, DirectFixture.fixedMs)
        XCTAssertEqual(summary.expiresAtMs, DirectFixture.fixedMs + 600_000)
        XCTAssertNil(summary.revokedAtMs)
        XCTAssertEqual(summary.useCount, 0)
        XCTAssertEqual(summary.active, true)

        let alternateURI = await service.connectionURI(
            token: token, gatewayOrigin: "https://example.com/"
        )
        let expectedAlternate = "popopx://service/\(DirectFixture.serviceId)?fp=\(identity.fingerprint)&channel=\(token)&gateway=https%3A%2F%2Fexample.com"
        XCTAssertEqual(alternateURI, expectedAlternate)
        let defaultURI = await service.connectionURI(token: token)
        XCTAssertEqual(defaultURI, expectedLink)

        let invalidGateways = [
            "ftp://192.168.1.20:18920",
            "http://user:pass@192.168.1.20:18920",
            "http://192.168.1.20:18920/?a=1",
            "http://192.168.1.20:18920/#frag",
            "http://192.168.1.20:18920/has space",
            "not-a-url",
            "http://",
            ""
        ]
        for bad in invalidGateways {
            let failure = await channelFailure("gateway \(bad)") {
                try await service.createInvite(gatewayOrigin: bad)
            }
            XCTAssertEqual(failure?.testKind, "invalid", "gateway \(bad)")
            XCTAssertEqual(
                failure?.testDetail,
                "gateway origin must be http(s)://host[:port] with no query or credentials",
                "gateway \(bad)"
            )
        }
        let afterBadInvites = try await service.listInvites()
        XCTAssertEqual(afterBadInvites.invites?.count, 1)
        let statusAfterBad = await service.status()
        XCTAssertEqual(statusAfterBad.gatewayOrigin, "http://192.168.1.20:18920")

        let asset = try XCTUnwrap(DirectVideoChannelService.renderQR(link: expectedLink, pixelSize: 256))
        XCTAssertEqual(asset.pixelSize, 256)
        XCTAssertGreaterThan(asset.png.count, 100)
        XCTAssertEqual(Array(asset.png.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let missingRevoke = await channelFailure("revoke missing invite") {
            try await service.revokeInvite(id: "inv_missing")
        }
        XCTAssertEqual(missingRevoke?.testKind, "notFound")
        XCTAssertEqual(missingRevoke?.testDetail, "direct channel invite not found")
    }

    // MARK: 3. Redeem grants pairing, session and signed merchant card

    func testRedeemGrantsPairwiseSessionAndSignedMerchantCard() async throws {
        let service = makeService(rootName: "main")
        let invite = try await service.createInvite(label: "客厅 iPad")
        let token = try XCTUnwrap(invite.token)

        let firstReply = try await redeem(service, token: token, nonce: "nonce-0001")
        XCTAssertEqual(firstReply.status, 200)
        let first = jsonObject(firstReply)
        XCTAssertEqual(Set(first.keys), [
            "ok", "pairwise_connection_id", "session_token", "consent", "merchant", "card"
        ])
        XCTAssertEqual(first["ok"] as? Bool, true)
        let pair1 = try XCTUnwrap(first["pairwise_connection_id"] as? String)
        let session1 = try XCTUnwrap(first["session_token"] as? String)
        XCTAssertTrue(pair1.hasPrefix("pw_"))
        XCTAssertTrue(session1.hasPrefix("bcs_"))

        let consent = try XCTUnwrap(first["consent"] as? [String: Any])
        XCTAssertEqual(Set(consent.keys), ["scopes"])
        XCTAssertEqual(consent["scopes"] as? [String], ["video_channel"])

        let identity = try await service.identity()
        let merchant = try XCTUnwrap(first["merchant"] as? [String: Any])
        XCTAssertEqual(Set(merchant.keys), [
            "service_id", "display_name", "service_public_key", "fingerprint",
            "trust_badge", "capabilities"
        ])
        XCTAssertEqual(merchant["service_id"] as? String, DirectFixture.serviceId)
        XCTAssertEqual(merchant["display_name"] as? String, DirectFixture.displayName)
        XCTAssertEqual(merchant["service_public_key"] as? String, identity.publicKey)
        XCTAssertEqual(merchant["fingerprint"] as? String, identity.fingerprint)
        XCTAssertEqual(merchant["trust_badge"] as? String, "self_hosted")
        XCTAssertEqual(merchant["capabilities"] as? [String], ["video_channel"])

        let card = try XCTUnwrap(first["card"] as? [String: Any])
        XCTAssertEqual(Set(card.keys), [
            "schema", "card_type", "card_id", "issued_at_ms", "merchant", "fields", "actions", "signature"
        ])
        XCTAssertEqual(card["schema"] as? String, "popopx.business.card.v1")
        XCTAssertEqual(card["card_type"] as? String, "merchant_profile")
        XCTAssertEqual(card["card_id"] as? String, "identity-\(DirectFixture.serviceId)")
        XCTAssertEqual(card["issued_at_ms"] as? Int, DirectFixture.fixedMs)
        let cardMerchant = try XCTUnwrap(card["merchant"] as? [String: Any])
        XCTAssertEqual(Set(cardMerchant.keys), ["service_id", "display_name", "fingerprint"])
        XCTAssertEqual(cardMerchant["service_id"] as? String, DirectFixture.serviceId)
        XCTAssertEqual(cardMerchant["display_name"] as? String, DirectFixture.displayName)
        XCTAssertEqual(cardMerchant["fingerprint"] as? String, identity.fingerprint)
        let fields = try XCTUnwrap(card["fields"] as? [String: Any])
        XCTAssertEqual(Set(fields.keys), [
            "description", "industry", "certification_status", "availability",
            "welcome_message", "capabilities"
        ])
        XCTAssertEqual(
            fields["description"] as? String,
            "\(DirectFixture.displayName) — 本机直接发布的视频号 / self-hosted direct video channel"
        )
        XCTAssertEqual(fields["industry"] as? String, "video")
        XCTAssertEqual(fields["certification_status"] as? String, "self_hosted")
        XCTAssertEqual(fields["availability"] as? String, "available")
        XCTAssertEqual(fields["welcome_message"] as? String, "订阅本机视频号，直接播放本机发布的 HLS 节目。")
        XCTAssertEqual(fields["capabilities"] as? [String], ["video_channel"])
        let actions = try XCTUnwrap(card["actions"] as? [[String: Any]])
        XCTAssertEqual(actions.count, 1)
        let action = try XCTUnwrap(actions.first)
        XCTAssertEqual(Set(action.keys), ["action_id", "label", "endpoint", "requires_confirmation"])
        XCTAssertEqual(action["action_id"] as? String, "browse_catalog")
        XCTAssertEqual(action["label"] as? String, "浏览视频")
        XCTAssertEqual(action["endpoint"] as? String, "/api/v1/business/catalog")
        XCTAssertEqual(action["requires_confirmation"] as? Bool, false)
        XCTAssertTrue(isValidSignature(card, publicKey: identity.publicKey))

        let count1 = try await service.activeSessionCount()
        XCTAssertEqual(count1, 1)

        let secondReply = try await redeem(service, token: token, nonce: "nonce-0001")
        XCTAssertEqual(secondReply.status, 200)
        let second = jsonObject(secondReply)
        XCTAssertEqual(second["pairwise_connection_id"] as? String, pair1)
        let session2 = try XCTUnwrap(second["session_token"] as? String)
        XCTAssertNotEqual(session2, session1)
        let count2 = try await service.activeSessionCount()
        XCTAssertEqual(count2, 2)
        let listedAfterSameNonce = try await service.listInvites()
        let summaryAfterSameNonce = try XCTUnwrap(listedAfterSameNonce.invites?.first)
        XCTAssertEqual(summaryAfterSameNonce.useCount, 1)
        XCTAssertEqual(summaryAfterSameNonce.active, true)

        let thirdReply = try await redeem(service, token: token, nonce: "nonce-0002")
        XCTAssertEqual(thirdReply.status, 200)
        let third = jsonObject(thirdReply)
        let pair2 = try XCTUnwrap(third["pairwise_connection_id"] as? String)
        let session3 = try XCTUnwrap(third["session_token"] as? String)
        XCTAssertNotEqual(pair2, pair1)
        XCTAssertNotEqual(session3, session1)
        XCTAssertNotEqual(session3, session2)
        let count3 = try await service.activeSessionCount()
        XCTAssertEqual(count3, 3)
        let listedFinal = try await service.listInvites()
        let summaryFinal = try XCTUnwrap(listedFinal.invites?.first)
        XCTAssertEqual(summaryFinal.useCount, 2)
        XCTAssertEqual(summaryFinal.active, true)

        let ledgerURL = base.appendingPathComponent("main/index.json", isDirectory: false)
        let ledgerText = try String(contentsOf: ledgerURL, encoding: .utf8)
        XCTAssertFalse(ledgerText.contains(token))
        XCTAssertFalse(ledgerText.contains(session1))
        XCTAssertFalse(ledgerText.contains(session2))
        XCTAssertFalse(ledgerText.contains(session3))
    }

    // MARK: 4. Redeem validation, single-use, expiry and revocation

    func testRedeemTokenErrorsAndSingleUseRules() async throws {
        let service = makeService(rootName: "errors")
        let redeemTarget = "/api/v1/business/connect/redeem"

        let getReply = await service.handle(method: "GET", target: redeemTarget)
        assertError(getReply, status: 405, code: "method_not_allowed")
        XCTAssertEqual(getReply.headers["Allow"], "POST")

        let malformedBodies: [Data] = [
            Data(),
            Data("not-json".utf8),
            Data("[1,2]".utf8),
            Data(repeating: 0x20, count: 64 * 1024 + 1)
        ]
        for body in malformedBodies {
            let reply = await service.handle(method: "POST", target: redeemTarget, body: body)
            assertError(
                reply, status: 400, code: "invalid_request",
                detail: "expected a JSON object body"
            )
        }

        let invalidTokenBodies: [[String: Any]] = [
            ["client_nonce": "nonce-0001"],
            ["token": "", "client_nonce": "nonce-0001"],
            ["token": String(repeating: "a", count: 129), "client_nonce": "nonce-0001"],
            ["token": 123, "client_nonce": "nonce-0001"]
        ]
        for object in invalidTokenBodies {
            let body = try JSONSerialization.data(withJSONObject: object)
            let reply = await service.handle(method: "POST", target: redeemTarget, body: body)
            assertError(
                reply, status: 400, code: "invalid_request",
                detail: "token is required"
            )
        }

        let invalidNonceBodies: [[String: Any]] = [
            ["token": "bct_token", "client_nonce": "short"],
            ["token": "bct_token", "client_nonce": "bad nonce!"],
            ["token": "bct_token", "client_nonce": String(repeating: "a", count: 129)],
            ["token": "bct_token", "client_nonce": 123]
        ]
        for object in invalidNonceBodies {
            let body = try JSONSerialization.data(withJSONObject: object)
            let reply = await service.handle(method: "POST", target: redeemTarget, body: body)
            assertError(
                reply, status: 400, code: "invalid_request",
                detail: "client_nonce must match [A-Za-z0-9_.:-]{8,128}"
            )
        }

        let unknown = try await redeem(service, token: "bct_unknown", nonce: "nonce-0001")
        assertError(unknown, status: 401, code: "connection_token_invalid", detail: "unknown connection token")

        let singleInvite = try await service.createInvite(singleUse: true, label: "one")
        let singleID = try XCTUnwrap(singleInvite.inviteId)
        let singleToken = try XCTUnwrap(singleInvite.token)
        let singleFirst = try await redeem(service, token: singleToken, nonce: "single-nonce-1")
        XCTAssertEqual(singleFirst.status, 200)
        let singleFirstObj = jsonObject(singleFirst)
        let singlePair = try XCTUnwrap(singleFirstObj["pairwise_connection_id"] as? String)
        let singleSession1 = try XCTUnwrap(singleFirstObj["session_token"] as? String)
        let singleSecond = try await redeem(service, token: singleToken, nonce: "single-nonce-1")
        XCTAssertEqual(singleSecond.status, 200)
        let singleSecondObj = jsonObject(singleSecond)
        XCTAssertEqual(singleSecondObj["pairwise_connection_id"] as? String, singlePair)
        let singleSession2 = try XCTUnwrap(singleSecondObj["session_token"] as? String)
        XCTAssertNotEqual(singleSession1, singleSession2)
        let singleThird = try await redeem(service, token: singleToken, nonce: "single-nonce-2")
        assertError(singleThird, status: 410, code: "connection_token_used", detail: "single-use token was already redeemed")
        let listedSingle = try await service.listInvites()
        let singleSummary = try XCTUnwrap(listedSingle.invites?.first(where: { $0.inviteId == singleID }))
        XCTAssertEqual(singleSummary.useCount, 1)
        XCTAssertEqual(singleSummary.active, false)

        let expInvite = try await service.createInvite(ttlSeconds: 30, label: "exp")
        let expID = try XCTUnwrap(expInvite.inviteId)
        let expToken = try XCTUnwrap(expInvite.token)
        XCTAssertEqual(
            expInvite.expiresAt,
            DirectChannelWire.iso(DirectFixture.fixedMs + 30_000)
        )
        clock.advance(31)
        let expired = try await redeem(service, token: expToken, nonce: "expired-nonce-1")
        assertError(expired, status: 410, code: "connection_token_expired", detail: "connection token expired")
        let listedExpired = try await service.listInvites()
        let expiredSummary = try XCTUnwrap(listedExpired.invites?.first(where: { $0.inviteId == expID }))
        XCTAssertEqual(expiredSummary.active, false)

        let revokedService = makeService(rootName: "revoked")
        let revokeStartMs = clock.ms
        let revokedInvite = try await revokedService.createInvite(label: "revoked")
        let revokedID = try XCTUnwrap(revokedInvite.inviteId)
        let revokedToken = try XCTUnwrap(revokedInvite.token)
        let revokedSession = try await issueSession(
            revokedService, token: revokedToken, nonce: "revoked-nonce-1"
        )
        let revoked = try await revokedService.revokeInvite(id: revokedID)
        XCTAssertEqual(revoked.ok, true)
        XCTAssertEqual(revoked.verb, "invite_revoke")
        XCTAssertEqual(revoked.inviteId, revokedID)
        XCTAssertEqual(revoked.status, "revoked")
        let activeAfterRevoke = try await revokedService.activeSessionCount()
        XCTAssertEqual(activeAfterRevoke, 0)
        let listedRevoked = try await revokedService.listInvites()
        let revokedSummary = try XCTUnwrap(listedRevoked.invites?.first(where: { $0.inviteId == revokedID }))
        XCTAssertEqual(revokedSummary.revokedAtMs, revokeStartMs)
        XCTAssertEqual(revokedSummary.active, false)

        let redeemRevoked = try await redeem(
            revokedService, token: revokedToken, nonce: "revoked-nonce-1"
        )
        assertError(
            redeemRevoked, status: 401, code: "connection_token_invalid",
            detail: "connection token was revoked"
        )
        let oldSessionCatalog = await revokedService.handle(
            method: "GET",
            target: "/api/v1/business/catalog",
            headers: authHeaders(pairwise: revokedSession.pair, session: revokedSession.session)
        )
        assertError(
            oldSessionCatalog, status: 401, code: "business_session_invalid",
            detail: "pairing is unknown or revoked"
        )

        clock.advance(5)
        let revokedAgain = try await revokedService.revokeInvite(id: revokedID)
        XCTAssertEqual(revokedAgain.ok, true)
        let listedAgain = try await revokedService.listInvites()
        let revokedAgainSummary = try XCTUnwrap(listedAgain.invites?.first(where: { $0.inviteId == revokedID }))
        XCTAssertEqual(revokedAgainSummary.revokedAtMs, revokeStartMs)
        let missing = await channelFailure("revoke missing") {
            try await revokedService.revokeInvite(id: "inv_missing")
        }
        XCTAssertEqual(missing?.testKind, "notFound")
        XCTAssertEqual(missing?.testDetail, "direct channel invite not found")
    }

    // MARK: 5. Catalog, watch and mine

    func testCatalogWatchMineIssueSignedVideoCardsAndTickets() async throws {
        let service = makeService(rootName: "catalog")
        let watermark = DirectChannelWatermarkInfo(
            queueId: 7,
            queueName: "warroom",
            payloadBits: 64,
            slots: 12,
            repeats: 3,
            holes: 1,
            approvalId: "apr-1",
            artifactName: "wm.mp4",
            traceSha256: "trace123"
        )
        let summary = try await DirectFixture.registerSampleVideo(
            on: service,
            videoID: "vlog01",
            title: "周末 Vlog <1>",
            description: "第一集 & 花絮",
            channelID: "demo",
            durationMs: 12_345,
            hasAudio: true,
            watermark: watermark,
            manifestSha256: DirectFixture.defaultManifest,
            publishedAtMs: DirectFixture.fixedMs - 10_000
        )
        XCTAssertEqual(summary.videoId, "vlog01")
        XCTAssertEqual(summary.title, "周末 Vlog <1>")
        XCTAssertEqual(summary.description, "第一集 & 花絮")
        XCTAssertEqual(summary.publishedAtMs, DirectFixture.fixedMs - 10_000)

        let invite = try await service.createInvite(label: "watch")
        let token = try XCTUnwrap(invite.token)
        let session = try await issueSession(service, token: token, nonce: "catalog-nonce-1")
        let headers = authHeaders(pairwise: session.pair, session: session.session)
        let identity = try await service.identity()

        let missingAuth = await service.handle(
            method: "GET", target: "/api/v1/business/catalog"
        )
        assertError(
            missingAuth, status: 401, code: "business_session_required",
            detail: "missing business session headers"
        )
        let wrongMerchant = await service.handle(
            method: "GET",
            target: "/api/v1/business/catalog",
            headers: authHeaders(pairwise: session.pair, session: session.session, merchant: "svc-other")
        )
        assertError(
            wrongMerchant, status: 401, code: "business_session_invalid",
            detail: "session headers do not match this service"
        )
        let unknownPair = await service.handle(
            method: "GET",
            target: "/api/v1/business/catalog",
            headers: authHeaders(pairwise: "pw_unknown", session: session.session)
        )
        assertError(
            unknownPair, status: 401, code: "business_session_invalid",
            detail: "pairing is unknown or revoked"
        )
        let badSession = await service.handle(
            method: "GET",
            target: "/api/v1/business/catalog",
            headers: authHeaders(pairwise: session.pair, session: session.session + "x")
        )
        assertError(
            badSession, status: 401, code: "business_session_invalid",
            detail: "session is unknown, expired or revoked"
        )

        let catalogPost = await service.handle(
            method: "POST", target: "/api/v1/business/catalog", headers: headers
        )
        assertError(catalogPost, status: 405, code: "method_not_allowed")
        XCTAssertEqual(catalogPost.headers["Allow"], "GET, HEAD")
        let minePost = await service.handle(
            method: "POST", target: "/api/v1/business/mine", headers: headers
        )
        assertError(minePost, status: 405, code: "method_not_allowed")
        XCTAssertEqual(minePost.headers["Allow"], "GET, HEAD")

        let catalogReply = await service.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: headers
        )
        XCTAssertEqual(catalogReply.status, 200)
        XCTAssertEqual(catalogReply.headers["Content-Type"], "application/json; charset=utf-8")
        XCTAssertEqual(catalogReply.headers["X-Content-Type-Options"], "nosniff")
        XCTAssertEqual(catalogReply.headers["Cache-Control"], "private, no-store")
        let catalog = jsonObject(catalogReply)
        XCTAssertEqual(Set(catalog.keys), ["ok", "cards", "video_cards"])
        XCTAssertEqual(catalog["ok"] as? Bool, true)
        XCTAssertEqual((catalog["cards"] as? [Any])?.isEmpty, true)
        let cards = try XCTUnwrap(catalog["video_cards"] as? [[String: Any]])
        XCTAssertEqual(cards.count, 1)
        let card = try XCTUnwrap(cards.first)
        XCTAssertEqual(Set(card.keys), [
            "schema", "card_type", "card_id", "issued_at_ms", "merchant", "fields", "actions", "signature"
        ])
        XCTAssertEqual(card["schema"] as? String, "popopx.business.card.v1")
        XCTAssertEqual(card["card_type"] as? String, "video_content")
        XCTAssertEqual(card["card_id"] as? String, "video-vlog01")
        XCTAssertEqual(card["issued_at_ms"] as? Int, DirectFixture.fixedMs)
        let cardMerchant = try XCTUnwrap(card["merchant"] as? [String: Any])
        XCTAssertEqual(cardMerchant["service_id"] as? String, DirectFixture.serviceId)
        XCTAssertEqual(cardMerchant["display_name"] as? String, DirectFixture.displayName)
        XCTAssertEqual(cardMerchant["fingerprint"] as? String, identity.fingerprint)
        let cardFields = try XCTUnwrap(card["fields"] as? [String: Any])
        XCTAssertEqual(Set(cardFields.keys), [
            "video_id", "title", "description", "cover_url", "duration_ms",
            "requires_entitlement", "required_item_id", "locked", "media_access_ref",
            "player_url", "watermark"
        ])
        XCTAssertEqual(cardFields["video_id"] as? String, "vlog01")
        XCTAssertEqual(cardFields["title"] as? String, "周末 Vlog <1>")
        XCTAssertEqual(cardFields["description"] as? String, "第一集 & 花絮")
        XCTAssertEqual(cardFields["duration_ms"] as? Int, 12_345)
        XCTAssertEqual(cardFields["requires_entitlement"] as? Bool, false)
        XCTAssertEqual(cardFields["required_item_id"] as? String, "")
        XCTAssertEqual(cardFields["locked"] as? Bool, false)
        XCTAssertEqual(cardFields["media_access_ref"] as? String, "direct-hls:vlog01")
        let cardCover = try XCTUnwrap(cardFields["cover_url"] as? String)
        let cardPlayer = try XCTUnwrap(cardFields["player_url"] as? String)
        XCTAssertTrue(cardCover.hasPrefix("http://node.local:18920/media/cover/vlog01.jpg?ticket=vht1."))
        XCTAssertTrue(cardPlayer.hasPrefix("http://node.local:18920/h5/video/vlog01?ticket=vht1."))
        let catalogTicket = try XCTUnwrap(queryValue(cardPlayer, name: "ticket"))
        XCTAssertEqual(catalogTicket.split(separator: ".").count, 3)
        let cardWatermark = try XCTUnwrap(cardFields["watermark"] as? [String: Any])
        XCTAssertEqual(Set(cardWatermark.keys), [
            "queue_id", "queue_name", "payload_bits", "slots", "repeats",
            "holes", "approval_id", "artifact_name", "trace_sha256"
        ])
        XCTAssertEqual(cardWatermark["queue_id"] as? Int, 7)
        XCTAssertEqual(cardWatermark["queue_name"] as? String, "warroom")
        XCTAssertEqual(cardWatermark["payload_bits"] as? Int, 64)
        XCTAssertEqual(cardWatermark["slots"] as? Int, 12)
        XCTAssertEqual(cardWatermark["repeats"] as? Int, 3)
        XCTAssertEqual(cardWatermark["holes"] as? Int, 1)
        XCTAssertEqual(cardWatermark["approval_id"] as? String, "apr-1")
        XCTAssertEqual(cardWatermark["artifact_name"] as? String, "wm.mp4")
        XCTAssertEqual(cardWatermark["trace_sha256"] as? String, "trace123")
        let cardActions = try XCTUnwrap(card["actions"] as? [[String: Any]])
        XCTAssertEqual(cardActions.count, 1)
        let cardAction = try XCTUnwrap(cardActions.first)
        XCTAssertEqual(cardAction["action_id"] as? String, "watch_video")
        XCTAssertEqual(cardAction["label"] as? String, "立即观看")
        XCTAssertEqual(cardAction["endpoint"] as? String, "/api/v1/business/videos/vlog01")
        XCTAssertEqual(cardAction["requires_confirmation"] as? Bool, false)
        XCTAssertTrue(isValidSignature(card, publicKey: identity.publicKey))

        let watchReply = await service.handle(
            method: "GET", target: "/api/v1/business/videos/vlog01", headers: headers
        )
        XCTAssertEqual(watchReply.status, 200)
        let watch = jsonObject(watchReply)
        XCTAssertEqual(Set(watch.keys), [
            "ok", "video_id", "player_url", "cover_url", "card", "message"
        ])
        XCTAssertEqual(watch["ok"] as? Bool, true)
        XCTAssertEqual(watch["video_id"] as? String, "vlog01")
        XCTAssertEqual(watch["message"] as? String, "player ticket issued")
        let playerURL = try XCTUnwrap(watch["player_url"] as? String)
        let coverURL = try XCTUnwrap(watch["cover_url"] as? String)
        XCTAssertTrue(playerURL.hasPrefix("http://node.local:18920/h5/video/vlog01?ticket=vht1."))
        XCTAssertTrue(coverURL.hasPrefix("http://node.local:18920/media/cover/vlog01.jpg?ticket=vht1."))
        let watchTicket = try XCTUnwrap(queryValue(playerURL, name: "ticket"))
        XCTAssertEqual(queryValue(coverURL, name: "ticket"), watchTicket)
        let watchCard = try XCTUnwrap(watch["card"] as? [String: Any])
        XCTAssertEqual(watchCard["card_id"] as? String, "video-vlog01")
        let watchFields = try XCTUnwrap(watchCard["fields"] as? [String: Any])
        XCTAssertEqual(watchFields["video_id"] as? String, "vlog01")
        XCTAssertTrue(isValidSignature(watchCard, publicKey: identity.publicKey))

        let unknownWatch = await service.handle(
            method: "GET", target: "/api/v1/business/videos/missing", headers: headers
        )
        assertError(unknownWatch, status: 404, code: "video_not_found", detail: "no such direct video")

        let mineReply = await service.handle(
            method: "GET", target: "/api/v1/business/mine", headers: headers
        )
        XCTAssertEqual(mineReply.status, 200)
        let mine = jsonObject(mineReply)
        XCTAssertEqual(Set(mine.keys), [
            "ok", "pairwise_connection_id", "service_id", "scopes",
            "connections", "entitlements", "subscriptions", "orders", "workflows",
            "tickets", "ai_tasks", "video_channels", "videos", "video_cards", "catalog"
        ])
        XCTAssertEqual(mine["ok"] as? Bool, true)
        XCTAssertEqual(mine["pairwise_connection_id"] as? String, session.pair)
        XCTAssertEqual(mine["service_id"] as? String, DirectFixture.serviceId)
        XCTAssertEqual(mine["scopes"] as? [String], ["video_channel"])
        for key in ["entitlements", "subscriptions", "orders", "workflows", "tickets", "ai_tasks"] {
            XCTAssertEqual((mine[key] as? [Any])?.isEmpty, true, key)
        }
        XCTAssertEqual((mine["catalog"] as? [Any])?.isEmpty, true)

        let connections = try XCTUnwrap(mine["connections"] as? [[String: Any]])
        XCTAssertEqual(connections.count, 1)
        let connection = try XCTUnwrap(connections.first)
        XCTAssertEqual(Set(connection.keys), [
            "pairwise_connection_id", "service_id", "status", "created_at_ms"
        ])
        XCTAssertEqual(connection["pairwise_connection_id"] as? String, session.pair)
        XCTAssertEqual(connection["service_id"] as? String, DirectFixture.serviceId)
        XCTAssertEqual(connection["status"] as? String, "active")
        XCTAssertEqual(connection["created_at_ms"] as? Int, DirectFixture.fixedMs)

        let channels = try XCTUnwrap(mine["video_channels"] as? [[String: Any]])
        XCTAssertEqual(channels.count, 1)
        let channel = try XCTUnwrap(channels.first)
        XCTAssertEqual(Set(channel.keys), [
            "merchant_id", "service_id", "display_name", "videos", "video_cards", "catalog"
        ])
        XCTAssertEqual(channel["merchant_id"] as? String, DirectFixture.serviceId)
        XCTAssertEqual(channel["service_id"] as? String, DirectFixture.serviceId)
        XCTAssertEqual(channel["display_name"] as? String, DirectFixture.displayName)
        let channelVideos = try XCTUnwrap(channel["videos"] as? [[String: Any]])
        XCTAssertEqual(channelVideos.count, 1)
        let channelVideo = try XCTUnwrap(channelVideos.first)
        XCTAssertEqual(Set(channelVideo.keys), [
            "video_id", "channel_id", "title", "description", "duration_ms",
            "published_at_ms", "has_audio", "locked", "cover_url", "player_url", "watermark"
        ])
        XCTAssertEqual(channelVideo["video_id"] as? String, "vlog01")
        XCTAssertEqual(channelVideo["channel_id"] as? String, "demo")
        XCTAssertEqual(channelVideo["title"] as? String, "周末 Vlog <1>")
        XCTAssertEqual(channelVideo["description"] as? String, "第一集 & 花絮")
        XCTAssertEqual(channelVideo["duration_ms"] as? Int, 12_345)
        XCTAssertEqual(channelVideo["published_at_ms"] as? Int, DirectFixture.fixedMs - 10_000)
        XCTAssertEqual(channelVideo["has_audio"] as? Bool, true)
        XCTAssertEqual(channelVideo["locked"] as? Bool, false)
        XCTAssertTrue((channelVideo["cover_url"] as? String)?.contains("?ticket=vht1.") == true)
        XCTAssertTrue((channelVideo["player_url"] as? String)?.contains("?ticket=vht1.") == true)
        XCTAssertEqual(
            (channelVideo["watermark"] as? [String: Any])?["approval_id"] as? String, "apr-1"
        )
        let channelCards = try XCTUnwrap(channel["video_cards"] as? [[String: Any]])
        XCTAssertEqual(channelCards.count, 1)
        let channelCatalog = try XCTUnwrap(channel["catalog"] as? [String: Any])
        XCTAssertEqual(Set(channelCatalog.keys), ["cards", "video_cards"])
        XCTAssertEqual((channelCatalog["cards"] as? [Any])?.isEmpty, true)
        XCTAssertEqual((channelCatalog["video_cards"] as? [[String: Any]])?.count, 1)
        let mineVideos = try XCTUnwrap(mine["videos"] as? [[String: Any]])
        XCTAssertEqual(mineVideos.count, 1)
        XCTAssertEqual(mineVideos.first?["video_id"] as? String, "vlog01")
        let mineCards = try XCTUnwrap(mine["video_cards"] as? [[String: Any]])
        XCTAssertEqual(mineCards.count, 1)
        let mineCard = try XCTUnwrap(mineCards.first)
        XCTAssertTrue(isValidSignature(mineCard, publicKey: identity.publicKey))
    }

    // MARK: 6. Signed H5 player

    func testH5PlayerRendersEscapedSignedVideoElementWithoutScripts() async throws {
        let service = makeService(rootName: "h5")
        let rawTitle = "周末 <script>alert(\"x\")</script> & 标题"
        let rawDescription = "a < b > c \"d\" 'e'"
        _ = try await DirectFixture.registerSampleVideo(
            on: service,
            videoID: "vlog01",
            title: rawTitle,
            description: rawDescription
        )
        let invite = try await service.createInvite(label: "h5")
        let token = try XCTUnwrap(invite.token)
        let session = try await issueSession(service, token: token, nonce: "h5-nonce-1")
        let headers = authHeaders(pairwise: session.pair, session: session.session)
        let watchReply = await service.handle(
            method: "GET", target: "/api/v1/business/videos/vlog01", headers: headers
        )
        XCTAssertEqual(watchReply.status, 200)
        let watch = jsonObject(watchReply)
        let playerURL = try XCTUnwrap(watch["player_url"] as? String)
        let ticket = try XCTUnwrap(queryValue(playerURL, name: "ticket"))
        let h5Target = requestTarget(playerURL)

        let h5Reply = await service.handle(method: "GET", target: h5Target)
        XCTAssertEqual(h5Reply.status, 200)
        XCTAssertEqual(Set(h5Reply.headers.keys), [
            "Content-Type", "Content-Security-Policy", "Referrer-Policy",
            "X-Content-Type-Options", "Cache-Control"
        ])
        let csp = "default-src 'none'; style-src 'unsafe-inline'; media-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'"
        XCTAssertEqual(h5Reply.headers["Content-Type"], "text/html; charset=utf-8")
        XCTAssertEqual(h5Reply.headers["Content-Security-Policy"], csp)
        XCTAssertEqual(h5Reply.headers["Referrer-Policy"], "no-referrer")
        XCTAssertEqual(h5Reply.headers["X-Content-Type-Options"], "nosniff")
        XCTAssertEqual(h5Reply.headers["Cache-Control"], "private, no-store")
        let html = try XCTUnwrap(String(data: h5Reply.body, encoding: .utf8))
        XCTAssertTrue(html.contains("<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\">"))
        let escapedTitle = "周末 &lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt; &amp; 标题"
        XCTAssertTrue(html.contains("<title>\(escapedTitle)</title>"))
        XCTAssertTrue(html.contains("<h1>\(escapedTitle)</h1>"))
        XCTAssertTrue(html.contains("<p>a &lt; b &gt; c &quot;d&quot; &#39;e&#39;</p>"))
        XCTAssertTrue(html.contains("POPOPX 本机直连视频号 · 原生 HLS"))
        let videoElement = "<video playsinline controls src=\"/media/hls/vlog01/playlist.m3u8?ticket=\(ticket)\" poster=\"/media/cover/vlog01.jpg?ticket=\(ticket)\" preload=\"metadata\" webkit-playsinline></video>"
        XCTAssertTrue(html.contains(videoElement))
        XCTAssertFalse(html.contains("<script"))

        let missingTicket = await service.handle(method: "GET", target: "/h5/video/vlog01")
        assertError(
            missingTicket, status: 403, code: "player_ticket_invalid",
            detail: "missing player ticket"
        )
        let tampered = await service.handle(
            method: "GET", target: "/h5/video/vlog01?ticket=\(ticket)x"
        )
        assertError(
            tampered, status: 403, code: "player_ticket_invalid",
            detail: "ticket signature is invalid"
        )
        let wrongVideo = await service.handle(
            method: "GET", target: "/h5/video/other?ticket=\(ticket)"
        )
        assertError(
            wrongVideo, status: 403, code: "player_ticket_scope_mismatch",
            detail: "ticket is for a different video"
        )
        let post = await service.handle(method: "POST", target: h5Target)
        assertError(post, status: 405, code: "method_not_allowed")
        XCTAssertEqual(post.headers["Allow"], "GET, HEAD")

        clock.advance(301)
        let expiredH5 = await service.handle(method: "GET", target: h5Target)
        assertError(
            expiredH5, status: 403, code: "player_ticket_expired",
            detail: "player ticket expired"
        )
        let expiredHLS = await service.handle(
            method: "GET",
            target: "/media/hls/vlog01/playlist.m3u8?ticket=\(ticket)"
        )
        assertError(
            expiredHLS, status: 403, code: "player_ticket_expired",
            detail: "player ticket expired"
        )
        let expiredCover = await service.handle(
            method: "GET",
            target: "/media/cover/vlog01.jpg?ticket=\(ticket)"
        )
        assertError(
            expiredCover, status: 403, code: "player_ticket_expired",
            detail: "player ticket expired"
        )

        let freshWatch = await service.handle(
            method: "GET", target: "/api/v1/business/videos/vlog01", headers: headers
        )
        XCTAssertEqual(freshWatch.status, 200)
        let freshPlayer = try XCTUnwrap(jsonObject(freshWatch)["player_url"] as? String)
        let freshH5 = await service.handle(method: "GET", target: requestTarget(freshPlayer))
        XCTAssertEqual(freshH5.status, 200)
    }

    // MARK: 7. HLS playback, rewrite, range and cover

    func testHLSPlaybackRequiresTicketAndRewritesPlaylistsWithRanges() async throws {
        let service = makeService(rootName: "hls")
        _ = try await DirectFixture.registerSampleVideo(
            on: service, videoID: "vlog01", title: "HLS 测试"
        )
        let invite = try await service.createInvite(label: "hls")
        let token = try XCTUnwrap(invite.token)
        let session = try await issueSession(service, token: token, nonce: "hls-nonce-1")
        let headers = authHeaders(pairwise: session.pair, session: session.session)
        let watchReply = await service.handle(
            method: "GET", target: "/api/v1/business/videos/vlog01", headers: headers
        )
        XCTAssertEqual(watchReply.status, 200)
        let watch = jsonObject(watchReply)
        let playerURL = try XCTUnwrap(watch["player_url"] as? String)
        let coverURL = try XCTUnwrap(watch["cover_url"] as? String)
        let ticket = try XCTUnwrap(queryValue(playerURL, name: "ticket"))

        let masterReply = await service.handle(
            method: "GET", target: "/media/hls/vlog01/playlist.m3u8?ticket=\(ticket)"
        )
        XCTAssertEqual(masterReply.status, 200)
        XCTAssertEqual(Set(masterReply.headers.keys), [
            "Content-Type", "Accept-Ranges", "Cache-Control",
            "X-Content-Type-Options", "Content-Length"
        ])
        XCTAssertEqual(masterReply.headers["Content-Type"], "application/vnd.apple.mpegurl")
        XCTAssertEqual(masterReply.headers["Accept-Ranges"], "bytes")
        XCTAssertEqual(masterReply.headers["Cache-Control"], "private, no-store")
        XCTAssertEqual(masterReply.headers["X-Content-Type-Options"], "nosniff")
        let expectedMaster = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720,CODECS=\"avc1.64001f,mp4a.40.2\",FRAME-RATE=30.000\nr720/media.m3u8?ticket=\(ticket)\n"
        XCTAssertEqual(String(data: masterReply.body, encoding: .utf8), expectedMaster)
        XCTAssertEqual(masterReply.headers["Content-Length"], "\(Data(expectedMaster.utf8).count)")

        let mediaReply = await service.handle(
            method: "GET", target: "/media/hls/vlog01/r720/media.m3u8?ticket=\(ticket)"
        )
        XCTAssertEqual(mediaReply.status, 200)
        XCTAssertEqual(mediaReply.headers["Content-Type"], "application/vnd.apple.mpegurl")
        let expectedMedia = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:2",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-MAP:URI=\"init.mp4?ticket=\(ticket)\"",
            "#EXTINF:2.000,",
            "seg0.m4s?ticket=\(ticket)",
            "#EXTINF:2.000,",
            "seg1.m4s?ticket=\(ticket)",
            "#EXT-X-ENDLIST"
        ].joined(separator: "\n")
        XCTAssertEqual(String(data: mediaReply.body, encoding: .utf8), expectedMedia)

        let initReply = await service.handle(
            method: "GET", target: "/media/hls/vlog01/r720/init.mp4?ticket=\(ticket)"
        )
        XCTAssertEqual(initReply.status, 200)
        XCTAssertEqual(initReply.headers["Content-Type"], "video/mp4")
        XCTAssertEqual(initReply.headers["Accept-Ranges"], "bytes")
        XCTAssertEqual(initReply.headers["Cache-Control"], "private, no-store")
        XCTAssertEqual(initReply.headers["X-Content-Type-Options"], "nosniff")
        XCTAssertEqual(initReply.headers["Content-Length"], "\(DirectFixture.initData.count)")
        XCTAssertEqual(initReply.body, DirectFixture.initData)

        let segmentTarget = "/media/hls/vlog01/r720/seg0.m4s?ticket=\(ticket)"
        let segmentReply = await service.handle(method: "GET", target: segmentTarget)
        XCTAssertEqual(segmentReply.status, 200)
        XCTAssertEqual(segmentReply.headers["Content-Type"], "video/iso.segment")
        XCTAssertEqual(segmentReply.headers["Content-Length"], "120")
        XCTAssertEqual(segmentReply.body, DirectFixture.segment0Data)

        let prefixRange = await service.handle(
            method: "GET", target: segmentTarget, headers: ["Range": "bytes=0-3"]
        )
        XCTAssertEqual(prefixRange.status, 206)
        XCTAssertEqual(prefixRange.body, Data(DirectFixture.segment0Data.prefix(4)))
        XCTAssertEqual(prefixRange.headers["Content-Range"], "bytes 0-3/120")
        XCTAssertEqual(prefixRange.headers["Content-Length"], "4")

        let openRange = await service.handle(
            method: "GET", target: segmentTarget, headers: ["Range": "bytes=4-"]
        )
        XCTAssertEqual(openRange.status, 206)
        XCTAssertEqual(openRange.body, Data(DirectFixture.segment0Data.dropFirst(4)))
        XCTAssertEqual(openRange.headers["Content-Range"], "bytes 4-119/120")
        XCTAssertEqual(openRange.headers["Content-Length"], "116")

        let suffixRange = await service.handle(
            method: "GET", target: segmentTarget, headers: ["Range": "bytes=-5"]
        )
        XCTAssertEqual(suffixRange.status, 206)
        XCTAssertEqual(suffixRange.body, Data(DirectFixture.segment0Data.suffix(5)))
        XCTAssertEqual(suffixRange.headers["Content-Range"], "bytes 115-119/120")

        let clampedRange = await service.handle(
            method: "GET", target: segmentTarget, headers: ["Range": "bytes=116-999"]
        )
        XCTAssertEqual(clampedRange.status, 206)
        XCTAssertEqual(clampedRange.body, Data(DirectFixture.segment0Data.suffix(4)))
        XCTAssertEqual(clampedRange.headers["Content-Range"], "bytes 116-119/120")

        for badRange in ["bytes=999-", "bytes=0-1,4-5", "bytes=5-2", "bytes=-0", "items=0-1", "bytes="] {
            let reply = await service.handle(
                method: "GET", target: segmentTarget, headers: ["Range": badRange]
            )
            assertError(
                reply, status: 416, code: "range_not_satisfiable",
                detail: "requested byte range cannot be satisfied"
            )
            XCTAssertEqual(reply.headers["Content-Range"], "bytes */120", badRange)
            XCTAssertEqual(reply.headers["Accept-Ranges"], "bytes", badRange)
            XCTAssertEqual(reply.headers["X-Content-Type-Options"], "nosniff", badRange)
        }

        let unknownRendition = await service.handle(
            method: "GET", target: "/media/hls/vlog01/r999/media.m3u8?ticket=\(ticket)"
        )
        assertError(
            unknownRendition, status: 404, code: "media_not_found",
            detail: "unknown rendition"
        )
        let unknownLeaf = await service.handle(
            method: "GET", target: "/media/hls/vlog01/r720/evil.m4s?ticket=\(ticket)"
        )
        assertError(
            unknownLeaf, status: 404, code: "media_not_found",
            detail: "unknown media file"
        )
        let extraPath = await service.handle(
            method: "GET", target: "/media/hls/vlog01/r720/init.mp4/extra?ticket=\(ticket)"
        )
        assertError(
            extraPath, status: 404, code: "media_not_found",
            detail: "unknown media path"
        )
        let tooShort = await service.handle(
            method: "GET", target: "/media/hls/vlog01/r720?ticket=\(ticket)"
        )
        assertError(
            tooShort, status: 404, code: "media_not_found",
            detail: "unknown media path"
        )
        let wrongScope = await service.handle(
            method: "GET", target: "/media/hls/other/playlist.m3u8?ticket=\(ticket)"
        )
        assertError(
            wrongScope, status: 403, code: "player_ticket_scope_mismatch",
            detail: "ticket is for a different video"
        )
        let missingTicket = await service.handle(
            method: "GET", target: "/media/hls/vlog01/playlist.m3u8"
        )
        assertError(
            missingTicket, status: 403, code: "player_ticket_invalid",
            detail: "missing player ticket"
        )
        let tampered = await service.handle(
            method: "GET", target: "/media/hls/vlog01/playlist.m3u8?ticket=\(ticket)x"
        )
        assertError(
            tampered, status: 403, code: "player_ticket_invalid",
            detail: "ticket signature is invalid"
        )
        let putMaster = await service.handle(
            method: "PUT",
            target: "/media/hls/vlog01/playlist.m3u8?ticket=\(ticket)"
        )
        assertError(putMaster, status: 405, code: "method_not_allowed")
        XCTAssertEqual(putMaster.headers["Allow"], "GET, HEAD")

        let coverTarget = requestTarget(coverURL)
        let coverReply = await service.handle(method: "GET", target: coverTarget)
        XCTAssertEqual(coverReply.status, 200)
        XCTAssertEqual(coverReply.headers["Content-Type"], "image/jpeg")
        XCTAssertEqual(coverReply.headers["Accept-Ranges"], "bytes")
        XCTAssertEqual(coverReply.headers["Cache-Control"], "private, no-store")
        XCTAssertEqual(coverReply.headers["X-Content-Type-Options"], "nosniff")
        XCTAssertEqual(coverReply.headers["Content-Length"], "\(DirectFixture.coverData.count)")
        XCTAssertEqual(coverReply.body, DirectFixture.coverData)
        let coverRange = await service.handle(
            method: "GET", target: coverTarget, headers: ["Range": "bytes=0-1"]
        )
        XCTAssertEqual(coverRange.status, 206)
        XCTAssertEqual(coverRange.body, Data(DirectFixture.coverData.prefix(2)))
        XCTAssertEqual(
            coverRange.headers["Content-Range"],
            "bytes 0-1/\(DirectFixture.coverData.count)"
        )
        let pngCover = await service.handle(
            method: "GET", target: "/media/cover/vlog01.png?ticket=\(ticket)"
        )
        assertError(
            pngCover, status: 404, code: "media_not_found",
            detail: "cover must be a .jpg"
        )
        let missingCoverTicket = await service.handle(
            method: "GET", target: "/media/cover/vlog01.jpg"
        )
        assertError(
            missingCoverTicket, status: 403, code: "player_ticket_invalid",
            detail: "missing player ticket"
        )
        let coverScope = await service.handle(
            method: "GET", target: "/media/cover/other.jpg?ticket=\(ticket)"
        )
        assertError(
            coverScope, status: 403, code: "player_ticket_scope_mismatch",
            detail: "ticket is for a different video"
        )
    }

    // MARK: 8. Malformed targets

    func testMalformedTargetsAndDuplicateQueryAreRejected() async throws {
        let service = makeService(rootName: "targets")
        let malformedTargets = [
            "",
            "api/v1/catalog",
            "//api/v1/catalog",
            "/api/../x",
            "/api/%2e%2e/x",
            "/api/%2f/x",
            "/api/%5c/x",
            "/api/%00/x",
            "/api/%ZZ",
            "/api/v1/",
            "/api/v1/business/catalog/",
            "/api/v1?x=http://a",
            "/api/v1#frag",
            "/api\\x",
            "/api/v1/business/catalog?ticket=a&ticket=b",
            "/api/v1/business/catalog?&&",
            "/api/v1/business/catalog?=v",
            "/api/v1/business/catalog?ticket=%ZZ",
            "/api/v1/business/catalog?a=1&",
            "/" + String(repeating: "a", count: 4_096)
        ]
        for target in malformedTargets {
            let reply = await service.handle(method: "GET", target: target)
            assertError(
                reply, status: 400, code: "invalid_request",
                detail: "malformed request target"
            )
        }

        for target in [
            "/api/v1/business/catalog?",
            "/api/v1/business/catalog?ticket"
        ] {
            let reply = await service.handle(method: "GET", target: target)
            assertError(
                reply, status: 401, code: "business_session_required",
                detail: "missing business session headers"
            )
        }

        let identityBase = "/api/v1/suite/identity/services/\(DirectFixture.serviceId)"
        let withEmptyQuery = await service.handle(method: "GET", target: identityBase + "?")
        XCTAssertEqual(withEmptyQuery.status, 200)
        let withQuery = await service.handle(method: "GET", target: identityBase + "?foo=bar")
        XCTAssertEqual(withQuery.status, 200)
        let decodedUnicode = await service.handle(method: "GET", target: "/api/v1/%E4%B8%AD")
        assertError(
            decodedUnicode, status: 404, code: "not_found",
            detail: "unknown direct channel route"
        )
    }

    // MARK: 9. Disconnect

    func testDisconnectRevokesPairAndIsIdempotent() async throws {
        let service = makeService(rootName: "disconnect")
        _ = try await DirectFixture.registerSampleVideo(
            on: service, videoID: "v1", title: "断开测试"
        )
        let invite = try await service.createInvite(label: "multi")
        let token = try XCTUnwrap(invite.token)
        let first = try await issueSession(service, token: token, nonce: "disconnect-nonce-1")
        let second = try await issueSession(service, token: token, nonce: "disconnect-nonce-2")
        let firstHeaders = authHeaders(pairwise: first.pair, session: first.session)
        let secondHeaders = authHeaders(pairwise: second.pair, session: second.session)

        let watchReply = await service.handle(
            method: "GET", target: "/api/v1/business/videos/v1", headers: firstHeaders
        )
        XCTAssertEqual(watchReply.status, 200)
        let playerURL = try XCTUnwrap(jsonObject(watchReply)["player_url"] as? String)
        let firstTicket = try XCTUnwrap(queryValue(playerURL, name: "ticket"))
        let h5Before = await service.handle(
            method: "GET", target: "/h5/video/v1?ticket=\(firstTicket)"
        )
        XCTAssertEqual(h5Before.status, 200)
        let activeBefore = try await service.activeSessionCount()
        XCTAssertEqual(activeBefore, 2)

        let missingHeaders = await service.handle(
            method: "POST", target: "/api/v1/business/connect/disconnect"
        )
        assertError(
            missingHeaders, status: 401, code: "business_session_required",
            detail: "missing business session headers"
        )
        let wrongMerchant = await service.handle(
            method: "POST",
            target: "/api/v1/business/connect/disconnect",
            headers: authHeaders(pairwise: first.pair, session: first.session, merchant: "svc-other")
        )
        assertError(
            wrongMerchant, status: 401, code: "business_session_invalid",
            detail: "session headers do not match this service"
        )
        let unknownPair = await service.handle(
            method: "POST",
            target: "/api/v1/business/connect/disconnect",
            headers: authHeaders(pairwise: "pw_missing", session: first.session)
        )
        assertError(
            unknownPair, status: 401, code: "business_session_invalid",
            detail: "session is unknown"
        )
        let foreignSession = await service.handle(
            method: "POST",
            target: "/api/v1/business/connect/disconnect",
            headers: authHeaders(pairwise: first.pair, session: second.session)
        )
        assertError(
            foreignSession, status: 401, code: "business_session_invalid",
            detail: "session is unknown"
        )
        let getDisconnect = await service.handle(
            method: "GET", target: "/api/v1/business/connect/disconnect", headers: firstHeaders
        )
        assertError(getDisconnect, status: 405, code: "method_not_allowed")
        XCTAssertEqual(getDisconnect.headers["Allow"], "POST")
        let putDisconnect = await service.handle(
            method: "PUT", target: "/api/v1/business/connect/disconnect", headers: firstHeaders
        )
        assertError(putDisconnect, status: 405, code: "method_not_allowed")
        XCTAssertEqual(putDisconnect.headers["Allow"], "POST")

        let disconnected = await service.handle(
            method: "POST",
            target: "/api/v1/business/connect/disconnect",
            headers: firstHeaders
        )
        XCTAssertEqual(disconnected.status, 200)
        let disconnectBody = jsonObject(disconnected)
        XCTAssertEqual(Set(disconnectBody.keys), [
            "ok", "status", "pairwise_connection_id", "revoked_at", "revoked_at_ms"
        ])
        XCTAssertEqual(disconnectBody["ok"] as? Bool, true)
        XCTAssertEqual(disconnectBody["status"] as? String, "revoked")
        XCTAssertEqual(disconnectBody["pairwise_connection_id"] as? String, first.pair)
        XCTAssertEqual(disconnectBody["revoked_at_ms"] as? Int, DirectFixture.fixedMs)
        XCTAssertEqual(
            disconnectBody["revoked_at"] as? String,
            DirectChannelWire.iso(DirectFixture.fixedMs)
        )
        let activeAfter = try await service.activeSessionCount()
        XCTAssertEqual(activeAfter, 1)

        let firstCatalog = await service.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: firstHeaders
        )
        assertError(
            firstCatalog, status: 401, code: "business_session_invalid",
            detail: "pairing is unknown or revoked"
        )
        let firstWatch = await service.handle(
            method: "GET", target: "/api/v1/business/videos/v1", headers: firstHeaders
        )
        assertError(
            firstWatch, status: 401, code: "business_session_invalid",
            detail: "pairing is unknown or revoked"
        )
        let oldH5 = await service.handle(
            method: "GET", target: "/h5/video/v1?ticket=\(firstTicket)"
        )
        assertError(
            oldH5, status: 403, code: "player_ticket_invalid",
            detail: "ticket session is not active"
        )
        let oldHLS = await service.handle(
            method: "GET", target: "/media/hls/v1/playlist.m3u8?ticket=\(firstTicket)"
        )
        assertError(
            oldHLS, status: 403, code: "player_ticket_invalid",
            detail: "ticket session is not active"
        )
        let oldCover = await service.handle(
            method: "GET", target: "/media/cover/v1.jpg?ticket=\(firstTicket)"
        )
        assertError(
            oldCover, status: 403, code: "player_ticket_invalid",
            detail: "ticket session is not active"
        )
        let secondCatalog = await service.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: secondHeaders
        )
        XCTAssertEqual(secondCatalog.status, 200)

        let revokedRedeem = try await redeem(service, token: token, nonce: "disconnect-nonce-1")
        assertError(
            revokedRedeem, status: 401, code: "connection_revoked",
            detail: "this pairing was revoked"
        )
        let newSession = try await issueSession(service, token: token, nonce: "disconnect-nonce-3")
        let activeAfterNew = try await service.activeSessionCount()
        XCTAssertEqual(activeAfterNew, 2)

        clock.advance(10)
        let disconnectedAgain = await service.handle(
            method: "POST",
            target: "/api/v1/business/connect/disconnect",
            headers: firstHeaders
        )
        XCTAssertEqual(disconnectedAgain.status, 200)
        let againBody = jsonObject(disconnectedAgain)
        XCTAssertEqual(againBody["revoked_at_ms"] as? Int, DirectFixture.fixedMs)
        XCTAssertEqual(
            againBody["revoked_at"] as? String,
            DirectChannelWire.iso(DirectFixture.fixedMs)
        )

        let singleInvite = try await service.createInvite(singleUse: true, label: "single")
        let singleToken = try XCTUnwrap(singleInvite.token)
        let singleSession = try await issueSession(
            service, token: singleToken, nonce: "single-disconnect-1"
        )
        let singleHeaders = authHeaders(
            pairwise: singleSession.pair, session: singleSession.session
        )
        let singleDisconnect = await service.handle(
            method: "POST",
            target: "/api/v1/business/connect/disconnect",
            headers: singleHeaders
        )
        XCTAssertEqual(singleDisconnect.status, 200)
        let singleDisconnectBody = jsonObject(singleDisconnect)
        let singleRevokedAt = try XCTUnwrap(singleDisconnectBody["revoked_at_ms"] as? Int)
        XCTAssertEqual(singleRevokedAt, clock.ms)
        let singleAgain = try await redeem(
            service, token: singleToken, nonce: "single-disconnect-1"
        )
        assertError(
            singleAgain, status: 401, code: "connection_revoked",
            detail: "this pairing was revoked"
        )
        let singleNewNonce = try await redeem(
            service, token: singleToken, nonce: "single-disconnect-2"
        )
        assertError(
            singleNewNonce, status: 410, code: "connection_token_used",
            detail: "single-use token was already redeemed"
        )

        let revokeAll = try await service.revokeAllSessions()
        XCTAssertTrue(revokeAll.ok)
        XCTAssertEqual(revokeAll.verb, "revoke_sessions")
        XCTAssertEqual(revokeAll.detail, "")
        XCTAssertEqual(revokeAll.status, "revoked")
        let activeAfterAll = try await service.activeSessionCount()
        XCTAssertEqual(activeAfterAll, 0)
        let secondAfterAll = await service.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: secondHeaders
        )
        assertError(
            secondAfterAll, status: 401, code: "business_session_invalid",
            detail: "pairing is unknown or revoked"
        )
        _ = newSession
    }

    // MARK: 10. Staging, atomic commit, reload and removal

    func testStagingValidationAtomicCommitReloadAndRemoval() async throws {
        let base = self.base!
        let service = makeService(rootName: "main")
        let stagingRoot = base.appendingPathComponent("main/staging", isDirectory: true)

        for badID in ["bad id", "../x", "", String(repeating: "a", count: 49)] {
            let failure = await channelFailure("bad video id \(badID)") {
                try await service.beginStaging(videoID: badID)
            }
            XCTAssertEqual(failure?.testKind, "invalid")
            XCTAssertEqual(failure?.testDetail, "video id must match [A-Za-z0-9_-]{1,48}")
        }

        let emptyStage = try await service.beginStaging(videoID: "empty01")
        let emptyFailure = await channelFailure("empty staging") {
            try await service.commitStaging(
                registration: DirectFixture.registration(videoID: "empty01"),
                stagingDirectory: emptyStage
            )
        }
        XCTAssertEqual(emptyFailure?.testKind, "invalid")
        XCTAssertEqual(
            emptyFailure?.testDetail,
            "staging is missing playlist or init segment for rendition r720"
        )
        await service.discardStaging(emptyStage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: emptyStage.path))

        let outside = base.appendingPathComponent("outside-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideFailure = await channelFailure("outside staging") {
            try await service.commitStaging(
                registration: DirectFixture.registration(videoID: "outside01"),
                stagingDirectory: outside
            )
        }
        XCTAssertEqual(outsideFailure?.testKind, "invalid")
        XCTAssertEqual(
            outsideFailure?.testDetail,
            "staging directory is not inside the direct-channel staging root"
        )

        let noCoverStage = try await service.beginStaging(videoID: "nocover")
        try DirectFixture.writeSampleMedia(to: noCoverStage, includeCover: false)
        let noCoverFailure = await channelFailure("missing cover") {
            try await service.commitStaging(
                registration: DirectFixture.registration(videoID: "nocover"),
                stagingDirectory: noCoverStage
            )
        }
        XCTAssertEqual(noCoverFailure?.testKind, "invalid")
        XCTAssertEqual(noCoverFailure?.testDetail, "staging is missing cover.jpg")
        await service.discardStaging(noCoverStage)

        let noPlaylistStage = try await service.beginStaging(videoID: "noplaylist")
        try DirectFixture.writeSampleMedia(to: noPlaylistStage)
        try FileManager.default.removeItem(
            at: noPlaylistStage.appendingPathComponent("r720/media.m3u8")
        )
        let noPlaylistFailure = await channelFailure("missing playlist") {
            try await service.commitStaging(
                registration: DirectFixture.registration(videoID: "noplaylist"),
                stagingDirectory: noPlaylistStage
            )
        }
        XCTAssertEqual(noPlaylistFailure?.testKind, "invalid")
        XCTAssertEqual(
            noPlaylistFailure?.testDetail,
            "staging is missing playlist or init segment for rendition r720"
        )
        await service.discardStaging(noPlaylistStage)

        let noSegmentStage = try await service.beginStaging(videoID: "noseg")
        try DirectFixture.writeSampleMedia(to: noSegmentStage)
        try FileManager.default.removeItem(
            at: noSegmentStage.appendingPathComponent("r720/seg1.m4s")
        )
        let noSegmentFailure = await channelFailure("missing segment") {
            try await service.commitStaging(
                registration: DirectFixture.registration(videoID: "noseg"),
                stagingDirectory: noSegmentStage
            )
        }
        XCTAssertEqual(noSegmentFailure?.testKind, "invalid")
        XCTAssertEqual(noSegmentFailure?.testDetail, "staging is missing segment seg1.m4s")
        await service.discardStaging(noSegmentStage)

        let badRenditionStage = try await service.beginStaging(videoID: "badrend")
        let badRenditionFailure = await channelFailure("bad rendition id") {
            try await service.commitStaging(
                registration: DirectFixture.registration(
                    videoID: "badrend",
                    renditions: [DirectFixture.rendition(id: "../x")]
                ),
                stagingDirectory: badRenditionStage
            )
        }
        XCTAssertEqual(badRenditionFailure?.testKind, "invalid")
        XCTAssertEqual(badRenditionFailure?.testDetail, "invalid or duplicate rendition id: ../x")
        await service.discardStaging(badRenditionStage)

        let duplicateRenditionStage = try await service.beginStaging(videoID: "duprend")
        try DirectFixture.writeSampleMedia(to: duplicateRenditionStage)
        let duplicateRenditionFailure = await channelFailure("duplicate rendition id") {
            try await service.commitStaging(
                registration: DirectFixture.registration(
                    videoID: "duprend",
                    renditions: [DirectFixture.rendition(), DirectFixture.rendition()]
                ),
                stagingDirectory: duplicateRenditionStage
            )
        }
        XCTAssertEqual(duplicateRenditionFailure?.testKind, "invalid")
        XCTAssertEqual(
            duplicateRenditionFailure?.testDetail,
            "invalid or duplicate rendition id: r720"
        )
        await service.discardStaging(duplicateRenditionStage)

        let badInitStage = try await service.beginStaging(videoID: "badinit")
        let badInitFailure = await channelFailure("bad init name") {
            try await service.commitStaging(
                registration: DirectFixture.registration(
                    videoID: "badinit",
                    renditions: [DirectFixture.rendition(initName: "media.m3u8")]
                ),
                stagingDirectory: badInitStage
            )
        }
        XCTAssertEqual(badInitFailure?.testKind, "invalid")
        XCTAssertEqual(badInitFailure?.testDetail, "invalid init segment name")
        await service.discardStaging(badInitStage)

        let duplicateSegmentStage = try await service.beginStaging(videoID: "dupseg")
        try DirectFixture.writeSampleMedia(to: duplicateSegmentStage)
        let duplicateSegmentFailure = await channelFailure("duplicate segment name") {
            try await service.commitStaging(
                registration: DirectFixture.registration(
                    videoID: "dupseg",
                    renditions: [DirectFixture.rendition(segmentNames: ["seg0.m4s", "seg0.m4s"])]
                ),
                stagingDirectory: duplicateSegmentStage
            )
        }
        XCTAssertEqual(duplicateSegmentFailure?.testKind, "invalid")
        XCTAssertEqual(
            duplicateSegmentFailure?.testDetail,
            "invalid or duplicate segment name in rendition r720"
        )
        await service.discardStaging(duplicateSegmentStage)

        let emptyRenditionStage = try await service.beginStaging(videoID: "emptyrend")
        let emptyRenditionFailure = await channelFailure("empty renditions") {
            try await service.commitStaging(
                registration: DirectFixture.registration(videoID: "emptyrend", renditions: []),
                stagingDirectory: emptyRenditionStage
            )
        }
        XCTAssertEqual(emptyRenditionFailure?.testKind, "invalid")
        XCTAssertEqual(
            emptyRenditionFailure?.testDetail,
            "a direct video needs at least one rendition"
        )
        await service.discardStaging(emptyRenditionStage)

        let identityBefore = try await service.identity()
        let clipStage = try await service.beginStaging(videoID: "clip01")
        try DirectFixture.writeSampleMedia(to: clipStage)
        let committed = try await service.commitStaging(
            registration: DirectFixture.registration(
                videoID: "clip01",
                title: "   ",
                description: "  描述  ",
                channelID: "  ",
                durationMs: -10,
                hasAudio: true,
                manifestSha256: DirectFixture.defaultManifest,
                publishedAtMs: DirectFixture.fixedMs + 123
            ),
            stagingDirectory: clipStage
        )
        XCTAssertEqual(committed.videoId, "clip01")
        XCTAssertEqual(committed.channelId, "direct")
        XCTAssertEqual(committed.title, "视频 clip01")
        XCTAssertEqual(committed.description, "描述")
        XCTAssertEqual(committed.durationMs, 0)
        XCTAssertEqual(committed.publishedAtMs, DirectFixture.fixedMs + 123)
        XCTAssertEqual(committed.renditionCount, 1)
        XCTAssertEqual(committed.segmentCount, 2)
        XCTAssertEqual(committed.hasAudio, true)
        XCTAssertEqual(committed.manifestSha256, DirectFixture.defaultManifest)
        XCTAssertNil(committed.watermark)
        XCTAssertFalse(FileManager.default.fileExists(atPath: clipStage.path))
        let installedSegment = base.appendingPathComponent("main/media/clip01/r720/seg0.m4s")
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedSegment.path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: base.appendingPathComponent("main/media/clip01/cover.jpg").path
            )
        )

        let duplicateBegin = await channelFailure("duplicate begin staging") {
            try await service.beginStaging(videoID: "clip01")
        }
        XCTAssertEqual(duplicateBegin?.testKind, "conflict")
        XCTAssertEqual(duplicateBegin?.testDetail, "a direct video with this id already exists")
        let manualStage = stagingRoot.appendingPathComponent("clip01-manual", isDirectory: true)
        try FileManager.default.createDirectory(at: manualStage, withIntermediateDirectories: true)
        let duplicateCommit = await channelFailure("duplicate commit") {
            try await service.commitStaging(
                registration: DirectFixture.registration(videoID: "clip01"),
                stagingDirectory: manualStage
            )
        }
        XCTAssertEqual(duplicateCommit?.testKind, "conflict")
        XCTAssertEqual(duplicateCommit?.testDetail, "a direct video with this id already exists")
        try? FileManager.default.removeItem(at: manualStage)

        let listing = try await service.listVideos()
        XCTAssertTrue(listing.ok)
        XCTAssertEqual(listing.verb, "videos")
        XCTAssertEqual(listing.videos?.count, 1)
        XCTAssertEqual(listing.videos?.first, committed)
        let stagingLeftovers = (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path)) ?? []
        XCTAssertTrue(stagingLeftovers.isEmpty)

        let reloaded = DirectVideoChannelService(
            root: base.appendingPathComponent("main", isDirectory: true),
            ledgerURL: base.appendingPathComponent("main/index.json"),
            keyDirectory: base.appendingPathComponent("main/keys", isDirectory: true),
            mediaDirectory: base.appendingPathComponent("main/media", isDirectory: true),
            stagingDirectory: base.appendingPathComponent("main/staging", isDirectory: true),
            serviceId: "svc-different",
            displayName: "Should Not Replace",
            enabled: true,
            ticketTTLSeconds: 300,
            sessionTTLSeconds: 30 * 24 * 60 * 60,
            now: { self.clock.now }
        )
        let reloadStatus = await reloaded.status()
        XCTAssertTrue(reloadStatus.ok)
        XCTAssertEqual(reloadStatus.serviceId, DirectFixture.serviceId)
        XCTAssertEqual(reloadStatus.displayName, DirectFixture.displayName)
        XCTAssertEqual(reloadStatus.fingerprint, identityBefore.fingerprint)
        XCTAssertEqual(reloadStatus.videos?.map(\.videoId), ["clip01"])

        let renamed = try await service.setDisplayName("  新频道  ")
        XCTAssertTrue(renamed.ok)
        XCTAssertEqual(renamed.verb, "set_display_name")
        XCTAssertEqual(renamed.displayName, "新频道")
        let emptyRename = await channelFailure("empty display name") {
            try await service.setDisplayName("   ")
        }
        XCTAssertEqual(emptyRename?.testKind, "invalid")
        XCTAssertEqual(emptyRename?.testDetail, "display name must not be empty")
        let identityAfter = try await service.identity()
        XCTAssertEqual(identityAfter.displayName, "新频道")
        XCTAssertNotEqual(identityAfter.signature, identityBefore.signature)
        let identityHTTP = await service.handle(
            method: "GET",
            target: "/api/v1/suite/identity/services/\(DirectFixture.serviceId)"
        )
        XCTAssertEqual(identityHTTP.status, 200)
        let identityHTTPObject = try XCTUnwrap(
            jsonObject(identityHTTP)["service"] as? [String: Any]
        )
        XCTAssertEqual(identityHTTPObject["service_name"] as? String, "新频道")
        let renamedPublicKey = try XCTUnwrap(identityHTTPObject["public_key"] as? String)
        let renamedSignature = try XCTUnwrap(identityHTTPObject["signature"] as? String)
        XCTAssertFalse(renamedSignature.isEmpty)
        XCTAssertTrue(isValidSignature(identityHTTPObject, publicKey: renamedPublicKey))
        XCTAssertTrue(
            isValidSignature(signedIdentityObject(identityAfter), publicKey: renamedPublicKey)
        )

        let mismatchService = makeService(
            rootName: "main",
            keyDirectoryOverride: base.appendingPathComponent("mismatch-keys", isDirectory: true)
        )
        let mismatchIdentity = await channelFailure("mismatched key identity") {
            try await mismatchService.identity()
        }
        XCTAssertEqual(mismatchIdentity?.testKind, "failed")
        XCTAssertEqual(
            mismatchIdentity?.testDetail,
            "direct channel identity key does not match the ledger fingerprint"
        )
        let mismatchStatus = await mismatchService.status()
        XCTAssertEqual(mismatchStatus.ok, false)
        XCTAssertEqual(mismatchStatus.detail, "direct channel unavailable")
        let mismatchHTTP = await mismatchService.handle(
            method: "GET",
            target: "/api/v1/suite/identity/services/\(DirectFixture.serviceId)"
        )
        assertError(
            mismatchHTTP, status: 500, code: "direct_channel_unavailable",
            detail: "direct channel storage unavailable"
        )

        let removeMissing = await channelFailure("remove missing video") {
            try await service.removeVideo(videoID: "missing")
        }
        XCTAssertEqual(removeMissing?.testKind, "notFound")
        XCTAssertEqual(removeMissing?.testDetail, "direct video not found")
        let removed = try await service.removeVideo(videoID: "clip01")
        XCTAssertTrue(removed.ok)
        XCTAssertEqual(removed.verb, "video_remove")
        XCTAssertEqual(removed.videoId, "clip01")
        XCTAssertEqual(removed.status, "removed")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: base.appendingPathComponent("main/media/clip01").path
            )
        )
        let listedAfterRemove = try await service.listVideos()
        XCTAssertEqual(listedAfterRemove.videos?.isEmpty, true)
        let removeAgain = await channelFailure("remove removed video") {
            try await service.removeVideo(videoID: "clip01")
        }
        XCTAssertEqual(removeAgain?.testKind, "notFound")
        XCTAssertEqual(removeAgain?.testDetail, "direct video not found")

        let reloadedAfterRemove = DirectVideoChannelService(
            root: base.appendingPathComponent("main", isDirectory: true),
            ledgerURL: base.appendingPathComponent("main/index.json"),
            keyDirectory: base.appendingPathComponent("main/keys", isDirectory: true),
            mediaDirectory: base.appendingPathComponent("main/media", isDirectory: true),
            stagingDirectory: base.appendingPathComponent("main/staging", isDirectory: true),
            serviceId: "svc-different",
            displayName: "Should Not Replace",
            enabled: true,
            now: { self.clock.now }
        )
        let finalStatus = await reloadedAfterRemove.status()
        XCTAssertTrue(finalStatus.ok)
        XCTAssertEqual(finalStatus.serviceId, DirectFixture.serviceId)
        XCTAssertEqual(finalStatus.displayName, "新频道")
        XCTAssertEqual(finalStatus.videos?.isEmpty, true)
        XCTAssertEqual(finalStatus.fingerprint, identityBefore.fingerprint)
    }

    // MARK: 11. Disabled switch

    func testDisabledServiceRefusesEverything() async throws {
        let service = makeService(rootName: "disabled", enabled: false)
        let initialStatus = await service.status()
        XCTAssertTrue(initialStatus.ok)
        XCTAssertEqual(initialStatus.verb, "status")
        XCTAssertEqual(initialStatus.enabled, false)
        XCTAssertEqual(initialStatus.status, "disabled")
        XCTAssertNotNil(initialStatus.identity)

        let routes: [(String, String, Data)] = [
            ("GET", "/api/v1/suite/identity/services/\(DirectFixture.serviceId)", Data()),
            ("POST", "/api/v1/suite/identity/services/\(DirectFixture.serviceId)", Data()),
            ("POST", "/api/v1/business/connect/redeem", Data("{}".utf8)),
            ("GET", "/api/v1/business/catalog", Data()),
            ("GET", "/api/v1/business/mine", Data()),
            ("GET", "/api/v1/business/videos/vlog01", Data()),
            ("GET", "/h5/video/vlog01?ticket=abc", Data()),
            ("GET", "/media/hls/vlog01/playlist.m3u8?ticket=abc", Data()),
            ("GET", "/media/cover/vlog01.jpg?ticket=abc", Data()),
            ("POST", "/api/v1/business/connect/disconnect", Data())
        ]
        for (method, target, body) in routes {
            let reply = await service.handle(method: method, target: target, body: body)
            assertError(
                reply, status: 503, code: "direct_channel_disabled",
                detail: "direct video channel is switched off"
            )
        }
        let malformed = await service.handle(method: "GET", target: "/api/v1/../x")
        assertError(
            malformed, status: 400, code: "invalid_request",
            detail: "malformed request target"
        )

        await service.setEnabled(true)
        let enabledNow = await service.isEnabled
        XCTAssertTrue(enabledNow)
        let identityReply = await service.handle(
            method: "GET",
            target: "/api/v1/suite/identity/services/\(DirectFixture.serviceId)"
        )
        XCTAssertEqual(identityReply.status, 200)
        let statusAfter = await service.status()
        XCTAssertEqual(statusAfter.enabled, true)
        XCTAssertEqual(statusAfter.status, "active")
    }

    // MARK: 12. Delivery mode model

    func testDeliveryModesRawValuesTitlesAndSettingsDefaults() throws {
        XCTAssertEqual(
            VideoChannelDeliveryMode.allCases,
            [.directOnly, .suiteBridgeOnly, .dualHybrid]
        )
        XCTAssertEqual(VideoChannelDeliveryMode.directOnly.rawValue, "directOnly")
        XCTAssertEqual(VideoChannelDeliveryMode.suiteBridgeOnly.rawValue, "suiteBridgeOnly")
        XCTAssertEqual(VideoChannelDeliveryMode.dualHybrid.rawValue, "dualHybrid")
        XCTAssertEqual(VideoChannelDeliveryMode.recommended, .dualHybrid)

        XCTAssertTrue(VideoChannelDeliveryMode.directOnly.allowsDirect)
        XCTAssertFalse(VideoChannelDeliveryMode.directOnly.allowsSuiteBridge)
        XCTAssertFalse(VideoChannelDeliveryMode.suiteBridgeOnly.allowsDirect)
        XCTAssertTrue(VideoChannelDeliveryMode.suiteBridgeOnly.allowsSuiteBridge)
        XCTAssertTrue(VideoChannelDeliveryMode.dualHybrid.allowsDirect)
        XCTAssertTrue(VideoChannelDeliveryMode.dualHybrid.allowsSuiteBridge)

        XCTAssertEqual(VideoChannelDeliveryMode.directOnly.titleZh, "仅本地直连")
        XCTAssertEqual(VideoChannelDeliveryMode.suiteBridgeOnly.titleZh, "仅商业网关")
        XCTAssertEqual(VideoChannelDeliveryMode.dualHybrid.titleZh, "双模并行（推荐）")
        XCTAssertEqual(VideoChannelDeliveryMode.directOnly.titleEn, "Direct only")
        XCTAssertEqual(VideoChannelDeliveryMode.suiteBridgeOnly.titleEn, "Service Suite bridge only")
        XCTAssertEqual(VideoChannelDeliveryMode.dualHybrid.titleEn, "Dual hybrid (recommended)")

        for mode in VideoChannelDeliveryMode.allCases {
            XCTAssertEqual(mode.title(.chineseSimplified), mode.titleZh)
            XCTAssertEqual(mode.title(.chineseTraditional), mode.titleZh)
            XCTAssertEqual(mode.title(.english), mode.titleEn)
            XCTAssertEqual(mode.title(.japanese), mode.titleEn)
            let data = try JSONEncoder().encode(mode)
            XCTAssertEqual(String(data: data, encoding: .utf8), "\"\(mode.rawValue)\"")
            XCTAssertEqual(try JSONDecoder().decode(VideoChannelDeliveryMode.self, from: data), mode)
        }

        let defaults = RuntimeConfig()
        XCTAssertEqual(defaults.mode, .dualHybrid)
        XCTAssertTrue(defaults.directChannelEnabled)
        XCTAssertEqual(defaults.bindHost, "0.0.0.0")
        XCTAssertEqual(defaults.bindPort, 18_920)
        XCTAssertNil(defaults.gatewayOrigin)
        XCTAssertNil(defaults.serviceId)
        XCTAssertNil(defaults.channelName)
        XCTAssertNil(defaults.suiteBridgeOrigin)
        XCTAssertTrue(defaults.directActive)
        XCTAssertTrue(defaults.suiteBridgeActive)

        XCTAssertTrue(RuntimeConfig(mode: .directOnly, directChannelEnabled: true).directActive)
        XCTAssertFalse(RuntimeConfig(mode: .directOnly, directChannelEnabled: true).suiteBridgeActive)
        XCTAssertFalse(RuntimeConfig(mode: .directOnly, directChannelEnabled: false).directActive)
        XCTAssertFalse(RuntimeConfig(mode: .suiteBridgeOnly, directChannelEnabled: true).directActive)
        XCTAssertTrue(RuntimeConfig(mode: .suiteBridgeOnly, directChannelEnabled: true).suiteBridgeActive)
        XCTAssertFalse(RuntimeConfig(mode: .dualHybrid, directChannelEnabled: false).directActive)
        XCTAssertTrue(RuntimeConfig(mode: .dualHybrid, directChannelEnabled: false).suiteBridgeActive)

        let config = RuntimeConfig(
            mode: .suiteBridgeOnly,
            directChannelEnabled: false,
            bindHost: "127.0.0.1",
            bindPort: 19_000,
            gatewayOrigin: "http://192.168.1.9:19000",
            serviceId: "svc-x",
            channelName: "Home",
            suiteBridgeOrigin: "https://suite.example"
        )
        let encodedConfig = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(RuntimeConfig.self, from: encodedConfig), config)

        var settings = NodeSettings()
        XCTAssertNil(settings.videoChannelDeliveryMode)
        XCTAssertNil(settings.directChannelEnabled)
        XCTAssertEqual(settings.resolvedVideoChannelDeliveryMode, .dualHybrid)
        XCTAssertTrue(settings.isDirectChannelEnabled)

        let directOnly = settings.withVideoChannelDeliveryMode(.directOnly)
        XCTAssertEqual(directOnly.videoChannelDeliveryMode, .directOnly)
        XCTAssertEqual(directOnly.resolvedVideoChannelDeliveryMode, .directOnly)
        XCTAssertNil(directOnly.directChannelEnabled)
        XCTAssertTrue(directOnly.isDirectChannelEnabled)
        settings.videoChannelDeliveryMode = .suiteBridgeOnly
        settings.directChannelEnabled = false
        XCTAssertEqual(settings.resolvedVideoChannelDeliveryMode, .suiteBridgeOnly)
        XCTAssertFalse(settings.isDirectChannelEnabled)
        let copied = settings.withVideoChannelDeliveryMode(.dualHybrid).withDirectChannelEnabled(true)
        XCTAssertEqual(copied.resolvedVideoChannelDeliveryMode, .dualHybrid)
        XCTAssertTrue(copied.isDirectChannelEnabled)
        XCTAssertEqual(settings.resolvedVideoChannelDeliveryMode, .suiteBridgeOnly)
        XCTAssertFalse(settings.isDirectChannelEnabled)

        let explicit = NodeSettings(videoChannelDeliveryMode: .suiteBridgeOnly, directChannelEnabled: false)
        let data = try XCTUnwrap(NodeJSON.encodePretty(explicit))
        let roundtripped = try XCTUnwrap(NodeJSON.decode(NodeSettings.self, from: data))
        XCTAssertEqual(roundtripped.videoChannelDeliveryMode, .suiteBridgeOnly)
        XCTAssertEqual(roundtripped.directChannelEnabled, false)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("\"videoChannelDeliveryMode\""))
        XCTAssertTrue(text.contains("\"suiteBridgeOnly\""))
        XCTAssertTrue(text.contains("\"directChannelEnabled\""))
    }

    // MARK: 13. Runtime hot switch

    func testRuntimeHotSwitchAcrossAllThreeModes() async throws {
        let service = makeService(rootName: "runtime")
        let clock = self.clock!
        let gateway = "http://192.168.1.50:18920"
        let initial = RuntimeConfig(
            mode: .dualHybrid,
            directChannelEnabled: true,
            bindHost: "0.0.0.0",
            bindPort: 18_920,
            gatewayOrigin: gateway,
            serviceId: nil,
            channelName: "客厅节点",
            suiteBridgeOrigin: "https://suite.example"
        )
        let runtime = ChannelDeliveryRuntime(
            config: initial, directChannel: service, now: { clock.now }
        )
        let identityStart = try await service.identity()
        let currentConfig = await runtime.currentConfig()
        XCTAssertEqual(currentConfig, initial)

        let status0 = await runtime.apply(initial)
        XCTAssertEqual(status0.mode, .dualHybrid)
        XCTAssertTrue(status0.directActive)
        XCTAssertTrue(status0.directEnabled)
        XCTAssertTrue(status0.suiteBridgeActive)
        XCTAssertEqual(status0.bindHost, "0.0.0.0")
        XCTAssertEqual(status0.bindPort, 18_920)
        XCTAssertEqual(status0.gatewayOrigin, gateway)
        XCTAssertEqual(status0.serviceId, DirectFixture.serviceId)
        XCTAssertEqual(status0.suiteBridgeTokenCount, 0)

        let defaultOrigin = await service.defaultOrigin()
        XCTAssertEqual(defaultOrigin, gateway)
        let invite = try await service.createInvite(label: "runtime")
        let inviteToken = try XCTUnwrap(invite.token)
        XCTAssertTrue(invite.link?.contains("gateway=http%3A%2F%2F192.168.1.50%3A18920") == true)
        let inviteID = try XCTUnwrap(invite.inviteId)
        _ = inviteID
        _ = try await DirectFixture.registerSampleVideo(
            on: service, videoID: "rt01", title: "运行时节目"
        )
        let directSession = try await issueSession(
            service, token: inviteToken, nonce: "runtime-nonce-1"
        )
        let directHeaders = authHeaders(
            pairwise: directSession.pair, session: directSession.session
        )
        let identityTarget = "/api/v1/suite/identity/services/\(DirectFixture.serviceId)"
        let initialCatalog = await service.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: directHeaders
        )
        XCTAssertEqual(initialCatalog.status, 200)

        let issuedToken = await runtime.issueSuiteBridgeToken()
        let bridgeToken = try XCTUnwrap(issuedToken)
        XCTAssertTrue(bridgeToken.hasPrefix("sbs_"))
        let bridgeValid = await runtime.validateSuiteBridgeToken(bridgeToken)
        XCTAssertTrue(bridgeValid)
        let rawCount1 = await runtime.suiteBridgeTokenCount()
        XCTAssertEqual(rawCount1, 1)
        let status1 = await runtime.status()
        XCTAssertEqual(status1.suiteBridgeTokenCount, 1)

        let bridgeAsDirect = await runtime.validateSuiteBridgeToken(inviteToken)
        XCTAssertFalse(bridgeAsDirect)
        let directSessionAsBridge = await runtime.validateSuiteBridgeToken(directSession.session)
        XCTAssertFalse(directSessionAsBridge)
        let suiteTokenRedeem = try await redeem(service, token: bridgeToken, nonce: "suite-as-direct")
        assertError(
            suiteTokenRedeem, status: 401, code: "connection_token_invalid",
            detail: "unknown connection token"
        )

        var suiteConfig = initial
        suiteConfig.mode = .suiteBridgeOnly
        let suiteStatus = await runtime.apply(suiteConfig)
        XCTAssertEqual(suiteStatus.mode, .suiteBridgeOnly)
        XCTAssertFalse(suiteStatus.directActive)
        XCTAssertFalse(suiteStatus.directEnabled)
        XCTAssertTrue(suiteStatus.suiteBridgeActive)
        XCTAssertEqual(suiteStatus.suiteBridgeTokenCount, 1)
        XCTAssertEqual(suiteStatus.serviceId, DirectFixture.serviceId)
        XCTAssertEqual(suiteStatus.gatewayOrigin, gateway)
        let validInSuite = await runtime.validateSuiteBridgeToken(bridgeToken)
        XCTAssertTrue(validInSuite)
        let directEnabledAfterSuite = await service.isEnabled
        XCTAssertFalse(directEnabledAfterSuite)
        let identitySuiteOnly = await service.handle(method: "GET", target: identityTarget)
        assertError(
            identitySuiteOnly, status: 503, code: "direct_channel_disabled",
            detail: "direct video channel is switched off"
        )
        let preservedVideos = try await service.listVideos()
        XCTAssertEqual(preservedVideos.videos?.map(\.videoId), ["rt01"])
        let directStatusDisabled = await service.status()
        XCTAssertEqual(directStatusDisabled.enabled, false)
        XCTAssertEqual(directStatusDisabled.status, "disabled")
        XCTAssertEqual(directStatusDisabled.videos?.map(\.videoId), ["rt01"])

        var directConfig = initial
        directConfig.mode = .directOnly
        let directStatus = await runtime.apply(directConfig)
        XCTAssertEqual(directStatus.mode, .directOnly)
        XCTAssertTrue(directStatus.directActive)
        XCTAssertTrue(directStatus.directEnabled)
        XCTAssertFalse(directStatus.suiteBridgeActive)
        XCTAssertEqual(directStatus.suiteBridgeTokenCount, 0)
        let bridgeAfterDirect = await runtime.validateSuiteBridgeToken(bridgeToken)
        XCTAssertFalse(bridgeAfterDirect)
        let issueInDirectOnly = await runtime.issueSuiteBridgeToken()
        XCTAssertNil(issueInDirectOnly)
        let rawCountDirect = await runtime.suiteBridgeTokenCount()
        XCTAssertEqual(rawCountDirect, 0)
        let directEnabledAfterDirect = await service.isEnabled
        XCTAssertTrue(directEnabledAfterDirect)
        let identityDirectOnly = await service.handle(method: "GET", target: identityTarget)
        XCTAssertEqual(identityDirectOnly.status, 200)
        let oldSessionDirectOnly = await service.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: directHeaders
        )
        XCTAssertEqual(oldSessionDirectOnly.status, 200)
        let secondDirectSession = try await issueSession(
            service, token: inviteToken, nonce: "runtime-nonce-2"
        )
        XCTAssertNotEqual(secondDirectSession.pair, directSession.pair)

        let dualAgainStatus = await runtime.apply(initial)
        XCTAssertTrue(dualAgainStatus.directActive)
        XCTAssertTrue(dualAgainStatus.directEnabled)
        XCTAssertTrue(dualAgainStatus.suiteBridgeActive)
        XCTAssertEqual(dualAgainStatus.suiteBridgeTokenCount, 0)
        let oldBridgeStillInvalid = await runtime.validateSuiteBridgeToken(bridgeToken)
        XCTAssertFalse(oldBridgeStillInvalid)
        let newIssuedToken = await runtime.issueSuiteBridgeToken()
        let newBridgeToken = try XCTUnwrap(newIssuedToken)
        XCTAssertTrue(newBridgeToken.hasPrefix("sbs_"))
        let newBridgeValid = await runtime.validateSuiteBridgeToken(newBridgeToken)
        XCTAssertTrue(newBridgeValid)
        let oldSessionDualAgain = await service.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: directHeaders
        )
        XCTAssertEqual(oldSessionDualAgain.status, 200)
        let statusDualAgain = await runtime.status()
        XCTAssertEqual(statusDualAgain.suiteBridgeTokenCount, 1)

        var directOffConfig = initial
        directOffConfig.directChannelEnabled = false
        let offStatus = await runtime.apply(directOffConfig)
        XCTAssertEqual(offStatus.mode, .dualHybrid)
        XCTAssertFalse(offStatus.directActive)
        XCTAssertFalse(offStatus.directEnabled)
        XCTAssertTrue(offStatus.suiteBridgeActive)
        XCTAssertEqual(offStatus.suiteBridgeTokenCount, 1)
        XCTAssertEqual(offStatus.serviceId, DirectFixture.serviceId)
        let bridgeStillValid = await runtime.validateSuiteBridgeToken(newBridgeToken)
        XCTAssertTrue(bridgeStillValid)
        let identityDirectOff = await service.handle(method: "GET", target: identityTarget)
        assertError(
            identityDirectOff, status: 503, code: "direct_channel_disabled",
            detail: "direct video channel is switched off"
        )
        let oldSessionDirectOff = await service.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: directHeaders
        )
        assertError(
            oldSessionDirectOff, status: 503, code: "direct_channel_disabled",
            detail: "direct video channel is switched off"
        )

        let reenabledStatus = await runtime.apply(initial)
        XCTAssertTrue(reenabledStatus.directActive)
        XCTAssertTrue(reenabledStatus.directEnabled)
        XCTAssertTrue(reenabledStatus.suiteBridgeActive)
        XCTAssertEqual(reenabledStatus.suiteBridgeTokenCount, 1)
        let oldSessionReenabled = await service.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: directHeaders
        )
        XCTAssertEqual(oldSessionReenabled.status, 200)
        let bridgeReenabledValid = await runtime.validateSuiteBridgeToken(newBridgeToken)
        XCTAssertTrue(bridgeReenabledValid)

        let ttlIssued = await runtime.issueSuiteBridgeToken(ttlSeconds: 1)
        let ttlToken = try XCTUnwrap(ttlIssued)
        let ttlValidBefore = await runtime.validateSuiteBridgeToken(ttlToken)
        XCTAssertTrue(ttlValidBefore)
        let ttlRawBefore = await runtime.suiteBridgeTokenCount()
        XCTAssertEqual(ttlRawBefore, 2)
        let ttlStatusBefore = await runtime.status()
        XCTAssertEqual(ttlStatusBefore.suiteBridgeTokenCount, 2)
        clock.advance(2)
        let ttlValidAfter = await runtime.validateSuiteBridgeToken(ttlToken)
        XCTAssertFalse(ttlValidAfter)
        let bridgeStillValidAfterTtl = await runtime.validateSuiteBridgeToken(newBridgeToken)
        XCTAssertTrue(bridgeStillValidAfterTtl)
        let ttlRawAfter = await runtime.suiteBridgeTokenCount()
        XCTAssertEqual(ttlRawAfter, 2)
        let ttlStatusAfter = await runtime.status()
        XCTAssertEqual(ttlStatusAfter.suiteBridgeTokenCount, 1)
        let revokedExpired = await runtime.revokeSuiteBridgeToken(ttlToken)
        XCTAssertTrue(revokedExpired)
        let revokedExpiredAgain = await runtime.revokeSuiteBridgeToken(ttlToken)
        XCTAssertFalse(revokedExpiredAgain)
        let rawAfterRevoke = await runtime.suiteBridgeTokenCount()
        XCTAssertEqual(rawAfterRevoke, 1)

        let identityEnd = try await service.identity()
        XCTAssertEqual(identityEnd.serviceId, identityStart.serviceId)
        XCTAssertEqual(identityEnd.displayName, identityStart.displayName)
        XCTAssertEqual(identityEnd.publicKey, identityStart.publicKey)
        XCTAssertEqual(identityEnd.fingerprint, identityStart.fingerprint)
        XCTAssertTrue(
            isValidSignature(signedIdentityObject(identityEnd), publicKey: identityEnd.publicKey)
        )
        XCTAssertTrue(
            isValidSignature(signedIdentityObject(identityStart), publicKey: identityStart.publicKey)
        )

        let virtualConfig = RuntimeConfig(
            mode: .directOnly,
            directChannelEnabled: true,
            serviceId: "svc-virtual",
            channelName: "Virtual",
            suiteBridgeOrigin: "https://suite.example"
        )
        let virtualRuntime = ChannelDeliveryRuntime(
            config: virtualConfig, directChannel: nil, now: { clock.now }
        )
        let virtualInitial = await virtualRuntime.status()
        XCTAssertFalse(virtualInitial.directActive)
        XCTAssertFalse(virtualInitial.directEnabled)
        XCTAssertFalse(virtualInitial.suiteBridgeActive)
        XCTAssertEqual(virtualInitial.serviceId, "svc-virtual")
        XCTAssertEqual(virtualInitial.suiteBridgeTokenCount, 0)
        let virtualApplied = await virtualRuntime.apply(virtualConfig)
        XCTAssertFalse(virtualApplied.directActive)
        XCTAssertFalse(virtualApplied.directEnabled)
        let virtualIssue = await virtualRuntime.issueSuiteBridgeToken()
        XCTAssertNil(virtualIssue)
        let virtualValidate = await virtualRuntime.validateSuiteBridgeToken("sbs_any")
        XCTAssertFalse(virtualValidate)
        let virtualRaw = await virtualRuntime.suiteBridgeTokenCount()
        XCTAssertEqual(virtualRaw, 0)
        let virtualDual = await virtualRuntime.apply(
            RuntimeConfig(mode: .dualHybrid, serviceId: "svc-virtual")
        )
        XCTAssertFalse(virtualDual.directActive)
        XCTAssertFalse(virtualDual.directEnabled)
        XCTAssertTrue(virtualDual.suiteBridgeActive)
        XCTAssertEqual(virtualDual.serviceId, "svc-virtual")
    }

    // MARK: 14. Watermark workflow approval + single use

    func testWatermarkWorkflowRequiresApprovalAndExecutesOnce() async throws {
        let base = self.base!
        let clock = self.clock!
        let sourceDir = base.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("session.mp4")
        try Data("movie-bytes".utf8).write(to: sourceURL)
        let outputDirectory = base.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let direct = makeService(rootName: "watermark")
        let signer = OneShotApprovalSigner(
            key: Data(repeating: 0x42, count: 32), persisted: false
        )
        let gate = OneShotApprovalGate(signer: signer)
        let recorder = DirectWorkflowRecorder(outputDirectory: outputDirectory, direct: direct)
        let workflow = DirectChannelWatermarkWorkflow(
            gate: gate,
            direct: direct,
            outputDirectory: outputDirectory,
            clock: { clock.now },
            embed: { payload in recorder.runEmbed(payload) },
            publish: { sourceURL, channelID, title, description, requestedVideo, watermark in
                try await recorder.publish(
                    sourceURL: sourceURL,
                    channelID: channelID,
                    title: title,
                    description: description,
                    requestedVideo: requestedVideo,
                    watermark: watermark
                )
            }
        )

        let missingEmpty = await channelFailure("empty source") {
            try await workflow.requestEmbed(
                inputPath: "   ", queueID: 1, channelID: "demo", title: "t"
            )
        }
        XCTAssertEqual(missingEmpty?.testKind, "invalid")
        XCTAssertEqual(missingEmpty?.testDetail, "watermark_request needs a source file path")

        let missingFile = await channelFailure("missing source") {
            try await workflow.requestEmbed(
                inputPath: sourceDir.appendingPathComponent("missing.mp4").path,
                queueID: 1, channelID: "demo", title: "t"
            )
        }
        XCTAssertEqual(missingFile?.testKind, "invalid")
        XCTAssertEqual(
            missingFile?.testDetail,
            "watermark source file does not exist or is not a regular file"
        )
        let directorySource = await channelFailure("directory source") {
            try await workflow.requestEmbed(
                inputPath: sourceDir.path, queueID: 1, channelID: "demo", title: "t"
            )
        }
        XCTAssertEqual(directorySource?.testKind, "invalid")
        XCTAssertEqual(
            directorySource?.testDetail,
            "watermark source file does not exist or is not a regular file"
        )
        let badQueue = await channelFailure("negative queue") {
            try await workflow.requestEmbed(
                inputPath: sourceURL.path, queueID: -1, channelID: "demo", title: "t"
            )
        }
        XCTAssertEqual(badQueue?.testKind, "invalid")
        XCTAssertEqual(badQueue?.testDetail, "queue id must be a non-negative integer")
        let badVideo = await channelFailure("bad video id") {
            try await workflow.requestEmbed(
                inputPath: sourceURL.path, queueID: 1, channelID: "demo", title: "t",
                requestedVideoID: "bad id"
            )
        }
        XCTAssertEqual(badVideo?.testKind, "invalid")
        XCTAssertEqual(
            badVideo?.testDetail,
            "requested video id must match [A-Za-z0-9_-]{1,48}"
        )
        let pendingZero = await workflow.pendingApprovals()
        XCTAssertTrue(pendingZero.isEmpty)
        let countZero = await workflow.pendingCount()
        XCTAssertEqual(countZero, 0)
        XCTAssertEqual(recorder.embedCallCount(), 0)
        XCTAssertTrue(recorder.publishCalls().isEmpty)

        let request = try await workflow.requestEmbed(
            inputPath: sourceURL.path,
            queueID: 9,
            queueName: "  Warroom Queue  ",
            channelID: "demo",
            title: "  水印节目  ",
            description: "  描述  ",
            requestedVideoID: "wm01"
        )
        XCTAssertTrue(request.ok)
        XCTAssertEqual(request.verb, "watermark_request")
        let approvalDetail = "zero_trust_warroom.embed queueID 9 (Warroom Queue) · source session.mp4 · 批准后仅执行一次"
        XCTAssertEqual(request.detail, approvalDetail)
        XCTAssertEqual(request.videoId, "wm01")
        XCTAssertEqual(request.serviceId, DirectFixture.serviceId)
        XCTAssertEqual(request.approvalStatus ?? "", "pending_user_approval")
        XCTAssertEqual(request.pendingCount ?? -1, 1)
        let approvalID = try XCTUnwrap(request.approvalId)

        let pending = await workflow.pendingApprovals()
        XCTAssertEqual(pending.count, 1)
        let row = try XCTUnwrap(pending.first)
        XCTAssertEqual(row.approvalId, approvalID)
        XCTAssertEqual(row.title, "水印节目")
        XCTAssertEqual(row.detail, approvalDetail)
        XCTAssertEqual(row.status, "pending_user_approval")
        XCTAssertEqual(row.video ?? "", "wm01")
        XCTAssertEqual(row.sourceName ?? "", "session.mp4")
        let pendingOne = await workflow.pendingCount()
        XCTAssertEqual(pendingOne, 1)

        let ticketOptional = await gate.ticket(id: approvalID)
        let ticket = try XCTUnwrap(ticketOptional)
        XCTAssertEqual(ticket.card.title, "视频水印审批 · session.mp4")
        XCTAssertEqual(ticket.card.detail, approvalDetail)
        XCTAssertEqual(ticket.binding.kind, "execution.zero_trust_warroom")
        XCTAssertEqual(ticket.binding.target, "zero_trust_warroom.embed")
        let expectedPayload: [String: JSONValue] = [
            "input": .string(sourceURL.path),
            "id": .int(9)
        ]
        let expectedBinding = NodeExecutionCoordinator.approvalBinding(
            engine: EngineKind.zeroTrustWarroom.rawValue,
            action: "embed",
            payload: expectedPayload
        )
        XCTAssertEqual(ticket.binding.digest, expectedBinding.digest)

        let unapproved = await channelFailure("unapproved publish") {
            try await workflow.publishApproved(approvalId: approvalID)
        }
        XCTAssertEqual(unapproved?.testKind, "refused")
        XCTAssertTrue(unapproved?.testDetail.contains("not been granted") == true)
        XCTAssertEqual(recorder.embedCallCount(), 0)
        XCTAssertTrue(recorder.publishCalls().isEmpty)

        let approved = try await workflow.approve(approvalId: approvalID)
        XCTAssertTrue(approved.ok)
        XCTAssertEqual(approved.verb, "watermark_approve")
        XCTAssertEqual(
            approved.detail,
            "approved; run watermark_publish to execute the single-use embed"
        )
        XCTAssertEqual(approved.approvalStatus ?? "", "approved")
        XCTAssertEqual(approved.pendingCount ?? -1, 0)

        let published = try await workflow.publishApproved(approvalId: approvalID)
        XCTAssertTrue(published.ok)
        XCTAssertEqual(published.verb, "watermark_publish")
        XCTAssertEqual(published.detail, DirectWorkflowRecorder.publishDetail)
        XCTAssertEqual(published.serviceId, DirectFixture.serviceId)
        let directIdentity = try await direct.identity()
        XCTAssertEqual(published.fingerprint, directIdentity.fingerprint)
        XCTAssertEqual(published.displayName, DirectFixture.displayName)
        XCTAssertEqual(published.videoId, "wm01")
        XCTAssertEqual(published.approvalId, approvalID)
        XCTAssertEqual(published.approvalStatus ?? "", "consumed")
        XCTAssertEqual(published.pendingCount ?? -1, 0)
        XCTAssertEqual(published.manifestDigest, DirectWorkflowRecorder.publishManifest)

        let expectedArtifact = "session-\(ENGGopWatermark.fingerprint(queue: "", queueID: 9)).mp4"
        let expectedWatermark = DirectChannelWatermarkInfo(
            queueId: 9,
            queueName: "Warroom Queue",
            payloadBits: 64,
            slots: 16,
            repeats: 2,
            holes: 1,
            approvalId: approvalID,
            artifactName: expectedArtifact,
            traceSha256: Digest.sha256Hex(DirectWorkflowRecorder.traceData)
        )
        let publishedWatermark = try XCTUnwrap(published.watermark)
        XCTAssertEqual(publishedWatermark, expectedWatermark)
        XCTAssertEqual(recorder.embedCallCount(), 1)
        let payloads = recorder.recordedPayloads()
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads.first?["input"]?.stringValue, sourceURL.path)
        XCTAssertEqual(payloads.first?["id"]?.intValue, 9)
        let publishCalls = recorder.publishCalls()
        XCTAssertEqual(publishCalls.count, 1)
        let call = try XCTUnwrap(publishCalls.first)
        XCTAssertEqual(call.sourceName, expectedArtifact)
        XCTAssertEqual(call.channelID, "demo")
        XCTAssertEqual(call.title, "水印节目")
        XCTAssertEqual(call.description, "描述")
        XCTAssertEqual(call.requestedVideo ?? "", "wm01")
        XCTAssertEqual(call.watermark, expectedWatermark)

        let listed = try await direct.listVideos()
        XCTAssertEqual(listed.videos?.count, 1)
        let video = try XCTUnwrap(listed.videos?.first)
        XCTAssertEqual(video.videoId, "wm01")
        XCTAssertEqual(video.channelId, "demo")
        XCTAssertEqual(video.title, "水印节目")
        XCTAssertEqual(video.description, "描述")
        XCTAssertEqual(video.durationMs, 5_000)
        XCTAssertEqual(video.publishedAtMs, DirectFixture.publishedMs)
        XCTAssertEqual(video.watermark, expectedWatermark)
        XCTAssertEqual(video.manifestSha256, DirectWorkflowRecorder.publishManifest)

        let invite = try await direct.createInvite(label: "watermark")
        let token = try XCTUnwrap(invite.token)
        let session = try await issueSession(direct, token: token, nonce: "watermark-nonce-1")
        let catalogReply = await direct.handle(
            method: "GET",
            target: "/api/v1/business/catalog",
            headers: authHeaders(pairwise: session.pair, session: session.session)
        )
        XCTAssertEqual(catalogReply.status, 200)
        let catalog = jsonObject(catalogReply)
        let cards = try XCTUnwrap(catalog["video_cards"] as? [[String: Any]])
        XCTAssertEqual(cards.count, 1)
        let card = try XCTUnwrap(cards.first)
        let cardFields = try XCTUnwrap(card["fields"] as? [String: Any])
        XCTAssertEqual(cardFields["title"] as? String, "水印节目")
        XCTAssertEqual(cardFields["description"] as? String, "描述")
        XCTAssertEqual(cardFields["duration_ms"] as? Int, 5_000)
        let cardWatermark = try XCTUnwrap(cardFields["watermark"] as? [String: Any])
        XCTAssertEqual(cardWatermark["queue_id"] as? Int, 9)
        XCTAssertEqual(cardWatermark["queue_name"] as? String, "Warroom Queue")
        XCTAssertEqual(cardWatermark["payload_bits"] as? Int, 64)
        XCTAssertEqual(cardWatermark["slots"] as? Int, 16)
        XCTAssertEqual(cardWatermark["repeats"] as? Int, 2)
        XCTAssertEqual(cardWatermark["holes"] as? Int, 1)
        XCTAssertEqual(cardWatermark["approval_id"] as? String, approvalID)
        XCTAssertEqual(cardWatermark["artifact_name"] as? String, expectedArtifact)
        XCTAssertEqual(
            cardWatermark["trace_sha256"] as? String,
            Digest.sha256Hex(DirectWorkflowRecorder.traceData)
        )
        XCTAssertTrue(isValidSignature(card, publicKey: directIdentity.publicKey))

        let replay = await channelFailure("replayed publish") {
            try await workflow.publishApproved(approvalId: approvalID)
        }
        XCTAssertEqual(replay?.testKind, "conflict")
        XCTAssertTrue(replay?.testDetail.contains("already used once") == true)
        XCTAssertEqual(recorder.embedCallCount(), 1)
        XCTAssertEqual(recorder.publishCalls().count, 1)

        let unknownApprove = await channelFailure("approve unknown") {
            try await workflow.approve(approvalId: "missing-id")
        }
        XCTAssertEqual(unknownApprove?.testKind, "notFound")
        XCTAssertEqual(unknownApprove?.testDetail, "no such watermark approval")
        let unknownReject = await channelFailure("reject unknown") {
            try await workflow.reject(approvalId: "missing-id")
        }
        XCTAssertEqual(unknownReject?.testKind, "notFound")
        XCTAssertEqual(unknownReject?.testDetail, "no such watermark approval")
        let unknownPublish = await channelFailure("publish unknown") {
            try await workflow.publishApproved(approvalId: "missing-id")
        }
        XCTAssertEqual(unknownPublish?.testKind, "notFound")
        XCTAssertEqual(unknownPublish?.testDetail, "no such watermark approval")
    }

    // MARK: 15. Watermark workflow refusal, expiry and missing output

    func testWatermarkWorkflowRefusalExpiryAndMissingOutput() async throws {
        let base = self.base!
        let clock = self.clock!
        let sourceDir = base.appendingPathComponent("source15", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("clip.mp4")
        try Data("movie".utf8).write(to: sourceURL)
        let outputDirectory = base.appendingPathComponent("output15", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let direct = makeService(rootName: "watermark15")
        let signer = OneShotApprovalSigner(
            key: Data(repeating: 0x24, count: 32), persisted: false
        )
        let gate = OneShotApprovalGate(signer: signer)
        let recorder = DirectWorkflowRecorder(outputDirectory: outputDirectory, direct: direct)
        let workflow = DirectChannelWatermarkWorkflow(
            gate: gate,
            direct: direct,
            outputDirectory: outputDirectory,
            clock: { clock.now },
            embed: { payload in recorder.runEmbed(payload) },
            publish: { sourceURL, channelID, title, description, requestedVideo, watermark in
                try await recorder.publish(
                    sourceURL: sourceURL,
                    channelID: channelID,
                    title: title,
                    description: description,
                    requestedVideo: requestedVideo,
                    watermark: watermark
                )
            }
        )

        let rejectRequest = try await workflow.requestEmbed(
            inputPath: sourceURL.path, queueID: 2, channelID: "demo", title: "拒绝片段"
        )
        let rejectID = try XCTUnwrap(rejectRequest.approvalId)
        let rejected = try await workflow.reject(approvalId: rejectID)
        XCTAssertTrue(rejected.ok)
        XCTAssertEqual(rejected.verb, "watermark_reject")
        XCTAssertEqual(rejected.detail, "rejected; nothing was embedded or published")
        XCTAssertEqual(rejected.approvalStatus ?? "", "denied")
        XCTAssertEqual(rejected.pendingCount ?? -1, 0)
        let publishRejected = await channelFailure("publish rejected") {
            try await workflow.publishApproved(approvalId: rejectID)
        }
        XCTAssertEqual(publishRejected?.testKind, "refused")
        XCTAssertTrue(publishRejected?.testDetail.contains("owner denied") == true)
        XCTAssertEqual(recorder.embedCallCount(), 0)
        XCTAssertEqual(recorder.publishCalls().count, 0)

        let expiryRequest = try await workflow.requestEmbed(
            inputPath: sourceURL.path, queueID: 3, channelID: "demo", title: "过期片段"
        )
        let expiryID = try XCTUnwrap(expiryRequest.approvalId)
        let expiryApproved = try await workflow.approve(approvalId: expiryID)
        XCTAssertEqual(expiryApproved.approvalStatus ?? "", "approved")
        clock.advance(601)
        let publishExpired = await channelFailure("publish expired") {
            try await workflow.publishApproved(approvalId: expiryID)
        }
        XCTAssertEqual(publishExpired?.testKind, "refused")
        XCTAssertTrue(publishExpired?.testDetail.contains("approval expired") == true)
        XCTAssertEqual(recorder.embedCallCount(), 0)
        XCTAssertEqual(recorder.publishCalls().count, 0)

        clock.set(DirectFixture.fixedNow)
        recorder.setMode(.missingFiles)
        let missingRequest = try await workflow.requestEmbed(
            inputPath: sourceURL.path, queueID: 4, channelID: "demo", title: "缺文件"
        )
        let missingID = try XCTUnwrap(missingRequest.approvalId)
        _ = try await workflow.approve(approvalId: missingID)
        let missingFailure = await channelFailure("missing output") {
            try await workflow.publishApproved(approvalId: missingID)
        }
        XCTAssertEqual(missingFailure?.testKind, "failed")
        XCTAssertEqual(
            missingFailure?.testDetail,
            "the watermarked output file was not found in the output directory"
        )
        XCTAssertEqual(recorder.embedCallCount(), 1)
        XCTAssertEqual(recorder.publishCalls().count, 0)
        let missingReplay = await channelFailure("missing output replay") {
            try await workflow.publishApproved(approvalId: missingID)
        }
        XCTAssertEqual(missingReplay?.testKind, "conflict")
        XCTAssertTrue(missingReplay?.testDetail.contains("already used once") == true)
        XCTAssertEqual(recorder.embedCallCount(), 1)
        XCTAssertEqual(recorder.publishCalls().count, 0)

        recorder.setMode(.fail)
        let failRequest = try await workflow.requestEmbed(
            inputPath: sourceURL.path, queueID: 5, channelID: "demo", title: "失败"
        )
        let failID = try XCTUnwrap(failRequest.approvalId)
        _ = try await workflow.approve(approvalId: failID)
        let failFailure = await channelFailure("embed failure") {
            try await workflow.publishApproved(approvalId: failID)
        }
        XCTAssertEqual(failFailure?.testKind, "failed")
        XCTAssertTrue(failFailure?.testDetail.contains("zero_trust_warroom embed failed") == true)
        XCTAssertEqual(recorder.embedCallCount(), 2)
        XCTAssertEqual(recorder.publishCalls().count, 0)
        let failReplay = await channelFailure("embed failure replay") {
            try await workflow.publishApproved(approvalId: failID)
        }
        XCTAssertEqual(failReplay?.testKind, "conflict")
        XCTAssertTrue(failReplay?.testDetail.contains("already used once") == true)
        XCTAssertEqual(recorder.embedCallCount(), 2)
        XCTAssertEqual(recorder.publishCalls().count, 0)
    }

    // MARK: 16. ChannelService publication bridge

    func testChannelServicePublicationRegistersVideoForDirectPlayback() async throws {
        let base = self.base!
        let clock = self.clock!
        let direct = makeService(rootName: "direct-publish")
        let directRoot = base.appendingPathComponent("direct-publish", isDirectory: true)
        let stagingRoot = directRoot.appendingPathComponent("staging", isDirectory: true)
        let channelDirectory = base.appendingPathComponent("channel-publish", isDirectory: true)
        let channelRoot = channelDirectory.appendingPathComponent("channels", isDirectory: true)
        let service = ChannelService(
            root: channelRoot,
            ledgerURL: channelRoot.appendingPathComponent("index.json"),
            keyDirectory: channelDirectory.appendingPathComponent("vault/channels", isDirectory: true),
            contentKeyDirectory: channelDirectory.appendingPathComponent("vault/channels/content", isDirectory: true),
            segmentSeconds: 1,
            sink: nil,
            nodeID: "test-node",
            verifyWorkspace: channelDirectory.appendingPathComponent("sandboxes", isDirectory: true),
            directChannel: direct,
            now: { clock.now }
        )
        var createRequest = ChannelControlRequest(verb: "create_channel")
        createRequest.channel = "demo"
        createRequest.title = "Demo Channel"
        createRequest.access = "free"
        let created = try await service.control(createRequest)
        XCTAssertTrue(created.ok)

        let sourceURL = base.appendingPathComponent("source16/clip.mp4", isDirectory: false)
        try writeSourceMovie(to: sourceURL, seconds: 2, fps: 15)
        let watermark = DirectChannelWatermarkInfo(
            queueId: 4,
            queueName: "审批水印",
            approvalId: "apr-test",
            traceSha256: String(repeating: "b", count: 64)
        )
        let report = try await service.publishExternalSource(
            sourceURL: sourceURL,
            channelID: "demo",
            requestedVideo: "direct01",
            title: "直连测试片",
            description: "来自 ChannelTranscoder",
            deleteSource: false,
            watermark: watermark
        )
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.verb, "publish_external")
        XCTAssertEqual(report.channel ?? "", "demo")
        XCTAssertEqual(report.video ?? "", "direct01")
        XCTAssertEqual(report.status ?? "", "published")
        let manifestDigest = try XCTUnwrap(report.manifestDigest)
        let merkleRoot = try XCTUnwrap(report.merkleRoot)
        XCTAssertFalse(manifestDigest.isEmpty)
        XCTAssertFalse(merkleRoot.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))

        let listed = try await direct.listVideos()
        XCTAssertEqual(listed.videos?.count, 1)
        let video = try XCTUnwrap(listed.videos?.first)
        XCTAssertEqual(video.videoId, "direct01")
        XCTAssertEqual(video.channelId, "demo")
        XCTAssertEqual(video.title, "直连测试片")
        XCTAssertEqual(video.description, "来自 ChannelTranscoder")
        XCTAssertGreaterThan(video.durationMs, 1_500)
        XCTAssertLessThan(video.durationMs, 5_000)
        XCTAssertEqual(video.publishedAtMs, clock.ms)
        XCTAssertEqual(video.watermark, watermark)
        XCTAssertEqual(video.manifestSha256, manifestDigest)
        XCTAssertGreaterThanOrEqual(video.renditionCount, 1)
        XCTAssertGreaterThanOrEqual(video.segmentCount, 1)
        let remainingStaging = (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path)) ?? []
        XCTAssertTrue(remainingStaging.isEmpty)

        let invite = try await direct.createInvite(label: "publish")
        let token = try XCTUnwrap(invite.token)
        let session = try await issueSession(direct, token: token, nonce: "publish-nonce-1")
        let headers = authHeaders(pairwise: session.pair, session: session.session)
        let identity = try await direct.identity()
        let catalogReply = await direct.handle(
            method: "GET", target: "/api/v1/business/catalog", headers: headers
        )
        XCTAssertEqual(catalogReply.status, 200)
        let catalog = jsonObject(catalogReply)
        let cards = try XCTUnwrap(catalog["video_cards"] as? [[String: Any]])
        XCTAssertEqual(cards.count, 1)
        let card = try XCTUnwrap(cards.first)
        let cardFields = try XCTUnwrap(card["fields"] as? [String: Any])
        XCTAssertEqual(cardFields["title"] as? String, "直连测试片")
        XCTAssertEqual(cardFields["description"] as? String, "来自 ChannelTranscoder")
        XCTAssertEqual(cardFields["duration_ms"] as? Int, video.durationMs)
        let cardWatermark = try XCTUnwrap(cardFields["watermark"] as? [String: Any])
        XCTAssertEqual(cardWatermark["approval_id"] as? String, "apr-test")
        XCTAssertEqual(cardWatermark["queue_id"] as? Int, 4)
        XCTAssertTrue(isValidSignature(card, publicKey: identity.publicKey))

        let watchReply = await direct.handle(
            method: "GET", target: "/api/v1/business/videos/direct01", headers: headers
        )
        XCTAssertEqual(watchReply.status, 200)
        let watch = jsonObject(watchReply)
        let playerURL = try XCTUnwrap(watch["player_url"] as? String)
        let coverURL = try XCTUnwrap(watch["cover_url"] as? String)
        let ticket = try XCTUnwrap(queryValue(playerURL, name: "ticket"))
        let h5Reply = await direct.handle(method: "GET", target: requestTarget(playerURL))
        XCTAssertEqual(h5Reply.status, 200)
        let html = try XCTUnwrap(String(data: h5Reply.body, encoding: .utf8))
        XCTAssertTrue(
            html.contains("<video playsinline controls src=\"/media/hls/direct01/playlist.m3u8?ticket=")
        )
        XCTAssertFalse(html.contains("<script"))

        let masterReply = await direct.handle(
            method: "GET", target: "/media/hls/direct01/playlist.m3u8?ticket=\(ticket)"
        )
        XCTAssertEqual(masterReply.status, 200)
        let masterText = try XCTUnwrap(String(data: masterReply.body, encoding: .utf8))
        let masterLines = masterText
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        let masterURI = try XCTUnwrap(masterLines.first)
        XCTAssertTrue(masterURI.contains("?ticket="))
        let renditionPath = masterURI.components(separatedBy: "?").first ?? masterURI
        let renditionParts = renditionPath.split(separator: "/").map(String.init)
        XCTAssertEqual(renditionParts.count, 2)
        XCTAssertEqual(renditionParts[1], "media.m3u8")
        let renditionID = renditionParts[0]

        let mediaReply = await direct.handle(
            method: "GET",
            target: "/media/hls/direct01/\(renditionPath)?ticket=\(ticket)"
        )
        XCTAssertEqual(mediaReply.status, 200)
        let mediaText = try XCTUnwrap(String(data: mediaReply.body, encoding: .utf8))
        XCTAssertTrue(mediaText.contains("#EXT-X-MAP:URI=\"init.mp4?ticket=\(ticket)\""))
        let mediaLeaves = mediaText
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        XCTAssertFalse(mediaLeaves.isEmpty)
        let firstLeafLine = try XCTUnwrap(mediaLeaves.first)
        let firstLeaf = firstLeafLine.components(separatedBy: "?").first ?? firstLeafLine
        XCTAssertTrue(firstLeafLine.hasPrefix("\(firstLeaf)?"))
        XCTAssertTrue(firstLeafLine.hasSuffix("?ticket=\(ticket)"))

        let initReply = await direct.handle(
            method: "GET",
            target: "/media/hls/direct01/\(renditionID)/init.mp4?ticket=\(ticket)"
        )
        XCTAssertEqual(initReply.status, 200)
        XCTAssertEqual(initReply.headers["Content-Type"], "video/mp4")
        XCTAssertFalse(initReply.body.isEmpty)

        let segmentReply = await direct.handle(
            method: "GET",
            target: "/media/hls/direct01/\(renditionID)/\(firstLeaf)?ticket=\(ticket)"
        )
        XCTAssertEqual(segmentReply.status, 200)
        XCTAssertEqual(segmentReply.headers["Content-Type"], "video/iso.segment")
        XCTAssertFalse(segmentReply.body.isEmpty)
        let total = segmentReply.body.count
        let rangeReply = await direct.handle(
            method: "GET",
            target: "/media/hls/direct01/\(renditionID)/\(firstLeaf)?ticket=\(ticket)",
            headers: ["Range": "bytes=0-1"]
        )
        XCTAssertEqual(rangeReply.status, 206)
        XCTAssertEqual(rangeReply.body.count, 2)
        XCTAssertEqual(rangeReply.headers["Content-Range"], "bytes 0-1/\(total)")

        let coverReply = await direct.handle(method: "GET", target: requestTarget(coverURL))
        XCTAssertEqual(coverReply.status, 200)
        XCTAssertEqual(coverReply.headers["Content-Type"], "image/jpeg")
        XCTAssertGreaterThan(coverReply.body.count, 100)
        XCTAssertEqual(Array(coverReply.body.prefix(2)), [0xFF, 0xD8])

        let duplicate = await channelFailure("duplicate publish") {
            try await service.publishExternalSource(
                sourceURL: sourceURL,
                channelID: "demo",
                requestedVideo: "direct01",
                title: "Duplicate",
                deleteSource: false
            )
        }
        XCTAssertEqual(duplicate?.testKind, "conflict")
        XCTAssertEqual(duplicate?.testDetail, "a video with that id already exists")
        let listedAfterDuplicate = try await direct.listVideos()
        XCTAssertEqual(listedAfterDuplicate.videos?.count, 1)
        let stagingAfterDuplicate = (
            try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path)
        ) ?? []
        XCTAssertTrue(stagingAfterDuplicate.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))

        let missingURL = base.appendingPathComponent("source16/missing.mp4", isDirectory: false)
        let missing = await channelFailure("missing external source") {
            try await service.publishExternalSource(
                sourceURL: missingURL,
                channelID: "demo",
                requestedVideo: "direct02",
                title: "Missing",
                deleteSource: false
            )
        }
        XCTAssertEqual(missing?.testKind, "invalid")
        XCTAssertEqual(missing?.testDetail, "the external source file does not exist")
        let listedFinal = try await direct.listVideos()
        XCTAssertEqual(listedFinal.videos?.count, 1)
        let stagingFinal = (
            try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path)
        ) ?? []
        XCTAssertTrue(stagingFinal.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    func testChannelServicePublicationHandlesAudioBearingExternalSource() async throws {
        let base = self.base!
        let channelRoot = base.appendingPathComponent("channels-audio", isDirectory: true)
        let channelDirectory = base.appendingPathComponent("channel-audio", isDirectory: true)
        let direct = makeService(rootName: "direct-audio")
        let service = ChannelService(
            root: channelRoot,
            ledgerURL: channelRoot.appendingPathComponent("index.json"),
            keyDirectory: channelDirectory.appendingPathComponent("vault/channels", isDirectory: true),
            contentKeyDirectory: channelDirectory.appendingPathComponent("vault/channels/content", isDirectory: true),
            segmentSeconds: 1,
            sink: nil,
            nodeID: "test-node",
            verifyWorkspace: channelDirectory.appendingPathComponent("sandboxes", isDirectory: true),
            directChannel: direct,
            now: { self.clock.now }
        )
        var createRequest = ChannelControlRequest(verb: "create_channel")
        createRequest.channel = "demo"
        createRequest.title = "Demo Channel"
        createRequest.access = "free"
        let created = try await service.control(createRequest)
        XCTAssertTrue(created.ok)

        let sourceDirectory = base.appendingPathComponent("source-audio", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let sourceURL = sourceDirectory.appendingPathComponent("clip-audio.mp4")
        let ffmpeg = try XCTUnwrap(
            Shell.which("ffmpeg"),
            "ffmpeg is required for the audio-bearing external ingest test"
        )
        let generated = await Shell.run(
            ffmpeg,
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-f", "lavfi", "-i", "testsrc=duration=2:size=160x90:rate=25",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                "-g", "25", "-keyint_min", "25", "-sc_threshold", "0",
                "-c:a", "aac", "-shortest", sourceURL.path
            ],
            timeout: 60
        )
        XCTAssertTrue(generated.succeeded, generated.combinedOutput)

        let report = try await service.publishExternalSource(
            sourceURL: sourceURL,
            channelID: "demo",
            requestedVideo: "audio01",
            title: "有音频节目",
            description: "ffmpeg 音视频直连上架",
            deleteSource: false
        )
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.video, "audio01")
        XCTAssertEqual(report.channel, "demo")

        let listed = try await direct.listVideos()
        let video = try XCTUnwrap(listed.videos?.first(where: { $0.videoId == "audio01" }))
        XCTAssertTrue(video.hasAudio)
        XCTAssertGreaterThan(video.durationMs, 1_500)
        XCTAssertLessThan(video.durationMs, 3_500)
        XCTAssertGreaterThanOrEqual(video.segmentCount, 1)
        XCTAssertEqual(video.description, "ffmpeg 音视频直连上架")

        let invite = try await direct.createInvite(label: "audio")
        let token = try XCTUnwrap(invite.token)
        let session = try await issueSession(direct, token: token, nonce: "audio-nonce-1")
        let headers = authHeaders(pairwise: session.pair, session: session.session)
        let watchReply = await direct.handle(
            method: "GET", target: "/api/v1/business/videos/audio01", headers: headers
        )
        XCTAssertEqual(watchReply.status, 200)
        let watch = jsonObject(watchReply)
        let playerURL = try XCTUnwrap(watch["player_url"] as? String)
        let ticket = try XCTUnwrap(queryValue(playerURL, name: "ticket"))
        let masterReply = await direct.handle(
            method: "GET", target: "/media/hls/audio01/playlist.m3u8?ticket=\(ticket)"
        )
        XCTAssertEqual(masterReply.status, 200)
        let master = try XCTUnwrap(String(data: masterReply.body, encoding: .utf8))
        XCTAssertTrue(master.contains("avc1.640029,mp4a.40.2"), master)
        XCTAssertTrue(master.contains("FRAME-RATE=25.000"), master)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    // MARK: 17. POSIX server

    func testDirectServerServesRealHTTPAndEnforcesLimits() async throws {
        let service = makeService(rootName: "server")
        let server = DirectVideoChannelServer(service: service, host: "127.0.0.1", port: 0)
        let bound = try server.start()
        defer { server.stop() }
        XCTAssertGreaterThan(bound, 0)
        XCTAssertEqual(server.actualPort, bound)
        XCTAssertTrue(server.isRunning)
        let startedAgain = try server.start()
        XCTAssertEqual(startedAgain, bound)

        let identityTarget = "/api/v1/suite/identity/services/\(DirectFixture.serviceId)"
        let identityRaw = rawHTTP(
            port: bound, method: "GET", target: identityTarget
        )
        let identityReply = parseRawReply(identityRaw)
        XCTAssertEqual(identityReply.status, 200)
        XCTAssertEqual(identityReply.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertEqual(identityReply.headers["content-length"], "\(identityReply.body.count)")
        XCTAssertEqual(identityReply.headers["connection"], "close")
        XCTAssertEqual(identityReply.headers["cache-control"], "private, no-store")
        XCTAssertEqual(identityReply.headers["x-content-type-options"], "nosniff")
        let identityObject = jsonObject(data: identityReply.body)
        let serviceObject = try XCTUnwrap(identityObject["service"] as? [String: Any])
        let publicKey = try XCTUnwrap(serviceObject["public_key"] as? String)
        XCTAssertTrue(isValidSignature(serviceObject, publicKey: publicKey))

        let headReply = parseRawReply(
            rawHTTP(port: bound, method: "HEAD", target: identityTarget)
        )
        XCTAssertEqual(headReply.status, 200)
        XCTAssertTrue(headReply.body.isEmpty)
        XCTAssertEqual(headReply.headers["content-length"], "\(identityReply.body.count)")

        let invite = try await service.createInvite(label: "raw")
        let token = try XCTUnwrap(invite.token)
        let redeemBody = try JSONSerialization.data(withJSONObject: [
            "token": token,
            "client_nonce": "raw-nonce-0001"
        ])
        let redeemReply = parseRawReply(
            rawHTTP(
                port: bound,
                method: "POST",
                target: "/api/v1/business/connect/redeem",
                headers: ["Content-Type": "application/json"],
                body: redeemBody
            )
        )
        XCTAssertEqual(redeemReply.status, 200)
        let redeemObject = jsonObject(data: redeemReply.body)
        XCTAssertTrue((redeemObject["pairwise_connection_id"] as? String)?.hasPrefix("pw_") == true)
        XCTAssertTrue((redeemObject["session_token"] as? String)?.hasPrefix("bcs_") == true)

        let garbage = parseRawReply(
            rawExchange(port: bound, request: Data("GARBAGE\r\n\r\n".utf8))
        )
        XCTAssertEqual(garbage.status, 400)
        XCTAssertEqual(jsonObject(data: garbage.body)["error"] as? String, "invalid_request")

        let badHeaderName = parseRawReply(
            rawExchange(
                port: bound,
                request: Data("GET / HTTP/1.1\r\nHost : x\r\n\r\n".utf8)
            )
        )
        XCTAssertEqual(badHeaderName.status, 400)
        XCTAssertEqual(jsonObject(data: badHeaderName.body)["error"] as? String, "invalid_request")

        let duplicateHost = parseRawReply(
            rawExchange(
                port: bound,
                request: Data(
                    "GET \(identityTarget) HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n".utf8
                )
            )
        )
        XCTAssertEqual(duplicateHost.status, 400)
        XCTAssertEqual(jsonObject(data: duplicateHost.body)["error"] as? String, "invalid_request")

        let foldedHeader = parseRawReply(
            rawExchange(
                port: bound,
                request: Data(
                    "GET / HTTP/1.1\r\nHost: a\r\n continuation\r\n\r\n".utf8
                )
            )
        )
        XCTAssertEqual(foldedHeader.status, 400)
        XCTAssertEqual(jsonObject(data: foldedHeader.body)["error"] as? String, "invalid_request")

        let hugeBody = parseRawReply(
            rawExchange(
                port: bound,
                request: Data(
                    "POST /api/v1/business/connect/redeem HTTP/1.1\r\nHost: node.local\r\nContent-Length: 99999999\r\n\r\n".utf8
                )
            )
        )
        XCTAssertEqual(hugeBody.status, 413)
        XCTAssertEqual(jsonObject(data: hugeBody.body)["error"] as? String, "payload_too_large")

        let chunked = parseRawReply(
            rawExchange(
                port: bound,
                request: Data(
                    "POST /api/v1/business/connect/redeem HTTP/1.1\r\nHost: node.local\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8
                )
            )
        )
        XCTAssertEqual(chunked.status, 400)
        XCTAssertEqual(jsonObject(data: chunked.body)["error"] as? String, "invalid_request")

        let unknownRoute = parseRawReply(
            rawHTTP(port: bound, method: "GET", target: "/nope")
        )
        XCTAssertEqual(unknownRoute.status, 404)
        XCTAssertEqual(jsonObject(data: unknownRoute.body)["error"] as? String, "not_found")

        server.stop()
        XCTAssertFalse(server.isRunning)
        let closedFD = rawConnect(port: bound)
        XCTAssertEqual(closedFD, -1)
        if closedFD >= 0 {
            close(closedFD)
        }
        server.stop()
    }
}

private extension ChannelFailure {
    var testKind: String {
        switch self {
        case .unavailable: return "unavailable"
        case .notFound: return "notFound"
        case .invalid: return "invalid"
        case .range: return "range"
        case .refused: return "refused"
        case .conflict: return "conflict"
        case .tooLarge: return "tooLarge"
        case .failed: return "failed"
        }
    }

    var testDetail: String {
        switch self {
        case let .unavailable(detail), let .notFound(detail), let .invalid(detail),
             let .range(detail), let .refused(detail), let .conflict(detail),
             let .tooLarge(detail), let .failed(detail):
            return detail
        }
    }
}
