//
//  SecretCustody.swift
//  PopopxMacNode — ROUND_P4_1/R5: key and credential custody diagnostics.
//
//  The node keeps two kinds of secrets:
//
//  * **Keychain values** (mail, IM, home-automation credentials) behind
//    `HubSecretStoring` — the real Keychain in a bundled app, a volatile
//    process-memory store under `swift run`/CI. That abstraction already
//    existed; R5 reports which backing is live instead of assuming one.
//  * **Owner-only files** this node mints itself: the pairing node key and
//    device whitelist, the vault HMAC keys, the mesh identity seed and the
//    per-launch console token. `HardenedFileWrite`-era writers already chmod
//    these 0600 under 0700 directories; nothing re-checked them after the
//    fact. This auditor does, stat-only.
//
//  There is deliberately **no backup master key (`field.key`)**: backups
//  exclude the secret classes instead of encrypting them (NodeBackupModels
//  §7 exclusion list), so a "missing field.key" is the designed shape, not a
//  finding. The report states that fact instead of inventing a key to check.
//
//  File *contents* are never read here — a custody check that opens the
//  secret becomes a leak vector itself. The answer is existence, ownership,
//  mode and symlink status.
//

import Foundation

public struct SecretCustodyEntry: Sendable, Equatable {
    public var name: String
    public var url: URL
    public var exists: Bool
    public var isSymlink: Bool
    /// `stat.st_mode & 0o777`; 0 when missing.
    public var permissions: mode_t
    public var ownedByUser: Bool
    public var isDirectory: Bool

    public var permissionString: String {
        String(permissions, radix: 8)
    }
}

public struct SecretCustodyReport: Sendable, Equatable {
    public var entries: [SecretCustodyEntry]
    /// Hard findings: a symlinked secret, a foreign owner, a group/world bit.
    public var violations: [String]
    /// Soft findings: volatile Keychain, an identity directory with no seed.
    public var warnings: [String]
    public var keychainBacking: String
    public var keychainPersistent: Bool
    /// The designed-absent fact, carried so the panel can state it.
    public var backupMasterKeyNote: String

    public var state: DoctorCheckState {
        if !violations.isEmpty { return .failed }
        if !warnings.isEmpty { return .warning }
        return .ok
    }

    public var detail: String {
        var line = "已检 \(entries.count) 个密钥面 · 违规 \(violations.count) · 警示 \(warnings.count)"
            + " · 钥匙串 \(keychainBacking)\(keychainPersistent ? "" : "（易失 / volatile）")"
            + " · 备份主密钥：不存在（备份排除密钥类）/ no backup master key by design"
        if let first = violations.first {
            line += " · \(first)"
        } else if let first = warnings.first {
            line += " · \(first)"
        }
        return line
    }
}

public enum SecretCustody {
    public static let sealedDirectoryName = "sealed"
    public static let backupMasterKeyNote =
        "无备份主密钥：备份按排除清单跳过密钥类，而不是加密打包 / no backup master key exists; backups exclude secret classes"

    /// The file classes this node mints, as relative paths under `root` — the
    /// same layout `AppPaths` resolves. Directory entries are walked one level.
    public static func fileClasses(root: URL) -> [(name: String, url: URL, isDirectory: Bool)] {
        [
            ("配对节点私钥 / pairing node key", root.appendingPathComponent("pairing/node.key"), false),
            ("网格盐 / mesh HKDF salt", root.appendingPathComponent("pairing/node-salt.key"), false),
            ("配对设备白名单 / paired-device whitelist", root.appendingPathComponent("pairing/devices.json"), false),
            ("控制台令牌 / console token", root.appendingPathComponent("console-token"), false),
            ("vault/privacy-approval.key", root.appendingPathComponent("vault/privacy-approval.key"), false),
            ("vault/update-approval.key", root.appendingPathComponent("vault/update-approval.key"), false),
            ("vault/discover-signing.key", root.appendingPathComponent("vault/discover-signing.key"), false),
            ("vault/assistant-approval.key", root.appendingPathComponent("vault/assistant-approval.key"), false),
            ("vault/assistant-rag.key", root.appendingPathComponent("vault/assistant-rag.key"), false),
            ("vault/compute-approval.key", root.appendingPathComponent("vault/compute-approval.key"), false),
            ("vault/oneshot-approval.key", root.appendingPathComponent("vault/oneshot-approval.key"), false),
            ("vault/sealed", root.appendingPathComponent("vault/sealed"), true),
            ("mesh/keys", root.appendingPathComponent("mesh/keys"), true),
        ]
    }

    /// Stat-only inspection. Never opens a secret file for reading.
    public static func inspect(
        root: URL,
        store: any HubSecretStoring,
        fileManager: FileManager = .default
    ) -> SecretCustodyReport {
        var entries: [SecretCustodyEntry] = []
        for item in fileClasses(root: root) {
            collect(item: item, into: &entries, fileManager: fileManager)
        }
        var violations: [String] = []
        for entry in entries {
            guard entry.exists else { continue }
            if entry.isSymlink {
                violations.append("\(entry.name) · 符号链接 / symlink")
                continue
            }
            if !entry.ownedByUser {
                violations.append("\(entry.name) · 属主非本用户 / foreign owner")
            }
            if entry.permissions & 0o077 != 0 {
                violations.append("\(entry.name) · 权限 \(entry.permissionString)（应为 600/700）/ mode is not owner-only")
            }
        }
        var warnings: [String] = []
        if !store.isPersistent {
            warnings.append("钥匙串为易失存储 \(store.backingName) / volatile secret store")
        }
        let meshIdentity = root.appendingPathComponent("mesh/node-id")
        if fileManager.fileExists(atPath: meshIdentity.path) {
            let seedFiles = entries.filter {
                $0.url.deletingLastPathComponent().lastPathComponent == "keys" && $0.exists && !$0.isDirectory
            }
            if seedFiles.isEmpty {
                warnings.append("mesh/node-id 存在但 mesh/keys 无种子 / identity minted, seed missing")
            }
        }
        return SecretCustodyReport(
            entries: entries,
            violations: violations,
            warnings: warnings,
            keychainBacking: store.backingName,
            keychainPersistent: store.isPersistent,
            backupMasterKeyNote: backupMasterKeyNote
        )
    }

    private static func collect(
        item: (name: String, url: URL, isDirectory: Bool),
        into entries: inout [SecretCustodyEntry],
        fileManager: FileManager
    ) {
        if item.isDirectory {
            var status = stat()
            let exists = lstat(item.url.path, &status) == 0
            if exists {
                let type = status.st_mode & S_IFMT
                entries.append(SecretCustodyEntry(
                    name: item.name,
                    url: item.url,
                    exists: true,
                    isSymlink: type == S_IFLNK,
                    permissions: status.st_mode & 0o777,
                    ownedByUser: status.st_uid == getuid(),
                    isDirectory: type == S_IFDIR
                ))
                if type == S_IFDIR {
                    // One level: every file inside a secret directory is a
                    // secret of the same class.
                    let contents = (try? fileManager.contentsOfDirectory(
                        at: item.url, includingPropertiesForKeys: nil)) ?? []
                    for child in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                        var childStatus = stat()
                        guard lstat(child.path, &childStatus) == 0 else { continue }
                        let childType = childStatus.st_mode & S_IFMT
                        entries.append(SecretCustodyEntry(
                            name: "\(item.name)/\(child.lastPathComponent)",
                            url: child,
                            exists: true,
                            isSymlink: childType == S_IFLNK,
                            permissions: childStatus.st_mode & 0o777,
                            ownedByUser: childStatus.st_uid == getuid(),
                            isDirectory: childType == S_IFDIR
                        ))
                    }
                }
            }
            return
        }
        var status = stat()
        let exists = lstat(item.url.path, &status) == 0
        let type = exists ? status.st_mode & S_IFMT : 0
        entries.append(SecretCustodyEntry(
            name: item.name,
            url: item.url,
            exists: exists,
            isSymlink: type == S_IFLNK,
            permissions: exists ? status.st_mode & 0o777 : 0,
            ownedByUser: exists ? status.st_uid == getuid() : true,
            isDirectory: type == S_IFDIR
        ))
    }
}

public extension LiveIntegrationDoctor {
    /// R5: custody of every secret surface this node owns, plus which Keychain
    /// backing is live. Stat-only; no secret value is read, and the report can
    /// therefore be pasted into a bug report.
    static func secretCustodyProbe(
        root: URL = AppPaths.root,
        store: any HubSecretStoring
    ) -> DoctorProbe {
        DoctorProbe(id: "secret_custody", title: "密钥托管 / Secret custody") {
            let report = SecretCustody.inspect(root: root, store: store)
            return DoctorProbeResult(report.state, report.detail)
        }
    }
}
