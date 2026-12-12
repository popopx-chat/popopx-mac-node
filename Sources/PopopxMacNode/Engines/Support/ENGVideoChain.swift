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

    /// The node secret used as an HKDF salt. It has its own file since the
    /// out-of-the-box round: sharing `node.key` meant an identity migration
    /// rewrote the salt and every prior mesh return stopped decrypting. Legacy
    /// installs are adopted by copying the old bytes once, so returns encrypted
    /// before this change stay readable.
    static func nodeSalt() -> Data {
        if let existing = try? Data(contentsOf: AppPaths.nodeSaltFile), existing.count >= 16 {
            return Data(existing.prefix(64))
        }
        if let legacy = try? Data(contentsOf: AppPaths.nodeKeyFile), legacy.count >= 16 {
            let adopted = Data(legacy.prefix(64))
            _ = SBStore.writeRaw(adopted, to: AppPaths.nodeSaltFile, fileProtection: true)
            return adopted
        }
        let generated = ENGFiles.randomBytes(32)
        // Same class as the pairing key writer: this file is read on the next
        // launch, so Complete would strand it while the session is locked.
        _ = SBStore.writeRaw(generated, to: AppPaths.nodeSaltFile, fileProtection: true)
        return generated
    }

}
