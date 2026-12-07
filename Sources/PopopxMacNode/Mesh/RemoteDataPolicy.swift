//
//  RemoteDataPolicy.swift
//  PopopxMacNode — P3-09: four-tier remote data classification and the
//  never-on-the-wire list.
//
//  Every mesh dispatch declares the tier of the data it carries:
//
//    * localOnly              — never leaves this node; refused outright.
//    * trustedNodesOnly       — may reach only nodes this node has trusted.
//    * approvedNodesOnly      — needs a node the caller named explicitly,
//                               not one the scheduler happened to pick.
//    * explicitRemoteExecution — the caller asked for remote execution.
//
//  Independently of the tier, the payload is scanned for content classes that
//  must never travel: private-key material, Keychain references, credential
//  directories, and whole-home transfers. The scan is a shape/label heuristic
//  — a defense-in-depth gate in front of the lease and capability checks, not
//  a data-loss-prevention guarantee — and it refuses rather than redacts so
//  the caller learns their payload was classified, not silently altered.
//

import Foundation

public enum MeshDataTier: String, Codable, Sendable, CaseIterable, Comparable {
    case localOnly
    case trustedNodesOnly
    case approvedNodesOnly
    case explicitRemoteExecution

    private var rank: Int {
        switch self {
        case .localOnly: return 0
        case .trustedNodesOnly: return 1
        case .approvedNodesOnly: return 2
        case .explicitRemoteExecution: return 3
        }
    }

    public static func < (lhs: MeshDataTier, rhs: MeshDataTier) -> Bool { lhs.rank < rhs.rank }
}

public struct RemoteDataPolicyViolation: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case localOnlyData
        case unapprovedTarget
        case sensitiveField
        case secretMaterial
        case keychainReference
        case credentialPath
        case wholeHomeTransfer
    }

    public var kind: Kind
    /// Dotted path into the payload, plus `dataTier`/`targetNodeID` for the
    /// classification-level refusals.
    public var field: String
    public var detail: String
}

public enum RemoteDataPolicy {
    /// Lowercased, separator-stripped key fragments whose presence marks a
    /// field as secret-shaped. Matched on exact or suffix match of the
    /// normalized key so `client_secret` and `apiKey` both hit while a word
    /// that merely contains the substring does not.
    static let sensitiveKeyFragments: [String] = [
        "secret", "privatekey", "seed", "passphrase", "password", "mnemonic",
        "apikey", "accesstoken", "refreshtoken", "authtoken",
        "credential", "credentials", "sessionkey", "signingkey", "keychain"
    ]

    static let secretValueMarkers: [String] = [
        "-----BEGIN", "PRIVATE KEY-----", "keychain://"
    ]

    /// A value that names the whole home directory (the transfer-the-home
    /// request) rather than a file inside it.
    static func isWholeHomePath(_ value: String) -> Bool {
        if value == "/" || value == "~" || value == "~/" || value == "/Users" || value == "/Users/" {
            return true
        }
        return value.range(of: "^/Users/[A-Za-z0-9._-]+/?$", options: .regularExpression) != nil
    }

    static func isCredentialPath(_ value: String) -> Bool {
        value.contains("/.ssh/") || value.hasSuffix("/.ssh")
            || value.contains("/Library/Keychains")
            || value.contains("/.aws/") || value.hasSuffix("/.aws")
            || value.contains("/.gnupg/") || value.hasSuffix("/.gnupg")
    }

    static func normalizedKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func isSensitiveKey(_ key: String) -> Bool {
        let normalized = normalizedKey(key)
        guard !normalized.isEmpty else { return false }
        return sensitiveKeyFragments.contains { fragment in
            normalized == fragment || normalized.hasSuffix(fragment)
        }
    }

    /// Classifies one dispatch before anything is recorded or sent.
    public static func inspect(
        tier: MeshDataTier,
        targetNodeID: String?,
        payload: [String: JSONValue]
    ) -> [RemoteDataPolicyViolation] {
        var violations: [RemoteDataPolicyViolation] = []
        switch tier {
        case .localOnly:
            violations.append(RemoteDataPolicyViolation(
                kind: .localOnlyData,
                field: "dataTier",
                detail: "local-only data must never enter a mesh dispatch"
            ))
        case .trustedNodesOnly, .explicitRemoteExecution:
            break
        case .approvedNodesOnly:
            if targetNodeID == nil {
                violations.append(RemoteDataPolicyViolation(
                    kind: .unapprovedTarget,
                    field: "targetNodeID",
                    detail: "approved-nodes-only data needs an explicitly named target node"
                ))
            }
        }
        scan(object: payload, path: "payload", into: &violations)
        return violations
    }

    /// Scans arbitrary JSON-shaped content for never-on-the-wire shapes.
    public static func scan(
        object: [String: JSONValue],
        into violations: inout [RemoteDataPolicyViolation]
    ) {
        scan(object: object, path: "payload", into: &violations)
    }

    private static func scan(
        object: [String: JSONValue],
        path: String,
        into violations: inout [RemoteDataPolicyViolation]
    ) {
        for key in object.keys.sorted() {
            let fieldPath = "\(path).\(key)"
            if isSensitiveKey(key) {
                violations.append(RemoteDataPolicyViolation(
                    kind: .sensitiveField,
                    field: fieldPath,
                    detail: "the field name marks this value as secret-shaped"
                ))
            }
            guard let value = object[key] else { continue }
            scan(value: value, path: fieldPath, into: &violations)
        }
    }

    private static func scan(
        value: JSONValue,
        path: String,
        into violations: inout [RemoteDataPolicyViolation]
    ) {
        switch value {
        case .null, .bool, .int, .double:
            break
        case let .string(text):
            scan(string: text, path: path, into: &violations)
        case let .array(items):
            for (index, item) in items.enumerated() {
                scan(value: item, path: "\(path)[\(index)]", into: &violations)
            }
        case let .object(fields):
            scan(object: fields, path: path, into: &violations)
        }
    }

    private static func scan(
        string text: String,
        path: String,
        into violations: inout [RemoteDataPolicyViolation]
    ) {
        if text.contains("keychain://") {
            violations.append(RemoteDataPolicyViolation(
                kind: .keychainReference,
                field: path,
                detail: "Keychain references are local-only and must never be transmitted"
            ))
            return
        }
        if secretValueMarkers.contains(where: { text.contains($0) }) {
            violations.append(RemoteDataPolicyViolation(
                kind: .secretMaterial,
                field: path,
                detail: "the value contains private-key material"
            ))
            return
        }
        if isCredentialPath(text) {
            violations.append(RemoteDataPolicyViolation(
                kind: .credentialPath,
                field: path,
                detail: "the value points into a credential directory"
            ))
            return
        }
        if isWholeHomePath(text) {
            violations.append(RemoteDataPolicyViolation(
                kind: .wholeHomeTransfer,
                field: path,
                detail: "the value names a whole home directory, not a file"
            ))
        }
    }

    /// One-line reason for structured errors and audit records.
    public static func describe(_ violations: [RemoteDataPolicyViolation]) -> String {
        violations
            .map { "\($0.kind.rawValue)@\($0.field)" }
            .joined(separator: ", ")
    }
}
