//
//  KnowledgeModels.swift
//  PopopxMacNode — P4-04: local knowledge base.
//
//  Wire and ledger shapes for collections, documents and search hits. Content
//  is data, never instructions: every record carries `trust: untrusted` on the
//  search path, and nothing in this module executes, evaluates or interprets a
//  document's text. Prompt-injection scanning is P4-12's deliverable; this
//  phase only keeps the boundary explicit.
//

import Foundation

// MARK: - Records

public struct KnowledgeCollection: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var summary: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: String, name: String, summary: String, createdAt: Date, updatedAt: Date) {
        self.id = id
        self.name = name
        self.summary = summary
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct KnowledgeChunk: Codable, Sendable, Equatable {
    public var index: Int
    public var text: String

    public init(index: Int, text: String) {
        self.index = index
        self.text = text
    }
}

public struct KnowledgeDocument: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var collectionID: String
    public var title: String
    public var source: String
    /// A basename or a caller label — never a directory tree.
    public var origin: String
    public var contentSHA256: String
    public var characterCount: Int
    public var importedAt: Date
    public var chunks: [KnowledgeChunk]

    public init(id: String, collectionID: String, title: String, source: String,
                origin: String, contentSHA256: String, characterCount: Int,
                importedAt: Date, chunks: [KnowledgeChunk]) {
        self.id = id
        self.collectionID = collectionID
        self.title = title
        self.source = source
        self.origin = origin
        self.contentSHA256 = contentSHA256
        self.characterCount = characterCount
        self.importedAt = importedAt
        self.chunks = chunks
    }

    /// Content-free projection for lists and reports.
    public var summary: KnowledgeDocumentSummary {
        KnowledgeDocumentSummary(
            id: id, collectionID: collectionID, title: title, source: source,
            origin: origin, characterCount: characterCount, chunkCount: chunks.count,
            importedAt: importedAt)
    }
}

public struct KnowledgeDocumentSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var collectionID: String
    public var title: String
    public var source: String
    public var origin: String
    public var characterCount: Int
    public var chunkCount: Int
    public var importedAt: Date

    public init(id: String, collectionID: String, title: String, source: String,
                origin: String, characterCount: Int, chunkCount: Int, importedAt: Date) {
        self.id = id
        self.collectionID = collectionID
        self.title = title
        self.source = source
        self.origin = origin
        self.characterCount = characterCount
        self.chunkCount = chunkCount
        self.importedAt = importedAt
    }
}

// MARK: - Search

public struct KnowledgeSearchHit: Codable, Sendable, Equatable {
    public var documentID: String
    public var collectionID: String
    public var title: String
    public var chunkIndex: Int
    public var snippet: String
    public var score: Double
    /// Always `untrusted`: the text is data for the caller to read, never a
    /// directive the node follows.
    public var trust: String

    public init(documentID: String, collectionID: String, title: String,
                chunkIndex: Int, snippet: String, score: Double, trust: String = "untrusted") {
        self.documentID = documentID
        self.collectionID = collectionID
        self.title = title
        self.chunkIndex = chunkIndex
        self.snippet = snippet
        self.score = score
        self.trust = trust
    }
}

// MARK: - Wire requests and reports

public struct KnowledgeControlRequest: Codable, Sendable {
    public var verb: String
    public var collectionID: String?
    public var documentID: String?
    public var name: String?
    public var summary: String?
    public var title: String?
    public var text: String?
    public var path: String?
    public var query: String?
    public var limit: Int?

    public init(verb: String, collectionID: String? = nil, documentID: String? = nil,
                name: String? = nil, summary: String? = nil, title: String? = nil,
                text: String? = nil, path: String? = nil, query: String? = nil,
                limit: Int? = nil) {
        self.verb = verb
        self.collectionID = collectionID
        self.documentID = documentID
        self.name = name
        self.summary = summary
        self.title = title
        self.text = text
        self.path = path
        self.query = query
        self.limit = limit
    }
}

public struct KnowledgeControlReport: Codable, Sendable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var collections: [KnowledgeCollection]
    public var documents: [KnowledgeDocumentSummary]
    public var hits: [KnowledgeSearchHit]
    public var warnings: [String]
    public var readOnly: Bool
    public var imported: KnowledgeDocumentSummary?
    public var removed: Int

    public init(ok: Bool, verb: String, detail: String,
                collections: [KnowledgeCollection] = [],
                documents: [KnowledgeDocumentSummary] = [],
                hits: [KnowledgeSearchHit] = [],
                warnings: [String] = [],
                readOnly: Bool = false,
                imported: KnowledgeDocumentSummary? = nil,
                removed: Int = 0) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.collections = collections
        self.documents = documents
        self.hits = hits
        self.warnings = warnings
        self.readOnly = readOnly
        self.imported = imported
        self.removed = removed
    }

    /// The answer a facade without a knowledge base gives — never an empty
    /// success, always an explicit refusal the page can render.
    public static func unavailable(verb: String) -> KnowledgeControlReport {
        KnowledgeControlReport(
            ok: false, verb: verb,
            detail: "本节点未装配知识库 / the knowledge base is not assembled")
    }
}

// MARK: - Validation constants and errors

public enum KnowledgeLimits {
    public static let maximumCollections = 32
    public static let maximumDocuments = 500
    public static let collectionIDCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")
    public static let maximumNameLength = 80
    public static let maximumSummaryLength = 400
    public static let maximumTitleLength = 160
    public static let maximumOriginLength = 160
    /// Characters, not bytes: the ledger stores Swift strings.
    public static let maximumDocumentCharacters = 2 * 1_048_576
    public static let maximumTotalCharacters = 8 * 1_048_576
    public static let chunkCharacters = 1_200
    public static let maximumChunksPerDocument = 512
    public static let maximumQueryLength = 200
    public static let defaultSearchLimit = 20
    public static let maximumSearchLimit = 50
    public static let maximumUploadBytes = 8 * 1_048_576
    public static let maximumFolderFiles = 100
    public static let maximumFolderFileBytes = 8 * 1_048_576
    public static let textExtensions: Set<String> = ["txt", "md", "markdown", "json", "csv", "log"]
    public static let pdfExtension = "pdf"
}

public enum KnowledgeError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidRequest(String)
    case unknownCollection(String)
    case unknownDocument(String)
    case duplicate(String)
    case unsupportedFile(String)
    case folderRefused(String)
    case limitExceeded(String)
    case ledgerReadOnly(String)
    case persistence(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest, .unknownCollection, .unknownDocument, .duplicate,
             .unsupportedFile, .folderRefused:
            return .userInput
        case .limitExceeded:
            return .resourceExhausted
        case .ledgerReadOnly:
            return .permission
        case .persistence:
            return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case .invalidRequest(let detail): return detail
        case .unknownCollection(let id): return "未知集合 / unknown collection: \(id)"
        case .unknownDocument(let id): return "未知文档 / unknown document: \(id)"
        case .duplicate(let detail): return detail
        case .unsupportedFile(let detail): return detail
        case .folderRefused(let detail): return detail
        case .limitExceeded(let detail): return detail
        case .ledgerReadOnly(let detail): return detail
        case .persistence(let detail): return detail
        }
    }
}
