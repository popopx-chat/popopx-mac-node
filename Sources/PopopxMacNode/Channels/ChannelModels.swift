//
//  ChannelModels.swift
//  PopopxMacNode — POPOPX Channels: wire and console types.
//
//  Everything here is public metadata: ids, hashes, public keys, ISO-8601
//  timestamps and ciphertext envelope fields. Seeds, content keys, access
//  tokens' HMAC key and filesystem paths never appear in any type in this file.
//

import Foundation

// MARK: - Failure

/// The typed refusal surface of the channels module. The HTTP layer maps it to
/// status codes the same way it maps every other module failure.
public enum ChannelFailure: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    /// No channels service is assembled in this build. 503.
    case unavailable(String)
    /// The named channel, video, segment or task does not exist. 404.
    case notFound(String)
    /// The request itself is malformed or names an invalid value. 400.
    case invalid(String)
    /// A `Range` header could not be satisfied for the file's length. 416.
    case range(String)
    /// A security gate refused: a signature, a token, a pinned issuer, a
    /// membership, a replay or a sandbox boundary. 403.
    case refused(String)
    /// The mutation cannot be applied to the current state (duplicate id). 409.
    case conflict(String)
    /// A bounded resource was exceeded (body size, task output). 413.
    case tooLarge(String)
    /// Local storage failed. Retryable in principle.
    case failed(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unavailable: return .externalDependency
        case .notFound, .invalid, .range: return .userInput
        case .refused: return .permission
        case .conflict: return .nonRetryable
        case .tooLarge: return .resourceExhausted
        case .failed: return .retryable
        }
    }

    public var description: String {
        switch self {
        case let .unavailable(detail): return "channels: unavailable: \(detail)"
        case let .notFound(detail): return "channels: not found: \(detail)"
        case let .invalid(detail): return "channels: invalid request: \(detail)"
        case let .range(detail): return "channels: range not satisfiable: \(detail)"
        case let .refused(detail): return "channels: refused: \(detail)"
        case let .conflict(detail): return "channels: conflict: \(detail)"
        case let .tooLarge(detail): return "channels: too large: \(detail)"
        case let .failed(detail): return "channels: failed: \(detail)"
        }
    }

    public var httpStatus: Int {
        switch self {
        case .unavailable: return 503
        case .notFound: return 404
        case .invalid: return 400
        case .range: return 416
        case .refused: return 403
        case .conflict: return 409
        case .tooLarge: return 413
        case .failed: return 500
        }
    }
}

// MARK: - Limits

public enum ChannelLimits {
    public static let maximumChannels = 16
    public static let maximumVideosPerChannel = 512
    public static let maximumSubscribersPerChannel = 4_096
    public static let maximumSegmentsPerVideo = 20_000
    public static let maximumCoverBytes = 80 * 1024
    public static let maximumIngestBytes = 8 * 1024 * 1024 * 1024
    /// Decoded bytes per `ingest_chunk` request; the route body cap is 8 MiB
    /// and the chunk travels base64-encoded inside JSON.
    public static let maximumIngestChunkBytes = 2 * 1024 * 1024
    public static let watchedFolderImportedRows = 512
    public static let watchedFolderScanIntervalSeconds: TimeInterval = 15
    public static let relayCacheMaxBytes = 64 * 1024 * 1024
    public static let relayCacheTTLSeconds: TimeInterval = 6 * 60 * 60
    public static let receiptReferenceSeconds: TimeInterval = 7 * 24 * 60 * 60
    public static let receiptFutureToleranceSeconds: TimeInterval = 5 * 60
    public static let accessTokenLifetimeSeconds: TimeInterval = 24 * 60 * 60
    public static let membershipDaySeconds: TimeInterval = 30 * 24 * 60 * 60
    public static let maximumTaskOutputBytes = 4 * 1024 * 1024
    public static let announcementLifetimeSeconds: TimeInterval = 10 * 60
    public static let ledgerReceiptRows = 2_048
    public static let ledgerEarningsRows = 2_048
    public static let ledgerAuditRows = 512
    public static let ledgerAnnouncementRows = 256
    public static let btcpayBindingRows = 16
    public static let btcpayInvoiceRows = 512
    public static let btcpayAddressPreviewCount = 3
    public static let btcpayDefaultTestInvoiceSats = 1_000
    public static let btcpayInvoicePollIntervalSeconds: TimeInterval = 60
    public static let segmentReadChunkBytes = 1 * 1024 * 1024
}

// MARK: - Payout

public enum ChannelPayoutKind: String, Codable, Sendable, CaseIterable {
    case bitcoin
    case lightningAddress = "lightning_address"
    case lnurl
    case btcpay
}

/// Self-custody payout configuration. The signature is over the
/// `ppx-channel-payout-v1` body; the node never pays anything, it only stores
/// and displays what the creator signed.
public struct ChannelPayoutRecord: Codable, Sendable, Equatable {
    public var kind: ChannelPayoutKind
    public var address: String
    public var label: String
    public var updatedAt: String
    public var signature: String

    public init(kind: ChannelPayoutKind, address: String, label: String = "",
                updatedAt: String, signature: String) {
        self.kind = kind
        self.address = address
        self.label = label
        self.updatedAt = updatedAt
        self.signature = signature
    }
}

// MARK: - Zero-server BTCPay binding (watch-only)

/// One channel's binding to a BTCPay store whose wallet is a watch-only
/// `zpub`/`xpub`. The wallet key itself stays in the Keychain (it is public,
/// but the ledger only needs a fingerprint); the API key never leaves the
/// Keychain — `apiKeyReference` names it and `secretsPersistent` says whether
/// the store behind that name survives a restart.
public struct ChannelBTCPayBinding: Codable, Sendable, Equatable {
    public var channel: String
    /// Normalised `https://host[:port]` origin, no path, no credentials.
    public var server: String
    public var storeID: String
    public var storeName: String
    /// `zpub`/`xpub`/`ypub`/`tpub`/`vpub`/`upub` — never a private prefix.
    public var walletKind: String
    /// SHA-256 (hex) of the submitted watch-only scheme; the only wallet
    /// identifier the ledger keeps.
    public var walletFingerprint: String
    public var apiKeyReference: String
    public var secretsPersistent: Bool
    public var addedAt: String
    public var updatedAt: String
    public var lastSyncedAt: String?
    public var lastSyncDetail: String?

    public init(
        channel: String, server: String, storeID: String, storeName: String,
        walletKind: String, walletFingerprint: String, apiKeyReference: String,
        secretsPersistent: Bool, addedAt: String, updatedAt: String,
        lastSyncedAt: String? = nil, lastSyncDetail: String? = nil
    ) {
        self.channel = channel
        self.server = server
        self.storeID = storeID
        self.storeName = storeName
        self.walletKind = walletKind
        self.walletFingerprint = walletFingerprint
        self.apiKeyReference = apiKeyReference
        self.secretsPersistent = secretsPersistent
        self.addedAt = addedAt
        self.updatedAt = updatedAt
        self.lastSyncedAt = lastSyncedAt
        self.lastSyncDetail = lastSyncDetail
    }
}

/// One Greenfield invoice as the poller mirrors it. `amountSats` is the
/// store's own observed figure (a settled invoice is this store's authoritative
/// payment fact); the node still never holds the funds.
public struct ChannelBTCPayInvoiceRow: Codable, Sendable, Equatable {
    public var channel: String
    public var invoiceID: String
    /// `New` / `Processing` / `Settled` / `Expired` / `Invalid`.
    public var status: String
    public var amountSats: Int
    public var currency: String
    /// `membership` / `tip` / `test` / `unknown`, from invoice metadata.
    public var kind: String
    public var sku: String
    public var quantity: Int
    public var subscriberFingerprint: String?
    public var checkoutLink: String?
    public var createdTime: String
    public var settledTime: String?
    /// When this node acted on the settlement (granted membership, delivered
    /// the key grant). Nil on unsettled invoices and on settled invoices the
    /// node skipped, with `note` saying why.
    public var processedAt: String?
    public var note: String

    public init(
        channel: String, invoiceID: String, status: String, amountSats: Int,
        currency: String, kind: String, sku: String = "", quantity: Int = 1,
        subscriberFingerprint: String? = nil, checkoutLink: String? = nil,
        createdTime: String, settledTime: String? = nil,
        processedAt: String? = nil, note: String = ""
    ) {
        self.channel = channel
        self.invoiceID = invoiceID
        self.status = status
        self.amountSats = amountSats
        self.currency = currency
        self.kind = kind
        self.sku = sku
        self.quantity = quantity
        self.subscriberFingerprint = subscriberFingerprint
        self.checkoutLink = checkoutLink
        self.createdTime = createdTime
        self.settledTime = settledTime
        self.processedAt = processedAt
        self.note = note
    }
}

/// The console card: everything an owner may see about a binding. It carries
/// no wallet scheme and no credential — only the fingerprint and the name of
/// the Keychain item, which is not a secret.
public struct ChannelBTCPayCard: Codable, Sendable, Equatable {
    public var channel: String
    public var server: String
    public var storeID: String
    public var storeName: String
    public var walletKind: String
    public var walletFingerprint: String
    public var secretsPersistent: Bool
    public var addedAt: String
    public var updatedAt: String
    public var lastSyncedAt: String?
    public var lastSyncDetail: String?
    public var invoices: [ChannelBTCPayInvoiceRow]

    public init(binding: ChannelBTCPayBinding, invoices: [ChannelBTCPayInvoiceRow]) {
        self.channel = binding.channel
        self.server = binding.server
        self.storeID = binding.storeID
        self.storeName = binding.storeName
        self.walletKind = binding.walletKind
        self.walletFingerprint = binding.walletFingerprint
        self.secretsPersistent = binding.secretsPersistent
        self.addedAt = binding.addedAt
        self.updatedAt = binding.updatedAt
        self.lastSyncedAt = binding.lastSyncedAt
        self.lastSyncDetail = binding.lastSyncDetail
        self.invoices = invoices
    }
}

/// The console's one POST to `/api/channels/btcpay`. `action` names the
/// operation; every field a verb does not use is ignored, and every secret
/// (`derivationScheme`, `server`) is refused here if it is shaped like a
/// private key or carries credentials.
public struct ChannelBTCPayRequest: Codable, Sendable, Equatable {
    public var channel: String
    /// `bind` | `replace_wallet` | `unbind` | `preview` | `invoices` | `test_invoice`
    public var action: String
    /// `zpub`/`xpub` watch-only scheme for `bind` / `replace_wallet`.
    public var derivationScheme: String?
    /// Optional custom BTCPay origin; defaults to `https://bpay.popopx.im`.
    public var server: String?
    /// `test_invoice` amount; defaults to 1000 sats.
    public var amountSats: Int?

    public init(channel: String, action: String,
                derivationScheme: String? = nil, server: String? = nil,
                amountSats: Int? = nil) {
        self.channel = channel
        self.action = action
        self.derivationScheme = derivationScheme
        self.server = server
        self.amountSats = amountSats
    }
}

public struct ChannelBTCPayAddressPreview: Codable, Sendable, Equatable {
    public var address: String
    /// PNG of the address, base64 (not data-URL); the page builds the src.
    public var qrPNGBase64: String?

    public init(address: String, qrPNGBase64: String? = nil) {
        self.address = address
        self.qrPNGBase64 = qrPNGBase64
    }
}

public struct ChannelBTCPayInvoicePreview: Codable, Sendable, Equatable {
    public var invoiceID: String
    public var checkoutLink: String
    public var qrPNGBase64: String?

    public init(invoiceID: String, checkoutLink: String, qrPNGBase64: String? = nil) {
        self.invoiceID = invoiceID
        self.checkoutLink = checkoutLink
        self.qrPNGBase64 = qrPNGBase64
    }
}

/// One answer from `/api/channels/btcpay`. Fields not belonging to the action
/// are nil and drop off the JSON.
public struct ChannelBTCPayOutcome: Codable, Sendable, Equatable {
    public var ok: Bool
    public var action: String
    public var detail: String
    public var binding: ChannelBTCPayCard?
    public var addresses: [ChannelBTCPayAddressPreview]?
    public var invoice: ChannelBTCPayInvoicePreview?
    public var invoices: [ChannelBTCPayInvoiceRow]?
    public var autoUnlocked: Int?
    public var computedTips: Bool?

    public init(
        ok: Bool, action: String, detail: String,
        binding: ChannelBTCPayCard? = nil,
        addresses: [ChannelBTCPayAddressPreview]? = nil,
        invoice: ChannelBTCPayInvoicePreview? = nil,
        invoices: [ChannelBTCPayInvoiceRow]? = nil,
        autoUnlocked: Int? = nil, computedTips: Bool? = nil
    ) {
        self.ok = ok
        self.action = action
        self.detail = detail
        self.binding = binding
        self.addresses = addresses
        self.invoice = invoice
        self.invoices = invoices
        self.autoUnlocked = autoUnlocked
        self.computedTips = computedTips
    }
}

// MARK: - Manifest

public struct ChannelFileRef: Codable, Sendable, Equatable {
    public var name: String
    public var sha256: String
    public var bytes: Int

    public init(name: String, sha256: String, bytes: Int) {
        self.name = name
        self.sha256 = sha256
        self.bytes = bytes
    }
}

public struct ChannelSegmentRef: Codable, Sendable, Equatable {
    public var name: String
    public var sha256: String
    public var bytes: Int
    public var durationMs: Int

    public init(name: String, sha256: String, bytes: Int, durationMs: Int) {
        self.name = name
        self.sha256 = sha256
        self.bytes = bytes
        self.durationMs = durationMs
    }
}

public struct ChannelRendition: Codable, Sendable, Equatable {
    public var id: String
    public var width: Int
    public var height: Int
    public var bandwidth: Int
    public var codecs: String
    public var playlist: String
    public var playlistSha256: String
    public var `init`: ChannelFileRef
    public var segments: [ChannelSegmentRef]

    public init(id: String, width: Int, height: Int, bandwidth: Int, codecs: String,
                playlist: String, playlistSha256: String, init initFile: ChannelFileRef,
                segments: [ChannelSegmentRef]) {
        self.id = id
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.codecs = codecs
        self.playlist = playlist
        self.playlistSha256 = playlistSha256
        self.`init` = initFile
        self.segments = segments
    }
}

/// `popopx.channel.manifest.v1` — the signed publication record. Signature is
/// over `ppx-channel-manifest-v1` (see `ChannelCrypto.manifestBody`).
public struct ChannelManifest: Codable, Sendable, Equatable {
    public var schema: String
    public var channel: String
    public var video: String
    public var title: String
    public var createdAt: String
    public var durationMs: Int
    public var access: String
    public var contentKeyId: String
    public var publisherKey: String
    public var cover: ChannelFileRef
    public var renditions: [ChannelRendition]
    public var merkleRoot: String
    public var payout: ChannelPayoutRecord?
    public var signature: String

    public init(
        schema: String = "popopx.channel.manifest.v1",
        channel: String, video: String, title: String, createdAt: String,
        durationMs: Int, access: String, contentKeyId: String, publisherKey: String,
        cover: ChannelFileRef, renditions: [ChannelRendition], merkleRoot: String,
        payout: ChannelPayoutRecord? = nil, signature: String
    ) {
        self.schema = schema
        self.channel = channel
        self.video = video
        self.title = title
        self.createdAt = createdAt
        self.durationMs = durationMs
        self.access = access
        self.contentKeyId = contentKeyId
        self.publisherKey = publisherKey
        self.cover = cover
        self.renditions = renditions
        self.merkleRoot = merkleRoot
        self.payout = payout
        self.signature = signature
    }
}

// MARK: - Metadata push frame

/// `popopx.channel.update.v1` — the light frame a publication pushes to the
/// follow plane. Contains no media bytes beyond an optional poster no larger
/// than `ChannelLimits.maximumCoverBytes`.
public struct ChannelUpdateFrame: Codable, Sendable, Equatable {
    public var schema: String
    public var channel: String
    public var video: String
    public var title: String
    public var durationMs: Int
    public var access: String
    public var coverSha256: String
    public var coverBase64: String?
    public var manifestSha256: String
    public var publishedAt: String
    public var publisherKey: String
    public var signature: String

    public init(
        schema: String = "popopx.channel.update.v1",
        channel: String, video: String, title: String, durationMs: Int, access: String,
        coverSha256: String, coverBase64: String? = nil, manifestSha256: String,
        publishedAt: String, publisherKey: String, signature: String
    ) {
        self.schema = schema
        self.channel = channel
        self.video = video
        self.title = title
        self.durationMs = durationMs
        self.access = access
        self.coverSha256 = coverSha256
        self.coverBase64 = coverBase64
        self.manifestSha256 = manifestSha256
        self.publishedAt = publishedAt
        self.publisherKey = publisherKey
        self.signature = signature
    }
}

// MARK: - Follow / access

public struct ChannelFollowRequest: Codable, Sendable, Equatable {
    public var schema: String
    public var link: String
    public var displayName: String
    public var signingKey: String
    public var sealingKey: String
    public var nonce: String
    public var issuedAt: String
    public var signature: String

    public init(
        schema: String = "popopx.channel.follow.v1",
        link: String, displayName: String, signingKey: String, sealingKey: String,
        nonce: String, issuedAt: String, signature: String
    ) {
        self.schema = schema
        self.link = link
        self.displayName = displayName
        self.signingKey = signingKey
        self.sealingKey = sealingKey
        self.nonce = nonce
        self.issuedAt = issuedAt
        self.signature = signature
    }
}

/// A content key sealed to one follower's X25519 key. `ct` is the combined
/// ChaChaPoly box (`nonce ‖ ciphertext ‖ tag`), so opening it needs only the
/// follower's private key.
public struct ChannelKeyEnvelope: Codable, Sendable, Equatable {
    public var video: String
    public var contentKeyId: String
    public var epk: String
    public var n: String
    public var ct: String

    public init(video: String, contentKeyId: String, epk: String, n: String, ct: String) {
        self.video = video
        self.contentKeyId = contentKeyId
        self.epk = epk
        self.n = n
        self.ct = ct
    }
}

public struct ChannelAccessGrant: Codable, Sendable, Equatable {
    public var schema: String
    public var channel: String
    public var subscriber: String
    public var status: String
    public var token: String
    public var expiresAt: String
    public var envelopes: [ChannelKeyEnvelope]

    public init(
        schema: String = "popopx.channel.access.v1",
        channel: String, subscriber: String, status: String, token: String,
        expiresAt: String, envelopes: [ChannelKeyEnvelope]
    ) {
        self.schema = schema
        self.channel = channel
        self.subscriber = subscriber
        self.status = status
        self.token = token
        self.expiresAt = expiresAt
        self.envelopes = envelopes
    }
}

// MARK: - Tips protocol (popopx.tips.v1)

/// A money tip or subscription receipt arriving over a POPOPX E2E session.
/// The subscriber signs `ppx-tips-receipt-v1\n` + the shared MeshCrypto body
/// with their Ed25519 key; `receipt` is the `popopx://btcpay?kind=receipt…`
/// v2 wire string whose P-256 issuer signature the node re-verifies against
/// the pinned creator issuers before crediting anything.
public struct ChannelTipsReceiptFrame: Codable, Sendable, Equatable {
    public var schema: String
    public var channel: String
    public var subscriber: String
    public var receipt: String
    public var at: String
    public var signature: String

    public init(
        schema: String = "popopx.tips.receipt.v1",
        channel: String, subscriber: String, receipt: String, at: String,
        signature: String
    ) {
        self.schema = schema
        self.channel = channel
        self.subscriber = subscriber
        self.receipt = receipt
        self.at = at
        self.signature = signature
    }
}

/// The node's answer to a verified tip: the sealed content keys plus the
/// membership term they are good for. Signed by the channel's Ed25519 key so
/// any client can check it against the publisher key it already pins.
public struct ChannelKeyGrant: Codable, Sendable, Equatable {
    public var schema: String
    public var channel: String
    public var subscriber: String
    public var memberUntil: String
    public var envelopes: [ChannelKeyEnvelope]
    /// `receipt` | `invoice` | `compute` | `approval` — what unlocked this.
    public var source: String
    public var reference: String
    public var issuedAt: String
    public var publisherKey: String
    public var signature: String

    public init(
        schema: String = "popopx.channel.keygrant.v1",
        channel: String, subscriber: String, memberUntil: String,
        envelopes: [ChannelKeyEnvelope], source: String, reference: String,
        issuedAt: String, publisherKey: String, signature: String
    ) {
        self.schema = schema
        self.channel = channel
        self.subscriber = subscriber
        self.memberUntil = memberUntil
        self.envelopes = envelopes
        self.source = source
        self.reference = reference
        self.issuedAt = issuedAt
        self.publisherKey = publisherKey
        self.signature = signature
    }
}

// MARK: - Badges

public struct ChannelBadge: Codable, Sendable, Equatable {
    public var schema: String
    public var channel: String
    public var kind: String
    public var subject: String
    public var subjectFingerprint: String
    public var video: String?
    public var issuedAt: String
    public var nonce: String
    public var signature: String

    public init(
        schema: String = "popopx.channel.badge.v1",
        channel: String, kind: String, subject: String, subjectFingerprint: String,
        video: String? = nil, issuedAt: String, nonce: String, signature: String
    ) {
        self.schema = schema
        self.channel = channel
        self.kind = kind
        self.subject = subject
        self.subjectFingerprint = subjectFingerprint
        self.video = video
        self.issuedAt = issuedAt
        self.nonce = nonce
        self.signature = signature
    }
}

// MARK: - Compute tasks

public enum ChannelTaskKind: String, Codable, Sendable, CaseIterable {
    case relaySegment = "relay_segment"
    case transcodeRendition = "transcode_rendition"
    case subtitle
}

public struct ChannelRenditionSpec: Codable, Sendable, Equatable {
    public var id: String
    public var width: Int
    public var height: Int
    public var bandwidth: Int

    public init(id: String, width: Int, height: Int, bandwidth: Int) {
        self.id = id
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
    }
}

public struct ChannelComputeTask: Codable, Sendable, Equatable {
    public var schema: String
    public var task: String
    public var channel: String
    public var kind: ChannelTaskKind
    public var video: String
    public var segment: String?
    public var rendition: ChannelRenditionSpec?
    public var expectedSha256: String?
    public var expectedBytes: Int?
    public var reward: String
    public var rewardDays: Int
    public var deadline: String
    public var issuedAt: String
    public var coordinatorKey: String
    public var signature: String
    // Lifecycle (not signed; the signed frame above is immutable).
    public var status: String
    public var worker: String?
    public var claimedAt: String?
    public var submittedAt: String?
    public var outputSha256: String?
    public var outputBytes: Int?
    public var verifiedAt: String?
    public var rejection: String?

    public init(
        schema: String = "popopx.channel.task.v1",
        task: String, channel: String, kind: ChannelTaskKind, video: String,
        segment: String? = nil, rendition: ChannelRenditionSpec? = nil,
        expectedSha256: String? = nil, expectedBytes: Int? = nil,
        reward: String, rewardDays: Int, deadline: String, issuedAt: String,
        coordinatorKey: String, signature: String,
        status: String = "open", worker: String? = nil, claimedAt: String? = nil,
        submittedAt: String? = nil, outputSha256: String? = nil, outputBytes: Int? = nil,
        verifiedAt: String? = nil, rejection: String? = nil
    ) {
        self.schema = schema
        self.task = task
        self.channel = channel
        self.kind = kind
        self.video = video
        self.segment = segment
        self.rendition = rendition
        self.expectedSha256 = expectedSha256
        self.expectedBytes = expectedBytes
        self.reward = reward
        self.rewardDays = rewardDays
        self.deadline = deadline
        self.issuedAt = issuedAt
        self.coordinatorKey = coordinatorKey
        self.signature = signature
        self.status = status
        self.worker = worker
        self.claimedAt = claimedAt
        self.submittedAt = submittedAt
        self.outputSha256 = outputSha256
        self.outputBytes = outputBytes
        self.verifiedAt = verifiedAt
        self.rejection = rejection
    }
}

public struct ChannelProofRequest: Codable, Sendable, Equatable {
    public var schema: String
    public var task: String
    public var channel: String
    public var worker: String
    public var outputSha256: String
    public var outputBytes: Int
    public var at: String
    public var outputBase64: String?
    public var signature: String

    public init(
        schema: String = "popopx.channel.proof.v1",
        task: String, channel: String, worker: String, outputSha256: String,
        outputBytes: Int, at: String, outputBase64: String? = nil, signature: String
    ) {
        self.schema = schema
        self.task = task
        self.channel = channel
        self.worker = worker
        self.outputSha256 = outputSha256
        self.outputBytes = outputBytes
        self.at = at
        self.outputBase64 = outputBase64
        self.signature = signature
    }
}

/// The client-side policy a follower evaluates before accepting crowd work.
/// Pure and deterministic so a future worker daemon and this node agree.
public struct ChannelComputeEligibility: Codable, Sendable, Equatable {
    public var wifiRequired: Bool
    public var chargingRequired: Bool
    public var maxConcurrent: Int
    public var quietStartHour: Int
    public var quietEndHour: Int

    public init(
        wifiRequired: Bool = true, chargingRequired: Bool = true, maxConcurrent: Int = 2,
        quietStartHour: Int = 1, quietEndHour: Int = 7
    ) {
        self.wifiRequired = wifiRequired
        self.chargingRequired = chargingRequired
        self.maxConcurrent = max(1, min(maxConcurrent, 8))
        self.quietStartHour = quietStartHour
        self.quietEndHour = quietEndHour
    }

    public func eligible(now: Date, onWiFi: Bool, onACPower: Bool, activeTasks: Int) -> Bool {
        let calendar = Calendar(identifier: .gregorian)
        let hour = calendar.component(.hour, from: now)
        let inQuiet = quietStartHour <= quietEndHour
            ? (hour >= quietStartHour && hour < quietEndHour)
            : (hour >= quietStartHour || hour < quietEndHour)
        if inQuiet { return false }
        if wifiRequired && !onWiFi { return false }
        if chargingRequired && !onACPower { return false }
        return activeTasks < maxConcurrent
    }
}

// MARK: - Mirror swarm

public struct ChannelMirrorAnnouncement: Codable, Sendable, Equatable {
    public var schema: String
    public var mirror: String
    public var channel: String
    public var video: String
    public var segmentsDigest: String
    public var endpointsDigest: String
    public var endpoints: [String]
    public var issuedAt: String
    public var expiresAt: String
    public var publicKey: String
    public var signature: String

    public init(
        schema: String = "popopx.channel.mirror.v1",
        mirror: String, channel: String, video: String, segmentsDigest: String,
        endpointsDigest: String, endpoints: [String], issuedAt: String,
        expiresAt: String, publicKey: String, signature: String
    ) {
        self.schema = schema
        self.mirror = mirror
        self.channel = channel
        self.video = video
        self.segmentsDigest = segmentsDigest
        self.endpointsDigest = endpointsDigest
        self.endpoints = endpoints
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.publicKey = publicKey
        self.signature = signature
    }
}

public struct ChannelMirrorEntry: Codable, Sendable, Equatable {
    public var mirror: String
    public var scope: String
    public var endpoint: String
    public var segmentsDigest: String
    public var lastSeen: String
    /// `lan` / `relay` / `direct` — how the endpoint is reached.
    public var transport: String? = nil

    public init(mirror: String, scope: String, endpoint: String,
                segmentsDigest: String, lastSeen: String, transport: String? = nil) {
        self.mirror = mirror
        self.scope = scope
        self.endpoint = endpoint
        self.segmentsDigest = segmentsDigest
        self.lastSeen = lastSeen
        self.transport = transport
    }
}

/// `popopx.channel.mirror.assist.v1` — mirror entries for one video, scoped to
/// the followers of the same channel only. The bearer access token is the
/// gate; no cross-channel subscriber list is ever included.
public struct ChannelMirrorAssist: Codable, Sendable, Equatable {
    public var schema: String
    public var channel: String
    public var video: String
    public var audience: String
    public var mirrors: [ChannelMirrorEntry]
    public var servedAt: String

    public init(
        schema: String = "popopx.channel.mirror.assist.v1",
        channel: String, video: String, audience: String = "channel-followers",
        mirrors: [ChannelMirrorEntry], servedAt: String
    ) {
        self.schema = schema
        self.channel = channel
        self.video = video
        self.audience = audience
        self.mirrors = mirrors
        self.servedAt = servedAt
    }
}

/// `popopx.channel.coordination.v1` — the signed manifest plus where else its
/// segments live. The inner manifest keeps its own signature.
public struct ChannelCoordination: Codable, Sendable, Equatable {
    public var schema: String
    public var manifest: ChannelManifest
    public var mirrors: [ChannelMirrorEntry]
    public var servedAt: String

    public init(
        schema: String = "popopx.channel.coordination.v1",
        manifest: ChannelManifest, mirrors: [ChannelMirrorEntry], servedAt: String
    ) {
        self.schema = schema
        self.manifest = manifest
        self.mirrors = mirrors
        self.servedAt = servedAt
    }
}

// MARK: - Ledger records (node-local truth)

public struct ChannelWatchedFile: Codable, Sendable, Equatable {
    /// The external file's plain base name — never a path.
    public var name: String
    public var size: Int64
    public var modifiedAtMs: Int64
    public var video: String
    public var importedAt: String

    public init(name: String, size: Int64, modifiedAtMs: Int64,
                video: String, importedAt: String) {
        self.name = name
        self.size = size
        self.modifiedAtMs = modifiedAtMs
        self.video = video
        self.importedAt = importedAt
    }
}

/// Watched external folder bound to one channel through a Security-Scoped
/// Bookmark. Files are read in place (zero-copy: the source is never copied
/// into the node's inbox or deleted) and recorded by name so a rescan never
/// imports the same file twice.
public struct ChannelWatchedFolder: Codable, Sendable, Equatable {
    public var displayName: String
    public var bookmark: String
    public var addedAt: String
    public var lastScanAt: String?
    public var imported: [ChannelWatchedFile]

    public init(
        displayName: String, bookmark: String, addedAt: String,
        lastScanAt: String? = nil, imported: [ChannelWatchedFile] = []
    ) {
        self.displayName = displayName
        self.bookmark = bookmark
        self.addedAt = addedAt
        self.lastScanAt = lastScanAt
        self.imported = imported
    }
}

public struct ChannelRecord: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var description: String
    public var access: String
    public var publicKey: String
    public var fingerprint: String
    public var payout: ChannelPayoutRecord?
    public var receiptIssuers: [String]
    /// The creator's switch for fan compute tipping (`popopx.tips.compute.v1`).
    /// Optional so ledgers written before the switch existed keep decoding;
    /// `nil` means off.
    public var computeTipping: Bool?
    /// Explicit opt-in for cross-network public direct mirror endpoints.
    /// `nil`/false keeps relay-first masking: public direct endpoints are
    /// never advertised. Optional for older ledgers.
    public var allowPublicDirect: Bool?
    /// External watched-folder binding for zero-copy ingest. Optional so older
    /// ledgers keep decoding.
    public var watchedFolder: ChannelWatchedFolder?
    public var createdAt: String
    public var updatedAt: String

    public init(
        id: String, title: String, description: String = "", access: String,
        publicKey: String, fingerprint: String, payout: ChannelPayoutRecord? = nil,
        receiptIssuers: [String] = [], computeTipping: Bool? = nil,
        allowPublicDirect: Bool? = nil, watchedFolder: ChannelWatchedFolder? = nil,
        createdAt: String, updatedAt: String
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.access = access
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        self.payout = payout
        self.receiptIssuers = receiptIssuers
        self.computeTipping = computeTipping
        self.allowPublicDirect = allowPublicDirect
        self.watchedFolder = watchedFolder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct ChannelVideoRecord: Codable, Sendable, Equatable {
    public var id: String
    public var channel: String
    public var title: String
    public var access: String
    public var durationMs: Int
    public var createdAt: String
    public var manifestSha256: String
    public var merkleRoot: String
    public var contentKeyId: String
    public var coverSha256: String
    public var segmentCount: Int
    public var totalBytes: Int
    /// The inbox file name only — never a path.
    public var sourceName: String

    public init(
        id: String, channel: String, title: String, access: String, durationMs: Int,
        createdAt: String, manifestSha256: String, merkleRoot: String,
        contentKeyId: String, coverSha256: String, segmentCount: Int,
        totalBytes: Int, sourceName: String
    ) {
        self.id = id
        self.channel = channel
        self.title = title
        self.access = access
        self.durationMs = durationMs
        self.createdAt = createdAt
        self.manifestSha256 = manifestSha256
        self.merkleRoot = merkleRoot
        self.contentKeyId = contentKeyId
        self.coverSha256 = coverSha256
        self.segmentCount = segmentCount
        self.totalBytes = totalBytes
        self.sourceName = sourceName
    }
}

public struct ChannelSubscriberRecord: Codable, Sendable, Equatable {
    public var channel: String
    public var publicKey: String
    public var sealingKey: String
    public var fingerprint: String
    public var displayName: String
    public var status: String
    public var paidUntil: String?
    public var joinedAt: String
    public var lastSeenAt: String?

    public init(
        channel: String, publicKey: String, sealingKey: String, fingerprint: String,
        displayName: String, status: String, paidUntil: String? = nil,
        joinedAt: String, lastSeenAt: String? = nil
    ) {
        self.channel = channel
        self.publicKey = publicKey
        self.sealingKey = sealingKey
        self.fingerprint = fingerprint
        self.displayName = displayName
        self.status = status
        self.paidUntil = paidUntil
        self.joinedAt = joinedAt
        self.lastSeenAt = lastSeenAt
    }

    /// Paid membership only. A free subscriber has no `paidUntil` and is not a
    /// member — the paid gate must never read "no expiry" as "never expires".
    public func isMember(at now: Date) -> Bool {
        guard status == "active", let paidUntil, let until = Date.ppxFromISO8601(paidUntil) else {
            return false
        }
        return until > now
    }
}

// MARK: - BTCPay v2 SKU catalogue

/// The channel SKUs the BTCPay checkout sells. Prices are quoted by the
/// checkout page (`popopx-chat-BTCPay` `bot/src/commerce/sku.ts`); the node
/// never prices anything and never touches the money. `days` is what one unit
/// grants — a receipt's expiry already folds quantity in, so verification
/// never recomputes a term.
public enum ChannelSubscriptionPlan: String, Codable, Sendable, CaseIterable {
    case monthly = "com.popopx.channel.sub.monthly"
    case quarterly = "com.popopx.channel.sub.quarterly"
    case annual = "com.popopx.channel.sub.annual"

    public var days: Int {
        switch self {
        case .monthly: return 30
        case .quarterly: return 90
        case .annual: return 365
        }
    }

    public var priceUSD: String {
        switch self {
        case .monthly: return "9.99"
        case .quarterly: return "24.99"
        case .annual: return "79.99"
        }
    }
}

/// What one v2 receipt can be: a channel subscription or a tip. The v1
/// `channel:` / `video:` / `tip:` SKUs are retired and refused.
public enum ChannelReceiptSKU: Sendable, Equatable {
    case subscription(ChannelSubscriptionPlan)
    case tip

    public static let tipRawValue = "com.popopx.channel.tip"

    public init?(rawValue: String) {
        if let plan = ChannelSubscriptionPlan(rawValue: rawValue) {
            self = .subscription(plan)
        } else if rawValue == Self.tipRawValue {
            self = .tip
        } else {
            return nil
        }
    }

    public var rawValue: String {
        switch self {
        case let .subscription(plan): return plan.rawValue
        case .tip: return Self.tipRawValue
        }
    }
}

public struct ChannelReceiptRecord: Codable, Sendable, Equatable {
    public var channel: String
    public var nonce: String
    public var txId: String
    public var sku: String
    public var quantity: Int
    /// The tip's target video, when the receipt named one. Optional so a
    /// ledger written before this field existed still decodes.
    public var video: String?
    /// The signed membership expiry (`0` for a tip). Audit only: the
    /// subscriber record already holds the effective `paidUntil`.
    public var expiresAtMs: Int64?
    public var subjectFingerprint: String
    public var at: String

    public init(channel: String, nonce: String, txId: String, sku: String,
                quantity: Int, video: String? = nil, expiresAtMs: Int64? = nil,
                subjectFingerprint: String, at: String) {
        self.channel = channel
        self.nonce = nonce
        self.txId = txId
        self.sku = sku
        self.quantity = quantity
        self.video = video
        self.expiresAtMs = expiresAtMs
        self.subjectFingerprint = subjectFingerprint
        self.at = at
    }
}

public struct ChannelEarningsRow: Codable, Sendable, Equatable {
    public var channel: String
    public var kind: String
    public var sku: String
    public var sats: Int
    public var quantity: Int
    public var txFingerprint: String
    public var subjectFingerprint: String
    public var at: String
    public var note: String

    public init(channel: String, kind: String, sku: String, sats: Int, quantity: Int,
                txFingerprint: String, subjectFingerprint: String, at: String, note: String = "") {
        self.channel = channel
        self.kind = kind
        self.sku = sku
        self.sats = sats
        self.quantity = quantity
        self.txFingerprint = txFingerprint
        self.subjectFingerprint = subjectFingerprint
        self.at = at
        self.note = note
    }
}

public struct ChannelMirrorRecord: Codable, Sendable, Equatable {
    public var node: String
    public var publicKey: String
    public var displayName: String
    public var addedAt: String

    public init(node: String, publicKey: String, displayName: String, addedAt: String) {
        self.node = node
        self.publicKey = publicKey
        self.displayName = displayName
        self.addedAt = addedAt
    }
}

public struct ChannelAuditRow: Codable, Sendable, Equatable {
    public var at: String
    public var channel: String
    public var action: String
    public var outcome: String
    public var subjectFingerprint: String

    public init(at: String, channel: String, action: String,
                outcome: String, subjectFingerprint: String = "") {
        self.at = at
        self.channel = channel
        self.action = action
        self.outcome = outcome
        self.subjectFingerprint = subjectFingerprint
    }
}

/// The one document the channel store persists.
public struct ChannelLedgerState: Codable, Sendable, Equatable {
    public var channels: [ChannelRecord]
    public var videos: [ChannelVideoRecord]
    public var subscribers: [ChannelSubscriberRecord]
    public var receipts: [ChannelReceiptRecord]
    public var earnings: [ChannelEarningsRow]
    public var tasks: [ChannelComputeTask]
    public var mirrors: [ChannelMirrorRecord]
    public var announcements: [ChannelMirrorAnnouncement]
    public var badges: [ChannelBadge]
    public var audit: [ChannelAuditRow]
    /// One Greenfield binding per channel (watch-only; the API key itself lives
    /// in the Keychain under the reference the binding names).
    public var btcpayBindings: [ChannelBTCPayBinding]
    /// The bounded invoice mirror the poller maintains.
    public var btcpayInvoices: [ChannelBTCPayInvoiceRow]

    public init(
        channels: [ChannelRecord] = [], videos: [ChannelVideoRecord] = [],
        subscribers: [ChannelSubscriberRecord] = [], receipts: [ChannelReceiptRecord] = [],
        earnings: [ChannelEarningsRow] = [], tasks: [ChannelComputeTask] = [],
        mirrors: [ChannelMirrorRecord] = [], announcements: [ChannelMirrorAnnouncement] = [],
        badges: [ChannelBadge] = [], audit: [ChannelAuditRow] = [],
        btcpayBindings: [ChannelBTCPayBinding] = [],
        btcpayInvoices: [ChannelBTCPayInvoiceRow] = []
    ) {
        self.channels = channels
        self.videos = videos
        self.subscribers = subscribers
        self.receipts = receipts
        self.earnings = earnings
        self.tasks = tasks
        self.mirrors = mirrors
        self.announcements = announcements
        self.badges = badges
        self.audit = audit
        self.btcpayBindings = btcpayBindings
        self.btcpayInvoices = btcpayInvoices
    }

    /// Ledgers written before the BTCPay binding existed must keep decoding:
    /// the two new arrays are read with `decodeIfPresent` while every original
    /// field keeps its strict requirement. Encoding stays synthesized.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        channels = try container.decode([ChannelRecord].self, forKey: .channels)
        videos = try container.decode([ChannelVideoRecord].self, forKey: .videos)
        subscribers = try container.decode([ChannelSubscriberRecord].self, forKey: .subscribers)
        receipts = try container.decode([ChannelReceiptRecord].self, forKey: .receipts)
        earnings = try container.decode([ChannelEarningsRow].self, forKey: .earnings)
        tasks = try container.decode([ChannelComputeTask].self, forKey: .tasks)
        mirrors = try container.decode([ChannelMirrorRecord].self, forKey: .mirrors)
        announcements = try container.decode([ChannelMirrorAnnouncement].self, forKey: .announcements)
        badges = try container.decode([ChannelBadge].self, forKey: .badges)
        audit = try container.decode([ChannelAuditRow].self, forKey: .audit)
        btcpayBindings = try container.decodeIfPresent(
            [ChannelBTCPayBinding].self, forKey: .btcpayBindings) ?? []
        btcpayInvoices = try container.decodeIfPresent(
            [ChannelBTCPayInvoiceRow].self, forKey: .btcpayInvoices) ?? []
    }
}

// MARK: - Console cards

public struct ChannelChannelCard: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var description: String
    public var access: String
    public var publicKey: String
    public var fingerprint: String
    public var payoutKind: String?
    public var payoutAddress: String?
    public var receiptIssuerCount: Int
    public var videoCount: Int
    public var subscriberCount: Int
    public var openTaskCount: Int
    public var computeTipping: Bool = false
    public var allowPublicDirect: Bool = false
    public var watchedFolderName: String?
    public var createdAt: String
}

public struct ChannelVideoCard: Codable, Sendable, Equatable {
    public var id: String
    public var channel: String
    public var title: String
    public var access: String
    public var durationMs: Int
    public var createdAt: String
    public var segmentCount: Int
    public var totalBytes: Int
    public var merkleRoot: String
    public var manifestSha256: String
    public var coverSha256: String
    public var sourceName: String
}

public struct ChannelSubscriberCard: Codable, Sendable, Equatable {
    public var channel: String
    public var fingerprint: String
    /// The follower's Ed25519 public key exactly as it followed. Public by
    /// definition, and the owner panel needs it to approve or revoke by key.
    public var publicKey: String
    public var displayName: String
    public var status: String
    public var paidUntil: String?
    public var joinedAt: String
    public var lastSeenAt: String?
}

public struct ChannelEarningsCard: Codable, Sendable, Equatable {
    public var channel: String
    public var kind: String
    public var sku: String
    public var sats: Int
    public var quantity: Int
    public var txFingerprint: String
    public var subjectFingerprint: String
    public var at: String
    public var note: String
}

public struct ChannelTaskCard: Codable, Sendable, Equatable {
    public var task: String
    public var channel: String
    public var kind: String
    public var video: String
    public var status: String
    public var reward: String
    public var rewardDays: Int
    public var deadline: String
    public var workerFingerprint: String?
    public var outputSha256: String?
    public var issuedAt: String
    public var rejection: String?
}

public struct ChannelMirrorCard: Codable, Sendable, Equatable {
    public var node: String
    public var displayName: String
    public var fingerprint: String
    public var addedAt: String
    public var announcements: Int
    public var lastSeenAt: String?
}

public struct ChannelSnapshotTotals: Codable, Sendable, Equatable {
    public var channels: Int
    public var videos: Int
    public var bytes: Int
    public var subscribers: Int
    public var openTasks: Int
    public var sats: Int
    public var tips: Int

    public init(channels: Int, videos: Int, bytes: Int, subscribers: Int,
                openTasks: Int, sats: Int, tips: Int) {
        self.channels = channels
        self.videos = videos
        self.bytes = bytes
        self.subscribers = subscribers
        self.openTasks = openTasks
        self.sats = sats
        self.tips = tips
    }
}

public struct ChannelOwnerSnapshot: Codable, Sendable, Equatable {
    public var available: Bool
    public var warning: String?
    public var channels: [ChannelChannelCard]
    public var videos: [ChannelVideoCard]
    public var subscribers: [ChannelSubscriberCard]
    public var earnings: [ChannelEarningsCard]
    public var tasks: [ChannelTaskCard]
    public var mirrors: [ChannelMirrorCard]
    public var btcpay: [ChannelBTCPayCard]
    public var eligibility: ChannelComputeEligibility
    public var totals: ChannelSnapshotTotals

    public init(
        available: Bool = false, warning: String? = nil,
        channels: [ChannelChannelCard] = [], videos: [ChannelVideoCard] = [],
        subscribers: [ChannelSubscriberCard] = [], earnings: [ChannelEarningsCard] = [],
        tasks: [ChannelTaskCard] = [], mirrors: [ChannelMirrorCard] = [],
        btcpay: [ChannelBTCPayCard] = [],
        eligibility: ChannelComputeEligibility = ChannelComputeEligibility(),
        totals: ChannelSnapshotTotals = ChannelSnapshotTotals(
            channels: 0, videos: 0, bytes: 0, subscribers: 0, openTasks: 0, sats: 0, tips: 0)
    ) {
        self.available = available
        self.warning = warning
        self.channels = channels
        self.videos = videos
        self.subscribers = subscribers
        self.earnings = earnings
        self.tasks = tasks
        self.mirrors = mirrors
        self.btcpay = btcpay
        self.eligibility = eligibility
        self.totals = totals
    }
}

// MARK: - Control surface

/// One owner verb. The route decodes this document; every mutating effect is
/// validate-then-write inside `ChannelService`.
public struct ChannelControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var channel: String?
    public var title: String?
    public var detail: String?
    public var access: String?
    public var kind: String?
    public var address: String?
    public var label: String?
    public var issuer: String?
    public var video: String?
    public var name: String?
    public var task: String?
    public var worker: String?
    public var segment: String?
    public var deadline: String?
    public var reward: String?
    public var rewardDays: Int?
    public var width: Int?
    public var height: Int?
    public var bandwidth: Int?
    public var link: String?
    public var displayName: String?
    public var signingKey: String?
    public var sealingKey: String?
    public var nonce: String?
    public var issuedAt: String?
    public var signature: String?
    public var publicKey: String?
    public var endpoints: [String]?
    public var segmentsDigest: String?
    public var expiresAt: String?
    public var enabled: Bool?
    /// Watched-folder path supplied by the owner (set_watched_folder).
    public var path: String?
    /// Chunked external ingest: upload id, byte offset, total size, base64 data.
    public var uploadId: String?
    public var uploadOffset: Int?
    public var uploadTotal: Int?
    public var uploadData: String?
    /// Cover frame position in seconds (nil = automatic).
    public var coverAt: Double?

    public init(verb: String) {
        self.verb = verb
    }
}

public struct ChannelControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var channel: String?
    public var video: String?
    public var link: String?
    public var token: String?
    public var status: String?
    public var subject: String?
    public var manifestDigest: String?
    public var merkleRoot: String?
    public var verified: Bool?
    public var issued: Int?

    public init(
        ok: Bool, verb: String, detail: String, channel: String? = nil,
        video: String? = nil, link: String? = nil, token: String? = nil,
        status: String? = nil, subject: String? = nil, manifestDigest: String? = nil,
        merkleRoot: String? = nil, verified: Bool? = nil, issued: Int? = nil
    ) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.channel = channel
        self.video = video
        self.link = link
        self.token = token
        self.status = status
        self.subject = subject
        self.manifestDigest = manifestDigest
        self.merkleRoot = merkleRoot
        self.verified = verified
        self.issued = issued
    }
}

public struct ChannelReceiptOutcome: Codable, Sendable, Equatable {
    public var ok: Bool
    public var channel: String
    public var kind: String
    public var sats: Int
    public var memberUntil: String?
    public var badge: ChannelBadge?
    public var envelopes: [ChannelKeyEnvelope]
    public var detail: String

    public init(ok: Bool, channel: String, kind: String, sats: Int = 0,
                memberUntil: String? = nil, badge: ChannelBadge? = nil,
                envelopes: [ChannelKeyEnvelope] = [], detail: String) {
        self.ok = ok
        self.channel = channel
        self.kind = kind
        self.sats = sats
        self.memberUntil = memberUntil
        self.badge = badge
        self.envelopes = envelopes
        self.detail = detail
    }
}

public struct ChannelProofOutcome: Codable, Sendable, Equatable {
    public var ok: Bool
    public var task: String
    public var status: String
    public var badge: ChannelBadge?
    public var rewardDays: Int
    public var detail: String

    public init(ok: Bool, task: String, status: String, badge: ChannelBadge? = nil,
                rewardDays: Int = 0, detail: String) {
        self.ok = ok
        self.task = task
        self.status = status
        self.badge = badge
        self.rewardDays = rewardDays
        self.detail = detail
    }
}

public struct ChannelSegmentAsset: Sendable, Equatable {
    public var data: Data
    public var contentType: String
    public var totalBytes: Int
    /// Inclusive bounds when the reply is a 206; `nil` for a full 200 body.
    public var rangeLower: Int?
    public var rangeUpper: Int?

    public init(data: Data, contentType: String = "video/mp4", totalBytes: Int? = nil,
                rangeLower: Int? = nil, rangeUpper: Int? = nil) {
        self.data = data
        self.contentType = contentType
        self.totalBytes = totalBytes ?? data.count
        self.rangeLower = rangeLower
        self.rangeUpper = rangeUpper
    }

    public var isPartial: Bool { rangeLower != nil && rangeUpper != nil }
}

/// Where a publication's light frame goes. The app wires this to the POPOPX
/// bridge; tests wire a recorder. A sink failure never fails the publish — the
/// video is already signed and local.
public protocol ChannelUpdateSink: Sendable {
    func deliverChannelUpdate(_ frame: ChannelUpdateFrame, channel: ChannelRecord) async
    func deliverChannelKeyGrant(_ grant: ChannelKeyGrant) async
}

public extension ChannelUpdateSink {
    /// Sinks that only carry publications ignore key grants.
    func deliverChannelKeyGrant(_ grant: ChannelKeyGrant) async {}
}

// MARK: - Small shared helpers

enum ChannelAccess: String {
    case free
    case members

    static func normalised(_ raw: String?) -> ChannelAccess {
        ChannelAccess(rawValue: (raw ?? "free").lowercased()) ?? .free
    }
}

/// Inclusive ciphertext byte range from one `Range` header.
public struct ChannelByteRange: Sendable, Equatable {
    public var lower: Int
    public var upper: Int?

    public init(lower: Int, upper: Int?) {
        self.lower = lower
        self.upper = upper
    }

    /// Parses `bytes=start-`, `bytes=start-end` and `bytes=-suffix`.
    public init?(header: String, totalBytes: Int) {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes="), totalBytes > 0 else { return nil }
        let spec = trimmed.dropFirst("bytes=".count)
        guard !spec.contains(",") else { return nil }
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
            let length = min(suffix, totalBytes)
            self.init(lower: totalBytes - length, upper: totalBytes - 1)
            return
        }
        guard let start = Int(parts[0]), start >= 0, start < totalBytes else { return nil }
        if parts[1].isEmpty {
            self.init(lower: start, upper: nil)
        } else {
            guard let end = Int(parts[1]), end >= start else { return nil }
            self.init(lower: start, upper: min(end, totalBytes - 1))
        }
    }

    public func clampedSlice(of data: Data) -> (data: Data, lower: Int, upper: Int) {
        let high = min(upper ?? (data.count - 1), data.count - 1)
        let low = min(max(lower, 0), high)
        return (data.subdata(in: low..<(high + 1)), low, high)
    }
}
