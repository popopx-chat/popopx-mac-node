//
//  ENGIndicator.swift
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

// MARK: - Health indicators

/// Reference-range parsing and comparison for the offline report reader. The
/// ranges are user text from `HealthConfig.referenceRanges` — things like
/// `90-120 mmHg`, `< 3.4 mmol/L`, `> 1.0 mmol/L` — so the parser is deliberately
/// tolerant and reports what it could not understand instead of guessing.
public enum ENGIndicator {
    public enum Verdict: String, Sendable {
        case low, normal, high, unknown

        public var glyph: String {
            switch self {
            case .low: return "↓"
            case .normal: return "✓"
            case .high: return "↑"
            case .unknown: return "?"
            }
        }
    }

    /// A parsed reference band. Deliberately not named `Range` — shadowing
    /// `Swift.Range` inside this enum broke every `Range(_, in:)` regex helper.
    public struct Band: Sendable {
        public let minimum: Double?
        public let maximum: Double?
        public let unit: String
        public let raw: String

        public func verdict(for value: Double) -> Verdict {
            if let minimum, value < minimum { return .low }
            if let maximum, value > maximum { return .high }
            if minimum == nil && maximum == nil { return .unknown }
            return .normal
        }

        public var display: String {
            switch (minimum, maximum) {
            case (let low?, let high?): return "\(trim(low))–\(trim(high)) \(unit)".trimmingCharacters(in: .whitespaces)
            case (nil, let high?): return "< \(trim(high)) \(unit)".trimmingCharacters(in: .whitespaces)
            case (let low?, nil): return "> \(trim(low)) \(unit)".trimmingCharacters(in: .whitespaces)
            default: return raw
            }
        }

        private func trim(_ value: Double) -> String {
            value == value.rounded() ? String(Int(value)) : String(format: "%.2f", value)
        }
    }

    public static func parseRange(_ text: String) -> Band {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let unit = trailingUnit(of: cleaned)
        let numericPortion = cleaned.replacingOccurrences(
            of: "[A-Za-z%°/]+[^0-9<>=−-]*$",
            with: "",
            options: .regularExpression
        )
        let numbers = extractNumbers(from: numericPortion.isEmpty ? cleaned : numericPortion)
        if cleaned.contains("–") || cleaned.contains("-") || cleaned.contains("—") {
            let parts = cleaned.split(whereSeparator: { $0 == "-" || $0 == "–" || $0 == "—" })
            let low = numbers.first
            let high = parts.count >= 2 ? extractNumbers(from: String(parts[1])).first : nil
            if let low, let high { return Band(minimum: min(low, high), maximum: max(low, high), unit: unit, raw: cleaned) }
        }
        if cleaned.contains("<") || cleaned.contains("≤") || cleaned.contains("小于") {
            return Band(minimum: nil, maximum: numbers.first, unit: unit, raw: cleaned)
        }
        if cleaned.contains(">") || cleaned.contains("≥") || cleaned.contains("大于") {
            return Band(minimum: numbers.first, maximum: nil, unit: unit, raw: cleaned)
        }
        if numbers.count >= 2 {
            return Band(minimum: numbers[0], maximum: numbers[1], unit: unit, raw: cleaned)
        }
        return Band(minimum: nil, maximum: numbers.first, unit: unit, raw: cleaned)
    }

    private static func trailingUnit(of text: String) -> String {
        let match = try? NSRegularExpression(pattern: "([A-Za-zµ%°/][A-Za-z0-9µ%°/\\.]*)\\s*$")
        guard let regex = match else { return "" }
        let range = NSRange(text.startIndex..., in: text)
        guard let found = regex.firstMatch(in: text, options: [], range: range),
              let unitRange = Swift.Range(found.range(at: 1), in: text) else { return "" }
        return String(text[unitRange])
    }

    private static func extractNumbers(from text: String) -> [Double] {
        let pattern = "[-−]?\\d+(?:[.,]\\d+)?"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { found in
            guard let span = Swift.Range(found.range, in: text) else { return nil }
            let normalised = text[span]
                .replacingOccurrences(of: ",", with: ".")
                .replacingOccurrences(of: "−", with: "-")
            return Double(normalised)
        }
    }

    public struct Reading: Sendable {
        public let label: String
        public let value: Double
        public let unit: String?
        public let rangeText: String?
        public let verdict: Verdict
    }

    /// Pulls `name : value [unit]` triples out of OCR text. Anchored to a line
    /// so a stray number inside prose is not mistaken for a lab value.
    public static func extract(from text: String) -> [(String, Double, String?)] {
        let pattern = "(?im)^\\s*([^0-9\\n:：=]{2,44}?)\\s*[:：=]\\s*(-?\\d+(?:[.,]\\d+)?)\\s*([A-Za-zµ%°/\\.]{1,14})?"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var results: [(String, Double, String?)] = []
        let nsRange = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, options: [], range: nsRange) {
            guard match.numberOfRanges >= 2,
                  let labelRange = Swift.Range(match.range(at: 1), in: text),
                  let valueRange = Swift.Range(match.range(at: 2), in: text),
                  let value = Double(text[valueRange]
                        .replacingOccurrences(of: ",", with: ".")
                        .replacingOccurrences(of: "−", with: "-")) else { continue }
            let label = text[labelRange].trimmingCharacters(in: .whitespacesAndNewlines)
            var unit: String?
            if match.numberOfRanges >= 3, let unitRange = Swift.Range(match.range(at: 3), in: text) {
                unit = String(text[unitRange])
            }
            if label.isEmpty || label.count > 44 { continue }
            results.append((label, value, unit))
        }
        return results
    }

    /// Loose name matching: `Fasting Glucose` → `fasting-glucose`.
    public static func key(for label: String) -> String {
        let lowercased = label.lowercased()
        var scalarText = ""
        for scalar in lowercased.unicodeScalars {
            scalarText.append(CharacterSet.alphanumerics.contains(scalar) ? String(scalar) : "-")
        }
        while scalarText.contains("--") { scalarText = scalarText.replacingOccurrences(of: "--", with: "-") }
        return scalarText.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    public static func matchKey(_ extracted: String, in ranges: [String: String]) -> String? {
        if ranges.keys.contains(extracted) { return extracted }
        let tokens = Set(extracted.split(separator: "-").map(String.init))
        let best = ranges.keys
            .map { key -> (String, Int) in
                let parts = key.split(separator: "-").map(String.init)
                let overlap = parts.filter { tokens.contains($0) }.count
                return (key, overlap)
            }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .first
        return best?.0
    }

    /// Two-decimal-then-strip rendering: `5.20` reads as a measuring bug, `5.2`
    /// reads as a lab value.
    public static func format(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let rounded = (value * 100).rounded() / 100
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        return String(format: "%.2f", rounded)
    }

    public static func read(
        text: String,
        references: [String: String]
    ) -> (readings: [Reading], unmatched: [(String, Double, String?)]) {        var readings: [Reading] = []
        var unmatched: [(String, Double, String?)] = []
        for (label, value, unit) in extract(from: text) {
            let normalised = key(for: label)
            guard let matchedKey = matchKey(normalised, in: references),
                  let rangeText = references[matchedKey] else {
                unmatched.append((label, value, unit))
                continue
            }
            let range = parseRange(rangeText)
            readings.append(Reading(
                label: label,
                value: value,
                unit: unit ?? (range.unit.isEmpty ? nil : range.unit),
                rangeText: rangeText,
                verdict: range.verdict(for: value)
            ))
        }
        return (readings, unmatched)
    }
}
