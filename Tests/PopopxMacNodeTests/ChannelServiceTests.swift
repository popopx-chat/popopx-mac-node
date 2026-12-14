//
//  ChannelServiceTests.swift
//  PopopxMacNodeTests — POPOPX Channels: the runtime contract.
//
//  Every test here runs the real pipeline: a tiny H.264 source is written with
//  AVAssetWriter into a temporary inbox, `ChannelService` transcodes, seals,
//  signs and commits it, and the assertions check the bytes on disk, the
//  signed manifest, the token gates and the receipt ledger.
//

import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
import CryptoKit
@testable import PopopxMacNode

final class ChannelTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ date: Date) {
        self.value = date
    }

    var date: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class UpdateRecorder: ChannelUpdateSink, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [ChannelUpdateFrame] = []
    var onDeliver: (() -> Void)?

    func deliverChannelUpdate(_ frame: ChannelUpdateFrame, channel: ChannelRecord) async {
        lock.lock()
        frames.append(frame)
        lock.unlock()
        onDeliver?()
    }

    func recorded() -> [ChannelUpdateFrame] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

final class ChannelServiceTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private var directory: URL!
    private var clock: ChannelTestClock!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-channel-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = ChannelTestClock(fixedNow)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var root: URL { directory.appendingPathComponent("channels", isDirectory: true) }

    private func makeService(sink: (any ChannelUpdateSink)? = nil) -> ChannelService {
        let clock = self.clock!
        return ChannelService(
            root: root,
            ledgerURL: root.appendingPathComponent("index.json"),
            keyDirectory: directory.appendingPathComponent("vault/channels", isDirectory: true),
            contentKeyDirectory: directory.appendingPathComponent("vault/channels/content", isDirectory: true),
            segmentSeconds: 1,
            sink: sink,
            nodeID: "test-node",
            verifyWorkspace: directory.appendingPathComponent("sandboxes", isDirectory: true),
            now: { clock.date }
        )
    }

    private func request(_ verb: String,
                         _ build: (inout ChannelControlRequest) -> Void = { _ in }) -> ChannelControlRequest {
        var request = ChannelControlRequest(verb: verb)
        build(&request)
        return request
    }

    // MARK: Fixtures

    /// A three-second 320×180 H.264 movie with a moving gradient. The encoder
    /// is the platform H.264 encoder; a missing encoder fails the test rather
    /// than skipping it.
    private func writeSourceMovie(to url: URL, seconds: Int = 3, fps: Int32 = 15) throws {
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

    private func stageInboxVideo(channel: String, name: String = "clip.mp4",
                                 seconds: Int = 3) throws {
        let inbox = root.appendingPathComponent(channel, isDirectory: true)
            .appendingPathComponent("inbox", isDirectory: true)
        try writeSourceMovie(to: inbox.appendingPathComponent(name), seconds: seconds)
    }

    private struct TestFollower {
        let signing = Curve25519.Signing.PrivateKey()
        let sealing = Curve25519.KeyAgreement.PrivateKey()

        var signingText: String { MeshCrypto.base64URL(signing.publicKey.rawRepresentation) }
        var sealingText: String { MeshCrypto.base64URL(sealing.publicKey.rawRepresentation) }
    }

    private func follow(_ service: ChannelService, channel: String,
                        follower: TestFollower = TestFollower(),
                        displayName: String = "Fan") async throws -> ChannelControlReport {
        let linkReport = try await service.control(request("link") { $0.channel = channel })
        let link = try XCTUnwrap(linkReport.link)
        var follow = ChannelFollowRequest(
            link: link, displayName: displayName,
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
            $0.displayName = displayName
            $0.signingKey = follower.signingText
            $0.sealingKey = follower.sealingText
            $0.nonce = follow.nonce
            $0.issuedAt = follow.issuedAt
            $0.signature = follow.signature
        })
    }

    private func receiptToken(
        issuer: P256.Signing.PrivateKey, nonce: String, sku: String,
        quantity: Int = 1, txId: String, channel: String,
        video: String? = nil, expiresAtMs: Int64
    ) throws -> String {
        let issuedAtMs = Int64(clock.date.timeIntervalSince1970 * 1000)
        let canonical = Data(
            "popopx|btcpay_channel_receipt|\(nonce)|\(sku)|\(quantity)|\(txId)|\(issuedAtMs)|\(channel)|\(video ?? "")|\(expiresAtMs)".utf8
        )
        let signature = try issuer.signature(for: canonical).derRepresentation
        var components = URLComponents()
        components.scheme = "popopx"
        components.host = "btcpay"
        var items = [
            URLQueryItem(name: "kind", value: "receipt"),
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "n", value: nonce),
            URLQueryItem(name: "sku", value: sku),
            URLQueryItem(name: "q", value: String(quantity)),
            URLQueryItem(name: "tx", value: txId),
            URLQueryItem(name: "t", value: String(issuedAtMs)),
            URLQueryItem(name: "ch", value: channel)
        ]
        if let video { items.append(URLQueryItem(name: "vid", value: video)) }
        items.append(URLQueryItem(name: "x", value: String(expiresAtMs)))
        items.append(URLQueryItem(
            name: "e", value: MeshCrypto.base64URL(issuer.publicKey.x963Representation)
        ))
        items.append(URLQueryItem(name: "s", value: MeshCrypto.base64URL(signature)))
        components.queryItems = items
        return try XCTUnwrap(components.string)
    }

    private func issuedAtMs() -> Int64 {
        Int64(clock.date.timeIntervalSince1970 * 1000)
    }

    private func pinIssuer(_ service: ChannelService, channel: String,
                           issuer: P256.Signing.PrivateKey) async throws {
        let issuerText = MeshCrypto.base64URL(issuer.publicKey.x963Representation)
        _ = try await service.control(request("set_receipt_issuer") {
            $0.channel = channel
            $0.issuer = issuerText
        })
    }

    private func manifest(channel: String, video: String) throws -> ChannelManifest {
        let url = root.appendingPathComponent(channel, isDirectory: true)
            .appendingPathComponent("videos", isDirectory: true)
            .appendingPathComponent(video, isDirectory: true)
            .appendingPathComponent("manifest.json")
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

    private func awaitFailure(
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

    // MARK: Publication

    func testPublishProducesASignedManifestOverTheSealedBytes() async throws {
        let delivered = expectation(description: "channel update delivered")
        let recorder = UpdateRecorder()
        recorder.onDeliver = { delivered.fulfill() }
        let service = makeService(sink: recorder)

        _ = try await service.control(request("create_channel") {
            $0.channel = "demo"
            $0.title = "Demo Channel"
            $0.access = "free"
        })
        try stageInboxVideo(channel: "demo")
        let report = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "clip.mp4"
            $0.title = "Harbour lights"
        })
        XCTAssertEqual(report.video, "harbour-lights",
                       "the video id derives from the title slug when no video id is given")
        XCTAssertEqual(report.verified, nil)

        let snapshot = await service.snapshot()
        XCTAssertTrue(snapshot.available)
        XCTAssertEqual(snapshot.totals.channels, 1)
        XCTAssertEqual(snapshot.totals.videos, 1)
        let channel = try XCTUnwrap(snapshot.channels.first)
        let card = try XCTUnwrap(snapshot.videos.first)
        XCTAssertEqual(card.id, "harbour-lights")
        XCTAssertEqual(card.access, "free")
        XCTAssertGreaterThan(card.segmentCount, 0)
        XCTAssertEqual(card.merkleRoot, report.merkleRoot)

        // The manifest on disk verifies under the channel's own Ed25519 key,
        // and its Merkle root is recomputable from the refs it lists.
        let manifest = try manifest(channel: "demo", video: "harbour-lights")
        XCTAssertEqual(manifest.channel, "demo")
        XCTAssertEqual(manifest.video, "harbour-lights")
        XCTAssertEqual(manifest.access, "free")
        XCTAssertEqual(manifest.publisherKey, channel.publicKey)
        XCTAssertTrue(ChannelCrypto.verify(
            body: ChannelCrypto.manifestSigningBody(manifest),
            signature: manifest.signature, publicKey: channel.publicKey
        ))
        var leaves: [String] = []
        for rendition in manifest.renditions {
            leaves.append(rendition.`init`.sha256)
            leaves.append(contentsOf: rendition.segments.map(\.sha256))
        }
        XCTAssertEqual(ChannelCrypto.merkleRoot(leaves: leaves), manifest.merkleRoot)
        XCTAssertEqual(card.manifestSha256, Digest.sha256Hex(
            try Data(contentsOf: videoDirectory(channel: "demo", video: "harbour-lights")
                .appendingPathComponent("manifest.json"))
        ))
        XCTAssertEqual(card.coverSha256, manifest.cover.sha256)

        // Every media file on disk is ciphertext matching its signed ref, the
        // playlist stays plaintext, and the first segment opens with the key.
        let folder = videoDirectory(channel: "demo", video: "harbour-lights")
        for rendition in manifest.renditions {
            let initURL = folder.appendingPathComponent(rendition.`init`.name)
            let initData = try Data(contentsOf: initURL)
            XCTAssertEqual(Digest.sha256Hex(initData), rendition.`init`.sha256)
            XCTAssertEqual(initData.count, rendition.`init`.bytes)
            for segment in rendition.segments {
                let bytes = try Data(contentsOf: folder.appendingPathComponent(segment.name))
                XCTAssertEqual(Digest.sha256Hex(bytes), segment.sha256)
                XCTAssertEqual(bytes.count, segment.bytes)
            }
            let playlist = try Data(contentsOf: folder.appendingPathComponent(rendition.playlist))
            XCTAssertEqual(Digest.sha256Hex(playlist), rendition.playlistSha256)
            XCTAssertTrue(String(decoding: playlist, as: UTF8.self).hasPrefix("#EXTM3U"))
        }
        let firstRendition = try XCTUnwrap(manifest.renditions.first)
        let firstSegment = try XCTUnwrap(firstRendition.segments.first)
        let key = contentKey(channel: "demo", video: "harbour-lights")
        XCTAssertEqual(key.count, 32)
        XCTAssertEqual(ChannelCrypto.contentKeyID(key), manifest.contentKeyId)
        let ciphertext = try Data(contentsOf: folder.appendingPathComponent(firstSegment.name))
        let plaintext = try ChannelCrypto.openSegment(ciphertext, contentKey: key)
        XCTAssertFalse(plaintext.isEmpty)
        XCTAssertNotEqual(plaintext, ciphertext)

        // The inbox source is consumed only after the commit.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("demo/inbox/clip.mp4").path
        ))

        // The push frame was delivered and signs under the channel key.
        await fulfillment(of: [delivered], timeout: 5)
        let frame = try XCTUnwrap(recorder.recorded().first)
        XCTAssertEqual(frame.video, "harbour-lights")
        XCTAssertEqual(frame.publisherKey, channel.publicKey)
        XCTAssertTrue(ChannelCrypto.verify(
            body: ChannelCrypto.updateSigningBody(frame),
            signature: frame.signature, publicKey: channel.publicKey
        ))

        // The feed re-derives the same frame independently.
        let feed = try await service.feed(channel: "demo")
        XCTAssertEqual(feed.count, 1)
        XCTAssertEqual(feed[0].manifestSha256, card.manifestSha256)
        XCTAssertTrue(ChannelCrypto.verify(
            body: ChannelCrypto.updateSigningBody(feed[0]),
            signature: feed[0].signature, publicKey: channel.publicKey
        ))

        let cover = try await service.cover(channel: "demo", video: "harbour-lights")
        XCTAssertEqual(cover.contentType, "image/jpeg")
        XCTAssertEqual(Digest.sha256Hex(cover.data), manifest.cover.sha256)
    }

    // MARK: Follow plane and range serving

    func testFollowOpensTheContentKeyAndSegmentsServeRanges() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        try stageInboxVideo(channel: "demo")
        _ = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "clip.mp4"
        })
        let manifest = try manifest(channel: "demo", video: "clip")
        let segmentName = try XCTUnwrap(manifest.renditions.first?.segments.first?.name)

        let follower = TestFollower()
        let follow = try await follow(service, channel: "demo", follower: follower)
        XCTAssertEqual(follow.status, "active")
        XCTAssertEqual(follow.issued, 1)
        let token = try XCTUnwrap(follow.token)

        let snapshot = await service.snapshot()
        let record = try XCTUnwrap(snapshot.subscribers.first)
        XCTAssertEqual(record.status, "active")

        // Renewal re-issues exactly the one reachable envelope.
        let renewed = try await service.control(request("renew_token") {
            $0.channel = "demo"
            $0.publicKey = follower.signingText
        })
        XCTAssertEqual(renewed.issued, 1)
        XCTAssertNotNil(renewed.token)

        // Re-mint through the public API and open the envelope it carries.
        let accessKey = try Data(contentsOf: directory
            .appendingPathComponent("vault/channels", isDirectory: true)
            .appendingPathComponent("access.key"))
        let subscriberRecord = ChannelSubscriberRecord(
            channel: "demo", publicKey: follower.signingText,
            sealingKey: follower.sealingText,
            fingerprint: MeshCrypto.fingerprint(publicKeyBase64URL: follower.signingText),
            displayName: "Fan", status: "active", joinedAt: clock.date.ppxISO8601
        )
        let minted = ChannelCrypto.mintAccessToken(
            accessKey: accessKey, channel: "demo", subscriber: subscriberRecord, now: clock.date
        )
        let key = contentKey(channel: "demo", video: "clip")
        let sealedEnvelope = try ChannelCrypto.sealContentKey(
            key, channel: "demo", video: "clip",
            subscriberSealingKeyBase64URL: follower.sealingText
        )
        XCTAssertEqual(
            try ChannelCrypto.openContentKey(
                sealedEnvelope, channel: "demo",
                subscriberSealingPrivateKey: follower.sealing,
                subscriberSealingKeyBase64URL: follower.sealingText
            ),
            key
        )
        XCTAssertEqual(
            ChannelCrypto.verifyAccessToken(minted.token, accessKey: accessKey, now: clock.date)?.channel,
            "demo"
        )

        // Full 200.
        let full = try await service.segment(
            channel: "demo", video: "clip", name: segmentName,
            rangeHeader: nil, token: token
        )
        XCTAssertFalse(full.isPartial)
        XCTAssertEqual(full.contentType, "video/mp4")
        let onDisk = try Data(contentsOf: videoDirectory(channel: "demo", video: "clip")
            .appendingPathComponent(segmentName))
        XCTAssertEqual(full.data, onDisk)
        XCTAssertEqual(full.totalBytes, onDisk.count)
        XCTAssertEqual(Digest.sha256Hex(onDisk),
                       manifest.renditions[0].segments[0].sha256)

        // 206 for `bytes=0-9`, 206 for a suffix range.
        let partial = try await service.segment(
            channel: "demo", video: "clip", name: segmentName,
            rangeHeader: "bytes=0-9", token: token
        )
        XCTAssertTrue(partial.isPartial)
        XCTAssertEqual(partial.rangeLower, 0)
        XCTAssertEqual(partial.rangeUpper, 9)
        XCTAssertEqual(partial.data, onDisk.prefix(10))
        XCTAssertEqual(partial.totalBytes, onDisk.count)
        let suffix = try await service.segment(
            channel: "demo", video: "clip", name: segmentName,
            rangeHeader: "bytes=-5", token: token
        )
        XCTAssertEqual(suffix.data, onDisk.suffix(5))

        // 416 for a start beyond the file.
        await awaitFailure({
            _ = try await service.segment(
                channel: "demo", video: "clip", name: segmentName,
                rangeHeader: "bytes=999999-", token: token
            )
        }, { failure in
            if case .range = failure { return true }
            return false
        }, "range beyond the file")

        // Playlists are public; init and media need a token.
        let playlist = try await service.segment(
            channel: "demo", video: "clip",
            name: try XCTUnwrap(manifest.renditions.first?.playlist),
            rangeHeader: nil, token: nil
        )
        XCTAssertEqual(playlist.contentType, "application/vnd.apple.mpegurl")
        XCTAssertTrue(String(decoding: playlist.data, as: UTF8.self).hasPrefix("#EXTM3U"))
        await awaitFailure({
            _ = try await service.segment(
                channel: "demo", video: "clip",
                name: try XCTUnwrap(manifest.renditions.first?.`init`.name),
                rangeHeader: nil, token: nil
            )
        }, isRefused, "init without a token")
        await awaitFailure({
            _ = try await service.segment(
                channel: "demo", video: "clip", name: segmentName,
                rangeHeader: nil, token: "ppxca1.deadbeef.deadbeef"
            )
        }, isRefused, "malformed token")
        await awaitFailure({
            _ = try await service.segment(
                channel: "demo", video: "clip", name: "../manifest.json",
                rangeHeader: nil, token: token
            )
        }, isNotFound, "traversal segment name")
    }

    // MARK: Membership receipts

    func testMembershipVideoNeedsAReceiptAndRevocationKillsTheToken() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        try stageInboxVideo(channel: "demo", name: "paid.mp4")
        _ = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "paid.mp4"
            $0.access = "members"
        })
        let manifest = try manifest(channel: "demo", video: "paid")
        let segmentName = try XCTUnwrap(manifest.renditions.first?.segments.first?.name)

        let follower = TestFollower()
        let follow = try await follow(service, channel: "demo", follower: follower)
        XCTAssertEqual(follow.status, "active")
        XCTAssertEqual(follow.issued, 0, "a members video has no envelope before a receipt")
        let token = try XCTUnwrap(follow.token)

        await awaitFailure({
            _ = try await service.segment(
                channel: "demo", video: "paid", name: segmentName,
                rangeHeader: nil, token: token
            )
        }, isRefused, "members video without a membership")

        let issuer = P256.Signing.PrivateKey()
        try await pinIssuer(service, channel: "demo", issuer: issuer)

        // A tip naming a video must name a published one.
        await awaitFailure({
            _ = try await service.redeemReceipt(
                try receiptToken(
                    issuer: issuer, nonce: "n-ghost", sku: "com.popopx.channel.tip",
                    txId: "tx-ghost-1", channel: "demo", video: "ghost",
                    expiresAtMs: 0
                ),
                channel: "demo", subscriberKey: follower.signingText
            )
        }, isNotFound, "a receipt for an unpublished video")

        let subscription = try receiptToken(
            issuer: issuer, nonce: "n-sub", sku: "com.popopx.channel.sub.monthly",
            txId: "tx-sub-1", channel: "demo",
            expiresAtMs: issuedAtMs() + 30 * 86_400_000
        )
        let outcome = try await service.redeemReceipt(
            subscription, channel: "demo", subscriberKey: follower.signingText
        )
        XCTAssertTrue(outcome.ok)
        XCTAssertEqual(outcome.kind, "membership")
        XCTAssertEqual(outcome.sats, 0, "the signed receipt carries no amount; funds never touch the node")
        let memberUntil = try XCTUnwrap(outcome.memberUntil.flatMap(Date.ppxFromISO8601))
        let expectedUntil = clock.date.addingTimeInterval(30 * 86_400)
        XCTAssertLessThan(abs(memberUntil.timeIntervalSince(expectedUntil)), 5)
        XCTAssertEqual(outcome.envelopes.count, 1)
        XCTAssertEqual(
            try ChannelCrypto.openContentKey(
                try XCTUnwrap(outcome.envelopes.first), channel: "demo",
                subscriberSealingPrivateKey: follower.sealing,
                subscriberSealingKeyBase64URL: follower.sealingText
            ),
            contentKey(channel: "demo", video: "paid")
        )
        let granted = try await service.segment(
            channel: "demo", video: "paid", name: segmentName,
            rangeHeader: nil, token: token
        )
        XCTAssertEqual(granted.data.count, manifest.renditions[0].segments[0].bytes)

        // The signed expiry is the term, and quantity scales it exactly as the
        // BTCPay signer computes it (x = t + days × quantity × 86 400 000).
        let quarterly = try receiptToken(
            issuer: issuer, nonce: "n-sub-q", sku: "com.popopx.channel.sub.quarterly",
            quantity: 2, txId: "tx-sub-2", channel: "demo",
            expiresAtMs: issuedAtMs() + 2 * 90 * 86_400_000
        )
        let extended = try await service.redeemReceipt(
            quarterly, channel: "demo", subscriberKey: follower.signingText
        )
        XCTAssertEqual(extended.kind, "membership")
        let extendedUntil = try XCTUnwrap(extended.memberUntil.flatMap(Date.ppxFromISO8601))
        let expectedExtended = clock.date.addingTimeInterval(2 * 90 * 86_400)
        XCTAssertLessThan(abs(extendedUntil.timeIntervalSince(expectedExtended)), 5)

        await awaitFailure({
            _ = try await service.redeemReceipt(
                subscription, channel: "demo", subscriberKey: follower.signingText
            )
        }, isRefused, "replayed subscription receipt")

        // A v1 SKU from before the locked protocol is refused.
        await awaitFailure({
            _ = try await service.redeemReceipt(
                try receiptToken(
                    issuer: issuer, nonce: "n-old", sku: "channel:demo",
                    txId: "tx-old-1", channel: "demo", expiresAtMs: 0
                ),
                channel: "demo", subscriberKey: follower.signingText
            )
        }, isInvalid, "a retired v1 SKU")

        // Revocation takes effect for tokens already handed out.
        _ = try await service.control(request("revoke_subscriber") {
            $0.channel = "demo"
            $0.publicKey = follower.signingText
        })
        await awaitFailure({
            _ = try await service.segment(
                channel: "demo", video: "paid", name: segmentName,
                rangeHeader: nil, token: token
            )
        }, isRefused, "revoked follower")
    }

    // MARK: Approval and tips

    func testMembersChannelApprovalAndSelfCustodyTip() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") {
            $0.channel = "vip"
            $0.access = "members"
        })
        try stageInboxVideo(channel: "vip")
        _ = try await service.control(request("publish") {
            $0.channel = "vip"
            $0.name = "clip.mp4"
        })
        let manifest = try manifest(channel: "vip", video: "clip")
        let segmentName = try XCTUnwrap(manifest.renditions.first?.segments.first?.name)

        let follower = TestFollower()
        let pending = try await follow(service, channel: "vip", follower: follower)
        XCTAssertEqual(pending.status, "pending")
        XCTAssertNil(pending.token)
        XCTAssertEqual(pending.issued, 0)

        let approved = try await service.control(request("approve_subscriber") {
            $0.channel = "vip"
            $0.publicKey = follower.signingText
        })
        XCTAssertEqual(approved.status, "active")
        XCTAssertEqual(approved.issued, 1)
        let token = try XCTUnwrap(approved.token)
        let served = try await service.segment(
            channel: "vip", video: "clip", name: segmentName,
            rangeHeader: nil, token: token
        )
        XCTAssertEqual(served.data.count, manifest.renditions[0].segments[0].bytes)

        let issuer = P256.Signing.PrivateKey()
        try await pinIssuer(service, channel: "vip", issuer: issuer)
        let tip = try receiptToken(
            issuer: issuer, nonce: "n-tip", sku: "com.popopx.channel.tip",
            txId: "tx-tip-1", channel: "vip", expiresAtMs: 0
        )
        let tipOutcome = try await service.redeemReceipt(
            tip, channel: "vip", subscriberKey: follower.signingText
        )
        XCTAssertEqual(tipOutcome.kind, "tip")
        XCTAssertEqual(tipOutcome.sats, 0, "a v2 tip receipt carries no amount to trust")
        let badge = try XCTUnwrap(tipOutcome.badge)
        XCTAssertEqual(badge.kind, "tip")
        let snapshot = await service.snapshot()
        let channel = try XCTUnwrap(snapshot.channels.first)
        XCTAssertTrue(ChannelCrypto.verify(
            body: ChannelCrypto.badgeSigningBody(badge),
            signature: badge.signature, publicKey: channel.publicKey
        ))
        XCTAssertEqual(snapshot.totals.sats, 0)
        XCTAssertEqual(snapshot.totals.tips, 1)
        let earning = try XCTUnwrap(snapshot.earnings.first)
        XCTAssertEqual(earning.kind, "tip")
        XCTAssertEqual(earning.sku, "com.popopx.channel.tip")
        XCTAssertEqual(earning.sats, 0)
        XCTAssertEqual(earning.note, "self-custody tip · btcpay v2")
    }

    // MARK: Compute proofs

    func testRelayProofVerifiesAndATamperedOutputIsRejected() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        try stageInboxVideo(channel: "demo")
        _ = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "clip.mp4"
        })
        let manifest = try manifest(channel: "demo", video: "clip")
        let segment = try XCTUnwrap(manifest.renditions.first?.segments.first)
        let follower = TestFollower()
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
        XCTAssertEqual(outcome.rewardDays, 30)
        let badge = try XCTUnwrap(outcome.badge)
        let afterProof = await service.snapshot()
        let channelPublicKey = try XCTUnwrap(afterProof.channels.first?.publicKey)
        XCTAssertTrue(ChannelCrypto.verify(
            body: ChannelCrypto.badgeSigningBody(badge),
            signature: badge.signature, publicKey: channelPublicKey
        ))

        let snapshot = await service.snapshot()
        let verifiedTask = snapshot.tasks.first(where: { $0.task == taskID })
        XCTAssertEqual(verifiedTask?.status, "verified")
        XCTAssertEqual(verifiedTask?.outputSha256, Digest.sha256Hex(ciphertext))
        XCTAssertNotNil(snapshot.subscribers.first?.paidUntil,
                        "rewardDays credits viewing time")

        // A second task on the same segment, answered with a tampered payload
        // that is honestly hashed and signed, is rejected for the bytes.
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
        XCTAssertTrue(rejected.detail.contains("promised ciphertext segment"))
        let after = await service.snapshot()
        XCTAssertEqual(after.tasks.first(where: { $0.task == secondID })?.status, "rejected")
    }

    // MARK: Mirrors

    func testMirrorAnnouncementsNeedTrustAndLANIsPreferred() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })
        try stageInboxVideo(channel: "demo")
        _ = try await service.control(request("publish") {
            $0.channel = "demo"
            $0.name = "clip.mp4"
        })
        let manifest = try manifest(channel: "demo", video: "clip")
        let lan = Curve25519.Signing.PrivateKey()
        let remote = Curve25519.Signing.PrivateKey()

        func announce(_ key: Curve25519.Signing.PrivateKey, endpoints: [String],
                      segmentsDigest: String) async throws -> ChannelControlReport {
            let publicKey = MeshCrypto.base64URL(key.publicKey.rawRepresentation)
            let issued = clock.date
            let expires = issued.addingTimeInterval(600)
            var announcement = ChannelMirrorAnnouncement(
                mirror: MeshCrypto.fingerprint(publicKeyBase64URL: publicKey),
                channel: "demo", video: "clip", segmentsDigest: segmentsDigest,
                endpointsDigest: Digest.sha256Hex(Data(endpoints.joined(separator: ",").utf8)),
                endpoints: endpoints, issuedAt: issued.ppxISO8601,
                expiresAt: expires.ppxISO8601, publicKey: publicKey, signature: ""
            )
            announcement.signature = try MeshCrypto.sign(
                body: ChannelCrypto.mirrorSigningBody(announcement), key: key
            )
            return try await service.control(request("announce_mirror") {
                $0.channel = "demo"
                $0.video = "clip"
                $0.publicKey = publicKey
                $0.endpoints = endpoints
                $0.segmentsDigest = segmentsDigest
                $0.issuedAt = announcement.issuedAt
                $0.expiresAt = announcement.expiresAt
                $0.signature = announcement.signature
            })
        }

        // Untrusted mirrors and wrong segment sets are refused.
        await awaitFailure({
            _ = try await announce(lan, endpoints: ["http://192.168.1.9:9000"],
                                   segmentsDigest: manifest.merkleRoot)
        }, isRefused, "untrusted mirror")
        _ = try await service.control(request("trust_mirror") {
            $0.publicKey = MeshCrypto.base64URL(lan.publicKey.rawRepresentation)
            $0.displayName = "Laptop mirror"
        })
        await awaitFailure({
            _ = try await announce(lan, endpoints: ["http://192.168.1.9:9000"],
                                   segmentsDigest: String(repeating: "f", count: 64))
        }, isRefused, "wrong segments digest")

        // Two trusted mirrors announce; coordination lists the LAN one first.
        _ = try await announce(lan, endpoints: ["http://192.168.1.9:9000"],
                               segmentsDigest: manifest.merkleRoot)
        _ = try await service.control(request("trust_mirror") {
            $0.publicKey = MeshCrypto.base64URL(remote.publicKey.rawRepresentation)
            $0.displayName = "Cloud mirror"
        })
        _ = try await announce(remote, endpoints: ["https://mirror.example.com"],
                               segmentsDigest: manifest.merkleRoot)

        // Relay-first masking is the default: the public direct endpoint is
        // stored as a signed announcement but never handed to followers.
        let masked = try await service.coordination(channel: "demo", video: "clip")
        XCTAssertEqual(masked.mirrors.count, 1)
        XCTAssertEqual(masked.mirrors.first?.endpoint, "http://192.168.1.9:9000")
        XCTAssertEqual(masked.mirrors.first?.transport, "lan")
        let snapshot = await service.snapshot()
        XCTAssertEqual(snapshot.mirrors.count, 2)
        XCTAssertEqual(snapshot.mirrors.compactMap(\.announcements).reduce(0, +), 2)
        XCTAssertEqual(snapshot.channels.first?.allowPublicDirect, false)

        // Explicit opt-in unmasks public direct acceleration after LAN and relay.
        let enabled = try await service.control(request("set_direct_connect") {
            $0.channel = "demo"
            $0.enabled = true
        })
        XCTAssertEqual(enabled.status, "on")
        let direct = try await service.coordination(channel: "demo", video: "clip")
        XCTAssertEqual(direct.mirrors.count, 2)
        XCTAssertEqual(direct.mirrors.first?.endpoint, "http://192.168.1.9:9000")
        XCTAssertEqual(direct.mirrors.first?.transport, "lan")
        XCTAssertEqual(direct.mirrors.last?.endpoint, "https://mirror.example.com")
        XCTAssertEqual(direct.mirrors.last?.transport, "direct")
        XCTAssertEqual(direct.manifest.signature, manifest.signature)
    }

    // MARK: Refusals

    func testPublishRefusesBadInboxNamesWithoutLeakingPaths() async throws {
        let service = makeService()
        _ = try await service.control(request("create_channel") { $0.channel = "demo" })

        do {
            _ = try await service.control(request("publish") {
                $0.channel = "demo"
                $0.name = "../manifest.json"
            })
            XCTFail("traversal inbox name accepted")
        } catch let failure as ChannelFailure {
            if case .invalid = failure {
                XCTAssertFalse(failure.description.contains(directory.path))
            } else {
                XCTFail("unexpected failure: \(failure)")
            }
        }

        do {
            _ = try await service.control(request("publish") {
                $0.channel = "demo"
                $0.name = "ghost.mp4"
            })
            XCTFail("missing inbox file accepted")
        } catch let failure as ChannelFailure {
            if case .notFound = failure {
                XCTAssertFalse(failure.description.contains(directory.path))
            } else {
                XCTFail("unexpected failure: \(failure)")
            }
        }
    }
}
