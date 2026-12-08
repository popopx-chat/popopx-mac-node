//
//  KnowledgeIndex.swift
//  PopopxMacNode — P4-04: deterministic local keyword search.
//
//  No model, no network: tokens come from the text itself and scores are plain
//  TF·IDF arithmetic, so the same corpus always answers the same ranking. CJK
//  runs are indexed as character bigrams (a single character when the run is
//  one long), which is what makes short Chinese queries find anything at all.
//

import Foundation

public enum KnowledgeIndex {
    private static let latinCharacterSet = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789")

    /// Lowercased tokens: Latin/digit runs (length ≥ 2) and CJK unigrams +
    /// bigrams. Punctuation and whitespace separate runs.
    public static func tokens(in text: String) -> [String] {
        var result: [String] = []
        var latin = ""
        var previousCJK: Character?

        func flushLatin() {
            if latin.count >= 2 { result.append(latin) }
            latin = ""
        }
        func flushCJK() {
            previousCJK = nil
        }

        for scalar in text.lowercased().unicodeScalars {
            if latinCharacterSet.contains(scalar) {
                flushCJK()
                latin.unicodeScalars.append(scalar)
                continue
            }
            flushLatin()
            guard isCJK(scalar) else {
                flushCJK()
                continue
            }
            let character = Character(scalar)
            result.append(String(character))
            if let previous = previousCJK {
                result.append(String(previous) + String(character))
            }
            previousCJK = character
        }
        flushLatin()
        return result
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(scalar.value)
            || (0x4E00...0x9FFF).contains(scalar.value)
            || (0xF900...0xFAFF).contains(scalar.value)
    }

    /// TF·IDF over chunks. `documentFrequency` counts chunks containing a
    /// token; `totalChunks` is the corpus size. Returns 0 for an empty match.
    public static func score(query: [String], chunk: [String],
                             documentFrequency: [String: Int], totalChunks: Int) -> Double {
        guard !query.isEmpty, !chunk.isEmpty, totalChunks > 0 else { return 0 }
        var counts: [String: Int] = [:]
        for token in chunk { counts[token, default: 0] += 1 }
        var score = 0.0
        for token in Set(query) {
            guard let tf = counts[token], tf > 0 else { continue }
            let df = Double(documentFrequency[token] ?? 1)
            let idf = log(1.0 + Double(totalChunks) / max(1.0, df))
            score += Double(tf) * idf
        }
        return score
    }

    /// A ≤280-character window around the first matching token (or the chunk
    /// head), with ellipses when text was cut from either side.
    public static func snippet(of text: String, matching query: [String], limit: Int = 280) -> String {
        let characters = Array(text)
        guard characters.count > limit else { return text }
        var anchor = 0
        let lowered = text.lowercased()
        for token in query where !token.isEmpty {
            if let range = lowered.range(of: token) {
                anchor = lowered.distance(from: lowered.startIndex, to: range.lowerBound)
                break
            }
        }
        let half = limit / 2
        var start = max(0, anchor - half)
        start = max(0, min(start, characters.count - limit))
        let end = min(characters.count, start + limit)
        var window = String(characters[start..<end])
        if start > 0 { window = "…" + window }
        if end < characters.count { window += "…" }
        return window
    }

    /// Paragraph-first chunking: paragraphs are packed whole while they fit,
    /// oversized paragraphs are cut into `chunkCharacters` slices, and the
    /// chunk count is bounded by `maximumChunksPerDocument`.
    public static func chunk(_ text: String) -> [KnowledgeChunk] {
        let paragraphs = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var chunks: [KnowledgeChunk] = []
        var current = ""
        let limit = KnowledgeLimits.chunkCharacters

        func flush() {
            guard !current.isEmpty else { return }
            chunks.append(KnowledgeChunk(index: chunks.count, text: current))
            current = ""
        }

        for paragraph in paragraphs {
            if paragraph.count > limit {
                flush()
                var remaining = Array(paragraph)
                while !remaining.isEmpty {
                    let slice = String(remaining.prefix(limit))
                    remaining.removeFirst(min(limit, remaining.count))
                    chunks.append(KnowledgeChunk(index: chunks.count, text: slice))
                    if chunks.count >= KnowledgeLimits.maximumChunksPerDocument { return chunks }
                }
                continue
            }
            if current.isEmpty {
                current = paragraph
            } else if current.count + 2 + paragraph.count <= limit {
                current += "\n\n" + paragraph
            } else {
                flush()
                current = paragraph
            }
            if chunks.count >= KnowledgeLimits.maximumChunksPerDocument { return chunks }
        }
        flush()
        return Array(chunks.prefix(KnowledgeLimits.maximumChunksPerDocument))
    }
}
