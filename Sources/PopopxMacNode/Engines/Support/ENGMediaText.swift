//
//  ENGMediaText.swift
//  PopopxMacNode — shared engine support, extracted from the owning engine's
//  extension under P4-F12 (the helpers were reachable from three engines while
//  living in one engine's file). Bodies are byte-verbatim; only the file that
//  owns them changed.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

extension TenBusinessEngines {

    /// Vision text recognition, on-device. Runs the whole OCR pass in one
    /// detached task so a 12-page report cannot stall the actor that answers the
    /// console; only `Sendable` values (URLs, strings) cross that boundary.
    func ocrText(in images: [URL]) async -> [String] {
        #if canImport(Vision)
        guard !images.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> [String] in
            var lines: [String] = []
            for url in images {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                // Pinned revision for reproducible readings. Revision 1 is still
                // selectable but predates the CJK coverage a Chinese lab report
                // or a bilingual field note needs, so the node pins the newest
                // text revision available on macOS 14.
                request.revision = VNRecognizeTextRequestRevision3
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    continue
                }
                for observation in request.results ?? [] {
                    if let candidate = observation.topCandidates(1).first {
                        let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { lines.append(text) }
                    }
                }
            }
            return lines
        }.value
        #else
        return []
        #endif
    }

    /// Rasterises PDF pages into the quarantine directory.
    func rasterizePDF(_ url: URL, maxPages: Int) -> [URL] {
        #if canImport(PDFKit)
        guard let document = PDFDocument(url: url) else { return [] }
        let directory = prepared(AppPaths.quarantine.appendingPathComponent("pdf-\(ENGFiles.stamp())-\(TextKit.fingerprint(url.path, length: 6))"))
        var outputs: [URL] = []
        let pages = min(document.pageCount, max(1, maxPages))
        for index in 0..<pages {
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let scale: CGFloat = 2.5
            let width = max(1, Int(bounds.width * scale))
            let height = max(1, Int(bounds.height * scale))
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { continue }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            page.draw(with: .mediaBox, to: context)
            guard let image = context.makeImage() else { continue }
            let target = directory.appendingPathComponent("page-\(String(format: "%03d", index)).png")
            guard let destination = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination) { outputs.append(target) }
        }
        return outputs
        #else
        return []
        #endif
    }
}
