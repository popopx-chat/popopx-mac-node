//
//  KnowledgeStore.swift
//  PopopxMacNode — P4-04: the local knowledge base.
//
//  One hardened single-document ledger (the same `AgentJSONLedger` the task,
//  workflow and engine stores use): `knowledge.json` holds collections and
//  documents with their chunks. Every cap is enforced before anything reaches
//  the document, duplicates are refused by content hash, and the search path
//  never leaves this process — there is no embedding service, no network call
//  and no model. A document's text is stored and returned as data; nothing in
//  this file ever interprets it.
//

import Foundation
import PDFKit

public actor KnowledgeStore {
    struct DocumentsDocument: Codable {
        var collections: [KnowledgeCollection]
        var documents: [KnowledgeDocument]
    }

    private let ledger: AgentJSONLedger<DocumentsDocument>
    private let clock: @Sendable () -> Date
    private var collections: [KnowledgeCollection]
    private var documents: [KnowledgeDocument]
    private let writesBlocked: Bool
    private let ledgerWarning: String?

    public init(url: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        let ledger = AgentJSONLedger<DocumentsDocument>(
            url: url,
            schemaVersion: 1,
            makeEmpty: { DocumentsDocument(collections: [], documents: []) }
        )
        self.ledger = ledger
        self.clock = now
        let loaded = ledger.load()
        self.collections = loaded.state.collections
        self.documents = loaded.state.documents
        self.writesBlocked = loaded.readOnly
        self.ledgerWarning = loaded.warning
    }

    public func warning() -> String? { ledgerWarning }
    public func isReadOnly() -> Bool { writesBlocked }

    // MARK: Reads

    public func allCollections() -> [KnowledgeCollection] {
        collections.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func documentSummaries(limit: Int) -> [KnowledgeDocumentSummary] {
        let bounded = min(max(limit, 1), KnowledgeLimits.maximumDocuments)
        return documents
            .sorted { $0.importedAt > $1.importedAt }
            .prefix(bounded)
            .map(\.summary)
    }

    public func document(_ id: String) -> KnowledgeDocument? {
        documents.first { $0.id == id }
    }

    // MARK: Collections

    @discardableResult
    public func createCollection(id: String, name: String, summary: String) throws -> KnowledgeCollection {
        try refuseIfBlocked()
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedID.isEmpty, trimmedID.count <= 64,
              trimmedID.unicodeScalars.allSatisfy({ KnowledgeLimits.collectionIDCharacters.contains($0) }) else {
            throw KnowledgeError.invalidRequest("集合 id 须为 1–64 位小写字母/数字/._- / collection id must be 1–64 chars of [a-z0-9._-]")
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.count <= KnowledgeLimits.maximumNameLength else {
            throw KnowledgeError.invalidRequest("集合名须为 1–\(KnowledgeLimits.maximumNameLength) 字符 / collection name must be 1–\(KnowledgeLimits.maximumNameLength) characters")
        }
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedSummary.count <= KnowledgeLimits.maximumSummaryLength else {
            throw KnowledgeError.invalidRequest("集合说明超长 / collection summary is too long")
        }
        let now = clock()
        let collection = KnowledgeCollection(
            id: trimmedID, name: trimmedName, summary: trimmedSummary,
            createdAt: now, updatedAt: now)
        var next = collections
        var result = collection
        if let index = next.firstIndex(where: { $0.id == trimmedID }) {
            result.createdAt = next[index].createdAt
            next[index] = result
        } else {
            guard next.count < KnowledgeLimits.maximumCollections else {
                throw KnowledgeError.limitExceeded(
                    "最多 \(KnowledgeLimits.maximumCollections) 个集合 / at most \(KnowledgeLimits.maximumCollections) collections")
            }
            next.append(result)
        }
        try persist(collections: next, documents: documents)
        collections = next
        return result
    }

    // MARK: Import

    @discardableResult
    public func importText(collectionID: String, title: String?, text: String,
                           source: String, origin: String) throws -> KnowledgeDocument {
        try refuseIfBlocked()
        let collection = try liveCollection(collectionID)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KnowledgeError.invalidRequest("文档内容为空 / the document text is empty")
        }
        guard trimmed.count <= KnowledgeLimits.maximumDocumentCharacters else {
            throw KnowledgeError.limitExceeded(
                "文档超过 \(KnowledgeLimits.maximumDocumentCharacters) 字符上限 / document exceeds the character cap")
        }
        let totalCharacters = documents.reduce(0) { $0 + $1.characterCount }
        guard totalCharacters + trimmed.count <= KnowledgeLimits.maximumTotalCharacters else {
            throw KnowledgeError.limitExceeded(
                "知识库总量将超过 \(KnowledgeLimits.maximumTotalCharacters) 字符上限 / the corpus would exceed its cap")
        }
        guard documents.count < KnowledgeLimits.maximumDocuments else {
            throw KnowledgeError.limitExceeded(
                "最多 \(KnowledgeLimits.maximumDocuments) 篇文档 / at most \(KnowledgeLimits.maximumDocuments) documents")
        }
        let digest = Digest.sha256Hex(trimmed)
        if let existing = documents.first(where: { $0.collectionID == collection.id && $0.contentSHA256 == digest }) {
            throw KnowledgeError.duplicate(
                "相同内容已存在 / identical content already imported: \(existing.id)")
        }
        let resolvedTitle = try Self.validTitle(title, origin: origin)
        let resolvedOrigin = String(origin.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(KnowledgeLimits.maximumOriginLength))
        guard !resolvedOrigin.isEmpty else {
            throw KnowledgeError.invalidRequest("来源标签为空 / origin label is empty")
        }
        let document = KnowledgeDocument(
            id: UUID().uuidString,
            collectionID: collection.id,
            title: resolvedTitle,
            source: source,
            origin: resolvedOrigin,
            contentSHA256: digest,
            characterCount: trimmed.count,
            importedAt: clock(),
            chunks: KnowledgeIndex.chunk(trimmed))
        var nextCollections = collections
        if let index = nextCollections.firstIndex(where: { $0.id == collection.id }) {
            nextCollections[index].updatedAt = clock()
        }
        try persist(collections: nextCollections, documents: documents + [document])
        collections = nextCollections
        documents.append(document)
        return document
    }

    /// Text file or PDF bytes, dispatched by the filename's extension. Bytes
    /// over the upload cap are refused before any parsing happens.
    @discardableResult
    public func importFile(collectionID: String, filename: String, data: Data) throws -> KnowledgeDocument {
        guard data.count <= KnowledgeLimits.maximumUploadBytes else {
            throw KnowledgeError.limitExceeded(
                "文件超过 \(KnowledgeLimits.maximumUploadBytes) 字节上限 / file exceeds the upload cap")
        }
        let base = (filename as NSString).lastPathComponent
        let ext = (base as NSString).pathExtension.lowercased()
        guard !base.isEmpty else {
            throw KnowledgeError.invalidRequest("文件名为空 / filename is empty")
        }
        if ext == KnowledgeLimits.pdfExtension {
            let text = try Self.extractPDFText(data)
            return try importText(collectionID: collectionID, title: base, text: text,
                                  source: "pdf", origin: base)
        }
        guard KnowledgeLimits.textExtensions.contains(ext) else {
            throw KnowledgeError.unsupportedFile(
                "不支持的文件类型 .\(ext) / unsupported file type; allowed: \(KnowledgeLimits.textExtensions.sorted().joined(separator: ", ")), pdf")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw KnowledgeError.unsupportedFile("文件不是 UTF-8 文本 / the file is not UTF-8 text")
        }
        return try importText(collectionID: collectionID, title: base, text: text,
                              source: "file", origin: base)
    }

    /// Depth-1 folder import: only regular files with a whitelisted extension,
    /// never through a symlink, count and size bounded. Duplicates are skipped
    /// with a warning instead of failing the batch.
    public func importFolder(collectionID: String, path: String) throws -> (imported: Int, skipped: Int, warnings: [String]) {
        try refuseIfBlocked()
        let collection = try liveCollection(collectionID)
        let resolved = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolved.isEmpty else {
            throw KnowledgeError.invalidRequest("目录路径为空 / folder path is empty")
        }
        let folder = URL(fileURLWithPath: resolved).standardizedFileURL
        var status = stat()
        let present = folder.withUnsafeFileSystemRepresentation { lstat($0, &status) == 0 }
        guard present, status.st_mode & S_IFMT == S_IFDIR else {
            throw KnowledgeError.folderRefused("不是目录或不可访问 / not an accessible directory")
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                .filter { !$0.hasPrefix(".") }
                .sorted()
        } catch {
            throw KnowledgeError.folderRefused("目录不可读 / the folder could not be read: \(error.localizedDescription)")
        }
        guard names.count <= KnowledgeLimits.maximumFolderFiles * 10 else {
            throw KnowledgeError.folderRefused("目录项目过多 / too many entries in the folder")
        }
        var imported = 0
        var skipped = 0
        var warnings: [String] = []
        for name in names {
            guard imported < KnowledgeLimits.maximumFolderFiles else {
                warnings.append("达到 \(KnowledgeLimits.maximumFolderFiles) 个文件上限，其余未导入 / file cap reached")
                break
            }
            let fileURL = folder.appendingPathComponent(name)
            var fileStatus = stat()
            let filePresent = fileURL.withUnsafeFileSystemRepresentation { lstat($0, &fileStatus) == 0 }
            guard filePresent else { continue }
            let type = fileStatus.st_mode & S_IFMT
            guard type == S_IFREG else {
                if type != S_IFDIR { skipped += 1 }
                continue
            }
            let ext = (name as NSString).pathExtension.lowercased()
            guard ext == KnowledgeLimits.pdfExtension || KnowledgeLimits.textExtensions.contains(ext) else {
                skipped += 1
                continue
            }
            guard Int(fileStatus.st_size) <= KnowledgeLimits.maximumFolderFileBytes else {
                skipped += 1
                warnings.append("\(name) 超过单文件上限，已跳过 / skipped: over the per-file cap")
                continue
            }
            do {
                let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
                _ = try importFile(collectionID: collection.id, filename: name, data: data)
                imported += 1
            } catch let error as KnowledgeError {
                if case .duplicate = error {
                    skipped += 1
                    continue
                }
                skipped += 1
                warnings.append("\(name): \(error.description)")
            } catch {
                skipped += 1
                warnings.append("\(name): \(error.localizedDescription)")
            }
        }
        return (imported, skipped, Array(warnings.prefix(20)))
    }

    // MARK: Search

    public func search(query: String, collectionID: String?, limit: Int) throws -> [KnowledgeSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KnowledgeError.invalidRequest("查询为空 / the query is empty")
        }
        guard trimmed.count <= KnowledgeLimits.maximumQueryLength else {
            throw KnowledgeError.invalidRequest("查询超过 \(KnowledgeLimits.maximumQueryLength) 字符 / query is too long")
        }
        if let collectionID, !collectionID.isEmpty {
            guard collections.contains(where: { $0.id == collectionID }) else {
                throw KnowledgeError.unknownCollection(collectionID)
            }
        }
        let scope = documents.filter { collectionID == nil || collectionID == "" || $0.collectionID == collectionID }
        let queryTokens = KnowledgeIndex.tokens(in: trimmed)
        guard !queryTokens.isEmpty else { return [] }

        var documentFrequency: [String: Int] = [:]
        var chunkTokens: [String: [String]] = [:]
        var totalChunks = 0
        for document in scope {
            for chunk in document.chunks {
                let tokens = KnowledgeIndex.tokens(in: chunk.text)
                chunkTokens[document.id + "#" + String(chunk.index)] = tokens
                totalChunks += 1
                for token in Set(tokens) { documentFrequency[token, default: 0] += 1 }
            }
        }

        let querySet = Set(queryTokens)
        var hits: [KnowledgeSearchHit] = []
        for document in scope {
            for chunk in document.chunks {
                guard let tokens = chunkTokens[document.id + "#" + String(chunk.index)] else { continue }
                guard tokens.contains(where: { querySet.contains($0) }) else { continue }
                let score = KnowledgeIndex.score(
                    query: queryTokens, chunk: tokens,
                    documentFrequency: documentFrequency, totalChunks: totalChunks)
                guard score > 0 else { continue }
                hits.append(KnowledgeSearchHit(
                    documentID: document.id,
                    collectionID: document.collectionID,
                    title: document.title,
                    chunkIndex: chunk.index,
                    snippet: KnowledgeIndex.snippet(of: chunk.text, matching: queryTokens),
                    score: score))
            }
        }
        let bounded = min(max(limit, 1), KnowledgeLimits.maximumSearchLimit)
        return hits
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.documentID < rhs.documentID
            }
            .prefix(bounded)
            .map { $0 }
    }

    // MARK: Delete / erase

    /// `true` only when the document existed and is now gone.
    public func remove(documentID: String) throws -> Bool {
        try refuseIfBlocked()
        guard let index = documents.firstIndex(where: { $0.id == documentID }) else { return false }
        var next = documents
        next.remove(at: index)
        try persist(collections: collections, documents: next)
        documents = next
        return true
    }

    /// Erases one collection (with its documents) or everything when `nil`.
    /// Returns the number of documents removed.
    public func erase(collectionID: String?) throws -> Int {
        try refuseIfBlocked()
        var nextDocuments = documents
        var nextCollections = collections
        let removed: Int
        if let collectionID {
            guard collections.contains(where: { $0.id == collectionID }) else {
                throw KnowledgeError.unknownCollection(collectionID)
            }
            let before = nextDocuments.count
            nextDocuments.removeAll { $0.collectionID == collectionID }
            nextCollections.removeAll { $0.id == collectionID }
            removed = before - nextDocuments.count
        } else {
            removed = nextDocuments.count
            nextDocuments = []
            nextCollections = []
        }
        try persist(collections: nextCollections, documents: nextDocuments)
        collections = nextCollections
        documents = nextDocuments
        return removed
    }

    // MARK: Internals

    private func liveCollection(_ id: String) throws -> KnowledgeCollection {
        guard let collection = collections.first(where: { $0.id == id }) else {
            throw KnowledgeError.unknownCollection(id)
        }
        return collection
    }

    private func refuseIfBlocked() throws {
        guard !writesBlocked else {
            throw KnowledgeError.ledgerReadOnly(
                "知识库账本为只读 / the knowledge ledger is read-only: \(ledgerWarning ?? "unknown reason")")
        }
    }

    private func persist(collections nextCollections: [KnowledgeCollection],
                         documents nextDocuments: [KnowledgeDocument]) throws {
        do {
            try ledger.save(DocumentsDocument(collections: nextCollections, documents: nextDocuments))
        } catch {
            throw KnowledgeError.persistence("写入知识库失败 / could not persist the knowledge ledger: \(error)")
        }
    }

    private static func validTitle(_ title: String?, origin: String) throws -> String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? origin : trimmed
        let bounded = String(base.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(KnowledgeLimits.maximumTitleLength))
        guard !bounded.isEmpty else {
            throw KnowledgeError.invalidRequest("标题为空 / title is empty")
        }
        return bounded
    }

    /// PDF text via PDFKit: page-bounded, character-bounded, temp file 0600.
    private static func extractPDFText(_ data: Data) throws -> String {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-kb-\(UUID().uuidString).pdf")
        guard FileManager.default.createFile(
            atPath: temporary.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]) else {
            throw KnowledgeError.persistence("无法创建临时文件 / could not create a temp file for the PDF")
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let pdf = PDFDocument(url: temporary) else {
            throw KnowledgeError.unsupportedFile("PDF 无法解析 / the PDF could not be parsed")
        }
        let maximumPages = min(pdf.pageCount, 400)
        var text = ""
        for index in 0..<maximumPages {
            guard let page = pdf.page(at: index), let pageText = page.string else { continue }
            if text.count + pageText.count > KnowledgeLimits.maximumDocumentCharacters { break }
            text += pageText + "\n\n"
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KnowledgeError.unsupportedFile("PDF 没有可提取的文本 / the PDF carries no extractable text")
        }
        return trimmed
    }
}
