//
//  ENGFiles.swift
//  PopopxMacNode — shared engine support, extracted from
//  TenBusinessEngines.swift (P1-01). Behaviour is unchanged.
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

// MARK: - Filesystem helpers

/// Small, boring file layer shared by the engines: JSON documents written
/// atomically, size accounting, media filtering, bounded text reads.
public enum ENGFiles {
    public static let manager = FileManager.default

    public static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "webm", "hevc", "mts"
    ]
    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "gif", "bmp", "webp"
    ]
    public static let audioExtensions: Set<String> = [
        "wav", "aiff", "aif", "mp3", "aac", "m4a", "flac", "opus"
    ]
    public static let textExtensions: Set<String> = [
        "md", "markdown", "txt", "text", "rtf", "json", "csv", "ics", "org"
    ]
    public static let documentExtensions: Set<String> = ["pdf"]

    public static var mediaExtensions: Set<String> {
        videoExtensions.union(imageExtensions).union(audioExtensions).union(documentExtensions)
    }

    public static func exists(_ url: URL) -> Bool {
        manager.fileExists(atPath: url.path)
    }

    public static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        return isDirectory.boolValue
    }

    public static func size(_ url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize else {
            return 0
        }
        return Int64(size)
    }

    /// Recursive byte total for a directory; used by the mesh sandbox meter.
    public static func directoryBytes(_ url: URL) -> Int64 {
        guard let enumerator = manager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .totalFileAllocatedSizeKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            let values = try? item.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
        return total
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return NodeJSON.decode(type, from: data)
    }

    /// Atomic write with intermediate directories created.
    /// `completeFileProtectionUntilFirstUserAuthentication`, matching
    /// `SettingsStore.persist`: these ledgers are read at startup, and the
    /// Complete class denies the next launch while the session is locked.
    @discardableResult
    public static func writeJSON<T: Encodable>(_ value: T, to url: URL) -> Bool {
        guard let data = NodeJSON.encodePretty(value) else { return false }
        return write(data, to: url)
    }

    @discardableResult
    public static func write(_ data: Data, to url: URL) -> Bool {
        do {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    public static func write(_ text: String, to url: URL) -> Bool {
        write(Data(text.utf8), to: url)
    }

    /// Reads at most `limit` UTF-8 bytes so a runaway log file cannot balloon a
    /// model prompt.
    public static func readText(_ url: URL, limit: Int = 4096) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: min(limit, 1 << 20))
        guard let text = String(data: data, encoding: .utf8) else {
            return String(decoding: data, as: UTF8.self)
        }
        return text
    }

    /// Files of one of the accepted media types inside a directory, newest first.
    public static func mediaFiles(in url: URL, limit: Int = 64) -> [URL] {
        guard let entries = try? manager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let media = entries.filter { mediaExtensions.contains($0.pathExtension.lowercased()) }
        return Array(sortedByModification(media, limit: limit))
    }

    public static func sortedByModification(_ urls: [URL], limit: Int) -> [URL] {
        let dated = urls.map { url -> (URL, Date) in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            return (url, values?.contentModificationDate ?? .distantPast)
        }
        return Array(dated.sorted { $0.1 > $1.1 }.prefix(max(0, limit))).map(\.0)
    }

    /// `yyyyMMdd-HHmmss` — sortable, shell-safe, no separators that confuse URLs.
    public static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    public static func freeDiskGB(at url: URL = AppPaths.root) -> Int {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return max(0, Int(Double(values?.volumeAvailableCapacityForImportantUsage ?? 0) / 1_073_741_824))
    }

    /// SecRandomCopyBytes into a fixed buffer; the only entropy source used for
    /// keys and shred padding.
    public static func randomBytes(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        var buffer = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer) != errSecSuccess {
            for index in buffer.indices { buffer[index] = UInt8.random(in: 0...255) }
        }
        return Data(buffer)
    }
}
