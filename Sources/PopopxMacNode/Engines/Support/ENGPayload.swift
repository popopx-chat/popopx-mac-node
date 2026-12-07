//
//  ENGPayload.swift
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

// MARK: - Payload access

/// Typed reads over the untyped `[String: JSONValue]` that arrives off the wire.
/// Every engine uses these so a missing key degrades into a refusal message
/// rather than a force-unwrap crash.
public enum ENGPayload {
    public static func string(_ payload: JSONValue, _ key: String, default fallback: String = "") -> String {
        payload[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? fallback
    }

    public static func int(_ payload: JSONValue, _ key: String, default fallback: Int = 0) -> Int {
        payload[key]?.intValue ?? fallback
    }

    public static func double(_ payload: JSONValue, _ key: String, default fallback: Double = 0) -> Double {
        payload[key]?.doubleValue ?? fallback
    }

    public static func bool(_ payload: JSONValue, _ key: String, default fallback: Bool = false) -> Bool {
        payload[key]?.boolValue ?? fallback
    }

    /// Tri-state read, for toggles where "absent" must mean *invert the current
    /// value* rather than *turn off*.
    public static func optionalBool(_ payload: JSONValue, _ key: String) -> Bool? {
        payload[key]?.boolValue
    }

    public static func strings(_ payload: JSONValue, _ key: String) -> [String] {
        guard let array = payload[key]?.arrayValue else {
            if let single = payload[key]?.stringValue, !single.isEmpty { return [single] }
            return []
        }
        return array.compactMap { value in
            let text = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (text?.isEmpty == false) ? text : nil
        }
    }

    /// Accepts a path under `input`, `file`, `source` or `path`, in that order,
    /// so the iOS card and the console button can use different field names.
    public static func path(_ payload: JSONValue) -> String {
        for key in ["input", "file", "source", "path", "url"] {
            let value = string(payload, key)
            if !value.isEmpty { return value }
        }
        return ""
    }

    public static func missing(_ key: String, engine: EngineKind, commandID: String?) -> CommandResult {
        CommandResult.failure(
            engine,
            "Payload is missing the required field “\(key)”.",
            commandID: commandID,
            category: EngineError.invalidInput("missing payload field").category
        )
    }
}
