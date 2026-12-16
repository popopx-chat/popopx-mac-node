//
//  TipGatewayCredential.swift
//  PopopxMacNode — auto-generated internal engine credential.
//
//  The 64-character hex token is minted here, stored in the Keychain in the
//  bundled app (or a 0600 hardened file for an unbundled run), and handed only
//  to the loopback engine client and the container runtime process environment.
//  Every report, log line and UI surface sees a fixed mask instead.
//

import Foundation
import Security

public enum TipCredentialMask {
    public static let masked = "••••••••"

    public static func mask(_ token: String) -> String {
        TipCredentialGenerator.isValid(token) || !token.isEmpty ? masked : "—"
    }
}

public enum TipCredentialGenerator {
    public static let tokenLength = 64
    public static let byteCount = 32

    public static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func isValid(_ token: String) -> Bool {
        guard token.count == tokenLength else { return false }
        return token.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) || (scalar.value >= 97 && scalar.value <= 102)
        }
    }
}

public protocol TipCredentialStorage: Sendable {
    func load() -> String?
    @discardableResult func save(_ value: String) -> Bool
    @discardableResult func remove() -> Bool
    var backingName: String { get }
}

/// Keychain-backed storage for the bundled app. Uses the same application
/// service namespace as every other bridge credential, with a dedicated
/// reference so rotation cannot collide with a user-configured secret.
public final class TipKeychainCredentialStorage: TipCredentialStorage, @unchecked Sendable {
    public static let reference = "tip-gateway/engine-token"
    private let store: HubSecretStoring
    private let reference: String

    public init(store: HubSecretStoring = HubSecrets.makeStore(), reference: String = TipKeychainCredentialStorage.reference) {
        self.store = store
        self.reference = reference
    }

    public var backingName: String { "keychain" }

    public func load() -> String? {
        store.secret(for: reference)
    }

    public func save(_ value: String) -> Bool {
        store.store(value, for: reference)
    }

    public func remove() -> Bool {
        store.delete(reference: reference)
    }
}

/// 0600 hardened file storage for unbundled runs and integration tests. The
/// containing directory is 0700; an existing world/group-readable file is
/// refused on read instead of being trusted.
public final class TipFileCredentialStorage: TipCredentialStorage, @unchecked Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public var backingName: String { "file-0600" }

    public func load() -> String? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return nil }
        do {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            if let permissions = attributes[.posixPermissions] as? NSNumber {
                let mode = permissions.intValue & 0o777
                guard mode & 0o077 == 0 else { return nil }
            }
            let data = try Data(contentsOf: url)
            guard data.count <= 1024 else { return nil }
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }

    public func save(_ value: String) -> Bool {
        do {
            try HardenedFileWrite.write(Data(value.utf8), to: url)
            return true
        } catch {
            return false
        }
    }

    public func remove() -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }
}

/// Serialises credential creation and rotation. The plaintext token is only
/// returned through `engineToken()`/`loadOrCreateToken()`; no `Codable`
/// representation exists, and errors never quote a token.
public actor TipCredentialVault {
    private let storage: any TipCredentialStorage
    private let generator: @Sendable () -> String
    private var cached: String?

    public init(storage: any TipCredentialStorage,
                generator: @escaping @Sendable () -> String = { TipCredentialGenerator.randomToken() }) {
        self.storage = storage
        self.generator = generator
    }

    public nonisolated var backingName: String { storage.backingName }

    public func existingToken() -> String? {
        if let cached { return cached }
        guard let stored = storage.load()?.trimmingCharacters(in: .whitespacesAndNewlines),
              TipCredentialGenerator.isValid(stored) else { return nil }
        cached = stored
        return stored
    }

    public func currentMasked() -> String {
        existingToken() == nil ? "—" : TipCredentialMask.masked
    }

    public func loadOrCreateToken() throws -> (token: String, created: Bool) {
        if let existing = existingToken() {
            return (existing, false)
        }
        let fresh = generator()
        guard TipCredentialGenerator.isValid(fresh) else {
            throw TipGatewayFailure.failed("安全收款环境暂时未能就绪，请稍后重试 / the secure payment environment is not ready yet. Please try again.")
        }
        guard storage.save(fresh) else {
            throw TipGatewayFailure.failed("安全收款环境暂时未能就绪，请稍后重试 / the secure payment environment is not ready yet. Please try again.")
        }
        cached = fresh
        return (fresh, true)
    }

    public func rotateToken() throws -> String {
        let fresh = generator()
        guard TipCredentialGenerator.isValid(fresh) else {
            throw TipGatewayFailure.failed("安全收款环境暂时未能就绪，请稍后重试 / the secure payment environment is not ready yet. Please try again.")
        }
        guard storage.save(fresh) else {
            throw TipGatewayFailure.failed("安全收款环境暂时未能就绪，请稍后重试 / the secure payment environment is not ready yet. Please try again.")
        }
        cached = fresh
        return fresh
    }

    public func removeToken() {
        _ = storage.remove()
        cached = nil
    }
}
