import AppKit
import XCTest
@testable import PopopxMacNode

/// The console's one-click pairing card: consecutive one-time offers, per-device
/// revocation over a multi-device whitelist, and the SVG emitter that lets the
/// page paint a fresh code without a second request.
///
/// Everything here is a seam the production path calls: `SBSigning.makeOffer` is
/// what `MacNodePopopxBridge.mintOffer` wraps, `SBDeviceWhitelist` is what the
/// bridge actor consults on every trigger and revoke click, and `SBQRCode.svg`
/// is the emitter behind `pairingSVG()`. The route tests in `WebConsoleBindTests`
/// cover the HTTP half; this file covers the values themselves.
final class PairingConsoleTests: XCTestCase {
    private let issuedAt = Date(timeIntervalSince1970: 1_766_400_000)

    // MARK: - Consecutive one-time offers

    func testEveryGenerateMintsADistinctSignedOneTimeOffer() throws {
        let identity = try XCTUnwrap(SBSigning.generate(), "CryptoKit Ed25519 unavailable")
        let link = "popopx:/i#abcdefghijklmnop/0123456789ABCDEFGHIJ"
        // Anchor in wall-clock time: `isValid` is checked against `Date()`, and a
        // credential minted around a fixed epoch would already be expired.
        let anchor = Date()

        var codes: Set<String> = []
        var links: Set<String> = []
        for offset in 0..<3 {
            let issued = anchor.addingTimeInterval(TimeInterval(offset * 61))
            let offer: PairingOffer
            switch SBSigning.makeOffer(link: link, identity: identity, issuedAt: issued) {
            case .success(let minted): offer = minted
            case .failure(let failure): return XCTFail("mint refused: \(failure)")
            }
            // What a phone can prove from the QR alone.
            let split = try XCTUnwrap(SBSigning.splitPairingCode(offer.code), "offer code does not split")
            XCTAssertTrue(SBSigning.verify(
                publicKeyBase64URL: identity.publicKeyBase64URL,
                signatureBase64URL: split.signature,
                body: split.body
            ), "the credential must verify against the node key")
            let fields = try XCTUnwrap(SBSigning.bodyFields(split.body))
            XCTAssertEqual(fields["link"] as? String, link)
            XCTAssertEqual(fields["once"] as? Bool, true, "a console QR must stay one-time")
            let issuedSeconds = try XCTUnwrap(fields["iat"] as? Int)
            let expiresSeconds = try XCTUnwrap(fields["exp"] as? Int)
            XCTAssertEqual(expiresSeconds - issuedSeconds, Int(NodeWire.pairingOfferLifetime))
            XCTAssertEqual(offer.invitationURI, link)
            XCTAssertEqual(offer.nodePublicKey, identity.publicKeyBase64URL)
            XCTAssertFalse(offer.used)
            XCTAssertTrue(offer.isValid)

            // The public form is the envelope, and it opens back to the credential.
            let sealed = try OpaquePairingCodec.pairingLink(offer.code)
            XCTAssertEqual(try OpaquePairingCodec.openPairing(sealed), offer.code)

            codes.insert(offer.code)
            links.insert(sealed)
        }
        XCTAssertEqual(codes.count, 3, "each generation must be its own credential")
        XCTAssertEqual(links.count, 3, "the envelope nonce must differ per generation")
    }

    func testConsecutiveGenerationsRenderDistinctSVGs() throws {
        let identity = try XCTUnwrap(SBSigning.generate())
        let link = "popopx:/i#abcdefghijklmnop/0123456789ABCDEFGHIJ"
        var svgs: Set<String> = []
        for offset in 0..<2 {
            let issued = issuedAt.addingTimeInterval(TimeInterval(offset * 61))
            let offer: PairingOffer
            switch SBSigning.makeOffer(link: link, identity: identity, issuedAt: issued) {
            case .success(let minted): offer = minted
            case .failure(let failure): return XCTFail("mint refused: \(failure)")
            }
            let sealed = try OpaquePairingCodec.pairingLink(offer.code)
            let output = SBQRCode.svg(sealed)
            let svg = try XCTUnwrap(output.svg, output.reason ?? "no SVG")
            XCTAssertGreaterThan(output.modules, 0)
            XCTAssertTrue(svg.hasPrefix("<svg xmlns=\"http://www.w3.org/2000/svg\""))
            XCTAssertTrue(svg.hasSuffix("</svg>"))
            XCTAssertFalse(svg.lowercased().contains("<script"))
            XCTAssertFalse(svg.contains("\n"), "one line keeps the data URI compact")
            svgs.insert(svg)
        }
        XCTAssertEqual(svgs.count, 2, "two offers sealed differently must not paint the same code")
    }

    func testSVGCarriesNoPayloadTextAtAll() throws {
        // The envelope is already public, but the SVG must still be geometry only:
        // no attribute ever repeats the payload, so a copied image cannot leak it.
        let payload = "https://popopx.chat/i/v1/" + String(repeating: "Ab3_-", count: 40)
        let svg = try XCTUnwrap(SBQRCode.svg(payload).svg)
        XCTAssertFalse(svg.contains("popopx.chat/i/v1"), "the SVG must not embed its payload as text")
        XCTAssertFalse(svg.contains("Ab3_-"))
    }

    // MARK: - Multi-device whitelist

    func testRevokingOneDeviceLeavesTheOthersAuthorized() throws {
        let now = Date(timeIntervalSince1970: 1_766_400_100)
        var devices = [
            SBPairedDevice(publicKey: "PPXKEY-alice-0001", contactId: "contact-1",
                           label: "Alice iPhone", deviceModel: "iPhone 17",
                           pairedAt: now, lastSeenAt: now, revoked: false, pairedWithOffer: nil),
            SBPairedDevice(publicKey: "PPXKEY-bob-0002", contactId: "contact-2",
                           label: "Bob Pixel", deviceModel: "Pixel 10",
                           pairedAt: now, lastSeenAt: now, revoked: false, pairedWithOffer: nil),
            SBPairedDevice(publicKey: "PPXKEY-carol-0003", contactId: "contact-3",
                           label: "Carol iPhone", deviceModel: nil,
                           pairedAt: now, lastSeenAt: nil, revoked: false, pairedWithOffer: nil),
        ]
        for device in devices {
            XCTAssertTrue(SBDeviceWhitelist.authorizes(devices, publicKey: device.publicKey))
        }
        // An off-the-wire probe may carry surrounding whitespace; the key body must
        // still match exactly, and an empty probe authorizes nothing.
        XCTAssertTrue(SBDeviceWhitelist.authorizes(devices, publicKey: "  PPXKEY-bob-0002\n"))
        XCTAssertFalse(SBDeviceWhitelist.authorizes(devices, publicKey: ""))
        XCTAssertFalse(SBDeviceWhitelist.authorizes(devices, publicKey: "PPXKEY-bob-0002-extra"))
        XCTAssertFalse(SBDeviceWhitelist.authorizes(devices, publicKey: "PPXKEY-stranger-9999"))

        let target = try XCTUnwrap(SBDeviceWhitelist.index(of: "PPXKEY-bob-0002", in: devices))
        XCTAssertEqual(devices[target].label, "Bob Pixel", "the click must land on the row it names")
        devices[target].revoked = true
        devices[target].lastSeenAt = now.addingTimeInterval(1)

        XCTAssertFalse(SBDeviceWhitelist.authorizes(devices, publicKey: "PPXKEY-bob-0002"),
                       "a revoked device loses authority on the next trigger")
        XCTAssertTrue(SBDeviceWhitelist.authorizes(devices, publicKey: "PPXKEY-alice-0001"))
        XCTAssertTrue(SBDeviceWhitelist.authorizes(devices, publicKey: "PPXKEY-carol-0003"))
        XCTAssertEqual(SBDeviceWhitelist.active(devices).map(\.label), ["Alice iPhone", "Carol iPhone"])
        // A second click on the same row still finds the revoked row, which is what
        // lets the bridge answer 「already revoked」 instead of 「unknown key」.
        XCTAssertNotNil(SBDeviceWhitelist.index(of: "PPXKEY-bob-0002", in: devices))
        XCTAssertEqual(SBDeviceWhitelist.active(devices).count, 2)
    }

    func testModelDeviceCarriesTheDisplayFingerprint() {
        let now = Date(timeIntervalSince1970: 1_766_400_100)
        let stored = SBPairedDevice(
            publicKey: "PPXKEY-alice-0001", contactId: "contact-1", label: "Alice iPhone",
            deviceModel: "iPhone 17", pairedAt: now, lastSeenAt: now,
            revoked: false, pairedWithOffer: nil
        )
        let model = stored.modelDevice
        XCTAssertEqual(model.fingerprint, TextKit.fingerprint("PPXKEY-alice-0001", length: 16))
        XCTAssertEqual(model.fingerprint?.count, 16)
        XCTAssertEqual(model.publicKey, stored.publicKey)
        XCTAssertEqual(model.label, stored.label)
        // The fingerprint is a display aid, not a second identity: two keys must not
        // share it by construction (hash prefix), and it never replaces the key.
        XCTAssertNotEqual(
            stored.modelDevice.fingerprint,
            SBPairedDevice(publicKey: "PPXKEY-bob-0002", contactId: "contact-2", label: "Bob",
                           deviceModel: nil, pairedAt: now, lastSeenAt: nil,
                           revoked: false, pairedWithOffer: nil).modelDevice.fingerprint
        )
    }

    // MARK: - SVG vs PNG

    func testSVGEncodesTheSameModulesAsThePNG() throws {
        let payload = "https://popopx.chat/i/v1/" + String(repeating: "Ab3_-", count: 40)
        let svgOutput = SBQRCode.svg(payload)
        let svg = try XCTUnwrap(svgOutput.svg, svgOutput.reason ?? "no SVG")
        let side = try XCTUnwrap(Self.viewBoxSide(svg), "viewBox missing")
        let quiet = SBQRCode.svgQuietZoneModules
        let modules = side - 2 * quiet
        XCTAssertEqual(modules, svgOutput.modules, "viewBox must be the emitted grid plus the quiet zone")

        var matrix = [[Bool]](repeating: [Bool](repeating: false, count: modules), count: modules)
        var painted = Set<Int>()
        let runPattern = try NSRegularExpression(pattern: #"M(\d+) (\d+)h(\d+)v1h-\d+z"#)
        let full = NSRange(svg.startIndex..., in: svg)
        runPattern.enumerateMatches(in: svg, options: [], range: full) { match, _, _ in
            guard let match, match.numberOfRanges == 4,
                  let xRange = Range(match.range(at: 1), in: svg),
                  let yRange = Range(match.range(at: 2), in: svg),
                  let lengthRange = Range(match.range(at: 3), in: svg),
                  let x = Int(svg[xRange]), let y = Int(svg[yRange]), let length = Int(svg[lengthRange])
            else { return }
            XCTAssertGreaterThanOrEqual(x, quiet)
            XCTAssertGreaterThanOrEqual(y, quiet)
            XCTAssertLessThan(x - quiet + length, modules + 1, "a run crosses the right edge")
            XCTAssertLessThan(y - quiet, modules, "a run sits below the last module row")
            for column in x..<min(x + length, quiet + modules) {
                matrix[y - quiet][column - quiet] = true
                painted.insert((y - quiet) * modules + (column - quiet))
            }
        }
        XCTAssertGreaterThan(painted.count, modules * modules / 20, "the SVG painted almost nothing")

        // The PNG is produced by a separate path (CoreImage → bitmap context →
        // PNG); sampling module centres from it cross-checks the SVG geometry.
        let rendered = SBQRCode.render(payload, pixelSize: 512)
        let png = try XCTUnwrap(rendered.png, rendered.reason ?? "no PNG")
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(rep.pixelsWide, 512)
        let cg = try XCTUnwrap(rep.cgImage)
        let target = 512
        let factor = max(1, target / modules)
        let scaledSide = modules * factor
        let offset = max(0, (target - scaledSide) / 2)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: target, height: target, bitsPerComponent: 8,
            bytesPerRow: target, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.interpolationQuality = .none
        context.setFillColor(gray: 1.0, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: target, height: target))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: target, height: target))
        let base = try XCTUnwrap(context.data)
        let bytes = base.bindMemory(to: UInt8.self, capacity: target * target)

        for row in 0..<modules {
            for column in 0..<modules {
                let x = offset + Int((Double(column) + 0.5) * Double(factor))
                let y = offset + Int((Double(row) + 0.5) * Double(factor))
                let dark = bytes[y * target + x] < 128
                XCTAssertEqual(dark, matrix[row][column],
                               "module (\(row),\(column)) differs between SVG and PNG")
            }
        }
        // Orientation anchors, absolute polarity: with the generator's own
        // one-module margin at matrix row/column 0, the timing pattern runs at
        // matrix row 7 / column 7 and alternates from the first dark module.
        XCTAssertTrue(matrix[7][9], "timing row must start dark at its first module")
        XCTAssertFalse(matrix[7][10])
        XCTAssertTrue(matrix[7][11])
        XCTAssertTrue(matrix[9][7], "timing column must start dark at its first module")
        XCTAssertFalse(matrix[10][7])
        XCTAssertTrue(matrix[11][7])
        // The quiet zone the SVG adds is its own; module row/column 0 of the
        // generator carries the raster's one-module margin and must be white.
        XCTAssertTrue(matrix[0].allSatisfy { !$0 })
        XCTAssertTrue(matrix.map { $0[0] }.allSatisfy { !$0 })
    }

    // MARK: - Page contract

    func testServedPageCarriesTheGenerateCardAndDeviceColumns() {
        let page = WEBConsoleHTML.document
        XCTAssertTrue(page.contains("pairingGenerate: \"/api/pairing/generate\""))
        XCTAssertTrue(page.contains("data-ppx-click=\"PPX.generatePairing()\""))
        XCTAssertTrue(page.contains("data-ppx-click=\"PPX.copyPairLink()\""))
        XCTAssertTrue(page.contains("generatePairing: doGenerate"))
        XCTAssertTrue(page.contains("copyPairLink: doCopyPairLink"))
        XCTAssertTrue(page.contains("id=\"pair-generate\""))
        XCTAssertTrue(page.contains("id=\"pair-copy-link\""))
        XCTAssertTrue(page.contains("var showQR = Boolean(offer) && PAIR_VIEW.name === \"qr\";"),
                      "a generated code must stay visible while devices are already bound")
        XCTAssertTrue(page.contains("\"deviceFingerprint\", \"pairedAt\", \"statusCol\", \"revoke\""))
        XCTAssertTrue(page.contains("S.pendingRevoke === device.publicKey ? \" is-armed\" : \"\""))
        XCTAssertTrue(page.contains(".btn.is-armed,.btn.is-armed:hover"))
        XCTAssertTrue(page.contains("deviceFingerprint: { zh: "))
        XCTAssertTrue(page.contains("revokeConfirm: { zh: "))
        // The generate answer paints the SVG through a data URI the CSP already
        // allows; the PNG route remains the fallback for a reloaded page.
        XCTAssertTrue(page.contains("data:image/svg+xml;charset=utf-8,"))
        XCTAssertTrue(page.contains("S.qrSVG && S.qrSVG.code === code && S.qrSVG.svg"))
    }

    // MARK: - Parsing helpers

    private static func viewBoxSide(_ svg: String) -> Int? {
        guard let expression = try? NSRegularExpression(pattern: #"viewBox="0 0 (\d+) (\d+)""#),
              let match = expression.firstMatch(in: svg, options: [], range: NSRange(svg.startIndex..., in: svg)),
              match.numberOfRanges == 3,
              let first = Range(match.range(at: 1), in: svg),
              let second = Range(match.range(at: 2), in: svg),
              let side = Int(svg[first]), Int(svg[second]) == side
        else { return nil }
        return side
    }
}
