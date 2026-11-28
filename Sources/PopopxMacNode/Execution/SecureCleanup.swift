//
//  SecureCleanup.swift
//  PopopxMacNode — removing a workspace, and being honest about what that means.
//
//  `zero_retention` overwrites every regular file with CSPRNG bytes, fsyncs,
//  unlinks the files, removes the directories, then re-checks that the root is
//  gone. The verified part of that sentence is the absence check: on APFS an
//  SSD may keep old blocks alive through copy-on-write, so this reduces
//  recoverability rather than guaranteeing physical destruction. The receipt
//  says `removed`, never "physically erased".
//
//  Symlinks are never followed. A workspace is created empty, but a worker can
//  create a link inside it, and a cleanup pass that walked the target would
//  destroy a file outside the workspace the owner authorized.
//

import Foundation
import Darwin

public struct SecureCleanupOutcome: Sendable, Equatable {
    public let mode: ComputeRetentionMode
    public let files: Int
    public let bytes: Int64
    public let digest: String
    public let removed: Bool

    public init(mode: ComputeRetentionMode, files: Int, bytes: Int64, digest: String, removed: Bool) {
        self.mode = mode
        self.files = files
        self.bytes = bytes
        self.digest = digest
        self.removed = removed
    }
}

public enum SecureCleanup {
    private static let fileManager = FileManager.default
    private static let chunkSize = 1_048_576

    /// Secure overwrite + unlink. Use only for `zero_retention`.
    public static func eraseDirectory(at root: URL) -> SecureCleanupOutcome {
        let entries = inventory(root)
        let summary = summary(of: entries)
        if isSymlink(root) {
            // Removing the link removes the link itself, never its target.
            try? fileManager.removeItem(at: root)
            return SecureCleanupOutcome(
                mode: .zeroRetention,
                files: summary.files,
                bytes: summary.bytes,
                digest: summary.digest,
                removed: !exists(root)
            )
        }
        for entry in entries where entry.isRegular {
            _ = overwrite(entry.url, size: entry.size)
        }
        for entry in entries where !entry.isDirectory {
            try? fileManager.removeItem(at: entry.url)
        }
        for entry in entries.filter(\.isDirectory).sorted(by: { $0.depth > $1.depth }) {
            try? fileManager.removeItem(at: entry.url)
        }
        try? fileManager.removeItem(at: root)
        return SecureCleanupOutcome(
            mode: .zeroRetention,
            files: summary.files,
            bytes: summary.bytes,
            digest: summary.digest,
            removed: !exists(root)
        )
    }

    /// Unlink without the overwrite pass. The signature and the outcome both say
    /// `session`, so a receipt cannot look like it came from `zero_retention`.
    public static func removeDirectory(at root: URL) -> SecureCleanupOutcome {
        let entries = inventory(root)
        let summary = summary(of: entries)
        try? fileManager.removeItem(at: root)
        return SecureCleanupOutcome(
            mode: .session,
            files: summary.files,
            bytes: summary.bytes,
            digest: summary.digest,
            removed: !exists(root)
        )
    }

    /// SHA-256 over `relative|size` lines, sorted. Deterministic and independent
    /// of directory order, so the same tree always yields the same digest.
    public static func manifestDigest(of root: URL) -> String {
        let entries = inventory(root).filter(\.isRegular)
        let lines = entries
            .sorted { $0.relative < $1.relative }
            .map { "\($0.relative)|\($0.size)" }
            .joined(separator: "\n")
        return Digest.sha256Hex(lines)
    }

    public static func fileCount(at root: URL) -> Int {
        inventory(root).filter(\.isRegular).count
    }

    public static func byteCount(at root: URL) -> Int64 {
        inventory(root).filter(\.isRegular).reduce(0) { $0 + $1.size }
    }

    // MARK: Walking and overwriting

    private struct Entry {
        let url: URL
        let relative: String
        let size: Int64
        let isDirectory: Bool
        let isSymlink: Bool
        let isRegular: Bool
        let depth: Int
    }

    private struct Summary {
        let files: Int
        let bytes: Int64
        let digest: String
    }

    private static func summary(of entries: [Entry]) -> Summary {
        let regular = entries.filter(\.isRegular).sorted { $0.relative < $1.relative }
        let lines = regular.map { "\($0.relative)|\($0.size)" }.joined(separator: "\n")
        return Summary(
            files: regular.count,
            bytes: regular.reduce(0) { $0 + $1.size },
            digest: Digest.sha256Hex(lines)
        )
    }

    /// Iterative walk. A symlinked directory is listed as a leaf and never
    /// descended into, because `contentsOfDirectory` on the link would walk the
    /// target outside the workspace.
    private static func inventory(_ root: URL) -> [Entry] {
        guard exists(root), !isSymlink(root) else { return [] }
        var entries: [Entry] = []
        var stack: [(URL, String, Int)] = [(root, "", 0)]
        while let (dir, prefix, depth) = stack.popLast() {
            let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
            guard let children = try? fileManager.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: keys, options: []
            ) else { continue }
            for child in children {
                guard let values = try? child.resourceValues(forKeys: Set(keys)) else { continue }
                let link = values.isSymbolicLink == true
                let directory = values.isDirectory == true && !link
                let regular = values.isRegularFile == true && !link && !directory
                let name = child.lastPathComponent
                let relative = prefix.isEmpty ? name : prefix + "/" + name
                entries.append(Entry(
                    url: child,
                    relative: relative,
                    size: Int64(values.fileSize ?? 0),
                    isDirectory: directory,
                    isSymlink: link,
                    isRegular: regular,
                    depth: depth + 1
                ))
                if directory { stack.append((child, relative, depth + 1)) }
            }
        }
        return entries
    }

    /// One pass of random bytes over the whole file, then fsync. Opening a FIFO
    /// or a device for writing can block, so only regular files reach this.
    private static func overwrite(_ url: URL, size: Int64) -> Bool {
        guard size > 0 else { return true }
        guard let handle = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? handle.close() }
        var remaining = size
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while remaining > 0 {
            let count = Int(min(Int64(chunkSize), remaining))
            arc4random_buf(&buffer, count)
            do {
                try handle.write(contentsOf: Data(buffer[0..<count]))
            } catch {
                return false
            }
            remaining -= Int64(count)
        }
        do {
            try handle.synchronize()
            return true
        } catch {
            return false
        }
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    private static func exists(_ url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }
}
