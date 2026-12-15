# POPOPX Channels — Decentralised Private Video Channels (Node Hosting + P2P Swarm)

Status: implemented on the feature branch `feat/channels-p2p-swarm`, phases 1–3 plus the
two creator-incentive extensions (self-custody tipping and compute tipping).
Owner surface: the Mac Node console panel `我的频道 / My Channel`.
Wire format in this release: canonical JSON + raw binary segments. `docs/channels.proto`
carries the field-numbered Protobuf image of the same messages so a future binary
transport cannot fork the semantics.

Hard rules this module keeps:

- No cloud upload. Every byte — source media, segments, manifests, keys — stays on disk.
- No local key or filesystem path ever leaves the node through an API answer, a log line,
  a push frame or an event payload. Answers carry key *fingerprints*, never key material.
- Creator signing keys are Ed25519 seeds in `0600` files under the vault tree, opened with
  `O_NOFOLLOW`; the private half never enters a manifest, a frame or a receipt.
- The existing console, engines and local-AI surfaces are untouched: the module adds
  routes, a facade protocol extension with honest defaults, and one panel.

---

## 1. Topology and trust model

```
+--------------------+        popopx://channel link / QR        +------------------+
|  Creator Mac Node  |  -------------------------------------->  | Follower client  |
|  (origin, signer)  |  <---- follow request (Ed25519 sig) ----  | (paired device)  |
|                    |                                           +------------------+
|  publish pipeline  |        metadata frame (popopx channel)              |
|  HLS fMP4 segments |  -------------------------------------->  follower inbox    |
|  signed manifests  |                                                    |
|  receipt verifier  |  <---- BTCPay receipt / tip receipt ----------------+
|  earnings ledger   |  <---- Proof-of-Compute (SHA-256) ------------------+
|  mirror registry   |  <---- mirror announcement (Ed25519) ---------------+
+--------------------+
        ^                                                           ^
        |  manifest coordination (mirror list, LAN -> relay -> opt-in direct)
        +---------------------------+-------------------------------+
                                    |
                      +------------------------------+
                      | Mirror nodes (authorised)    |
                      | cache ciphertext segments,   |
                      | verify creator Merkle tree   |
                      +------------------------------+
```

Trust roots:

1. **Channel key** — a per-channel Ed25519 keypair. Its public key is the channel's
   identity. The payout configuration, every manifest, every metadata frame, every task
   and every badge are signed with it. A follower that has the channel public key from
   the subscription link can verify the entire chain without asking the node.
2. **Subscriber key** — an Ed25519 key supplied by the follower at follow time; its
   signature binds the follow request to the link nonce.
3. **Sealing key** — an X25519 key supplied by the follower. Content keys travel only as
   ChaCha20-Poly1305 envelopes sealed to this key (X25519 ECDH → HKDF-SHA256 → AEAD).
   The node holds no decryption duty; possession of the envelope and the private sealing
   key is what opens content.
4. **Receipt issuer key** — the BTCPay-side ECDSA P-256 key whose x9.63 public key the
   creator pinned in the channel. Unpinned means every paid action is refused — the
   verifier never guesses. The exact canonical bytes, DER signature encoding and
   `popopx://btcpay?kind=receipt&v=2…` channel-receipt token are the ones locked with
   `popopx-chat-BTCPay` PR #4 (`bot/src/commerce/receipt.ts`,
   `canonicalChannelReceiptBytes`).
5. **Mirror key** — an Ed25519 mesh identity of a node the creator explicitly trusts.
   Mirror announcements are verified against that key and expire.

Funds never touch the node. Payout addresses are self-custody values signed into the
manifest; the node cannot move money, only display and verify.

## 2. On-disk layout (logical; the physical prefix is never served)

```
<node-root>/
  channels/
    index.json                          schema 1 ledger: channels, subscribers,
                                        receipts, earnings, tasks, mirrors
    <channel-id>/
      channel.json                      public profile + signed payout record
      inbox/                            owner drop folder (watched)
      videos/<video-id>/
        manifest.json                   signed manifest (canonical JSON)
        master.m3u8                     adaptive ladder
        <rendition>/init.mp4            fMP4 init segment
        <rendition>/media.m3u8          media playlist per rendition
        <rendition>/seg_00000.m4s …     ChaCha20-Poly1305 ciphertext + hashes
        cover.jpg                       <= 64 KiB cover (public poster)
  vault/channels/
    <channel-id>.signing.key            Ed25519 seed, 0600, O_NOFOLLOW
    access.key                          HMAC-SHA256 key for subscriber tokens, 0600
    content/<channel-id>--<video-id>.key per-video ChaCha20-Poly1305 content key, 0600
```

`index.json` is written through the shared hardened JSON ledger (0700 directory,
`O_EXLOCK` writer lock, temp+fsync+rename, newer-schema documents turn read-only).
Segment bytes are never rewritten in place: a publish materialises under
`videos/.partial-<id>/` and is renamed into place only after the signed manifest exists.

## 3. Phase 1 — publish, sign, distribute

### 3.1 Publish pipeline

1. Owner imports (or drops into `inbox/`) a video file.
2. `ChannelTranscoder` (AVFoundation; no external binary) probes duration and size,
   picks the dual-tier mobile golden ladder capped by the source height
   (standard data-saver: 720p class, long edge ≤1280 px, ≤1.8 Mbps, 30 fps;
   HD adaptive: 1080p class, long edge ≤1920 px, ≤4.5 Mbps, 30/60 fps), and writes
   fragmented MP4 via `AVAssetWriter` with `outputFileTypeProfile = .mpeg4AppleHLS`
   and its `AVAssetWriterDelegate` segment callbacks — the same byte layout an HLS
   fMP4 packager produces: one `init.mp4` plus media segments that start on sync
   samples. The video track is H.264 High Profile @ Level 4.1 (`avc1.640029`),
   8-bit yuv420p, with a VideoToolbox hardware-encoder preference, BT.709 SDR
   colour tags (HDR HLG/PQ/wide-gamut sources are tone-mapped in composition),
   fixed 2-second GOP (keyframe every 60 frames at 30 fps, 120 at 60 fps, no
   reordering, no dynamic GOP lengthening), and faststart packaging. Audio is
   AAC-LC (`mp4a.40.2`), 48 kHz stereo 128 kbps — no AC-3/DTS/PCM.
3. A compressed cover JPEG is grabbed with `AVAssetImageGenerator` (10 % into the
   timeline by default, or an explicit second; long edge ≤720 px, stepped JPEG
   quality until ≤80 KB).
4. The publisher generates a fresh 32-byte ChaCha20-Poly1305 **content key**, encrypts
   every segment as `nonce || ciphertext || tag` (`ChaChaPoly.SealedBox.combined`), and
   computes `SHA-256` over the stored ciphertext.
5. A binary Merkle tree is built over the ordered segment hashes (init segment first,
   then every media segment of every rendition in manifest order). Odd nodes are
   promoted unchanged; the root is the tree's single top hash.
6. The manifest is signed by the channel Ed25519 key over an explicit `field=value`
   signing body — never over re-encoded JSON — and written next to the media.
7. The index is updated atomically; a `popopx.channel.update.v1` frame is offered to the
   push sink for every active subscriber.

Failure leaves no half-published video: the partial directory is removed and the index
is not touched.

### 3.2 Manifest (JSON; `popopx.channel.manifest.v1`)

```json
{
  "schema": "popopx.channel.manifest.v1",
  "channel": "demo-channel",
  "video": "v-1a2b3c4d",
  "title": "Episode 1",
  "createdAt": "2026-12-14T10:00:00.000Z",
  "durationMs": 12500,
  "access": "free",
  "contentKeyId": "ck:sha256-prefix-32",
  "publisherKey": "<base64url Ed25519 public key>",
  "cover": { "name": "cover.jpg", "sha256": "…", "bytes": 20111 },
  "renditions": [
    {
      "id": "r720",
      "width": 1280, "height": 720, "bandwidth": 2800000,
      "codecs": "avc1.64001f,mp4a.40.2",
      "playlist": "r720/media.m3u8", "playlistSha256": "…",
      "init": { "name": "r720/init.mp4", "sha256": "…", "bytes": 701 },
      "segments": [
        { "name": "r720/seg_00000.m4s", "sha256": "…", "bytes": 183000, "durationMs": 4000 }
      ]
    }
  ],
  "merkleRoot": "…",
  "payout": { "kind": "bitcoin", "address": "bc1…", "label": "tips", "updatedAt": "…",
              "signature": "<base64url Ed25519 over the payout body>" },
  "signature": "<base64url Ed25519 over the manifest signing body>"
}
```

Manifest signing body (`MeshCrypto.signingBody` lines, escaped; field order is wire
format):

```
ppx-channel-manifest-v1
channel=<channel-id>
video=<video-id>
title=<title>
createdAt=<iso8601>
durationMs=<int>
access=free|members
contentKeyId=<CKID>
merkleRoot=<hex>
renditions=<r720:1280x720:2800000:playlistSha256:initSha256:segCount;…>
coverSha256=<hex>
payoutDigest=<sha256 of the payout signing body + signature>
publisherKey=<base64url>
```

### 3.3 Subscription link and QR

`POST /api/channels/control {"verb":"link","channel":"demo-channel"}` returns:

```
popopx://channel?v=1&p=<base64url JSON body>.<base64url signature>
```

- Body: `{channel, node, publicKey, nonce, expiresAt, access}` — public metadata as
  base64url JSON, not encrypted: the link carries nothing secret. The security property
  is the Ed25519 signature over `ppx-channel-link-v1`, which makes every field
  tamper-evident; a follower that alters `access` or `publicKey` breaks the signature.
- `GET /api/channels/link.png?channel=…` renders the same string as a QR.

Follow request (`POST /api/channels/control {"verb":"subscribe", …}` or the
`popopx.channel.follow.v1` frame):

```json
{
  "schema": "popopx.channel.follow.v1",
  "link": "popopx://channel?v=1&p=…",
  "displayName": "Ada",
  "signingKey": "<base64url Ed25519>",
  "sealingKey": "<base64url X25519>",
  "nonce": "<random>",
  "issuedAt": "2026-12-14T10:00:00.000Z",
  "signature": "<Ed25519 over ppx-channel-follow-v1 body>"
}
```

A free channel admits immediately (`status":"active"`). A paid channel records
`pending` and returns no content key. The answer `popopx.channel.access.v1` carries the
subscription token and, when admitted, one sealed content-key envelope per published
video:

```json
{
  "schema": "popopx.channel.access.v1",
  "channel": "demo-channel",
  "subscriber": "ed25519:<fingerprint>",
  "status": "active",
  "token": "ppxca1.<base64url body>.<hex hmac>",
  "expiresAt": "2026-12-15T10:00:00.000Z",
  "envelopes": [
    { "video": "v-1a2b3c4d", "contentKeyId": "ck:…", "epk": "…", "n": "…", "ct": "…" }
  ]
}
```

Envelope: ephemeral X25519 → `HKDF-SHA256(shared, salt=channel id, info="ppx-channel-keyenv-v1")`
→ `ChaChaPoly.seal(contentKey, authenticating: "ppx-channel-keyenv-v1|channel|video|subscriberKey")`.
`epk` is the ephemeral x9.63-style raw X25519 public key (32 bytes), `ct` is the combined
`nonce‖ciphertext‖tag` box.

### 3.4 Metadata push frame (`popopx.channel.update.v1`)

Deliberately small: title, duration, cover hash and an inline thumbnail no larger than
64 KiB, the manifest digest and the manifest URL path — never media bytes.

```json
{
  "schema": "popopx.channel.update.v1",
  "channel": "demo-channel",
  "video": "v-1a2b3c4d",
  "title": "Episode 1",
  "durationMs": 12500,
  "access": "free",
  "coverSha256": "…",
  "coverBase64": "<optional, ≤ 65536 bytes>",
  "manifestSha256": "…",
  "publishedAt": "…",
  "publisherKey": "…",
  "signature": "<Ed25519 over ppx-channel-update-v1 body>"
}
```

The sink is a protocol (`ChannelUpdateSink`); the app wires it to the existing POPOPX
bridge (`deliver`), tests wire a recorder. Frames are signed so a relay that tampers
with the title or the cover hash is detected by the follower before it trusts the card.

### 3.5 Playback endpoints (encrypted, Range-capable)

| Route | Auth | Answer |
| --- | --- | --- |
| `GET /api/channels/manifest?channel=&video=&st=` | subscriber token or console bearer | `popopx.channel.coordination.v1`: manifest + mirror list + playlist hints |
| `GET /api/channels/segment?channel=&video=&name=&st=` | same | ciphertext bytes; `Range` honoured (`206`/`416`), `Accept-Ranges: bytes` |
| `GET /api/channels/cover?channel=&video=&st=` | same | `image/jpeg` |
| `GET /api/channels/feed?channel=&st=` | subscriber token | published frames, newest first |

Segments are ciphertext on the wire, always. `Range` applies to the ciphertext file
(players fetch whole segments; the Range support is for resumable mirror transfers and
tests). Name resolution is allow-listed to the names inside the signed manifest; any
`..`, absolute path or symlink component is refused.

## 4. Phase 2 — paid membership, receipts, self-custody tips

### 4.1 Access policy

- Channel `access`: `free` | `members`; each video may override (`free` | `members`).
- Membership lives on the subscriber record: `paidUntil` ISO date taken from the last
  signed receipt expiry.
- A `members` video is served only when the subscriber token resolves to a record whose
  `paidUntil > now` and whose channel id matches.

### 4.2 Receipt verification (BTCPay v2 channel receipts)

The format is locked with `popopx-chat-BTCPay` PR #4 (`bot/src/commerce/receipt.ts`)
so the checkout, the POPOPX clients and this node verify byte-identically.

SKUs (order side): `com.popopx.channel.sub.monthly` (30 days, $9.99),
`com.popopx.channel.sub.quarterly` (90 days, $24.99),
`com.popopx.channel.sub.annual` (365 days, $79.99), and
`com.popopx.channel.tip` (custom `amount_usd`, quantity fixed at 1). Order parameters:
`channel_id` (`[A-Za-z0-9_-]{1,64}`), optional `video_id` (same grammar) and
`amount_usd` (positive decimal string, ≤ 8 decimals). `amount_usd` lives at checkout
only — it is not signed into the receipt, so the node never records an amount as money.

Canonical bytes (UTF-8), v2:

```
popopx|btcpay_channel_receipt|<nonce>|<sku>|<quantity>|<txId>|<issuedAtMs>|<channelId>|<videoId or empty>|<expiresAtMs>
```

- Signature: ECDSA P-256 / SHA-256, DER, unpadded base64url.
- Issuer public key `e`: x9.63 uncompressed P-256 point (`0x04||X||Y`), unpadded
  base64url. This is the BTCPay receipt key — not the Ed25519 channel or agent key.
- Token: `popopx://btcpay?kind=receipt&v=2&n=…&sku=…&q=…&tx=…&t=…&ch=…&vid=…&x=…&e=…&s=…`
  (`vid` omitted when the receipt names no video).
- `x` (`expiresAtMs`): a subscription uses
  `t + days × quantity × 86 400 000`, exactly as the signer computes it; a tip uses 0
  and grants no term.
- JSON form accepted too: `{nonce, sku, quantity, txId, issuedAtMs, channelId, videoId,
  expiresAtMs, publicKey, signature, paymentHash?}`.
- v1 receipts (`btcpay_receipt`, the badge/credit SKUs) are retired for channels and
  refused.

The verifier refuses unless: `e` decodes to a pinned P-256 key, the DER signature
verifies over the canonical bytes, the SKU is one of the four above, the channel and
video ids match `[A-Za-z0-9_-]{1,64}`, a tip carries quantity 1 while a subscription
carries 1–9 and names no video, `txId` matches `^[A-Za-z0-9_-]{1,80}$`, `issuedAtMs`
is within the freshness window (7 days back, 5 minutes forward), `x` is a safe integer
≥ 0 that is either 0 or after `t` (subscriptions need `x > 0`), the nonce and txId
were never redeemed on this node, and the receipt names this channel. Refusals are
typed (`ChannelFailure`) and counted in the console; the receipt text is never echoed.

On success the node:

1. appends an earnings row (`kind`, sku, quantity, tx fingerprint, subscriber
   fingerprint, `sats: 0` — the signed receipt carries no amount, and the node never
   claims one);
2. subscription: sets `paidUntil = max(signed expiry, existing)` — the signed `x` is the
   term and stacking never shortens it; tip: records the tip (with its optional
   published `video_id`) without granting a term;
3. issues a signed badge `popopx.channel.badge.v1` (`member` / `tip`);
4. returns sealed content-key envelopes for the videos the subscriber may now open;
5. emits a console event so the creator panel reflects it immediately.

Lightning tips: the `txId` field carries the 32-byte payment `preimage` as 64 hex
characters; when the receipt includes `paymentHash`, the verifier also checks
`SHA-256(preimage) == paymentHash`. On-chain tips carry the txid.

### 4.3 Self-custody payout configuration (three zero-server modes)

Every mode keeps funds out of the node; the console panel 「我的频道 → 收款设置」 drives all
three and no mode ever asks the creator for a public server.

| Mode | Console value | What the node stores | What it never stores |
| --- | --- | --- | --- |
| `direct_address` (default, recommended) | `bitcoin` / `lightning_address` / `lnurl` | the signed address in `channel.json`, digest in every manifest | nothing secret — an address is public data |
| `btcpay` (watch-only store) | `bind` wizard below | store ID, store name, server origin, wallet kind + SHA-256 fingerprint, Keychain reference | the API key stays in the Keychain; the xpub/zpub itself is never written |
| compute tipping | `set_compute_tipping` toggle | one boolean on the channel | – (rewards are badges + viewing time, no funds) |

Direct-address kinds and validation (`ChannelPayout.validate`):

- `bitcoin` — bech32/bech32m address (`bc1…`, `tb1…`, `bcrt1…`), checksum verified,
  length ≤ 90.
- `lightning_address` — LUD-16 `user@domain`, lowercase local part, DNS host.
- `lnurl` — `lnurl1…` bech32 string, checksum verified.
- `btcpay` — `https://` URL with host; no userinfo; no `http`.

The creator signs `ppx-channel-payout-v1` with the channel key:

```
ppx-channel-payout-v1
channel=<id>
kind=<kind>
address=<address>
label=<label>
updatedAt=<iso8601>
```

The signature and value are stored in `channel.json` and embedded in **every** manifest
(`payout` + `payoutDigest` inside the manifest signing body), so a mirror or relay that
swaps the address breaks the manifest signature. The node itself never pays anything —
the address is display-and-verify data.

A value shaped like a secret (extended **private** key `xprv/zprv/yprv/tprv/vprv/uprv…`,
WIF, mnemonic phrase, 64-hex string, or text containing "private key"/"mnemonic"/"seed
phrase") is refused at the payout form, at the BTCPay form and at the service boundary —
before any network request — because a creator who pastes a private key into a payout
field must be stopped, not helped. The BTCPay store binding, invoice settlement and the
tips.v1/keygrant frames are specified in §10.

## 5. Compute tipping (Proof-of-Compute)

### 5.1 Tasks

A creator publishes a signed `popopx.channel.task.v1`:

```json
{
  "schema": "popopx.channel.task.v1",
  "task": "c-7f3a2b10",
  "channel": "demo-channel",
  "kind": "relay_segment",
  "video": "v-1a2b3c4d",
  "segment": "r720/seg_00003.m4s",
  "spec": { "sha256": "…", "bytes": 183000 },
  "reward": "badge",
  "rewardDays": 0,
  "deadline": "2026-12-21T10:00:00.000Z",
  "issuedAt": "…",
  "coordinatorKey": "…",
  "signature": "…"
}
```

Kinds:

| kind | Worker work | Verification |
| --- | --- | --- |
| `relay_segment` | fetch and cache the named ciphertext segment | `SHA-256(bytes)` must equal the manifest hash; bytes are then hash-checked again before mirror ingest |
| `transcode_rendition` | produce one rendition of a published source with the given spec | submitted fMP4 is decoded with AVFoundation: moov/mdat presence, video track, codec `avc1`, natural size equals spec, duration within ±20 % of target |
| `subtitle` | produce an SRT for the video | SRT grammar: numbered cues, monotonic non-overlapping timings inside duration, non-empty text |

Claim (`{"verb":"claim_task", …}`) binds one worker key. Submit
(`POST /api/channels/proof`) carries the worker signature over:

```
ppx-channel-poc-v1
task=<id>
channel=<id>
worker=<base64url Ed25519>
outputSha256=<hex>
outputBytes=<int>
at=<iso8601>
```

and the output bytes (for `transcode_rendition` ≤ 4 MiB). The coordinator verifies the
signature, the assignment, the deadline, and the kind-specific check, then:

- marks the task `verified`, stores the output hash and size (bytes stay in a bounded
  staging file that is deleted after verification unless it is a relay cache ingest);
- issues a signed `compute_patron` badge, and/or credits `rewardDays` of membership to
  the worker's subscriber record when the worker key matches an active subscriber;
- credits are themselves mirrored into the earnings ledger as a zero-sats row with the
  compute unit count, so the creator panel shows work, not money.

A failed verification marks `rejected` with a typed reason; a task past its deadline is
re-openable by the creator. Every transition lands in the channel ledger with
fingerprints only.

### 5.2 Worker eligibility (client-side policy, same bytes)

The node ships `ChannelComputeEligibility` — the pure predicate a fan client (or a
future worker daemon) uses before it accepts work: `wifiRequired`, `chargingRequired`,
`maxConcurrent`, `quietHours`. `eligible(now:onWiFi:onAC:activeTasks:)` is deterministic
and unit-tested. The node does not run remote work itself; it is the coordinator for its
own channels.

## 6. Phase 3 — P2P swarm (mirror coordination)

- Trusted mirrors are Ed25519 mesh identities the creator pins on this node
  (`trust_mirror` verb, key fingerprint shown, never the key file).
- A mirror announces `popopx.channel.mirror.v1`, signed over
  `ppx-channel-mirror-v1`:
  `mirror`, `channel`, `video`, `segmentsDigest` (SHA-256 of the sorted segment-name
  list), `endpointsDigest`, `issuedAt`, `expiresAt`. Announcements older than `ttl`
  (default 10 minutes) are ignored; an unknown or untrusted key is refused.
- **Relay-first IP masking (default).** Every endpoint is classified by
  `ChannelEndpointPolicy`: same-LAN cabin (`localhost`, `::1`, `.local`, RFC1918,
  link-local, ULA/link-local IPv6), POPOPX encrypted relay (`relay.popopx.im` and
  `*.relay.popopx.im`), public direct (`direct`), or `refused` (non-http(s),
  credentials in URL). `selectEndpoint` ranks LAN 0, relay 1, direct 2, and the
  public direct class is skipped unless the channel owner explicitly enables
  `set_direct_connect`. Coordination lists only allowed endpoints (LAN then relay,
  then opt-in direct), each with a `transport` field (`lan` / `relay` / `direct`).
  Cross-network assistance therefore forwards sealed ciphertext through the relay
  or same-Wi-Fi cabin and never exposes the creator's or fan's real public IP to
  public DHT or unauthenticated nodes.
- `announce_mirror` refuses any endpoint whose host is a public literal IPv4/IPv6
  address (LAN literals are allowed); announcements are Ed25519-signed and expire.
- `GET /api/channels/manifest` answers the signed manifest inside a coordination
  wrapper: allowed `mirrors` are `{mirror, scope, endpoint, transport, segments,
  lastSeen}` sorted LAN first, then relay, then opt-in direct, then by coverage and
  recency.
- **Mirror assist scope.** `popopx.channel.mirror.assist.v1` (`ChannelService.mirrorAssist`)
  requires an active follower subscription token bound to the named channel; a
  token for another channel, an unknown video, an empty/malformed token or a
  revoked follower is refused. The answer carries only trusted mirror entries for
  that one channel/video, never cross-channel subscriber lists or signing keys.
- **Relay cache.** Verified relay proof outputs are stored as sealed ciphertext
  only in `ChannelRelayCache`, keyed by the SHA-256 hex of the stored bytes
  (`<key>.bin`, 0600, directory 0700); plaintext is never stored. Capacity is
  64 MiB with LRU eviction and a 6-hour TTL checked on every mutation, fetch and
  the app's periodic sweep. A digest mismatch, tampered file or malformed key is
  dropped and counted as a miss.
- Mirrors only ever hold ciphertext. The client verifies every fetched segment against
  the signed Merkle tree before decrypting, so a mirror cannot tamper; without a
  content-key envelope it cannot decrypt either (the envelope is sealed to the
  subscriber's X25519 key, not to the mirror).
- `ingestMirrorSegment` on the mirror side verifies the announced hash before caching;
  a mismatch is refused and audited. Serving is the same Range-capable segment route,
  so a mirror is byte-identical to the origin.

## 6.1 Mobile golden encode

- The contract constants live in `ChannelMobileEncode`: `avc1.640029`
  (H.264 High Profile @ Level 4.1), `AVVideoProfileLevelH264High41`, 8-bit
  `420v` pixel buffers, `AVVideoEncoderSpecificationKey` enabling the hardware
  encoder, BT.709 primaries/transfer/matrix, fixed GOP of `2.0 s`
  (`keyFrameIntervalFrames` = 60 @30 fps, 120 @60 fps) with frame reordering off
  and HLS faststart (`shouldOptimizeForNetworkUse`), audio `mp4a.40.2` (AAC-LC)
  stereo 48 kHz 128 kbps.
- Dual adaptive tiers: standard data-saver (long edge ≤1280 px, bitrate ≤1.8 Mbps,
  30 fps) and HD adaptive (long edge ≤1920 px, bitrate ≤4.5 Mbps, 30/60 fps);
  `fitLongEdge` never upscales and always returns even dimensions.
- HDR detection covers HLG, PQ and Rec.2020 primaries; composition renders those
  sources into SDR BT.709 before encoding.
- Covers are JPEG, long edge ≤720 px, ≤80 KB (`ChannelLimits.maximumCoverBytes`),
  fit for both portrait and landscape (generator `maximumSize` square box).

## 6.2 External video ingest and watched folders

- Supported families: `.mp4`, `.mov`, `.m4v`, `.mkv`, `.webm`, `.avi`. Container
  detection is magic-first (`ftyp` brand, EBML `webm`/`matroska`, RIFF `AVI`);
  the extension only breaks ties inside one family.
- Strategy (`ChannelExternalIngest.decide`): standard MP4-family container with
  H.264/HEVC video and (if present) AAC audio → `fast_remux` (video-only sources
  pass packet-for-packet into the same init/segments/playlist layout with no
  re-encode; because AVAssetWriter's HLS profile refuses dual passthrough, an
  audio track routes both tracks through the mobile golden encode); anything
  else → `transcode` through VideoToolbox with the mobile golden encode and
  compressed cover. MKV/WebM/AVI are recognised but refused with an honest
  "needs a demuxer this node does not bundle" error.
- Console panel (`发布新视频`): system file picker (`<input type=file>` opens the
  macOS file chooser) or drag-and-drop; files are uploaded in 2 MiB base64 chunks
  via `ingest_chunk` (`uploadId`, `uploadOffset`, `uploadTotal`, `uploadData`)
  into a `.upload-<id>.part`/`.json` staging pair, re-checked for offset/name/total,
  finalised into an `upload-<id>-<name>` source and published with Ed25519 signing.
- `ChannelSourcePath` validates every external source: local file URL only,
  no `..` traversal, plain filename grammar (no path separators, hidden names,
  controls or colon), allowed extension, leaf must be a real regular file via
  `lstat` (symlinks and directories refused), non-empty, within the 8 GiB ingest
  cap, and — when a root is supplied — canonically contained inside it. Errors
  never include filesystem paths.
- Watched folder (zero-copy): `set_watched_folder` stores a Security-Scoped
  Bookmark (0600 ledger; plain-bookmark fallback where the security scope is not
  available) plus the folder's display name, never its path. `scan_watched_folder`
  resolves the bookmark, validates each video file inside the folder, and publishes
  it with `deleteSource: false` so the file stays on the external disk; imports are
  de-duplicated by name in the channel ledger. The app scans every 15 seconds
  (`ChannelLimits.watchedFolderScanIntervalSeconds`) and sweeps the relay cache.
  `clear_watched_folder` unlinks the binding without touching the source files.

## 7. HTTP surface summary

All routes live behind the existing console gates: loopback authority, bearer or session
+ CSRF, method allow-list. Fan routes additionally require `?st=<subscription token>`.
No route exists outside `/api/`.

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/api/channels` | owner snapshot: channels, videos, subscribers, earnings, tasks, mirrors, worker policy |
| POST | `/api/channels/control` | owner verbs (see below) |
| GET | `/api/channels/feed` | follower feed frames (`st`) |
| GET | `/api/channels/link.png` | subscription QR |
| GET | `/api/channels/manifest` | signed manifest + coordination (`st`) |
| GET | `/api/channels/segment` | ciphertext segment, Range (`st`) |
| GET | `/api/channels/cover` | cover JPEG (`st`) |
| POST | `/api/channels/receipt` | submit BTCPay receipt / tip receipt (`st`) |
| POST | `/api/channels/proof` | submit Proof-of-Compute (`st`) |
| POST | `/api/channels/btcpay` | owner verbs: `bind`, `replace_wallet`, `unbind`, `preview`, `invoices`, `test_invoice` |

`/api/channels/control` verbs (owner only):
`create_channel`, `set_payout`, `set_access`, `set_receipt_issuer`, `link`, `publish`,
`publish_inbox`, `ingest_chunk`, `set_watched_folder`, `scan_watched_folder`,
`clear_watched_folder`, `set_direct_connect`, `announce_mirror`, `set_compute_tipping`,
`subscribe`, `approve_subscriber`, `revoke_subscriber`, `renew_token`,
`trust_mirror`, `publish_task`, `verify_task`, `credit_task` (alias of verify),
`revoke_badge`, `open_folder`.

Errors: malformed input is `400`, a refused credential/security gate is `403`, a missing
service is `503`, a stream that is not in the signed manifest is `404`.

## 8. Security analysis (what is proven by tests)

| Case | Expected | Test |
| --- | --- | --- |
| Manifest edited after signing | signature fails | `ChannelCryptoTests`, `ChannelPublishTests` |
| Payout address swapped by a relay | manifest signature fails | `ChannelPayoutTests` |
| Segment flipped by a mirror | Merkle leaf check fails before decrypt | `ChannelSwarmTests` |
| Receipt signed by an unpinned key | refused, typed | `ChannelReceiptTests` |
| Receipt replayed (nonce/txid) | refused, ledger untouched | `ChannelReceiptTests` |
| Lightning preimage ≠ payment hash | refused | `ChannelReceiptTests` |
| Subscription token edited | HMAC fails; 403 | `ChannelRoutesTests` |
| Range past EOF | 416, no bytes | `ChannelRangeTests` |
| `name=../../vault/...` | 404, no file read | `ChannelRangeTests` |
| Paid video without membership | no content key, 403 on segments | `ChannelPaywallTests` |
| Compute relay proof with wrong hash | rejected | `ChannelComputeTests` |
| Transcode proof with wrong resolution | rejected by decode check | `ChannelComputeTests` |
| Worker on cellular in eligibility policy | not eligible | `ChannelComputeTests` |
| Tipping updates earnings and badge | signed badge verifies, ledger row | `ChannelReceiptTests` |
| Private-key-shaped wallet pasted into a form | refused before any request | `ChannelPaymentsTests` |
| Store API key or raw zpub on disk / in errors | absent; reference name and fingerprint only | `ChannelPaymentsTests`, `ChannelBTCPayTests` |
| Settled invoice replayed by the poller | processed once, second sync grants nothing | `ChannelPaymentsTests` |
| Settled invoice for an unknown subscriber | recorded, never granted | `ChannelPaymentsTests` |
| tips.v1 frame whose receipt was tampered | refused as "does not verify" | `ChannelPaymentsTests` |
| tips.v1 frame replayed | refused as "already redeemed" | `ChannelPaymentsTests` |
| Compute task published while the toggle is off | refused before any video lookup | `ChannelPaymentsTests` |
| Keys or paths in API answers | absent (fingerprint only) | `ChannelRoutesTests` |
| Public direct mirror listed by default | masked; only LAN + relay until `set_direct_connect` | `ChannelRoundCRelayPolicyTests`, `ChannelRoundCServiceTests` |
| Public literal IP in a mirror announcement | refused before storage | `ChannelRoundCServiceTests` |
| Cross-channel / revoked token on mirror assist | refused; one channel's follower scope only | `ChannelRoundCServiceTests` |
| Relay cache entry tampered on disk | digest mismatch → dropped, counted as miss | `ChannelRoundCRelayCacheTests` |
| External path traversal, symlink, directory or wrong extension | refused; no path in error | `ChannelRoundCIngestUnitTests` |
| Chunk offset/total/name mismatch or bad base64 | refused; staging cleaned | `ChannelRoundCServiceTests` |
| Mobile encode settings drift | pinned H.264 High@4.1, 2 s GOP, AAC-LC, BT.709, hardware preference, dual-tier caps, ≤80 KB cover | `ChannelRoundCMobileEncodeTests`, `ChannelRoundCServiceTests` |

Honest limits:

- The console listener is loopback-only. Followers are POPOPX clients on the paired trust
  plane; a public internet relay is out of scope for this round.
- Link sealing is obfuscation + signature, not confidentiality against someone who can
  read the node (same posture as the pairing link).
- Cross-machine H.264 bytes are not deterministic, so a transcode task is verified by
  decoding its output (codec, resolution, duration) plus the worker's hash commitment,
  not by byte-equality with a local re-encode.
- Mirrors are trusted by pin; automatic reputation scoring is future work.
- MKV, WebM and AVI are recognised from file magic but AVFoundation does not
  demux them here; they are refused with an explicit "needs a demuxer this node
  does not bundle" error rather than half-imported. MP4/MOV/M4V go through the
  fast-remux or hardware-transcode path.
- The console's external import uses the web file input (which opens the macOS
  system file chooser) and drag-and-drop, not a native `NSOpenPanel` API; the
  watched folder is linked by absolute path and stored as a Security-Scoped
  Bookmark. Tests run unsandboxed (plain-bookmark fallback); access to a real
  external volume under the sandbox is not witnessed in this round.
- Relay-first masking is enforced locally (classification, coordination,
  announcements, mirror-assist scope and ciphertext cache); no live POPOPX relay
  deployment or cross-machine DHT was exercised in this round.
- Protobuf field numbers are reserved in `channels.proto`; the wire in this release is
  canonical JSON.

## 9. Frame index (JSON schema ids)

| Schema | Direction | Signed body prefix |
| --- | --- | --- |
| `popopx.channel.v1` | node-local record | `ppx-channel-payout-v1` (nested payout) |
| `popopx.channel.manifest.v1` | node → follower | `ppx-channel-manifest-v1` |
| `popopx.channel.update.v1` | node → follower | `ppx-channel-update-v1` |
| `popopx.channel.follow.v1` | follower → node | `ppx-channel-follow-v1` |
| `popopx.channel.access.v1` | node → follower | – (carries token + envelopes) |
| `popopx.channel.badge.v1` | node → follower | `ppx-channel-badge-v1` |
| `popopx.channel.task.v1` | node → follower | `ppx-channel-task-v1` |
| `popopx.channel.proof.v1` | follower → node | `ppx-channel-poc-v1` |
| `popopx.channel.mirror.v1` | mirror → node | `ppx-channel-mirror-v1` |
| `popopx.channel.coordination.v1` | node → follower | – (wrapper; inner manifest keeps its signature) |
| `popopx.channel.keygrant.v1` | node → follower (sink) | `ppx-channel-keygrant-v1` |
| `popopx.tips.receipt.v1` | follower → node | `ppx-tips-receipt-v1` |

Protobuf messages and reserved field numbers: `docs/channels.proto`.

## 10. Zero-server payouts — BTCPay store, invoice settlement, tips frames

This section is the creator-facing收款 engine behind the console panel 我的频道 →
收款设置. The operator is the creator; followers never see any of it.

### 10.1 One-click store provisioning (public non-custodial BTCPay)

Binding calls a POPOPX-extension endpoint on the chosen BTCPay host (default
`bpay.popopx.im`, custom `https://…` accepted only as a bare origin — no path, no
credentials, no `http`):

```
POST {server}/api/v1/stores/provision        (no Authorization header)
{ "name": "POPOPX <channel>", "derivationScheme": "<zpub|xpub|…>" }
→ 200 { "storeId": "st_…", "apiKey": "…", "name": "…" }
```

The provisioning answer must carry a non-empty `apiKey`; a keyless answer is refused.
The key is stored through `HubSecretStoring` under the reference
`channels/<channel>/btcpay-key` (a name, never a secret); the ledger keeps only that
reference, the store ID/name, the wallet kind and the SHA-256 (hex) fingerprint of the
submitted scheme. When the store is the in-memory fallback (tests, CLI without an app
bundle) the binding card reports `secretsPersistent: false` and the console says
「memory only … leaves with this run」 instead of pretending otherwise.

Watch-only wallet validation (`ChannelCrypto.validateWalletScheme`):

- accepted prefixes `zpub/xpub/ypub/tpub/vpub/upub`, 78-byte Base58Check payload whose
  key block starts with a compressed pubkey (`02`/`03`); the fingerprint is
  SHA-256 of the submitted string, hex, and is the only wallet identifier on disk;
- any private prefix, WIF, mnemonic, 64-hex or secret-shaped text is refused with a
  typed error **before any HTTP request**, and that error never echoes the value.

Steady-state Greenfield calls (all with `Authorization: token <apiKey>`):

| Call | Path |
| --- | --- |
| replace wallet | `PUT /api/v1/stores/{id}/payment-methods/onchain/BTC/wallet` `{derivationScheme}` |
| preview derived addresses | `GET /api/v1/stores/{id}/payment-methods/onchain/BTC/wallet/preview` (×3, rendered as QR) |
| create invoice | `POST /api/v1/stores/{id}/invoices` `{amount, currency:"SATS", metadata}` |
| list invoices | `GET /api/v1/stores/{id}/invoices?take=50` (accepts `{invoices:[…]}` or a bare array) |

Invoice amounts normalise to sats: `SATS` passes through, `BTC` decimal × 1e8, fiat is
refused (a USD invoice is not a sats invoice). Status classes: `401` → "re-bind the
store" (the key may have been revoked), `404` → notFound, `429` → rate-limiting note,
transport failures → "did not answer". No error body ever contains the API key.

Invoice metadata keys (set by the checkout link the phone opens):
`ppxChannel`, `ppxSku`, `ppxSubscriber` (Ed25519 public key, base64URL), `ppxQuantity`
(numeric string), `ppxVideo`, `ppxTest=1` (dry-run).

### 10.2 Settlement and auto-unlock

`invoices` / `syncInvoices(channel:)` polls the bound store and fulfils **once**:

- Rows are keyed by `(channel, invoiceID)`; `processedAt` is the idempotency latch, so a
  replayed settled invoice credits nothing the second time.
- `ppxTest=1` settlements are recorded with a "fulfillment skipped" note and never
  credited.
- `com.popopx.channel.sub.monthly|quarterly|annual` → `paidUntil =
  max(existing, settledTime + plan.days × quantity × 86400)`, earnings row
  (`kind: "membership"`, sats from the store's own amount), a signed `member` badge and a
  key grant with `source: "invoice"`, `reference: <invoiceID>`.
- `com.popopx.channel.tip` → earnings row `kind: "tip"` + signed `tip` badge (no grant).
- Unknown SKU, unknown subscriber (not a follower of this channel) or revoked
  subscriber → the row is still marked `processedAt`, carries an explanatory note, and
  counts as "settled but not granted" in `lastSyncDetail`; nothing is credited.

A key grant (`popopx.channel.keygrant.v1`) is an Ed25519-signed envelope carrying
`memberUntil`, every accessible video's ChaCha20-Poly1305 content key sealed to the
subscriber's sealing key, and `source`/`reference`. It is signed by the channel key over:

```
ppx-channel-keygrant-v1
channel=…
subscriber=…
memberUntil=…
envelopes=<digest>
source=invoice|receipt|compute
reference=<invoiceID|receipt nonce|task id>
issuedAt=…
publisherKey=…
```

Delivery is best-effort to the update sink; fulfilment is already durable in the ledger,
so a carrier that is down is retried by the next tip or poll. With no accessible video
there is nothing to seal, and the node sends no empty grant.

Polling: the Mac app runs a background loop (`ChannelLimits.btcpayInvoicePollIntervalSeconds`,
60 s) over every bound channel; failures are swallowed and retried next tick, and the
console's 手动刷新 button calls the same `invoices` verb. The loop runs only while the
app runs.

### 10.3 tips.v1 frames from POPOPX E2E sessions

`popopx.tips.receipt.v1` wraps a v2 channel receipt in a subscriber-signed envelope:
`{schema, channel, subscriber, receipt, at, signature}`. The subscriber signs with its
Ed25519 key over

```
ppx-tips-receipt-v1
channel=…
subscriber=…
receipt=<the full popopx://btcpay?kind=receipt&v=2&… URI>
at=<iso8601>
```

The node checks the freshness window (same lifetime as mirror announcements), verifies
the envelope signature against the named subscriber, then redeems the inner receipt
exactly like a console submission: P-256 receipt signature against the channel's pinned
issuers, canonical v2 bytes, nonce/txId replay latch. **Algorithm separation is
mandatory** — receipts are ECDSA P-256 (`e=` x9.63), channel documents (`channel.json`,
`manifest.json`), badges, tips frames and key grants are Ed25519; the two are never
mixed.

### 10.4 Console panel inventory (我的频道 → 收款设置)

1. 一键开通 / 更换收款钱包: the bind wizard defaults to `https://bpay.popopx.im` with a
   collapsed custom-URL field; `replace_wallet` and a two-click `unbind` are adjacent.
2. 派生收款地址核对: `preview` renders the three derived addresses with QR codes and a
   copy affordance (base64 PNG data URLs — CSP `img-src 'self' data:` covers them, no
   object URLs).
3. 发票流水与核销: the invoice table shows status (New/Processing/Settled/Expired),
   sats, SKU, processed/note; 刷新 now runs the same sync the poller runs; a settled
   membership row reports how many key grants were queued.
4. 一键验证收款链路: `test_invoice` creates a `ppxTest=1` invoice and renders its
   checkout QR; the panel states plainly that a settled test invoice is never fulfilled.

### 10.5 Honest limits

- **BLOCKED — live revenue loop**: none of §10 was witnessed against a real
  `bpay.popopx.im` deployment in this round; the client and settlement paths are proven
  against a stub transport that answers in the documented Greenfield shapes
  (`ChannelBTCPayTests`, `ChannelPaymentsTests`).
- **BLOCKED — cross-product byte alignment**: the `popopx.channels.v1` + `popopx.tips.v1`
  framing is shared by contract with the Android/iOS clients; the cross-product
  interop test is not available to this repository and is not claimed. Canonical bodies
  above are the reference.
- The invoice poller exists only while the app process is alive; there is no launchd
  helper for it.
- Refresh-token / scoped API-key rotation for the store is future work; today an
  invalidated key surfaces as the typed "re-bind" error.
