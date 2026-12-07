//
//  PairingDeviceLedger.swift
//  PopopxMacNode — the disk side of `pairing/devices.json`, made transactional.
//
//  Same class of defect the agent-lease ledger closed for leases: `revokeDevice`
//  used to answer success after a write it never checked, so a revoked phone
//  came back authorized on the next launch; and a corrupt file decoded to an
//  empty list that the next write overwrote, destroying the only copy. This
//  store therefore:
//
//  * writes atomically (0600 O_EXCL temp, fsync, renameat, directory fsync);
//  * serialises writers with an O_EXLOCK lock file and merges the disk state
//    into every save — revocation is monotonic (revoked wins on any side) and
//    rows another process paired are never dropped;
//  * refuses symlinked or non-regular files and a directory owned by another
//    uid, forcing 0700 / 0600;
//  * quarantines, never deletes, bytes it cannot decode, and refuses to write
//    while an incompatible newer schema occupies the path.
//

import Foundation
import Darwin

// MARK: - State

struct PairingDeviceLedgerState: Equatable {
    /// 2 = versioned envelope. The pre-versioning `SBDeviceDocument` (revision +
    /// updatedAt + devices, no schema_version) is read as schema 1.
    static let currentSchemaVersion = 2

    var schemaVersion: Int
    var devices: [SBPairedDevice]

    init(schemaVersion: Int = PairingDeviceLedgerState.currentSchemaVersion, devices: [SBPairedDevice]) {
        self.schemaVersion = schemaVersion
        self.devices = devices
    }
}

struct PairingDeviceLedgerLoad: Equatable {
    var state: PairingDeviceLedgerState
    var warning: String?
    var readOnly: Bool

    init(state: PairingDeviceLedgerState, warning: String? = nil, readOnly: Bool = false) {
        self.state = state
        self.warning = warning
        self.readOnly = readOnly
    }
}

enum PairingDeviceLedgerError: Error, Equatable, CustomStringConvertible {
    case directoryCreationFailed(String)
    case permissionFailed(String)
    case unsafePath(String)
    case readFailed(String)
    case writeFailed(String)
    case encodingFailed(String)
    case corrupted(String)
    case incompatibleSchema(found: Int, supported: Int)

    var description: String {
        switch self {
        case let .directoryCreationFailed(detail):
            return "设备名单目录创建失败 / directory creation failed: \(detail)"
        case let .permissionFailed(detail):
            return "设备名单权限设置失败 / permission change failed: \(detail)"
        case let .unsafePath(detail):
            return "设备名单路径不安全，已拒绝 / unsafe ledger path refused: \(detail)"
        case let .readFailed(detail):
            return "设备名单读取失败 / ledger read failed: \(detail)"
        case let .writeFailed(detail):
            return "设备名单写入失败 / ledger write failed: \(detail)"
        case let .encodingFailed(detail):
            return "设备名单编码失败 / ledger encoding failed: \(detail)"
        case let .corrupted(detail):
            return "设备名单数据损坏 / ledger is corrupted: \(detail)"
        case let .incompatibleSchema(found, supported):
            return "设备名单 schema v\(found) 高于本程序支持的 v\(supported)，拒绝覆盖 / newer ledger schema v\(found) > supported v\(supported); refusing to overwrite"
        }
    }
}

// MARK: - File store

final class FilePairingDeviceLedger: @unchecked Sendable {
    private static let tempPrefix = ".paired-devices.tmp-"
    private static let lockName = ".paired-devices.lock"

    let url: URL
    private let fileManager = FileManager.default

    init(url: URL) {
        self.url = url
    }

    private var directory: URL { url.deletingLastPathComponent() }
    private var ledgerName: String { url.lastPathComponent }

    // MARK: Load

    func load() throws -> PairingDeviceLedgerLoad {
        guard let data = try readLedgerDataIfPresent() else {
            return PairingDeviceLedgerLoad(state: PairingDeviceLedgerState(devices: []))
        }
        do {
            return PairingDeviceLedgerLoad(state: try Self.decode(data))
        } catch let error as PairingDeviceLedgerError {
            switch error {
            case .incompatibleSchema:
                return PairingDeviceLedgerLoad(state: PairingDeviceLedgerState(devices: []), warning: error.description, readOnly: true)
            case .corrupted:
                do {
                    let movedTo = try quarantine()
                    return PairingDeviceLedgerLoad(
                        state: PairingDeviceLedgerState(devices: []),
                        warning: "设备名单已损坏，原件已隔离为 \(movedTo)：\(error.description) / corrupt device ledger quarantined; starting from an empty whitelist"
                    )
                } catch {
                    return PairingDeviceLedgerLoad(
                        state: PairingDeviceLedgerState(devices: []),
                        warning: "设备名单已损坏且无法隔离，写入暂停 / corrupt device ledger could not be quarantined; writes blocked: \(error)",
                        readOnly: true
                    )
                }
            default:
                throw error
            }
        } catch {
            throw PairingDeviceLedgerError.corrupted(String(describing: error))
        }
    }

    private func readLedgerDataIfPresent() throws -> Data? {
        var status = stat()
        let present = url.withUnsafeFileSystemRepresentation { lstat($0, &status) == 0 }
        guard present else { return nil }
        let type = status.st_mode & S_IFMT
        if type == S_IFLNK {
            throw PairingDeviceLedgerError.unsafePath("\(ledgerName) is a symbolic link")
        }
        guard type == S_IFREG else {
            throw PairingDeviceLedgerError.unsafePath("\(ledgerName) is not a regular file")
        }
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw PairingDeviceLedgerError.readFailed("open errno \(errno)")
        }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else {
            throw PairingDeviceLedgerError.unsafePath("\(ledgerName) changed type between lstat and open")
        }
        return try Self.readAll(fd: fd)
    }

    private static func readAll(fd: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw PairingDeviceLedgerError.readFailed("read errno \(errno)")
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    /// Envelope first, legacy `SBDeviceDocument` second, anything else is corruption.
    static func decode(_ data: Data) throws -> PairingDeviceLedgerState {
        let decoder = NodeJSON.decoder()

        struct SchemaProbe: Decodable {
            var schemaVersion: Int?
            enum CodingKeys: String, CodingKey {
                case schemaVersion = "schema_version"
            }
        }

        if let probe = try? decoder.decode(SchemaProbe.self, from: data),
           let found = probe.schemaVersion {
            guard found <= PairingDeviceLedgerState.currentSchemaVersion else {
                throw PairingDeviceLedgerError.incompatibleSchema(
                    found: found,
                    supported: PairingDeviceLedgerState.currentSchemaVersion
                )
            }
            do {
                let envelope = try decoder.decode(Envelope.self, from: data)
                return PairingDeviceLedgerState(schemaVersion: envelope.schemaVersion, devices: envelope.devices)
            } catch {
                throw PairingDeviceLedgerError.corrupted(String(describing: error))
            }
        }
        if let legacy = try? decoder.decode(SBDeviceDocument.self, from: data) {
            return PairingDeviceLedgerState(schemaVersion: 1, devices: legacy.devices)
        }
        throw PairingDeviceLedgerError.corrupted("neither a v2 envelope nor a legacy device document")
    }

    private struct Envelope: Codable {
        var schemaVersion: Int
        var revision: Int
        var updatedAt: Date
        var devices: [SBPairedDevice]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case revision, updatedAt, devices
        }
    }

    // MARK: Save

    /// Persists `state`, merging it with whatever is on disk, and returns the
    /// merged state the caller must adopt as its new truth.
    func save(_ state: PairingDeviceLedgerState) throws -> PairingDeviceLedgerState {
        try ensureDirectory()
        return try withDirectoryDescriptor { descriptor in
            let lockFD = Self.lockName.withCString {
                openat(descriptor, $0, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, mode_t(0o600))
            }
            guard lockFD >= 0 else {
                throw PairingDeviceLedgerError.writeFailed("lock openat errno \(errno)")
            }
            defer { close(lockFD) }

            var status = stat()
            let present = ledgerName.withCString { fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW) == 0 }
            if present && (status.st_mode & S_IFMT) == S_IFLNK {
                throw PairingDeviceLedgerError.unsafePath("\(ledgerName) is a symbolic link")
            }

            let current = try currentStateForMerge()
            let merged = Self.merge(current: current, candidate: state)
            let data = try encodeEnvelope(merged)
            try writeAtomically(data, into: descriptor)
            try removeStaleTemps(in: descriptor)
            return merged
        }
    }

    private func ensureDirectory() throws {
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw PairingDeviceLedgerError.directoryCreationFailed(String(describing: error))
        }
    }

    private func withDirectoryDescriptor<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw PairingDeviceLedgerError.permissionFailed("directory open errno \(errno)")
        }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw PairingDeviceLedgerError.permissionFailed("directory fstat errno \(errno)")
        }
        guard status.st_uid == getuid() else {
            throw PairingDeviceLedgerError.unsafePath("\(directory.lastPathComponent) is owned by uid \(status.st_uid)")
        }
        guard fchmod(fd, 0o700) == 0 else {
            throw PairingDeviceLedgerError.permissionFailed("fchmod 0700 errno \(errno)")
        }
        return try body(fd)
    }

    private func currentStateForMerge() throws -> PairingDeviceLedgerState {
        guard let data = try readLedgerDataIfPresent() else {
            return PairingDeviceLedgerState(devices: [])
        }
        do {
            return try Self.decode(data)
        } catch let error as PairingDeviceLedgerError {
            if case .incompatibleSchema = error { throw error }
            _ = try quarantine()
            return PairingDeviceLedgerState(devices: [])
        }
    }

    @discardableResult
    private func quarantine() throws -> String {
        let stamp = Int(Date().timeIntervalSince1970)
        var destination = url.deletingLastPathComponent()
            .appendingPathComponent("\(ledgerName).corrupt-\(stamp)")
        var suffix = 1
        while fileManager.fileExists(atPath: destination.path) {
            destination = url.deletingLastPathComponent()
                .appendingPathComponent("\(ledgerName).corrupt-\(stamp)-\(suffix)")
            suffix += 1
        }
        do {
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            throw PairingDeviceLedgerError.writeFailed(
                "corrupt device ledger could not be quarantined, refusing to overwrite: \(error)"
            )
        }
        return destination.lastPathComponent
    }

    private func encodeEnvelope(_ state: PairingDeviceLedgerState) throws -> Data {
        let envelope = Envelope(
            schemaVersion: PairingDeviceLedgerState.currentSchemaVersion,
            revision: NodeVersion.schemaRevision,
            updatedAt: Date(),
            devices: state.devices
        )
        do {
            return try NodeJSON.encoder(prettyPrinted: true).encode(envelope)
        } catch {
            throw PairingDeviceLedgerError.encodingFailed(String(describing: error))
        }
    }

    private func writeAtomically(_ data: Data, into descriptor: Int32) throws {
        let tempName = Self.tempPrefix + TextKit.randomToken(bytes: 8)
        let fd = tempName.withCString {
            openat(descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw PairingDeviceLedgerError.writeFailed("temp openat errno \(errno)")
        }
        var renamed = false
        defer {
            close(fd)
            if !renamed {
                _ = tempName.withCString { unlinkat(descriptor, $0, 0) }
            }
        }
        do {
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = write(fd, raw.baseAddress?.advanced(by: offset), raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw PairingDeviceLedgerError.writeFailed("write errno \(errno)")
                    }
                    if written == 0 {
                        throw PairingDeviceLedgerError.writeFailed("short write")
                    }
                    offset += written
                }
            }
        } catch let error as PairingDeviceLedgerError {
            throw error
        } catch {
            throw PairingDeviceLedgerError.writeFailed(String(describing: error))
        }
        guard fsync(fd) == 0 else {
            throw PairingDeviceLedgerError.writeFailed("fsync errno \(errno)")
        }
        guard tempName.withCString({ temp in
            ledgerName.withCString { name in renameat(descriptor, temp, descriptor, name) == 0 }
        }) else {
            throw PairingDeviceLedgerError.writeFailed("renameat errno \(errno)")
        }
        renamed = true
        guard fsync(descriptor) == 0 else {
            throw PairingDeviceLedgerError.writeFailed("directory fsync errno \(errno)")
        }
    }

    private func removeStaleTemps(in descriptor: Int32) throws {
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(Self.tempPrefix) {
            _ = name.withCString { unlinkat(descriptor, $0, 0) }
        }
    }

    // MARK: Merge

    /// Revocation is monotonic — there is no verb that un-revokes a device, so
    /// no merge may. Rows only one side knows (a phone paired by another
    /// process) survive the write instead of being clobbered by a stale list.
    static func merge(current: PairingDeviceLedgerState, candidate: PairingDeviceLedgerState) -> PairingDeviceLedgerState {
        var byKey: [String: SBPairedDevice] = [:]
        var order: [String] = []
        for device in current.devices {
            byKey[device.publicKey] = device
            order.append(device.publicKey)
        }
        for device in candidate.devices {
            if let existing = byKey[device.publicKey] {
                byKey[device.publicKey] = reconcile(existing, device)
            } else {
                byKey[device.publicKey] = device
                order.append(device.publicKey)
            }
        }
        return PairingDeviceLedgerState(
            schemaVersion: PairingDeviceLedgerState.currentSchemaVersion,
            devices: order.compactMap { byKey[$0] }
        )
    }

    static func reconcile(_ disk: SBPairedDevice, _ candidate: SBPairedDevice) -> SBPairedDevice {
        var merged = candidate
        merged.revoked = disk.revoked || candidate.revoked
        merged.lastSeenAt = [disk.lastSeenAt, candidate.lastSeenAt].compactMap { $0 }.max()
        merged.pairedAt = min(disk.pairedAt, candidate.pairedAt)
        merged.pairedWithOffer = candidate.pairedWithOffer ?? disk.pairedWithOffer
        merged.deviceModel = candidate.deviceModel ?? disk.deviceModel
        if merged.label.isEmpty { merged.label = disk.label }
        if merged.contactId.isEmpty { merged.contactId = disk.contactId }
        return merged
    }
}
