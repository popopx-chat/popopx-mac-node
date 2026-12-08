//
//  KnowledgeControlHandler.swift
//  PopopxMacNode — P4-04: the verb surface over `KnowledgeStore`.
//
//  Mirrors `WorkflowCoordinator.control`: the server and facade speak reports,
//  the store speaks throws, and this file is the one place the two meet. A
//  failed call still answers with the fresh ledger state, so the page never
//  has to guess what happened to the list it is showing.
//

import Foundation

public struct KnowledgeControlHandler: Sendable {
    private let store: KnowledgeStore
    /// How many document summaries a report carries back. Bounded by the
    /// store's own cap; the console renders the newest ones.
    private static let reportDocumentLimit = 200

    public init(store: KnowledgeStore) {
        self.store = store
    }

    public func control(_ request: KnowledgeControlRequest) async -> KnowledgeControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        do {
            switch verb {
            case "list":
                return try await listReport(verb: verb, detail: "已列出知识库 / knowledge base listed")
            case "createcollection":
                guard let id = request.collectionID, !id.isEmpty else {
                    throw KnowledgeError.invalidRequest("collectionID 必填 / collectionID is required")
                }
                let collection = try await store.createCollection(
                    id: id, name: request.name ?? "", summary: request.summary ?? "")
                return try await listReport(
                    verb: verb,
                    detail: "集合已保存 / collection saved: \(collection.id)")
            case "import":
                guard let id = request.collectionID, !id.isEmpty else {
                    throw KnowledgeError.invalidRequest("collectionID 必填 / collectionID is required")
                }
                guard let text = request.text else {
                    throw KnowledgeError.invalidRequest("text 必填 / text is required")
                }
                let document = try await store.importText(
                    collectionID: id, title: request.title, text: text,
                    source: "text", origin: request.title ?? "console")
                var report = try await listReport(
                    verb: verb,
                    detail: "已导入 / imported: \(document.title)（\(document.characterCount) 字符）")
                report.imported = document.summary
                return report
            case "importfolder":
                guard let id = request.collectionID, !id.isEmpty else {
                    throw KnowledgeError.invalidRequest("collectionID 必填 / collectionID is required")
                }
                guard let path = request.path, !path.isEmpty else {
                    throw KnowledgeError.invalidRequest("path 必填 / path is required")
                }
                let outcome = try await store.importFolder(collectionID: id, path: path)
                var report = try await listReport(
                    verb: verb,
                    detail: "目录导入完成：\(outcome.imported) 篇，跳过 \(outcome.skipped) 项 / folder import: \(outcome.imported) imported, \(outcome.skipped) skipped")
                report.warnings = outcome.warnings
                return report
            case "search":
                guard let query = request.query else {
                    throw KnowledgeError.invalidRequest("query 必填 / query is required")
                }
                guard let id = request.collectionID, !id.isEmpty else {
                    throw KnowledgeError.invalidRequest("collectionID 必填 / collectionID is required")
                }
                let hits = try await store.search(
                    query: query, collectionID: id,
                    limit: request.limit ?? KnowledgeLimits.defaultSearchLimit)
                var report = try await listReport(
                    verb: verb, detail: "命中 \(hits.count) 个片段 / \(hits.count) chunk(s) matched")
                report.hits = hits
                return report
            case "remove":
                guard let documentID = request.documentID, !documentID.isEmpty else {
                    throw KnowledgeError.invalidRequest("documentID 必填 / documentID is required")
                }
                let removed = try await store.remove(documentID: documentID)
                var report = try await listReport(
                    verb: verb,
                    detail: removed
                        ? "文档已删除 / document removed: \(documentID)"
                        : "未找到该文档 / document not found: \(documentID)")
                report.ok = removed
                report.removed = removed ? 1 : 0
                return report
            case "erase":
                let id = (request.collectionID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let removed = try await store.erase(collectionID: id.isEmpty ? nil : id)
                var report = try await listReport(
                    verb: verb,
                    detail: id.isEmpty
                        ? "知识库已全部清空，删除 \(removed) 篇文档 / the whole knowledge base was erased"
                        : "集合已删除，移除 \(removed) 篇文档 / collection erased")
                report.removed = removed
                return report
            default:
                return KnowledgeControlReport(
                    ok: false, verb: verb,
                    detail: "未知知识库指令 / unknown knowledge verb: \(verb)",
                    readOnly: await store.isReadOnly())
            }
        } catch let error as KnowledgeError {
            return await failure(verb: verb, detail: error.description)
        } catch {
            return await failure(verb: verb, detail: String(describing: error))
        }
    }

    public func upload(collectionID: String, filename: String, data: Data) async -> KnowledgeControlReport {
        do {
            let document = try await store.importFile(
                collectionID: collectionID, filename: filename, data: data)
            var report = try await listReport(
                verb: "import",
                detail: "已导入 / imported: \(document.title)（\(document.characterCount) 字符）")
            report.imported = document.summary
            return report
        } catch let error as KnowledgeError {
            return await failure(verb: "import", detail: error.description)
        } catch {
            return await failure(verb: "import", detail: String(describing: error))
        }
    }

    // MARK: Internals

    private func listReport(verb: String, detail: String) async throws -> KnowledgeControlReport {
        let readOnly = await store.isReadOnly()
        let warning = await store.warning()
        return KnowledgeControlReport(
            ok: true,
            verb: verb,
            detail: detail,
            collections: await store.allCollections(),
            documents: await store.documentSummaries(limit: Self.reportDocumentLimit),
            warnings: warning.map { [$0] } ?? [],
            readOnly: readOnly
        )
    }

    private func failure(verb: String, detail: String) async -> KnowledgeControlReport {
        let readOnly = await store.isReadOnly()
        let warning = await store.warning()
        return KnowledgeControlReport(
            ok: false,
            verb: verb,
            detail: detail,
            collections: await store.allCollections(),
            documents: await store.documentSummaries(limit: Self.reportDocumentLimit),
            warnings: warning.map { [$0] } ?? [],
            readOnly: readOnly
        )
    }
}
