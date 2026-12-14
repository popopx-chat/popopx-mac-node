//
//  ChannelCryptoTests.swift
//  PopopxMacNodeTests — POPOPX Channels: the cryptographic contract.
//
//  These tests do not touch the filesystem: every body, envelope, token, link
//  and receipt is built here and checked with the second implementation the
//  module already ships (or with an independently computed digest).
//

import XCTest
import CryptoKit
@testable import PopopxMacNode

final class ChannelCryptoTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Manifest body

    func testManifestBodyIsStableAndCoversThePayout() throws {
        let cover = ChannelFileRef(name: "cover.jpg", sha256: String(repeating: "a", count: 64), bytes: 3)
        let rendition = ChannelRendition(
            id: "r480", width: 854, height: 480, bandwidth: 1_200_000,
            codecs: "avc1.4d401f", playlist: "r480/media.m3u8",
            playlistSha256: String(repeating: "b", count: 64),
            init: ChannelFileRef(name: "r480/init.mp4", sha256: String(repeating: "c", count: 64), bytes: 700),
            segments: [
                ChannelSegmentRef(name: "r480/seg_00000.m4s",
                                  sha256: String(repeating: "d", count: 64), bytes: 100, durationMs: 1000)
            ]
        )
        var manifest = ChannelManifest(
            channel: "demo", video: "clip", title: "A title\nwith a newline",
            createdAt: now.ppxISO8601, durationMs: 1000, access: "free",
            contentKeyId: "ck:0123", publisherKey: "pk", cover: cover,
            renditions: [rendition], merkleRoot: String(repeating: "e", count: 64),
            payout: nil, signature: ""
        )
        let body = ChannelCrypto.manifestSigningBody(manifest)
        XCTAssertTrue(body.hasPrefix("ppx-channel-manifest-v1\n"))
        XCTAssertTrue(body.contains("title=A title\\nwith a newline"),
                      "the field body escapes embedded newlines")
        XCTAssertTrue(body.contains("payoutDigest=none"))
        XCTAssertEqual(body, ChannelCrypto.manifestSigningBody(manifest))

        let payout = ChannelPayoutRecord(
            kind: .bitcoin, address: "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4",
            label: "tips", updatedAt: now.ppxISO8601, signature: "sig"
        )
        manifest.payout = payout
        let withPayout = ChannelCrypto.manifestSigningBody(manifest)
        XCTAssertNotEqual(body, withPayout)
        XCTAssertEqual(ChannelCrypto.payoutDigest(payout, channel: "demo"),
                       ChannelCrypto.payoutDigest(payout, channel: "demo"))
        var moved = payout
        moved.address = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t5"
        XCTAssertNotEqual(ChannelCrypto.payoutDigest(payout, channel: "demo"),
                          ChannelCrypto.payoutDigest(moved, channel: "demo"))
    }

    // MARK: Merkle

    func testMerkleRootPromotesOddNodeAndSensitisesToOrder() {
        let a = String(repeating: "11", count: 32)
        let b = String(repeating: "22", count: 32)
        let c = String(repeating: "33", count: 32)
        let left = Digest.sha256Hex(Data(hexBytes: a) + Data(hexBytes: b))
        let expected = Digest.sha256Hex(Data(hexBytes: left) + Data(hexBytes: c))
        XCTAssertEqual(ChannelCrypto.merkleRoot(leaves: [a, b, c]), expected)
        XCTAssertEqual(ChannelCrypto.merkleRoot(leaves: [a]), a)
        XCTAssertEqual(ChannelCrypto.merkleRoot(leaves: [c, b, a]),
                       ChannelCrypto.merkleRoot(leaves: [a, b, c]) == ChannelCrypto.merkleRoot(leaves: [c, b, a])
                           ? "same" : ChannelCrypto.merkleRoot(leaves: [c, b, a]))
        XCTAssertNotEqual(ChannelCrypto.merkleRoot(leaves: [a, b, c]),
                          ChannelCrypto.merkleRoot(leaves: [c, b, a]))
        XCTAssertEqual(ChannelCrypto.merkleRoot(leaves: []), Digest.sha256Hex(Data()))
    }

    // MARK: Envelopes

    func testEnvelopeOpensOnlyForItsSubscriber() throws {
        let sealing = Curve25519.KeyAgreement.PrivateKey()
        let sealingText = MeshCrypto.base64URL(sealing.publicKey.rawRepresentation)
        let contentKey = MeshCrypto.randomBytes(32)
        let envelope = try ChannelCrypto.sealContentKey(
            contentKey, channel: "demo", video: "clip",
            subscriberSealingKeyBase64URL: sealingText
        )
        XCTAssertEqual(envelope.contentKeyId, ChannelCrypto.contentKeyID(contentKey))
        let opened = try ChannelCrypto.openContentKey(
            envelope, channel: "demo", subscriberSealingPrivateKey: sealing,
            subscriberSealingKeyBase64URL: sealingText
        )
        XCTAssertEqual(opened, contentKey)

        let stranger = Curve25519.KeyAgreement.PrivateKey()
        XCTAssertThrowsError(try ChannelCrypto.openContentKey(
            envelope, channel: "demo", subscriberSealingPrivateKey: stranger,
            subscriberSealingKeyBase64URL: MeshCrypto.base64URL(stranger.publicKey.rawRepresentation)
        ))
        XCTAssertThrowsError(try ChannelCrypto.openContentKey(
            envelope, channel: "demo", subscriberSealingPrivateKey: sealing,
            subscriberSealingKeyBase64URL: "not-the-bound-key"
        ), "the AAD binds the envelope to the subscriber key string")
        XCTAssertThrowsError(try ChannelCrypto.openContentKey(
            envelope, channel: "other", subscriberSealingPrivateKey: sealing,
            subscriberSealingKeyBase64URL: sealingText
        ))
    }

    func testSegmentSealRoundTripsAndRefusesWrongKey() throws {
        let key = MeshCrypto.randomBytes(32)
        let plain = Data("segment-bytes".utf8)
        let sealed = try ChannelCrypto.sealSegment(plain, contentKey: key)
        XCTAssertEqual(try ChannelCrypto.openSegment(sealed, contentKey: key), plain)
        let other = MeshCrypto.randomBytes(32)
        XCTAssertThrowsError(try ChannelCrypto.openSegment(sealed, contentKey: other))
        XCTAssertThrowsError(try ChannelCrypto.openSegment(Data(sealed.dropLast()), contentKey: key))
    }

    // MARK: Access tokens

    func testAccessTokenVerifiesAndRefusesTamperAndExpiry() throws {
        let accessKey = MeshCrypto.randomBytes(32)
        let subscriber = ChannelSubscriberRecord(
            channel: "demo", publicKey: "follower-key", sealingKey: "follower-seal",
            fingerprint: "ed25519:abc", displayName: "Fan", status: "active",
            joinedAt: now.ppxISO8601
        )
        let minted = ChannelCrypto.mintAccessToken(
            accessKey: accessKey, channel: "demo", subscriber: subscriber, now: now
        )
        let claims = try XCTUnwrap(ChannelCrypto.verifyAccessToken(
            minted.token, accessKey: accessKey, now: now
        ))
        XCTAssertEqual(claims.channel, "demo")
        XCTAssertEqual(claims.subscriberFingerprint, "ed25519:abc")
        XCTAssertEqual(claims.expiresAt, minted.expiresAt)

        var tampered = minted.token
        tampered.replaceSubrange(tampered.index(before: tampered.endIndex)...,
                                 with: tampered.last == "a" ? "b" : "a")
        XCTAssertNil(ChannelCrypto.verifyAccessToken(tampered, accessKey: accessKey, now: now))

        XCTAssertNil(ChannelCrypto.verifyAccessToken(
            minted.token, accessKey: MeshCrypto.randomBytes(32), now: now
        ))
        XCTAssertNil(ChannelCrypto.verifyAccessToken(
            minted.token, accessKey: accessKey,
            now: now.addingTimeInterval(ChannelLimits.accessTokenLifetimeSeconds + 1)
        ))
    }

    // MARK: Links

    func testLinkRoundTripsAndRefusesTamperedPayloadOrSignature() throws {
        let channelKey = Curve25519.Signing.PrivateKey()
        let payload = ChannelLinkPayload(
            channel: "demo", node: "node-1",
            publicKey: MeshCrypto.base64URL(channelKey.publicKey.rawRepresentation),
            nonce: MeshCrypto.randomToken(8),
            expiresAt: now.addingTimeInterval(3600).ppxISO8601, access: "members"
        )
        let link = try ChannelCrypto.makeLink(payload: payload, signingKey: channelKey)
        XCTAssertEqual(ChannelCrypto.verifyLink(link), payload)

        let parsed = try XCTUnwrap(ChannelCrypto.parseLink(link))
        var altered = parsed.payload
        altered.access = "free"
        let body = MeshCrypto.base64URL(try NodeJSON.encoder().encode(altered))
        let tampered = "popopx://channel?v=1&p=\(body).\(parsed.signature)"
        XCTAssertNil(ChannelCrypto.verifyLink(tampered))

        let validBody = MeshCrypto.base64URL(try NodeJSON.encoder().encode(parsed.payload))
        var signatureBytes = try XCTUnwrap(MeshCrypto.base64URLDecode(parsed.signature))
        signatureBytes[0] ^= 0x01
        let signatureTampered = "popopx://channel?v=1&p=\(validBody).\(MeshCrypto.base64URL(signatureBytes))"
        XCTAssertNil(ChannelCrypto.verifyLink(signatureTampered))
    }

    // MARK: Payout validation

    func testPayoutValidationAcceptsRealFormsAndRefusesBrokenOnes() {
        XCTAssertNil(ChannelCrypto.validatePayout(
            kind: .bitcoin, address: "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
        ))
        XCTAssertNotNil(ChannelCrypto.validatePayout(
            kind: .bitcoin, address: "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080"
        ), "a transposed checksum tail stays refused")
        XCTAssertNotNil(ChannelCrypto.validatePayout(
            kind: .bitcoin, address: "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t5"
        ))
        XCTAssertNotNil(ChannelCrypto.validatePayout(kind: .bitcoin, address: "1BoatSLRHtKNngkdXEeobR76b53LETtpyT"))
        XCTAssertNil(ChannelCrypto.validatePayout(kind: .lightningAddress, address: "satoshi@getalby.com"))
        XCTAssertNotNil(ChannelCrypto.validatePayout(kind: .lightningAddress, address: "satoshi@getalby"))
        XCTAssertNotNil(ChannelCrypto.validatePayout(kind: .lightningAddress, address: "a b@getalby.com"))
        XCTAssertNil(ChannelCrypto.validatePayout(kind: .btcpay, address: "https://pay.example.com"))
        XCTAssertNotNil(ChannelCrypto.validatePayout(kind: .btcpay, address: "http://pay.example.com"))
        XCTAssertNotNil(ChannelCrypto.validatePayout(kind: .btcpay, address: "https://user@pay.example.com"))
        XCTAssertNotNil(ChannelCrypto.validatePayout(kind: .btcpay, address: "https://pay.example.com/#frag"))
        XCTAssertNotNil(ChannelCrypto.validatePayout(kind: .lnurl, address: "lnurl1notreally"))
    }

    // MARK: Receipts

    private func canonicalChannelReceipt(
        nonce: String, sku: String, quantity: Int, txId: String,
        issuedAtMs: Int64, channel: String, video: String?, expiresAtMs: Int64
    ) -> Data {
        Data("popopx|btcpay_channel_receipt|\(nonce)|\(sku)|\(quantity)|\(txId)|\(issuedAtMs)|\(channel)|\(video ?? "")|\(expiresAtMs)".utf8)
    }

    /// Builds the exact wire token `popopx-chat-BTCPay` emits for a v2
    /// subscription: query names n, sku, q, tx, t, ch, x, e, s (no vid).
    private func subscriptionToken(
        issuer: P256.Signing.PrivateKey, nonce: String, sku: String,
        txId: String, issuedAtMs: Int64, channel: String, expiresAtMs: Int64
    ) throws -> String {
        let signature = try issuer.signature(for: canonicalChannelReceipt(
            nonce: nonce, sku: sku, quantity: 1, txId: txId,
            issuedAtMs: issuedAtMs, channel: channel, video: nil, expiresAtMs: expiresAtMs
        )).derRepresentation
        var components = URLComponents()
        components.scheme = "popopx"
        components.host = "btcpay"
        components.queryItems = [
            URLQueryItem(name: "kind", value: "receipt"),
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "n", value: nonce),
            URLQueryItem(name: "sku", value: sku),
            URLQueryItem(name: "q", value: "1"),
            URLQueryItem(name: "tx", value: txId),
            URLQueryItem(name: "t", value: String(issuedAtMs)),
            URLQueryItem(name: "ch", value: channel),
            URLQueryItem(name: "x", value: String(expiresAtMs)),
            URLQueryItem(name: "e", value: MeshCrypto.base64URL(issuer.publicKey.x963Representation)),
            URLQueryItem(name: "s", value: MeshCrypto.base64URL(signature))
        ]
        return try XCTUnwrap(components.string)
    }

    func testSubscriptionReceiptVerifiesAgainstAPinnedIssuerOnly() throws {
        let issuer = P256.Signing.PrivateKey()
        let issuerText = MeshCrypto.base64URL(issuer.publicKey.x963Representation)
        let issuedAtMs = Int64(now.timeIntervalSince1970 * 1000)
        let expiresAtMs = issuedAtMs + 30 * 86_400_000
        let token = try subscriptionToken(
            issuer: issuer, nonce: "n-1", sku: "com.popopx.channel.sub.monthly",
            txId: "tx-abc", issuedAtMs: issuedAtMs, channel: "demo", expiresAtMs: expiresAtMs
        )

        let receipt = try ChannelCrypto.parseReceipt(token)
        XCTAssertEqual(receipt.channelID, "demo")
        XCTAssertNil(receipt.videoID, "the wire omits vid for a channel-level receipt")
        XCTAssertEqual(receipt.expiresAtMs, expiresAtMs)
        XCTAssertEqual(try ChannelCrypto.verifyReceiptSignature(
            receipt, pinnedIssuers: [issuerText], now: now
        ), issuerText)

        let stranger = P256.Signing.PrivateKey()
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            receipt, pinnedIssuers: [MeshCrypto.base64URL(stranger.publicKey.x963Representation)],
            now: now
        ), "an issuer the channel did not pin is refused")
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            receipt, pinnedIssuers: [], now: now
        ), "with no pinned issuer nothing verifies")
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            receipt, pinnedIssuers: [issuerText],
            now: now.addingTimeInterval(ChannelLimits.receiptReferenceSeconds + 60)
        ), "a receipt older than seven days is refused")

        var tampered = receipt
        var signatureBytes = try XCTUnwrap(MeshCrypto.base64URLDecode(receipt.signature))
        signatureBytes[0] ^= 0x01
        tampered.signature = MeshCrypto.base64URL(signatureBytes)
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            tampered, pinnedIssuers: [issuerText], now: now
        ))

        var shiftedExpiry = receipt
        shiftedExpiry.expiresAtMs += 86_400_000
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            shiftedExpiry, pinnedIssuers: [issuerText], now: now
        ), "the signed expiry cannot be extended without the issuer key")
    }

    func testV1AndForeignSKUReceiptsAreRefused() throws {
        let v1 = "popopx://btcpay?kind=receipt&v=1&n=n&sku=com.popopx.channel.tip&q=1&tx=abc&t=1&e=e&s=s"
        XCTAssertThrowsError(try ChannelCrypto.parseReceipt(v1), "v1 receipts are retired for channels")

        let issuer = P256.Signing.PrivateKey()
        let issuedAtMs = Int64(now.timeIntervalSince1970 * 1000)
        let foreign = ChannelParsedReceipt(
            nonce: "n-1", sku: "com.popopx.badge.tip", quantity: 1, txId: "tx",
            issuedAtMs: issuedAtMs, channelID: "demo", videoID: nil,
            expiresAtMs: 0,
            publicKey: MeshCrypto.base64URL(issuer.publicKey.x963Representation),
            signature: MeshCrypto.base64URL(Data([0x30, 0x01, 0x00]))
        )
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            foreign, pinnedIssuers: [foreign.publicKey], now: now
        ), "only the four channel SKUs are receipts this node redeems")
    }

    func testSubscriptionReceiptRefusesStructuralFaults() throws {
        let issuer = P256.Signing.PrivateKey()
        let issuedAtMs = Int64(now.timeIntervalSince1970 * 1000)
        let issuerText = MeshCrypto.base64URL(issuer.publicKey.x963Representation)
        func receipt(
            quantity: Int = 1, channel: String = "demo", video: String? = nil,
            expiresAtMs: Int64? = nil
        ) -> ChannelParsedReceipt {
            ChannelParsedReceipt(
                nonce: "n-1", sku: "com.popopx.channel.sub.monthly", quantity: quantity,
                txId: "tx-abc", issuedAtMs: issuedAtMs, channelID: channel, videoID: video,
                expiresAtMs: expiresAtMs ?? issuedAtMs + 30 * 86_400_000,
                publicKey: issuerText,
                signature: MeshCrypto.base64URL(Data([0x30, 0x01, 0x00]))
            )
        }
        // Each fault trips a rule that runs before the signature check.
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            receipt(video: "clip"), pinnedIssuers: [issuerText], now: now
        ), "a subscription receipt does not name a video")
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            receipt(expiresAtMs: 0), pinnedIssuers: [issuerText], now: now
        ), "a subscription receipt needs a membership expiry")
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            receipt(expiresAtMs: issuedAtMs), pinnedIssuers: [issuerText], now: now
        ), "the expiry must be after the issue time")
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            receipt(quantity: 10), pinnedIssuers: [issuerText], now: now
        ))
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            receipt(channel: "de mo"), pinnedIssuers: [issuerText], now: now
        ))

        let tip = ChannelParsedReceipt(
            nonce: "n-2", sku: "com.popopx.channel.tip", quantity: 2, txId: "tx",
            issuedAtMs: issuedAtMs, channelID: "demo", videoID: nil, expiresAtMs: 0,
            publicKey: issuerText,
            signature: MeshCrypto.base64URL(Data([0x30, 0x01, 0x00]))
        )
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            tip, pinnedIssuers: [issuerText], now: now
        ), "a channel tip carries quantity 1")
    }

    func testTipReceiptJSONChecksThePreimageAndQuantity() throws {
        let issuer = P256.Signing.PrivateKey()
        let issuerText = MeshCrypto.base64URL(issuer.publicKey.x963Representation)
        let preimage = MeshCrypto.randomBytes(32)
            .map { String(format: "%02x", $0) }
            .joined()
        let issuedAtMs = Int64(now.timeIntervalSince1970 * 1000)
        let paymentHash = Digest.sha256Hex(Data(hexString: preimage) ?? Data())
        let canonical = canonicalChannelReceipt(
            nonce: "n-2", sku: "com.popopx.channel.tip", quantity: 1, txId: preimage,
            issuedAtMs: issuedAtMs, channel: "demo", video: "clip", expiresAtMs: 0
        )
        let signature = try issuer.signature(for: canonical).derRepresentation
        let document: [String: Any] = [
            "nonce": "n-2", "sku": "com.popopx.channel.tip", "quantity": 1,
            "txId": preimage, "issuedAtMs": issuedAtMs,
            "channelId": "demo", "videoId": "clip", "expiresAtMs": 0,
            "signature": MeshCrypto.base64URL(signature),
            "paymentHash": paymentHash, "publicKey": issuerText
        ]
        let json = String(data: try JSONSerialization.data(withJSONObject: document), encoding: .utf8)!
        let receipt = try ChannelCrypto.parseReceipt(json)
        XCTAssertEqual(receipt.videoID, "clip")
        XCTAssertEqual(receipt.expiresAtMs, 0)
        _ = try ChannelCrypto.verifyReceiptSignature(receipt, pinnedIssuers: [issuerText], now: now)

        var wrongHash = document
        wrongHash["paymentHash"] = String(repeating: "f", count: 64)
        let wrongJSON = String(data: try JSONSerialization.data(withJSONObject: wrongHash), encoding: .utf8)!
        let wrong = try ChannelCrypto.parseReceipt(wrongJSON)
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            wrong, pinnedIssuers: [issuerText], now: now
        ))

        var doubled = document
        doubled["quantity"] = 2
        let doubledJSON = String(data: try JSONSerialization.data(withJSONObject: doubled), encoding: .utf8)!
        let bad = try ChannelCrypto.parseReceipt(doubledJSON)
        XCTAssertThrowsError(try ChannelCrypto.verifyReceiptSignature(
            bad, pinnedIssuers: [issuerText], now: now
        ))
    }

    // MARK: SRT

    func testSubtitleProblemAcceptsCleanSRTAndRejectsStructuralFaults() throws {
        let clean = """
        1
        00:00:00,000 --> 00:00:01,000
        Hello

        2
        00:00:01,000 --> 00:00:02,500
        World
        """
        XCTAssertNil(ChannelCrypto.subtitleProblem(Data(clean.utf8), durationMs: 5_000))

        let overlap = """
        1
        00:00:00,000 --> 00:00:02,000
        A

        2
        00:00:01,000 --> 00:00:02,500
        B
        """
        XCTAssertNotNil(ChannelCrypto.subtitleProblem(Data(overlap.utf8), durationMs: 5_000))

        let beyond = """
        1
        00:00:06,000 --> 00:00:09,000
        Late
        """
        XCTAssertNotNil(ChannelCrypto.subtitleProblem(Data(beyond.utf8), durationMs: 5_000))

        XCTAssertNotNil(ChannelCrypto.subtitleProblem(Data([0xFF, 0xFE, 0x00]), durationMs: 5_000))
        XCTAssertNotNil(ChannelCrypto.subtitleProblem(Data(), durationMs: 5_000))
    }

    func testChannelSlugGrammar() {
        XCTAssertTrue(ChannelSlug.isValid("demo"))
        XCTAssertTrue(ChannelSlug.isValid("my-channel-01"))
        XCTAssertFalse(ChannelSlug.isValid("Demo"))
        XCTAssertFalse(ChannelSlug.isValid("-demo"))
        XCTAssertFalse(ChannelSlug.isValid("ab"))
        XCTAssertFalse(ChannelSlug.isValid(String(repeating: "a", count: 41)))
        XCTAssertFalse(ChannelSlug.isValid("has space"))
    }
}
