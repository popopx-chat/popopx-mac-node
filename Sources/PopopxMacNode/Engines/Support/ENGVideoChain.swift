//
//  ENGVideoChain.swift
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

    /// Writes a concat list and re-muxes losslessly. Used by the warroom slices
    /// and by the morning bulletin's bumper + body join.
    func concatVideo(ffmpeg: String, parts: [URL], output: URL) async -> Bool {
        guard parts.count > 1 else { return false }
        let listFile = prepared(AppPaths.quarantine)
            .appendingPathComponent("concat-\(ENGFiles.stamp()).txt")
        let text = parts
            .map { "file '\($0.path.replacingOccurrences(of: "'", with: "'\\''"))'" }
            .joined(separator: "\n")
        guard ENGFiles.write(text, to: listFile) else { return false }
        let merged = await ENGFFmpeg.concat(ffmpeg: ffmpeg, listFile: listFile, output: output, timeout: 300)
        return merged.succeeded && ENGFiles.size(output) > 0
    }

    /// Measures this machine's sequential SHA-256 rate once per process; the
    /// chrono_ark round count is meaningless without it.
    func hashRate() async -> ENGHashChain.Rate {
        if let chainRate { return chainRate }
        let rate = await ENGHashChain.calibrate()
        chainRate = rate
        return rate
    }

    /// The node secret used as an HKDF salt. If the pairing bridge has not
    /// minted one yet, this creates it — mesh returns must stay decryptable
    /// across a restart, so the file is durable, not per-run.
    static func nodeSalt() -> Data {
        if let existing = try? Data(contentsOf: AppPaths.nodeKeyFile), existing.count >= 16 {
            return Data(existing.prefix(64))
        }
        let generated = ENGFiles.randomBytes(32)
        try? AppPaths.fileManager.createDirectory(at: AppPaths.nodeKeyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Same class as the pairing key writer: this file is read on the next
        // launch, so Complete would strand it while the session is locked.
        try? generated.write(to: AppPaths.nodeKeyFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return generated
    }

}
