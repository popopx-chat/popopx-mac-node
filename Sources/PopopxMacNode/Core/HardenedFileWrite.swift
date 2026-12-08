//
//  HardenedFileWrite.swift
//  PopopxMacNode — the ledger write discipline as a standalone primitive.
//
//  `AgentJSONLedger` owns the full read/repair protocol (schema envelope,
//  quarantine, read-only on newer schemas). Some documents keep their own
//  format and only need the *write* discipline upgraded: a 0600 temp file,
//  fsync before rename, renameat inside an owned 0700 directory, a directory
//  fsync after, and serialisation through a sibling `.lock` held under
//  O_EXLOCK. This type exposes exactly that, with the same syscalls the
//  ledger uses, so the privacy proposal ledger (P4-F10) can stop writing
//  with plain `.atomic` while keeping its on-disk format unchanged.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum HardenedFileWrite {
    /// Atomically replaces `url` with `data` under the ledger discipline.
    /// Throws `PersistenceError` with the same classification the ledger
    /// surfaces; a failed write leaves the previous document untouched.
    public static func write(_ data: Data, to url: URL) throws {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw PersistenceError.directoryCreationFailed(String(describing: error))
        }

        let descriptor = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw PersistenceError.permissionFailed("\(name): directory open errno \(errno)")
        }
        defer { close(descriptor) }

        var directoryStatus = stat()
        guard fstat(descriptor, &directoryStatus) == 0 else {
            throw PersistenceError.permissionFailed("\(name): directory fstat errno \(errno)")
        }
        guard directoryStatus.st_uid == getuid() else {
            throw PersistenceError.unsafePath("\(directory.lastPathComponent) is owned by uid \(directoryStatus.st_uid)")
        }
        guard fchmod(descriptor, 0o700) == 0 else {
            throw PersistenceError.permissionFailed("\(name): directory fchmod 0700 errno \(errno)")
        }

        let lockName = ".\(name).lock"
        let lockFD = lockName.withCString {
            openat(descriptor, $0, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, mode_t(0o600))
        }
        guard lockFD >= 0 else {
            throw PersistenceError.writeFailed("\(name): lock openat errno \(errno)")
        }
        defer { close(lockFD) }

        var status = stat()
        let present = name.withCString { fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) == 0 }
        if present && (status.st_mode & S_IFMT) == S_IFLNK {
            throw PersistenceError.unsafePath("\(name) is a symbolic link")
        }

        let tempName = ".\(name).tmp-\(TextKit.randomToken(bytes: 8))"
        let fd = tempName.withCString {
            openat(descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw PersistenceError.writeFailed("\(name): temp openat errno \(errno)")
        }
        var renamed = false
        defer {
            close(fd)
            if !renamed {
                _ = tempName.withCString { unlinkat(descriptor, $0, 0) }
            }
        }

        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress?.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw PersistenceError.writeFailed("\(name): write errno \(errno)")
                }
                if written == 0 {
                    throw PersistenceError.writeFailed("\(name): short write")
                }
                offset += written
            }
        }
        guard fsync(fd) == 0 else {
            throw PersistenceError.writeFailed("\(name): fsync errno \(errno)")
        }
        guard tempName.withCString({ temp in
            name.withCString { target in renameat(descriptor, temp, descriptor, target) == 0 }
        }) else {
            throw PersistenceError.writeFailed("\(name): renameat errno \(errno)")
        }
        renamed = true
        guard fsync(descriptor) == 0 else {
            throw PersistenceError.writeFailed("\(name): directory fsync errno \(errno)")
        }
    }
}
