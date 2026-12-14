//
//  ChannelCrypto.swift
//  PopopxMacNode — POPOPX Channels: signing bodies, Merkle tree, envelopes,
//  subscription tokens, payout validation and the BTCPay receipt verifier.
//
//  Rules kept here:
//   * signatures are over explicit `field=value` bodies (MeshCrypto.signingBody),
//     never over re-encoded JSON;
//   * the channel receipt canonical bytes are byte-identical to
//     popopx-chat-BTCPay PR #4 (v2):
//     `popopx|btcpay_channel_receipt|nonce|sku|quantity|txId|issuedAtMs|channelId|videoId|expiresAtMs`,
//     signed ECDSA P-256 / SHA-256 DER by an issuer key carried as `e`;
//   * no function in this file logs, returns or embeds a private key.
//

import Foundation
import CryptoKit

/// One link payload, embedded (base64url JSON) in `popopx://channel?v=1&p=…`.
/// The body is public metadata; the signature is what makes it tamper-evident.
public struct ChannelLinkPayload: Codable, Sendable, Equatable {
    public var channel: String
    public var node: String
    public var publicKey: String
    public var nonce: String
    public var expiresAt: String
    public var access: String

    public init(channel: String, node: String, publicKey: String,
                nonce: String, expiresAt: String, access: String) {
        self.channel = channel
        self.node = node
        self.publicKey = publicKey
        self.nonce = nonce
        self.expiresAt = expiresAt
        self.access = access
    }
}

public struct ChannelTokenClaims: Sendable, Equatable {
    public var channel: String
    public var subscriberKey: String
    public var subscriberFingerprint: String
    public var expiresAt: Date
}

public struct ChannelParsedReceipt: Sendable, Equatable {
    public var nonce: String
    public var sku: String
    public var quantity: Int
    public var txId: String
    public var issuedAtMs: Int64
    public var channelID: String
    /// A tip's optional target video; subscriptions never carry one.
    public var videoID: String?
    /// The signed membership expiry in ms; 0 for a tip, which grants no term.
    public var expiresAtMs: Int64
    /// The issuer's P-256 x9.63 public key carried as `e` (unpadded base64url).
    public var publicKey: String
    public var signature: String
    public var paymentHash: String?

    public init(nonce: String, sku: String, quantity: Int, txId: String,
                issuedAtMs: Int64, channelID: String, videoID: String? = nil,
                expiresAtMs: Int64, publicKey: String, signature: String,
                paymentHash: String? = nil) {
        self.nonce = nonce
        self.sku = sku
        self.quantity = quantity
        self.txId = txId
        self.issuedAtMs = issuedAtMs
        self.channelID = channelID
        self.videoID = videoID
        self.expiresAtMs = expiresAtMs
        self.publicKey = publicKey
        self.signature = signature
        self.paymentHash = paymentHash
    }
}

public enum ChannelCrypto {
    // MARK: Signing bodies

    public static func payoutSigningBody(channel: String, kind: String, address: String,
                                         label: String, updatedAt: String) -> String {
        "ppx-channel-payout-v1\n" + MeshCrypto.signingBody([
            ("channel", channel), ("kind", kind), ("address", address),
            ("label", label), ("updatedAt", updatedAt)
        ])
    }

    /// `sha256(payout body ‖ "\n" ‖ signature)`, or `"none"` without a payout.
    /// The manifest covers it, so a relay that swaps the address breaks the
    /// manifest signature even though the payout carries its own signature.
    public static func payoutDigest(_ payout: ChannelPayoutRecord?, channel: String) -> String {
        guard let payout else { return "none" }
        let body = payoutSigningBody(
            channel: channel, kind: payout.kind.rawValue, address: payout.address,
            label: payout.label, updatedAt: payout.updatedAt
        )
        return Digest.sha256Hex(Data((body + "\n" + payout.signature).utf8))
    }

    public static func renditionsDigest(_ renditions: [ChannelRendition]) -> String {
        renditions.map { rendition in
            "\(rendition.id):\(rendition.width)x\(rendition.height):\(rendition.bandwidth)"
                + ":\(rendition.playlistSha256):\(rendition.`init`.sha256):\(rendition.segments.count)"
        }.joined(separator: ";")
    }

    public static func manifestSigningBody(_ manifest: ChannelManifest) -> String {
        "ppx-channel-manifest-v1\n" + MeshCrypto.signingBody([
            ("channel", manifest.channel),
            ("video", manifest.video),
            ("title", manifest.title),
            ("createdAt", manifest.createdAt),
            ("durationMs", String(manifest.durationMs)),
            ("access", manifest.access),
            ("contentKeyId", manifest.contentKeyId),
            ("merkleRoot", manifest.merkleRoot),
            ("renditions", renditionsDigest(manifest.renditions)),
            ("coverSha256", manifest.cover.sha256),
            ("payoutDigest", payoutDigest(manifest.payout, channel: manifest.channel)),
            ("publisherKey", manifest.publisherKey)
        ])
    }

    public static func updateSigningBody(_ frame: ChannelUpdateFrame) -> String {
        "ppx-channel-update-v1\n" + MeshCrypto.signingBody([
            ("channel", frame.channel),
            ("video", frame.video),
            ("title", frame.title),
            ("durationMs", String(frame.durationMs)),
            ("access", frame.access),
            ("coverSha256", frame.coverSha256),
            ("manifestSha256", frame.manifestSha256),
            ("publishedAt", frame.publishedAt),
            ("publisherKey", frame.publisherKey)
        ])
    }

    public static func linkSigningBody(_ payload: ChannelLinkPayload) -> String {
        "ppx-channel-link-v1\n" + MeshCrypto.signingBody([
            ("channel", payload.channel), ("node", payload.node),
            ("publicKey", payload.publicKey), ("nonce", payload.nonce),
            ("expiresAt", payload.expiresAt), ("access", payload.access)
        ])
    }

    public static func followSigningBody(_ request: ChannelFollowRequest) -> String {
        "ppx-channel-follow-v1\n" + MeshCrypto.signingBody([
            ("linkDigest", Digest.sha256Hex(request.link)),
            ("displayName", request.displayName),
            ("signingKey", request.signingKey),
            ("sealingKey", request.sealingKey),
            ("nonce", request.nonce),
            ("issuedAt", request.issuedAt)
        ])
    }

    public static func badgeSigningBody(_ badge: ChannelBadge) -> String {
        "ppx-channel-badge-v1\n" + MeshCrypto.signingBody([
            ("channel", badge.channel), ("kind", badge.kind),
            ("subject", badge.subject), ("subjectFingerprint", badge.subjectFingerprint),
            ("video", badge.video ?? ""), ("issuedAt", badge.issuedAt),
            ("nonce", badge.nonce)
        ])
    }

    public static func taskSpecJSON(_ task: ChannelComputeTask) -> String {
        switch task.kind {
        case .relaySegment:
            return MeshCrypto.canonicalJSON(.object([
                "bytes": .int(task.expectedBytes ?? 0),
                "sha256": .string(task.expectedSha256 ?? "")
            ]))
        case .transcodeRendition:
            let spec = task.rendition ?? ChannelRenditionSpec(id: "", width: 0, height: 0, bandwidth: 0)
            return MeshCrypto.canonicalJSON(.object([
                "bandwidth": .int(spec.bandwidth),
                "height": .int(spec.height),
                "id": .string(spec.id),
                "width": .int(spec.width)
            ]))
        case .subtitle:
            return "{}"
        }
    }

    public static func taskSigningBody(_ task: ChannelComputeTask) -> String {
        "ppx-channel-task-v1\n" + MeshCrypto.signingBody([
            ("task", task.task), ("channel", task.channel), ("kind", task.kind.rawValue),
            ("video", task.video), ("segment", task.segment ?? ""),
            ("spec", taskSpecJSON(task)),
            ("expectedSha256", task.expectedSha256 ?? ""),
            ("expectedBytes", String(task.expectedBytes ?? 0)),
            ("reward", task.reward), ("rewardDays", String(task.rewardDays)),
            ("deadline", task.deadline), ("issuedAt", task.issuedAt),
            ("coordinatorKey", task.coordinatorKey)
        ])
    }

    public static func proofSigningBody(_ proof: ChannelProofRequest) -> String {
        "ppx-channel-poc-v1\n" + MeshCrypto.signingBody([
            ("task", proof.task), ("channel", proof.channel), ("worker", proof.worker),
            ("outputSha256", proof.outputSha256), ("outputBytes", String(proof.outputBytes)),
            ("at", proof.at)
        ])
    }

    public static func tipsReceiptSigningBody(_ frame: ChannelTipsReceiptFrame) -> String {
        "ppx-tips-receipt-v1\n" + MeshCrypto.signingBody([
            ("channel", frame.channel), ("subscriber", frame.subscriber),
            ("receipt", frame.receipt), ("at", frame.at)
        ])
    }

    /// One line per envelope, fields separated by `|`, envelopes by `;` —
    /// stable because the server writes envelopes in video order.
    public static func envelopeSigningDigest(_ envelopes: [ChannelKeyEnvelope]) -> String {
        envelopes.map {
            [$0.video, $0.contentKeyId, $0.epk, $0.n, $0.ct].joined(separator: "|")
        }.joined(separator: ";")
    }

    public static func keyGrantSigningBody(_ grant: ChannelKeyGrant) -> String {
        "ppx-channel-keygrant-v1\n" + MeshCrypto.signingBody([
            ("channel", grant.channel), ("subscriber", grant.subscriber),
            ("memberUntil", grant.memberUntil),
            ("envelopes", envelopeSigningDigest(grant.envelopes)),
            ("source", grant.source), ("reference", grant.reference),
            ("issuedAt", grant.issuedAt), ("publisherKey", grant.publisherKey)
        ])
    }

    public static func mirrorSigningBody(_ announcement: ChannelMirrorAnnouncement) -> String {
        "ppx-channel-mirror-v1\n" + MeshCrypto.signingBody([
            ("mirror", announcement.mirror), ("channel", announcement.channel),
            ("video", announcement.video), ("segmentsDigest", announcement.segmentsDigest),
            ("endpointsDigest", announcement.endpointsDigest),
            ("endpoints", announcement.endpoints.joined(separator: ",")),
            ("issuedAt", announcement.issuedAt), ("expiresAt", announcement.expiresAt),
            ("publicKey", announcement.publicKey)
        ])
    }

    public static func verify(body: String, signature: String, publicKey: String) -> Bool {
        MeshCrypto.verify(body: body, signatureBase64URL: signature, publicKeyBase64URL: publicKey)
    }

    // MARK: Merkle tree

    /// Binary Merkle root over ordered SHA-256 hex leaves. A promoted odd node
    /// is hashed with itself only when a pairing needs a right sibling; an
    /// unpaired last node is carried upward unchanged (the rule the manifest
    /// verifier implements).
    public static func merkleRoot(leaves: [String]) -> String {
        guard !leaves.isEmpty else { return Digest.sha256Hex(Data()) }
        var level = leaves.map { $0.lowercased() }
        while level.count > 1 {
            var next: [String] = []
            var index = 0
            while index < level.count {
                if index + 1 < level.count {
                    let left = Data(hexBytes: level[index])
                    let right = Data(hexBytes: level[index + 1])
                    next.append(Digest.sha256Hex(left + right))
                } else {
                    next.append(level[index])
                }
                index += 2
            }
            level = next
        }
        return level[0]
    }

    // MARK: Content-key envelopes

    public static func contentKeyID(_ key: Data) -> String {
        "ck:" + String(Digest.sha256Hex(key).prefix(32))
    }

    static func envelopeKey(sharedSecret: SharedSecret, channel: String) -> SymmetricKey {
        let material = SymmetricKey(data: sharedSecret.withUnsafeBytes { Data($0) })
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: material,
            salt: Data(channel.utf8),
            info: Data("ppx-channel-keyenv-v1".utf8),
            outputByteCount: 32
        )
    }

    static func envelopeAAD(channel: String, video: String, subscriberKey: String) -> Data {
        Data("ppx-channel-keyenv-v1|\(channel)|\(video)|\(subscriberKey)".utf8)
    }

    public static func sealContentKey(
        _ contentKey: Data,
        channel: String,
        video: String,
        subscriberSealingKeyBase64URL: String
    ) throws -> ChannelKeyEnvelope {
        guard let subscriberData = MeshCrypto.base64URLDecode(subscriberSealingKeyBase64URL),
              let subscriberKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: subscriberData) else {
            throw ChannelFailure.invalid("sealing key is not an X25519 public key")
        }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: subscriberKey)
        let key = envelopeKey(sharedSecret: shared, channel: channel)
        let sealed = try ChaChaPoly.seal(
            contentKey, using: key,
            authenticating: envelopeAAD(channel: channel, video: video,
                                        subscriberKey: subscriberSealingKeyBase64URL)
        )
        return ChannelKeyEnvelope(
            video: video,
            contentKeyId: contentKeyID(contentKey),
            epk: MeshCrypto.base64URL(ephemeral.publicKey.rawRepresentation),
            n: MeshCrypto.base64URL(Data(sealed.nonce)),
            ct: MeshCrypto.base64URL(sealed.ciphertext + sealed.tag)
        )
    }

    /// The follower-side open. Kept in the library so the unit test proves the
    /// envelope round-trips without a second implementation.
    public static func openContentKey(
        _ envelope: ChannelKeyEnvelope,
        channel: String,
        subscriberSealingPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        subscriberSealingKeyBase64URL: String
    ) throws -> Data {
        guard let epkData = MeshCrypto.base64URLDecode(envelope.epk),
              let ephemeralKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: epkData),
              let nonceData = MeshCrypto.base64URLDecode(envelope.n),
              let combined = MeshCrypto.base64URLDecode(envelope.ct),
              combined.count > 16 else {
            throw ChannelFailure.invalid("envelope is malformed")
        }
        let shared = try subscriberSealingPrivateKey.sharedSecretFromKeyAgreement(with: ephemeralKey)
        let key = envelopeKey(sharedSecret: shared, channel: channel)
        let box = try ChaChaPoly.SealedBox(
            nonce: ChaChaPoly.Nonce(data: nonceData),
            ciphertext: combined.prefix(combined.count - 16),
            tag: combined.suffix(16)
        )
        return try ChaChaPoly.open(
            box, using: key,
            authenticating: envelopeAAD(channel: channel, video: envelope.video,
                                        subscriberKey: subscriberSealingKeyBase64URL)
        )
    }

    // MARK: Segment sealing

    public static func sealSegment(_ plaintext: Data, contentKey: Data) throws -> Data {
        let sealed = try ChaChaPoly.seal(plaintext, using: SymmetricKey(data: contentKey))
        return sealed.combined ?? Data()
    }

    public static func openSegment(_ ciphertext: Data, contentKey: Data) throws -> Data {
        let box = try ChaChaPoly.SealedBox(combined: ciphertext)
        return try ChaChaPoly.open(box, using: SymmetricKey(data: contentKey))
    }

    // MARK: Subscription tokens

    private static func tokenMessage(_ bodyBase64URL: String) -> Data {
        Data("ppxca1.\(bodyBase64URL)".utf8)
    }

    public static func mintAccessToken(
        accessKey: Data,
        channel: String,
        subscriber: ChannelSubscriberRecord,
        now: Date
    ) -> (token: String, expiresAt: Date) {
        let expiresAt = now.addingTimeInterval(ChannelLimits.accessTokenLifetimeSeconds)
        let payload = MeshCrypto.canonicalJSON(.object([
            "c": .string(channel),
            "e": .int(Int(expiresAt.timeIntervalSince1970)),
            "f": .string(subscriber.fingerprint),
            "k": .string(subscriber.publicKey)
        ]))
        let body = MeshCrypto.base64URL(Data(payload.utf8))
        let mac = HMAC<SHA256>.authenticationCode(
            for: tokenMessage(body), using: SymmetricKey(data: accessKey)
        )
        let macHex = mac.map { String(format: "%02x", $0) }.joined()
        return ("ppxca1.\(body).\(macHex)", expiresAt)
    }

    public static func verifyAccessToken(
        _ token: String,
        accessKey: Data,
        now: Date
    ) -> ChannelTokenClaims? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "ppxca1" else { return nil }
        let body = String(parts[1])
        let mac = String(parts[2])
        let expected = HMAC<SHA256>.authenticationCode(
            for: tokenMessage(body), using: SymmetricKey(data: accessKey)
        ).map { String(format: "%02x", $0) }.joined()
        guard Digest.matches(mac, expected) else { return nil }
        guard let data = MeshCrypto.base64URLDecode(body),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let channel = object["c"] as? String,
              let key = object["k"] as? String,
              let fingerprint = object["f"] as? String,
              let epoch = object["e"] as? Int,
              ChannelSlug.isValid(channel) else {
            return nil
        }
        let expiresAt = Date(timeIntervalSince1970: TimeInterval(epoch))
        guard expiresAt > now else { return nil }
        return ChannelTokenClaims(
            channel: channel, subscriberKey: key,
            subscriberFingerprint: fingerprint, expiresAt: expiresAt
        )
    }

    // MARK: Subscription link

    public static func makeLink(
        payload: ChannelLinkPayload,
        signingKey: Curve25519.Signing.PrivateKey
    ) throws -> String {
        let data = try NodeJSON.encoder().encode(payload)
        let body = MeshCrypto.base64URL(data)
        let signature = try MeshCrypto.sign(body: linkSigningBody(payload), key: signingKey)
        return "popopx://channel?v=1&p=\(body).\(signature)"
    }

    public static func parseLink(_ link: String) -> (payload: ChannelLinkPayload, signature: String)? {
        guard let components = URLComponents(string: link),
              components.scheme == "popopx", components.host == "channel",
              components.queryItems?.first(where: { $0.name == "v" })?.value == "1",
              let raw = components.queryItems?.first(where: { $0.name == "p" })?.value else {
            return nil
        }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let data = MeshCrypto.base64URLDecode(String(parts[0])),
              let payload = try? NodeJSON.decoder().decode(ChannelLinkPayload.self, from: data) else {
            return nil
        }
        return (payload, String(parts[1]))
    }

    public static func verifyLink(_ link: String) -> ChannelLinkPayload? {
        guard let parsed = parseLink(link),
              verify(body: linkSigningBody(parsed.payload),
                     signature: parsed.signature,
                     publicKey: parsed.payload.publicKey) else {
            return nil
        }
        return parsed.payload
    }

    // MARK: Payout validation

    /// Refuses anything that is shaped like key material. Payout fields take
    /// public destinations only; a private key, seed phrase, WIF or extended
    /// private key must never reach the ledger, a log line or a manifest.
    public static func secretShapedReason(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let lower = value.lowercased()
        for prefix in ["xprv", "zprv", "yprv", "tprv", "vprv", "uprv"] where lower.hasPrefix(prefix) {
            return "this looks like an extended PRIVATE key (\(prefix)…); paste the watch-only zpub/xpub instead"
        }
        if lower.contains("private key") || lower.contains("mnemonic") || lower.contains("seed phrase") {
            return "this looks like secret material; only public payout destinations are accepted"
        }
        // WIF: 51/52-character base58 starting with 5/K/L (mainnet) or c (testnet).
        if value.count >= 50, value.count <= 53,
           let first = value.first, "5KLc".contains(first),
           value.allSatisfy({ Self.base58Alphabet.contains($0) }) {
            return "this looks like a WIF private key; only public payout destinations are accepted"
        }
        // BIP-39 style seed phrases: 12–24 alphabetic words.
        let words = value.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
        if [12, 15, 18, 21, 24].contains(words.count),
           words.allSatisfy({ $0.count <= 12 && $0.allSatisfy(\.isLetter) }) {
            return "this looks like a seed phrase; only public payout destinations are accepted"
        }
        // A bare 64-hex string is a raw private key, never an address.
        if value.count == 64, value.allSatisfy({ $0.isHexDigit }) {
            return "a 64-character hex string looks like a raw private key; only public destinations are accepted"
        }
        return nil
    }

    static let base58Alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

    /// Base58Check decode (BIP-32 style, 4-byte double-SHA-256 checksum).
    public static func base58CheckPayload(_ text: String) -> Data? {
        guard !text.isEmpty, text.count <= 128 else { return nil }
        var bytes: [UInt8] = []
        for character in text {
            guard let digit = base58Alphabet.firstIndex(of: character) else { return nil }
            var carry = base58Alphabet.distance(from: base58Alphabet.startIndex, to: digit)
            var index = bytes.count - 1
            while index >= 0 {
                carry += Int(bytes[index]) * 58
                bytes[index] = UInt8(carry & 0xff)
                carry >>= 8
                index -= 1
            }
            while carry > 0 {
                bytes.insert(UInt8(carry & 0xff), at: 0)
                carry >>= 8
            }
        }
        let leadingZeros = text.prefix(while: { $0 == "1" }).count
        bytes = Array(repeating: 0, count: leadingZeros) + bytes
        guard bytes.count >= 5 else { return nil }
        let payload = Data(bytes.dropLast(4))
        let checksum = Data(bytes.suffix(4))
        let first = Data(SHA256.hash(data: payload))
        let second = Data(SHA256.hash(data: first))
        guard second.prefix(4) == checksum else { return nil }
        return payload
    }

    /// Watch-only wallet validation for the BTCPay binding. Accepts the
    /// standard BIP-32 public forms and refuses every private prefix.
    public static func validateWalletScheme(_ raw: String) throws -> (kind: String, fingerprint: String) {
        let scheme = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scheme.isEmpty else {
            throw ChannelFailure.invalid("the watch-only wallet value is empty")
        }
        if let reason = secretShapedReason(scheme) {
            throw ChannelFailure.invalid(reason)
        }
        let lower = scheme.lowercased()
        let allowed = ["zpub", "xpub", "ypub", "tpub", "vpub", "upub"]
        guard let kind = allowed.first(where: { lower.hasPrefix($0) }) else {
            throw ChannelFailure.invalid(
                "a watch-only wallet must be a zpub/xpub (public) extended key, never xprv/zprv")
        }
        guard let payload = base58CheckPayload(scheme), payload.count == 78 else {
            throw ChannelFailure.invalid("the extended public key does not pass its Base58Check checksum")
        }
        let publicKey = payload.subdata(in: 45..<78)
        guard publicKey.first == 0x02 || publicKey.first == 0x03 else {
            throw ChannelFailure.invalid("the extended key does not carry a compressed public key")
        }
        return (kind, Digest.sha256Hex(Data(scheme.utf8)))
    }

    /// Normalises a BTCPay origin to `https://host[:port]`; refuses
    /// credentials, paths, queries and anything that is not https.
    public static func normalisedBTCPayServer(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else {
            throw ChannelFailure.invalid("the BTCPay server URL is empty or too long")
        }
        if let reason = secretShapedReason(trimmed) {
            throw ChannelFailure.invalid(reason)
        }
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            throw ChannelFailure.invalid(
                "a BTCPay server must be an https origin (https://host) with no path or credentials")
        }
        var origin = "https://\(host.lowercased())"
        if let port = components.port { origin += ":\(port)" }
        return origin
    }

    public static func validatePayout(kind: ChannelPayoutKind, address raw: String) -> String? {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, address.count <= 200,
              !address.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            return "the payout value is empty, too long or contains whitespace"
        }
        if let reason = secretShapedReason(address) { return reason }
        switch kind {
        case .bitcoin:
            guard address.lowercased().hasPrefix("bc1")
                || address.lowercased().hasPrefix("tb1")
                || address.lowercased().hasPrefix("bcrt1") else {
                return "a Bitcoin payout must be a bech32 address (bc1…, tb1…, bcrt1…)"
            }
            guard let decoded = Bech32.decode(address), decoded.constant == Bech32.segwitConstant(for: decoded.data) else {
                return "the Bitcoin address checksum does not verify"
            }
            return nil
        case .lightningAddress:
            return LightningAddress.reason(address)
        case .lnurl:
            guard address.lowercased().hasPrefix("lnurl1"),
                  let decoded = Bech32.decode(address),
                  decoded.hrp == "lnurl", decoded.constant == Bech32.checksumConstant else {
                return "an LNURL payout must be a bech32 lnurl1… string with a valid checksum"
            }
            return nil
        case .btcpay:
            guard let url = URLComponents(string: address),
                  url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil, url.fragment == nil else {
                return "a BTCPay payout must be an https URL with a host and no embedded credentials"
            }
            return nil
        }
    }

    // MARK: BTCPay receipts

    /// The v2 channel receipt, byte-identical to `popopx-chat-BTCPay`
    /// PR #4 (`bot/src/commerce/receipt.ts`): same canonical string, same
    /// P-256 / SHA-256 DER signature, same x9.63 issuer key, same wire token.
    /// v1 receipts (`btcpay_receipt`, the badge/credit SKUs) are a different
    /// product surface and are refused here.
    public static let receiptCanonicalPrefix = "popopx|btcpay_channel_receipt"
    public static let receiptVersion = "2"

    public static func receiptCanonicalBytes(_ receipt: ChannelParsedReceipt) -> Data {
        Data([
            receiptCanonicalPrefix,
            receipt.nonce,
            receipt.sku,
            String(receipt.quantity),
            receipt.txId,
            String(receipt.issuedAtMs),
            receipt.channelID,
            receipt.videoID ?? "",
            String(receipt.expiresAtMs)
        ].joined(separator: "|").utf8)
    }

    /// Accepts the wire token (`popopx://btcpay?kind=receipt&v=2&…`) and the
    /// JSON form. The token's query parameter names are the ones the sibling
    /// signer emits: n, sku, q, tx, t, ch, vid, x, e, s.
    public static func parseReceipt(_ text: String) throws -> ChannelParsedReceipt {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 8_192 else {
            throw ChannelFailure.invalid("the receipt is empty or too long")
        }
        if trimmed.lowercased().hasPrefix("popopx://") {
            guard let components = URLComponents(string: trimmed),
                  components.host == "btcpay",
                  components.queryItems?.first(where: { $0.name == "kind" })?.value == "receipt" else {
                throw ChannelFailure.invalid("the receipt token is not a btcpay receipt token")
            }
            guard components.queryItems?.first(where: { $0.name == "v" })?.value == receiptVersion else {
                throw ChannelFailure.invalid("v1 receipts are retired; a channel receipt is v=2")
            }
            func value(_ name: String) -> String? {
                components.queryItems?.first(where: { $0.name == name })?.value
            }
            guard let nonce = value("n"), let sku = value("sku"),
                  let quantityText = value("q"), let quantity = Int(quantityText),
                  let txId = value("tx"), let issuedText = value("t"), let issuedAtMs = Int64(issuedText),
                  let channelID = value("ch"), let expiresText = value("x"),
                  let expiresAtMs = Int64(expiresText),
                  let publicKey = value("e"), let signature = value("s") else {
                throw ChannelFailure.invalid("the receipt token is missing a required field")
            }
            let videoID = value("vid").flatMap { $0.isEmpty ? nil : $0 }
            return ChannelParsedReceipt(
                nonce: nonce, sku: sku, quantity: quantity, txId: txId,
                issuedAtMs: issuedAtMs, channelID: channelID, videoID: videoID,
                expiresAtMs: expiresAtMs, publicKey: publicKey, signature: signature
            )
        }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ChannelFailure.invalid("the receipt is neither a token nor a JSON document")
        }
        guard let nonce = object["nonce"] as? String,
              let sku = object["sku"] as? String,
              let quantity = object["quantity"] as? Int,
              let txId = object["txId"] as? String,
              let issuedAtMs = (object["issuedAtMs"] as? NSNumber)?.int64Value,
              let channelID = object["channelId"] as? String,
              let expiresAtMs = (object["expiresAtMs"] as? NSNumber)?.int64Value,
              let publicKey = (object["e"] as? String) ?? (object["publicKey"] as? String),
              let signature = (object["s"] as? String) ?? (object["signature"] as? String) else {
            throw ChannelFailure.invalid("the receipt JSON is missing a required field")
        }
        let videoID = (object["videoId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return ChannelParsedReceipt(
            nonce: nonce, sku: sku, quantity: quantity, txId: txId,
            issuedAtMs: issuedAtMs, channelID: channelID, videoID: videoID,
            expiresAtMs: expiresAtMs, publicKey: publicKey, signature: signature,
            paymentHash: object["paymentHash"] as? String
        )
    }

    /// Structural checks that do not need the channel: shape, freshness and
    /// signature. The channel binding and the replay ledger are the service's
    /// job because they need its state.
    public static func verifyReceiptSignature(
        _ receipt: ChannelParsedReceipt,
        pinnedIssuers: [String],
        now: Date
    ) throws -> String {
        guard !pinnedIssuers.isEmpty else {
            throw ChannelFailure.refused("no receipt issuer key is pinned for this channel")
        }
        guard let sku = ChannelReceiptSKU(rawValue: receipt.sku) else {
            throw ChannelFailure.invalid("the receipt SKU is not a channel subscription or a tip")
        }
        guard receipt.channelID.range(
            of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression
        ) != nil else {
            throw ChannelFailure.invalid("the receipt channel id must match [A-Za-z0-9_-]{1,64}")
        }
        if let videoID = receipt.videoID {
            guard videoID.range(
                of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression
            ) != nil else {
                throw ChannelFailure.invalid("the receipt video id must match [A-Za-z0-9_-]{1,64}")
            }
        }
        switch sku {
        case .tip:
            guard receipt.quantity == 1 else {
                throw ChannelFailure.invalid("a channel tip receipt carries quantity 1")
            }
        case .subscription:
            guard (1...9).contains(receipt.quantity) else {
                throw ChannelFailure.invalid("a subscription receipt carries quantity 1–9")
            }
            guard receipt.videoID == nil else {
                throw ChannelFailure.invalid("a subscription receipt does not name a video")
            }
        }
        guard receipt.txId.range(of: "^[A-Za-z0-9_-]{1,80}$", options: .regularExpression) != nil else {
            throw ChannelFailure.invalid("the receipt txId is not a txid or a 64-hex Lightning preimage")
        }
        let issuedAt = Date(timeIntervalSince1970: TimeInterval(receipt.issuedAtMs) / 1000)
        guard issuedAt <= now.addingTimeInterval(ChannelLimits.receiptFutureToleranceSeconds),
              issuedAt >= now.addingTimeInterval(-ChannelLimits.receiptReferenceSeconds) else {
            throw ChannelFailure.refused("the receipt is outside the freshness window")
        }
        guard receipt.expiresAtMs >= 0 else {
            throw ChannelFailure.invalid("the receipt expiry is negative")
        }
        if receipt.expiresAtMs != 0 {
            guard receipt.expiresAtMs > receipt.issuedAtMs else {
                throw ChannelFailure.invalid("the receipt expiry must be after the issue time (or 0 for a tip)")
            }
        }
        if case .subscription = sku {
            guard receipt.expiresAtMs > 0 else {
                throw ChannelFailure.invalid("a subscription receipt needs a membership expiry")
            }
        }
        if let paymentHash = receipt.paymentHash {
            guard receipt.txId.count == 64,
                  receipt.txId.range(of: "^[0-9a-fA-F]{64}$", options: .regularExpression) != nil,
                  paymentHash.count == 64,
                  let preimage = Data(hexString: receipt.txId) else {
                throw ChannelFailure.invalid("a Lightning receipt needs a 32-byte preimage and payment hash in hex")
            }
            let computed = Digest.sha256Hex(preimage)
            guard Digest.matches(computed.lowercased(), paymentHash.lowercased()) else {
                throw ChannelFailure.refused("the Lightning preimage does not hash to the payment hash")
            }
        }
        guard let signatureData = MeshCrypto.base64URLDecode(receipt.signature),
              let issuerData = MeshCrypto.base64URLDecode(receipt.publicKey),
              issuerData.count == 65,
              (try? P256.Signing.PublicKey(x963Representation: issuerData)) != nil else {
            throw ChannelFailure.invalid("the receipt issuer key e is not an uncompressed P-256 public key")
        }
        let matching = pinnedIssuers.filter { pinned in
            MeshCrypto.base64URLDecode(pinned) == issuerData
        }
        guard !matching.isEmpty else {
            throw ChannelFailure.refused("the receipt issuer key is not pinned for this channel")
        }
        let canonical = receiptCanonicalBytes(receipt)
        for candidate in matching {
            guard let keyData = MeshCrypto.base64URLDecode(candidate),
                  let key = try? P256.Signing.PublicKey(x963Representation: keyData),
                  let signature = try? P256.Signing.ECDSASignature(derRepresentation: signatureData) else {
                continue
            }
            if key.isValidSignature(signature, for: canonical) {
                return candidate
            }
        }
        throw ChannelFailure.refused("the receipt signature does not verify against a pinned issuer key")
    }

    // MARK: SRT verification

    /// `nil` when the SRT is structurally sound for this duration; else the
    /// rejection reason. Structural only — the text itself is never trusted.
    public static func subtitleProblem(_ data: Data, durationMs: Int) -> String? {
        guard data.count <= ChannelLimits.maximumTaskOutputBytes else {
            return "the subtitle file exceeds the task output cap"
        }
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            return "the subtitle file is not UTF-8 text"
        }
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !blocks.isEmpty, blocks.count <= 50_000 else {
            return "the subtitle file has no cues or too many"
        }
        var previousEnd = -1
        for (index, block) in blocks.enumerated() {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard lines.count >= 3,
                  lines[0].trimmingCharacters(in: .whitespaces).allSatisfy(\.isNumber),
                  let cue = SubtitleTiming.parse(lines[1]) else {
                return "cue \(index + 1) is not a numbered SRT cue"
            }
            guard cue.start >= previousEnd, cue.start < cue.end else {
                return "cue \(index + 1) overlaps or is empty"
            }
            guard cue.end <= durationMs + 1_000 else {
                return "cue \(index + 1) ends after the video"
            }
            let body = lines[2...].joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return "cue \(index + 1) has no text" }
            previousEnd = cue.end
        }
        return nil
    }
}

// MARK: - SRT timing

enum SubtitleTiming {
    static func parse(_ line: String) -> (start: Int, end: Int)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2,
              let start = milliseconds(parts[0]),
              let end = milliseconds(parts[1]) else {
            return nil
        }
        return (start, end)
    }

    private static func milliseconds(_ raw: String) -> Int? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        let parts = text.split(separator: ":")
        guard parts.count == 3,
              let hours = Int(parts[0]), let minutes = Int(parts[1]) else { return nil }
        let secondsParts = parts[2].split(separator: ",")
        guard secondsParts.count == 2, let seconds = Int(secondsParts[0]),
              secondsParts[1].count == 3, let millis = Int(secondsParts[1]) else { return nil }
        guard hours >= 0, (0..<60).contains(minutes), (0..<60).contains(seconds),
              (0..<1000).contains(millis) else { return nil }
        return ((hours * 60 + minutes) * 60 + seconds) * 1000 + millis
    }
}

// MARK: - Channel slug

public enum ChannelSlug {
    public static func isValid(_ raw: String) -> Bool {
        raw.range(of: "^[a-z0-9][a-z0-9-]{2,39}$", options: .regularExpression) != nil
    }
}

// MARK: - Bech32

/// BIP-173/BIP-350 decoder. Only what payout validation needs: the HRP, the
/// data values and which checksum constant verified.
enum Bech32 {
    static let checksumConstant: UInt32 = 1
    static let bech32mConstant: UInt32 = 0x2bc8_30a3
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")

    static func segwitConstant(for data: [Int]) -> UInt32 {
        (data.first ?? 0) == 0 ? checksumConstant : bech32mConstant
    }

    static func decode(_ text: String) -> (hrp: String, data: [Int], constant: UInt32)? {
        guard text.count <= 90 else { return nil }
        let hasLower = text.contains(where: { $0.isLowercase })
        let hasUpper = text.contains(where: { $0.isUppercase })
        guard !(hasLower && hasUpper) else { return nil }
        let lowered = text.lowercased()
        guard let separator = lowered.lastIndex(of: "1") else { return nil }
        let hrp = String(lowered[..<separator])
        let payload = String(lowered[lowered.index(after: separator)...])
        guard !hrp.isEmpty, hrp.count + 1 + payload.count >= 8,
              payload.count >= 6 else { return nil }
        var values: [Int] = []
        for character in payload {
            guard let index = charset.firstIndex(of: character) else { return nil }
            values.append(index)
        }
        let constant = polymod(hrp: hrp, values: values)
        guard constant == checksumConstant || constant == bech32mConstant else { return nil }
        return (hrp, Array(values.dropLast(6)), constant)
    }

    private static func polymod(hrp: String, values: [Int]) -> UInt32 {
        let generator: [UInt32] = [0x3b6a_57b2, 0x2650_8e6d, 0x1ea1_19fa, 0x3d42_33dd, 0x2a14_62b3]
        var checksum: UInt32 = 1
        func expand(_ checksum: UInt32, _ value: UInt32) -> UInt32 {
            let top = checksum >> 25
            var next = ((checksum & 0x1ff_ffff) << 5) ^ value
            for (index, generatorValue) in generator.enumerated() where (top >> UInt32(index)) & 1 == 1 {
                next ^= generatorValue
            }
            return next
        }
        for scalar in hrp.unicodeScalars {
            checksum = expand(checksum, scalar.value >> 5)
        }
        checksum = expand(checksum, 0)
        for scalar in hrp.unicodeScalars {
            checksum = expand(checksum, scalar.value & 31)
        }
        for value in values {
            checksum = expand(checksum, UInt32(value))
        }
        return checksum
    }
}

// MARK: - Lightning address

enum LightningAddress {
    static func reason(_ address: String) -> String? {
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return "a Lightning address must be user@domain" }
        let local = parts[0].lowercased()
        let domain = parts[1].lowercased()
        let localAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._%+-")
        guard !local.isEmpty, local.count <= 64,
              local.unicodeScalars.allSatisfy({ localAllowed.contains($0) }) else {
            return "the Lightning address local part has invalid characters"
        }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return "a Lightning address needs a dotted domain" }
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
                return "a Lightning address domain label is invalid"
            }
        }
        return nil
    }
}

// MARK: - Hex helpers

extension Data {
    init(hexBytes: String) {
        var bytes: [UInt8] = []
        var index = hexBytes.startIndex
        while index < hexBytes.endIndex {
            let next = hexBytes.index(index, offsetBy: 2, limitedBy: hexBytes.endIndex) ?? hexBytes.endIndex
            if let byte = UInt8(hexBytes[index..<next], radix: 16) { bytes.append(byte) }
            index = next
        }
        self.init(bytes)
    }

    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
