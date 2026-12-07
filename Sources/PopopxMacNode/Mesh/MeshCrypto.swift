//
//  MeshCrypto.swift
//  PopopxMacNode — P3: mesh cryptography primitives.
//
//  One key purpose per key: the mesh identity is an Ed25519 signing key
//  (`Curve25519.Signing`), stored as a 32-byte raw seed in a 0600 file inside a
//  0700 directory under `mesh/`. Private keys never leave the disk, never enter
//  a signed message and never travel over the wire. The checkpoint HMAC key is a
//  separate symmetric secret derived in CheckpointStore, not the identity key.
//
//  Signing bodies are explicit `field=value` lines (newline separated, escaped)
//  rather than JSON encoders: an encoder upgrade must never change what was
//  signed. Payload integrity travels as a sha256 digest field that the body
//  covers.
//

import Foundation
import CryptoKit
import Security

public enum MeshCryptoError: Error, Equatable, Sendable, NodeStructuredError {
    case keyUnavailable(String)
    case keyFileUnsafe(String)
    case signFailed(String)

    public var category: NodeErrorCategory {
        switch self {
        case .keyUnavailable, .keyFileUnsafe: return .permission
        case .signFailed: return .nonRetryable
        }
    }
}

public enum MeshCrypto {
    // MARK: Encodings

    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ text: String) -> Data? {
        var substituted = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while substituted.count % 4 != 0 { substituted += "=" }
        return Data(base64Encoded: substituted)
    }

    public static func sha256Hex(_ text: String) -> String {
        Digest.sha256Hex(Data(text.utf8))
    }

    public static func hmacSHA256Hex(key: Data, message: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: key)
        )
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return Data(bytes)
    }

    public static func randomToken(_ byteCount: Int = 24) -> String {
        base64URL(randomBytes(byteCount))
    }

    /// Human-comparable fingerprint of an Ed25519 public key: `ed25519:<32 hex>`.
    public static func fingerprint(publicKeyBase64URL: String) -> String {
        "ed25519:" + String(sha256Hex(publicKeyBase64URL).prefix(32))
    }

    // MARK: Signing

    public static func signingBody(_ fields: [(String, String)]) -> String {
        fields.map { "\($0.0)=\(escape($0.1))" }.joined(separator: "\n")
    }

    public static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    public static func sign(body: String, key: Curve25519.Signing.PrivateKey) throws -> String {
        guard let signature = try? key.signature(for: Data(body.utf8)) else {
            throw MeshCryptoError.signFailed("Ed25519 signature failed")
        }
        return base64URL(signature)
    }

    public static func verify(body: String, signatureBase64URL: String, publicKeyBase64URL: String) -> Bool {
        guard let signatureData = base64URLDecode(signatureBase64URL),
              let publicData = base64URLDecode(publicKeyBase64URL),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicData) else {
            return false
        }
        return publicKey.isValidSignature(signatureData, for: Data(body.utf8))
    }

    // MARK: Canonical JSON (payload digests)

    /// Deterministic rendering: sorted object keys, no whitespace. Payload
    /// digests are computed over this rendering so an equal payload always
    /// digests equal on both nodes.
    public static func canonicalJSON(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case let .bool(v): return v ? "true" : "false"
        case let .int(v): return String(v)
        case let .double(v): return String(v)
        case let .string(v): return quote(v)
        case let .array(items): return "[" + items.map(canonicalJSON).joined(separator: ",") + "]"
        case let .object(fields):
            let rendered = fields.keys.sorted().map { "\(quote($0)):\(canonicalJSON(fields[$0]!))" }
            return "{" + rendered.joined(separator: ",") + "}"
        }
    }

    public static func canonicalDigest(_ payload: [String: JSONValue]) -> String {
        sha256Hex(canonicalJSON(.object(payload)))
    }

    private static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

// MARK: - Key files

/// One seed file per key version: `<directory>/mesh-identity-v<N>.key`, 32 raw
/// bytes, 0600, inside a 0700 directory. Symlinks are refused (`O_NOFOLLOW`),
/// writes are temp+fsync+rename with a directory fsync, and a malformed file is
/// never overwritten in place — it fails closed instead.
public struct MeshKeyFileStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func seedURL(version: Int) -> URL {
        directory.appendingPathComponent("mesh-identity-v\(version).key")
    }

    public func seedExists(version: Int) -> Bool {
        FileManager.default.fileExists(atPath: seedURL(version: version).path)
    }

    /// Loads an existing seed or creates one. Failures never leave a partial
    /// file behind.
    public func loadOrCreateSeed(version: Int) throws -> Data {
        try ensureDirectory()
        let url = seedURL(version: version)
        if FileManager.default.fileExists(atPath: url.path) {
            return try readSeed(at: url)
        }
        let seed = MeshCrypto.randomBytes(32)
        try writeSeed(seed, to: url)
        return seed
    }

    /// Removes a retired version's seed. Best effort: the public key stays in
    /// the ledger, a leftover seed file only matters to an attacker who already
    /// reads the node's disk — and the key version is refused regardless.
    public func deleteSeed(version: Int) {
        try? FileManager.default.removeItem(at: seedURL(version: version))
    }

    private func ensureDirectory() throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw MeshCryptoError.keyFileUnsafe("mesh key directory path is not a directory")
            }
        } else {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func readSeed(at url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw MeshCryptoError.keyFileUnsafe("mesh key file cannot be opened safely: \(url.lastPathComponent)")
        }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 32)
        let readCount = read(fd, &buffer, 32)
        guard readCount == 32 else {
            throw MeshCryptoError.keyFileUnsafe("mesh key file is not a 32-byte Ed25519 seed: \(url.lastPathComponent)")
        }
        return Data(buffer)
    }

    private func writeSeed(_ seed: Data, to url: URL) throws {
        let temporary = directory.appendingPathComponent(".tmp-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw MeshCryptoError.keyFileUnsafe("cannot create mesh key temp file (errno \(errno))")
        }
        var failed = false
        seed.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let count = write(fd, raw.baseAddress!.advanced(by: written), raw.count - written)
                if count <= 0 { failed = true; return }
                written += count
            }
        }
        if failed || fsync(fd) != 0 { close(fd); unlink(temporary.path); throw MeshCryptoError.keyFileUnsafe("mesh key write failed") }
        close(fd)
        if rename(temporary.path, url.path) != 0 {
            unlink(temporary.path)
            throw MeshCryptoError.keyFileUnsafe("mesh key rename failed (errno \(errno))")
        }
        let directoryFD = open(directory.path, O_RDONLY)
        if directoryFD >= 0 {
            fsync(directoryFD)
            close(directoryFD)
        }
    }
}
