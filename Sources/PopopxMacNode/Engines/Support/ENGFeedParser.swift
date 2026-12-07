//
//  ENGFeedParser.swift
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

// MARK: - Feed parsing

/// One RSS/Atom entry after parsing and normalisation.
public struct ENGFeedItem: Sendable, Equatable {
    public var title: String
    public var link: String
    public var summary: String
    public var publishedAt: Date?
    public var feed: String
    public var id: String { Digest.short(Data((link + title).utf8), length: 16) }
}

/// Hand-written RSS 2.0 / Atom parser. Foundation's `XMLParser` is the only XML
/// in the package — the brief forbids third-party dependencies, and feeds are
/// shallow enough that a delegate with a small element stack is less code than
/// an XPath binding would be.
///
/// Entities arrive decoded from `XMLParser`; descriptions are frequently
/// double-encoded HTML, so `ENGFeedItem` text is run through a tag stripper and
/// the handful of named entities feeds actually use.
public final class ENGFeedParser: NSObject, XMLParserDelegate {
    private var items: [ENGFeedItem] = []
    private var stack: [String] = []
    private var text = ""
    private var current: ENGFeedItem?
    private var depth = 0
    private var inItem = false
    private let feed: String

    public init(feed: String) {
        self.feed = feed
        super.init()
    }

    public static func parse(data: Data, feed: String, limit: Int = 64) -> [ENGFeedItem] {
        let parser = XMLParser(data: data)
        let delegate = ENGFeedParser(feed: feed)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()
        return Array(delegate.results.prefix(max(1, limit)))
    }

    public var results: [ENGFeedItem] { items.filter { !$0.title.isEmpty } }

    public func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        depth += 1
        stack.append(elementName)
        let lowered = elementName.lowercased()
        if lowered == "item" || lowered == "entry" {
            inItem = true
            current = ENGFeedItem(title: "", link: "", summary: "", publishedAt: nil, feed: feed)
            text = ""
            return
        }
        guard inItem else { return }
        switch lowered {
        case "title", "link", "description", "summary", "content", "pubdate", "published",
             "updated", "dc:date", "category":
            text = ""
        case "id":
            text = ""
        default:
            break
        }
        if lowered == "link", let href = attributeDict["href"], current?.link.isEmpty == true {
            current?.link = href.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inItem else { return }
        text += string
    }

    public func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let lowered = elementName.lowercased()
        if !stack.isEmpty { stack.removeLast() }
        depth = max(0, depth - 1)
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        guard inItem, var item = current else {
            if lowered == "item" || lowered == "entry" {
                if let finished = current { items.append(finished) }
                current = nil
                inItem = false
            }
            return
        }
        switch lowered {
        case "title":
            item.title = Self.stripHTML(content)
        case "link":
            if item.link.isEmpty { item.link = Self.stripHTML(content) }
        case "description", "summary", "content", "content:encoded":
            let cleaned = Self.stripHTML(content)
            if cleaned.count > item.summary.count { item.summary = String(cleaned.prefix(600)) }
        case "pubdate", "published", "updated", "dc:date":
            if item.publishedAt == nil { item.publishedAt = Self.parseDate(content) }
        default:
            break
        }
        current = item
        if lowered == "item" || lowered == "entry" {
            items.append(item)
            current = nil
            inItem = false
        }
    }

    public func parser(_ parser: XMLParser, foundIgnorableWhitespace whitespaceString: String) {
        // Whitespace between elements is meaningful inside `<title>` in some
        // feeds; deliberately not treated as a terminator.
    }

    public static func parseDate(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rfc = DateFormatter()
        rfc.locale = Locale(identifier: "en_US_POSIX")
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "yyyy-MM-dd'T'HH:mm:ssZZZZZ",
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd"
        ] {
            rfc.dateFormat = format
            if let date = rfc.date(from: trimmed) { return date }
        }
        return Date.ppxFromISO8601(trimmed)
    }

    /// Removes markup without pulling in `NSAttributedString` document
    /// handling, which would resolve remote images during de-identification.
    public static func stripHTML(_ text: String) -> String {
        var output = text
        output = output.replacingOccurrences(of: "<!\\[CDATA\\[", with: "", options: .regularExpression)
        output = output.replacingOccurrences(of: "\\]\\]>", with: "", options: .regularExpression)
        output = output.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (entity, replacement) in [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&apos;", "'"), ("&nbsp;", " "), ("&#39;", "'"), ("&#x27;", "'")
        ] {
            output = output.replacingOccurrences(of: entity, with: replacement)
        }
        output = output.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Token set for near-duplicate detection between syndicated feeds.
    public static func tokens(_ text: String) -> Set<String> {
        Set(text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count > 3 })
    }

    public static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let intersection = a.intersection(b).count
        let union = a.union(b).count
        return union == 0 ? 0 : Double(intersection) / Double(union)
    }
}
