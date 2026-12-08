//
//  NodeBackupService.swift
//  PopopxMacNode — P4-08: snapshot / verify / restore / erase.
//
//  Snapshots are files in `backups/`, not bytes through HTTP: a knowledge
//  ledger can exceed the console's 8 MiB body cap, and a restore must name a
//  file the owner can see in Finder. Restore validates every member (catalog
//  identifier, byte count, SHA-256) *before* writing anything, then replaces
//  each target through `HardenedFileWrite` — one atomic rename per file. The
//  device allowlist is not in the catalog: undoing a revocation by restoring
//  an old snapshot is exactly the failure this refuses.
//

import Foundation

public actor NodeBackupService {
    private let directory: URL
    private let catalog: [BackupCatalogItem]
    private let clock: @Sendable () -> Date
    private let fileManager = FileManager.default

    public init(
        directory: URL = AppPaths.backups,
        catalog: [BackupCatalogItem] = BackupCatalogItem.defaultCatalog(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.catalog = catalog
        self.clock = now
    }

    // MARK: - Public surface

    public func control(_ request: BackupControlRequest) async -> BackupControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        do {
            switch verb {
            case "list":
                return try listReport(verb: verb, detail: "已列出备份 / snapshots listed")
            case "verify":
                let name = try validatedName(request.snapshot)
                let document = try loadDocument(name)
                let warnings = try verifiedWarnings(document)
                var report = try listReport(
                    verb: verb,
                    detail: warnings.isEmpty
                        ? "备份校验通过，共 \(document.items.count) 项 / snapshot verified"
                        : "备份校验发现 \(warnings.count) 处问题 / snapshot verification found problems")
                report.ok = warnings.isEmpty
                report.snapshot = summary(name: name, document: document)
                report.identifiers = document.items.map(\.identifier)
                report.warnings = warnings
                return report
            case "restore":
                let name = try validatedName(request.snapshot)
                guard request.confirm == true else {
                    throw BackupError.invalidRequest(
                        "恢复需要 confirm=true / restore requires confirm=true")
                }
                let document = try loadDocument(name)
                let warnings = try verifiedWarnings(document)
                guard warnings.isEmpty else {
                    var report = try listReport(
                        verb: verb,
                        detail: "备份未通过校验，未写入任何文件 / verification failed, nothing was written")
                    report.ok = false
                    report.snapshot = summary(name: name, document: document)
                    report.warnings = warnings
                    return report
                }
                let restored = try restoreItems(document)
                var report = try listReport(
                    verb: verb,
                    detail: "已恢复 \(restored.count) 项，需要重启节点生效 / restored \(restored.count) item(s); a restart is required")
                report.snapshot = summary(name: name, document: document)
                report.identifiers = restored
                report.requiresRestart = true
                return report
            case "erase":
                let name = try validatedName(request.snapshot)
                guard request.confirm == true else {
                    throw BackupError.invalidRequest(
                        "删除备份需要 confirm=true / erasing a snapshot requires confirm=true")
                }
                let url = try snapshotURL(name)
                guard fileManager.fileExists(atPath: url.path) else {
                    throw BackupError.unknownSnapshot(name)
                }
                do {
                    try fileManager.removeItem(at: url)
                } catch {
                    throw BackupError.persistence(
                        "无法删除备份 / could not erase the snapshot: \(error)")
                }
                return try listReport(
                    verb: verb, detail: "备份已删除 / snapshot erased: \(name)")
            default:
                var report = try listReport(verb: verb, detail: "")
                report.ok = false
                report.detail = "未知备份指令 / unknown backup verb: \(verb)"
                return report
            }
        } catch let error as BackupError {
            return failure(verb: verb, detail: error.description)
        } catch {
            return failure(verb: verb, detail: String(describing: error))
        }
    }

    /// Writes one fresh snapshot of everything currently on disk in the
    /// catalog. A missing member is normal (the feature was never used);
    /// an oversized or unreadable member is skipped with a warning, never
    /// silently truncated.
    public func create() async -> BackupControlReport {
        let verb = "create"
        do {
            try fileManager.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            var items: [BackupItemEntry] = []
            var warnings: [String] = []
            var totalBytes = 0
            for member in catalog {
                guard let data = try optionalRegularFileData(member.url, warnings: &warnings) else {
                    continue
                }
                guard data.count <= NodeBackupLimits.maximumItemBytes else {
                    warnings.append(
                        "跳过超限项 \(member.identifier)（\(data.count) 字节）/ skipped oversized item")
                    continue
                }
                totalBytes += data.count
                guard totalBytes <= NodeBackupLimits.maximumTotalBytes else {
                    throw BackupError.limitExceeded(
                        "备份总量超过 \(NodeBackupLimits.maximumTotalBytes) 字节上限 / the snapshot would exceed its total cap")
                }
                items.append(BackupItemEntry(
                    identifier: member.identifier,
                    kind: member.kind,
                    schemaVersion: Self.schemaVersion(of: data),
                    bytes: data.count,
                    sha256: Digest.sha256Hex(data),
                    payloadBase64: data.base64EncodedString()))
            }
            let createdAt = clock()
            let document = BackupSnapshotDocument(
                document: NodeBackupLimits.documentName,
                schemaVersion: NodeBackupLimits.schemaVersion,
                createdAt: createdAt,
                items: items,
                excluded: BackupCatalogItem.excludedCategories)
            let name = "\(NodeBackupLimits.snapshotPrefix)\(Self.nameStamp(createdAt))-\(TextKit.randomToken(bytes: 4)).json"
            let data = try Self.encode(document)
            do {
                try HardenedFileWrite.write(data, to: directory.appendingPathComponent(name))
            } catch {
                throw BackupError.persistence(
                    "写入备份失败 / could not write the snapshot: \(error)")
            }
            pruneSnapshots()
            var report = try listReport(
                verb: verb,
                detail: "已创建备份 \(name)，\(items.count) 项 / snapshot created")
            report.snapshot = BackupSnapshotSummary(
                name: name, createdAt: createdAt,
                itemCount: items.count, totalBytes: totalBytes)
            report.identifiers = items.map(\.identifier)
            report.warnings = warnings
            return report
        } catch let error as BackupError {
            return failure(verb: verb, detail: error.description)
        } catch {
            return failure(verb: verb, detail: String(describing: error))
        }
    }

    // MARK: - Internals

    private func listReport(verb: String, detail: String) throws -> BackupControlReport {
        var snapshots: [BackupSnapshotSummary] = []
        var warnings: [String] = []
        for url in try snapshotFiles() {
            do {
                let document = try loadDocument(url.lastPathComponent)
                snapshots.append(summary(name: url.lastPathComponent, document: document))
            } catch {
                warnings.append(
                    "跳过无法读取的快照 \(url.lastPathComponent) / skipped unreadable snapshot")
            }
        }
        snapshots.sort { $0.createdAt > $1.createdAt }
        return BackupControlReport(
            ok: true, verb: verb, detail: detail,
            snapshots: snapshots, warnings: warnings)
    }

    private func failure(verb: String, detail: String) -> BackupControlReport {
        let listed = (try? listReport(verb: verb, detail: detail)) ?? BackupControlReport(
            ok: false, verb: verb, detail: detail)
        var report = listed
        report.ok = false
        report.detail = detail
        return report
    }

    private func summary(name: String, document: BackupSnapshotDocument) -> BackupSnapshotSummary {
        BackupSnapshotSummary(
            name: name,
            createdAt: document.createdAt,
            itemCount: document.items.count,
            totalBytes: document.items.reduce(0) { $0 + $1.bytes })
    }

    private func snapshotFiles() throws -> [URL] {
        guard fileManager.fileExists(atPath: directory.path) else { return [] }
        let names = try fileManager.contentsOfDirectory(atPath: directory.path)
        return names.sorted()
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .map { directory.appendingPathComponent($0) }
            .filter { isRegularFile($0) }
    }

    private func validatedName(_ raw: String?) throws -> String {
        let name = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= NodeBackupLimits.maximumNameLength,
              name.hasSuffix(".json"), !name.hasPrefix("."),
              name.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0)
                      || CharacterSet(charactersIn: "._-").contains($0)
              }) else {
            throw BackupError.invalidRequest(
                "备份名须为 backups/ 下的 .json 文件名 / the snapshot must be a .json file name from backups/")
        }
        return name
    }

    private func snapshotURL(_ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name).standardizedFileURL
        guard url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path else {
            throw BackupError.invalidRequest(
                "备份名越出 backups/ 目录 / the snapshot name escapes backups/")
        }
        return url
    }

    private func loadDocument(_ name: String) throws -> BackupSnapshotDocument {
        let url = try snapshotURL(name)
        guard isRegularFile(url) else {
            throw BackupError.unknownSnapshot(name)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw BackupError.unknownSnapshot(name)
        }
        guard data.count <= NodeBackupLimits.maximumTotalBytes * 4 / 3 + 1_048_576 else {
            throw BackupError.limitExceeded(
                "备份文档超过可读上限 / the snapshot document exceeds the readable cap")
        }
        let document: BackupSnapshotDocument
        do {
            document = try Self.decode(data)
        } catch {
            throw BackupError.corrupted(
                "备份文档无法解析 / the snapshot document is not valid: \(name)")
        }
        guard document.document == NodeBackupLimits.documentName else {
            throw BackupError.corrupted(
                "备份文档标识不符 / the document is not a POPOPX node backup: \(name)")
        }
        guard document.schemaVersion <= NodeBackupLimits.schemaVersion else {
            throw BackupError.futureSchema(
                "备份为更新版本（schema \(document.schemaVersion)），只读拒写 / newer schema, refusing to touch it")
        }
        return document
    }

    /// Every member is checked against the catalog and its digest. Warnings
    /// are collected, not short-circuited: the owner sees all the problems in
    /// one answer.
    private func verifiedWarnings(_ document: BackupSnapshotDocument) throws -> [String] {
        var warnings: [String] = []
        let byIdentifier = Dictionary(uniqueKeysWithValues: catalog.map { ($0.identifier, $0) })
        for item in document.items {
            guard byIdentifier[item.identifier] != nil else {
                warnings.append("未知备份项 \(item.identifier) / identifier is not in the restore catalog")
                continue
            }
            guard let data = Data(base64Encoded: item.payloadBase64) else {
                warnings.append("\(item.identifier) 载荷不是合法 base64 / payload is not valid base64")
                continue
            }
            guard data.count == item.bytes else {
                warnings.append("\(item.identifier) 字节数不符 / byte count mismatch")
                continue
            }
            guard Digest.sha256Hex(data) == item.sha256 else {
                warnings.append("\(item.identifier) 摘要不符 / SHA-256 mismatch")
                continue
            }
        }
        return warnings
    }

    /// Verified-before-write: `verifiedWarnings` has already passed, so this
    /// only performs the staged writes. Each file is an atomic rename; a
    /// failure stops the loop and the thrown detail names what landed.
    private func restoreItems(_ document: BackupSnapshotDocument) throws -> [String] {
        let byIdentifier = Dictionary(uniqueKeysWithValues: catalog.map { ($0.identifier, $0) })
        var restored: [String] = []
        for item in document.items {
            guard let member = byIdentifier[item.identifier],
                  let data = Data(base64Encoded: item.payloadBase64) else {
                continue
            }
            do {
                try HardenedFileWrite.write(data, to: member.url)
            } catch {
                throw BackupError.persistence(
                    "恢复在 \(item.identifier) 处失败，已写入 \(restored.count) 项 / restore failed at \(item.identifier) after writing \(restored.count) item(s): \(error)")
            }
            restored.append(item.identifier)
        }
        return restored
    }

    private func optionalRegularFileData(_ url: URL, warnings: inout [String]) throws -> Data? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        guard isRegularFile(url) else {
            warnings.append(
                "跳过非普通文件 \(url.lastPathComponent) / skipped a non-regular file")
            return nil
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            warnings.append(
                "跳过无法读取的 \(url.lastPathComponent) / skipped an unreadable file")
            return nil
        }
    }

    private func isRegularFile(_ url: URL) -> Bool {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return false }
        return (status.st_mode & S_IFMT) == S_IFREG
    }

    private func pruneSnapshots() {
        var unreadable: [URL] = []
        var described: [(url: URL, createdAt: Date)] = []
        for url in (try? snapshotFiles()) ?? [] {
            guard url.lastPathComponent.hasPrefix(NodeBackupLimits.snapshotPrefix) else { continue }
            if let document = try? loadDocument(url.lastPathComponent) {
                described.append((url, document.createdAt))
            } else {
                unreadable.append(url)
            }
        }
        guard described.count + unreadable.count > NodeBackupLimits.maximumSnapshots else { return }
        described.sort { $0.createdAt > $1.createdAt }
        let overflow = described.count + unreadable.count - NodeBackupLimits.maximumSnapshots
        var victims = described.suffix(overflow).map(\.url)
        if victims.count < overflow {
            victims.append(contentsOf: unreadable.prefix(overflow - victims.count))
        }
        for url in victims {
            try? fileManager.removeItem(at: url)
        }
    }

    // MARK: - Static helpers

    static func encode(_ document: BackupSnapshotDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(document)
    }

    static func decode(_ data: Data) throws -> BackupSnapshotDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BackupSnapshotDocument.self, from: data)
    }

    /// The ledger envelope's `schema_version`, when the member is JSON with
    /// one. A plain config document simply has no schema version.
    static func schemaVersion(of data: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let value = dictionary["schema_version"] as? NSNumber else {
            return nil
        }
        return value.intValue
    }

    static func nameStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
