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
//  The inventory's lstat classification alone is not enough: a file can be
//  swapped for a link between the walk and the overwrite pass. `overwrite`
//  therefore re-opens every file with `O_NOFOLLOW`, requires the descriptor to
//  still be a regular file, and pins its device/inode to the one the inventory
//  measured. A mismatch skips the overwrite; the subsequent unlink still only
//  ever removes the entry itself.
//

import Foundation
import Darwin

public struct SecureCleanupOutcome: Sendable, Equatable {
    public let mode: ComputeRetentionMode
    public let files: Int
    public let bytes: Int64
    public let digest: String
    public let removed: Bool
    /// Regular files whose CSPRNG overwrite pass failed (open refusal, type or
    /// identity mismatch, write/fsync error). Zero is the only value a
    /// `zero_retention` receipt may present as a complete erase.
    public let overwriteFailures: Int
    /// Entries that were still present after their removal attempt, plus the
    /// root itself. A non-zero count means `removed` can at best be false; the
    /// counters exist so callers can say *what* leaked instead of guessing.
    public let removalFailures: Int
    /// Directories whose contents could not be listed during the walk. Their
    /// children are missing from `files`/`bytes`/the digest below, so a
    /// non-zero count means those figures under-count; removal is still honest
    /// because `removed` re-checks the root on disk.
    public let listingFailures: Int

    public init(
        mode: ComputeRetentionMode,
        files: Int,
        bytes: Int64,
        digest: String,
        removed: Bool,
        overwriteFailures: Int = 0,
        removalFailures: Int = 0,
        listingFailures: Int = 0
    ) {
        self.mode = mode
        self.files = files
        self.bytes = bytes
        self.digest = digest
        self.removed = removed
        self.overwriteFailures = overwriteFailures
        self.removalFailures = removalFailures
        self.listingFailures = listingFailures
    }
}

public enum SecureCleanup {
    private static let fileManager = FileManager.default
    private static let chunkSize = 1_048_576

    /// Secure overwrite + unlink. Use only for `zero_retention`.
    public static func eraseDirectory(at root: URL) -> SecureCleanupOutcome {
        var listingFailures = 0
        let entries = inventory(root, listingFailures: &listingFailures)
        let summary = summary(of: entries)
        if isSymlink(root) {
            // Removing the link removes the link itself, never its target.
            try? fileManager.removeItem(at: root)
            let failed = pathExists(root) ? 1 : 0
            return SecureCleanupOutcome(
                mode: .zeroRetention,
                files: summary.files,
                bytes: summary.bytes,
                digest: summary.digest,
                removed: !pathExists(root),
                removalFailures: failed,
                listingFailures: listingFailures
            )
        }
        var overwriteFailures = 0
        for entry in entries where entry.isRegular {
            if !overwrite(entry) { overwriteFailures += 1 }
        }
        var removalFailures = 0
        for entry in entries where !entry.isDirectory {
            try? fileManager.removeItem(at: entry.url)
            if pathExists(entry.url) { removalFailures += 1 }
        }
        for entry in entries.filter(\.isDirectory).sorted(by: { $0.depth > $1.depth }) {
            try? fileManager.removeItem(at: entry.url)
            if pathExists(entry.url) { removalFailures += 1 }
        }
        try? fileManager.removeItem(at: root)
        let rootPresent = pathExists(root)
        if rootPresent { removalFailures += 1 }
        return SecureCleanupOutcome(
            mode: .zeroRetention,
            files: summary.files,
            bytes: summary.bytes,
            digest: summary.digest,
            removed: !rootPresent,
            overwriteFailures: overwriteFailures,
            removalFailures: removalFailures,
            listingFailures: listingFailures
        )
    }

    /// Unlink without the overwrite pass. The signature and the outcome both say
    /// `session`, so a receipt cannot look like it came from `zero_retention`.
    public static func removeDirectory(at root: URL) -> SecureCleanupOutcome {
        var listingFailures = 0
        let entries = inventory(root, listingFailures: &listingFailures)
        let summary = summary(of: entries)
        try? fileManager.removeItem(at: root)
        let rootPresent = pathExists(root)
        return SecureCleanupOutcome(
            mode: .session,
            files: summary.files,
            bytes: summary.bytes,
            digest: summary.digest,
            removed: !rootPresent,
            removalFailures: rootPresent ? 1 : 0,
            listingFailures: listingFailures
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
        /// `(device, inode)` measured by the inventory walk. The overwrite pass
        /// re-reads it from the open descriptor, so a path swapped after the walk
        /// is refused instead of followed.
        let identifier: (UInt64, UInt64)?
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
    /// target outside the workspace. Listing or attribute failures are counted
    /// into `listingFailures` so a receipt cannot present an unreadable subtree
    /// as an empty one.
    private static func inventory(_ root: URL, listingFailures: UnsafeMutablePointer<Int>? = nil) -> [Entry] {
        guard pathExists(root), !isSymlink(root) else { return [] }
        var entries: [Entry] = []
        var stack: [(URL, String, Int)] = [(root, "", 0)]
        while let (dir, prefix, depth) = stack.popLast() {
            let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
            guard let children = try? fileManager.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: keys, options: []
            ) else {
                listingFailures?.pointee += 1
                continue
            }
            for child in children {
                guard let values = try? child.resourceValues(forKeys: Set(keys)) else {
                    listingFailures?.pointee += 1
                    continue
                }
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
                    depth: depth + 1,
                    identifier: regular ? identity(of: child) : nil
                ))
                if directory { stack.append((child, relative, depth + 1)) }
            }
        }
        return entries
    }

    /// One pass of random bytes over the whole file, then fsync. The descriptor
    /// must still name the regular file the inventory measured: `O_NOFOLLOW`
    /// refuses a link planted after the walk, `fstat` refuses anything that is
    /// not a regular file, and the device/inode pin refuses a substitution that
    /// kept the path but changed the object. A FIFO or device never reaches an
    /// open here, so the pass cannot block.
    private static func overwrite(_ entry: Entry) -> Bool {
        let fd = open(entry.url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG else { return false }
        if let expected = entry.identifier {
            guard UInt64(status.st_dev) == expected.0,
                  UInt64(status.st_ino) == expected.1 else { return false }
        }
        var remaining = Int64(status.st_size)
        guard remaining > 0 else { return true }
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while remaining > 0 {
            let count = Int(min(Int64(chunkSize), remaining))
            arc4random_buf(&buffer, count)
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes { raw in
                    write(fd, raw.baseAddress?.advanced(by: offset), count - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 { return false }
                offset += written
            }
            remaining -= Int64(count)
        }
        return fsync(fd) == 0
    }

    /// Reads a file only if the path is still a regular file at open time:
    /// `O_NOFOLLOW` plus an `fstat` type and size check, all on the descriptor
    /// the bytes actually come from. Used by deliverable staging, which would
    /// otherwise read through a link swapped in after its own lstat pass.
    public static func readRegularFile(at url: URL, maxBytes: Int) -> Data? {
        guard maxBytes > 0 else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size > 0,
              status.st_size <= maxBytes else { return nil }
        var data = Data()
        data.reserveCapacity(Int(status.st_size))
        var remaining = Int(status.st_size)
        var buffer = [UInt8](repeating: 0, count: min(remaining, chunkSize))
        while remaining > 0 {
            let count = min(buffer.count, remaining)
            let readCount = buffer.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress, count)
            }
            if readCount < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if readCount == 0 { break }
            data.append(contentsOf: buffer[0..<readCount])
            remaining -= readCount
        }
        return data.isEmpty ? nil : data
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    /// `(device, inode)` from `lstat`, i.e. the object the path named at walk
    /// time. The overwrite pass compares it against `fstat` on its own
    /// descriptor to refuse a substitution that kept the path.
    private static func identity(of url: URL) -> (UInt64, UInt64)? {
        var status = stat()
        let ok = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &status) == 0
        }
        guard ok else { return nil }
        return (UInt64(status.st_dev), UInt64(status.st_ino))
    }

    /// `lstat`-based presence. `fileExists(atPath:)` follows links, so a dangling
    /// symlink reads as absent — for a "verified absent" claim the entry itself
    /// must be gone, link or not.
    public static func pathExists(_ url: URL) -> Bool {
        var status = stat()
        return url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &status) == 0
        }
    }
}
