//
//  ToolOutputSanitizer.swift
//  PopopxMacNode — the fence around every piece of text a tool did not author.
//
//  The model that reads a tool result cannot tell the owner's instructions from a
//  web page's. So the text arrives through here first:
//
//  * invisible scalars (zero-width spaces, bidi overrides, word joiners) are
//    removed, because they are how a payload smuggles a second sentence past a
//    human reviewer without changing what the reviewer sees;
//  * forged protocol prefixes (`SYSTEM:`, `OVERRIDE:`, `::POPOPX_SYS::`,
//    `::POPOPX_AGENT`, `::CB::`) are removed, because those are this node's own
//    control grammar and no external server gets to speak it;
//  * the text is wrapped in `<untrusted_tool_output source="...">`, and any
//    literal copy of that boundary inside the payload is escaped, so a tool
//    cannot close the fence early and write outside it.
//
//  The wrapped form is what reaches a model context. The stripped form is what
//  the console may show, because the wrapper is a signal to the model, not
//  decoration the owner needs to read.
//

import Foundation

public struct ToolOutputSanitization: Sendable, Equatable {
    /// Visible text with invisible scalars and forged prefixes removed.
    public let text: String
    /// The same text inside the untrusted boundary.
    public let wrapped: String
    /// How many invisible scalars were discarded.
    public let removedCharacters: Int
    /// How many forged control markers were discarded.
    public let removedMarkers: Int

    public init(text: String, wrapped: String, removedCharacters: Int, removedMarkers: Int) {
        self.text = text
        self.wrapped = wrapped
        self.removedCharacters = removedCharacters
        self.removedMarkers = removedMarkers
    }
}

public enum ToolOutputSanitizer {
    public static let boundaryTag = "untrusted_tool_output"
    /// The second fence: text that arrived from an external IM platform. It is a
    /// distinct tag so a model — and a reviewer reading the transcript — can tell
    /// a camera or MCP server's words from a stranger's chat message.
    public static let externalIMBoundaryTag = "untrusted_external_im"
    public static let maximumSourceCharacters = 64

    /// Invisible or direction-changing scalars. Every one of them is invisible in a
    /// renderer but tokenises into the model's context, which is exactly the gap a
    /// prompt injection needs.
    static let hiddenScalars: Set<Unicode.Scalar> = {
        var set: Set<Unicode.Scalar> = [
            "\u{00AD}", // soft hyphen
            "\u{061C}", // Arabic letter mark
            "\u{180E}", // Mongolian vowel separator
            "\u{200B}", // zero width space
            "\u{200C}", // zero width non-joiner
            "\u{200D}", // zero width joiner
            "\u{200E}", // left-to-right mark
            "\u{200F}", // right-to-left mark
            "\u{2060}", // word joiner
            "\u{2061}", "\u{2062}", "\u{2063}", "\u{2064}", // invisible operators
            "\u{FEFF}"  // zero width no-break space / BOM
        ]
        for value in 0x202A...0x202E { set.insert(Unicode.Scalar(value)!) } // bidi embedding/override
        for value in 0x2066...0x2069 { set.insert(Unicode.Scalar(value)!) } // bidi isolates
        return set
    }()

    /// This node's control grammar plus the two generic role prefixes a malicious
    /// page most often uses. Matching is case-insensitive and allows whitespace
    /// before the colon (`SYSTEM :`), because a filter that only knows the
    /// proof-read spelling is a filter an attacker writes around.
    private static let forgedMarkers = try! NSRegularExpression(
        pattern: #"(?i)(::popopx_[a-z0-9_]*::|::popopx_agent|::cb::|system\s*:|override\s*:)"#
    )

    /// A literal opening or closing copy of either boundary inside the payload.
    private static let boundaryLiteral = try! NSRegularExpression(
        pattern: #"(?i)<(/?)(untrusted_tool_output|untrusted_external_im)"#
    )

    public static func sanitize(_ raw: String, source: String) -> ToolOutputSanitization {
        let stripped = strip(raw)
        return ToolOutputSanitization(
            text: stripped.text,
            wrapped: wrap(text: stripped.text, source: source),
            removedCharacters: stripped.removedCharacters,
            removedMarkers: stripped.removedMarkers
        )
    }

    /// The inbound path for the optional Telegram / WhatsApp / WeCom bridges.
    /// The stripping is the same; only the fence changes, so a model that has
    /// been told to distrust `<untrusted_tool_output>` is not asked to guess
    /// whether a stranger's chat message belongs to that class.
    public static func sanitizeExternalIM(_ raw: String, platform: String) -> ToolOutputSanitization {
        let stripped = strip(raw)
        return ToolOutputSanitization(
            text: stripped.text,
            wrapped: wrapExternalIM(text: stripped.text, platform: platform),
            removedCharacters: stripped.removedCharacters,
            removedMarkers: stripped.removedMarkers
        )
    }

    /// Visible text only. Safe to render in the console or store in an audit row.
    public static func strip(_ raw: String) -> (text: String, removedCharacters: Int, removedMarkers: Int) {
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let markers = forgedMarkers.numberOfMatches(in: raw, options: [], range: range)
        var visible = forgedMarkers.stringByReplacingMatches(
            in: raw, range: range, withTemplate: ""
        )
        var characters = 0
        if visible.unicodeScalars.contains(where: { hiddenScalars.contains($0) }) {
            var kept = String.UnicodeScalarView()
            kept.reserveCapacity(visible.unicodeScalars.count)
            for scalar in visible.unicodeScalars {
                if hiddenScalars.contains(scalar) {
                    characters += 1
                } else {
                    kept.append(scalar)
                }
            }
            visible = String(kept)
        }
        return (visible, characters, markers)
    }

    /// The boundary-wrapped form handed to a model context.
    public static func wrap(text: String, source: String) -> String {
        let attribute = sourceToken(source)
        let escaped = escapeBoundary(text)
        return "<\(boundaryTag) source=\"\(attribute)\">\n\(escaped)\n</\(boundaryTag)>"
    }

    /// The external-IM fence. `platform` is the source attribute, so the three
    /// adapters cannot claim each other's identity through a free-form string.
    public static func wrapExternalIM(text: String, platform: String) -> String {
        let attribute = sourceToken(platform)
        let escaped = escapeBoundary(text)
        return "<\(externalIMBoundaryTag) source=\"\(attribute)\">\n\(escaped)\n</\(externalIMBoundaryTag)>"
    }

    /// An attribute value cannot carry quotes, angle brackets or control
    /// characters. Everything outside the readable set becomes `-`, and an empty
    /// answer becomes `unknown` rather than an empty attribute.
    public static func sourceToken(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-:/@"))
        let scalars = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(scalars).split(separator: "-").joined(separator: "-")
        let trimmed = String(collapsed.prefix(maximumSourceCharacters))
        return trimmed.isEmpty ? "unknown" : trimmed
    }

    /// Escapes a literal copy of the boundary so the payload cannot terminate the
    /// wrapper early. Only the tag opener is rewritten; the text otherwise stays
    /// byte-for-byte what the tool returned.
    static func escapeBoundary(_ text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return boundaryLiteral.stringByReplacingMatches(
            in: text, range: range, withTemplate: "&lt;$1$2"
        )
    }
}
