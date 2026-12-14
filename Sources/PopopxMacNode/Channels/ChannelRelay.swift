//
//  ChannelRelay.swift
//  PopopxMacNode — POPOPX Channels: relay-first P2P privacy policy and the
//  bounded ciphertext relay cache.
//
//  Cross-network mirror assistance never hands out a public direct address by
//  default: endpoints are classified into same-LAN cabin, POPOPX encrypted
//  relay (blind ciphertext forwarding), and public direct (only after the owner
//  explicitly enables "allow public direct acceleration"). Listings and
//  announcements never carry public literal IP addresses, and the local relay
//  cache only ever stores sealed segment ciphertext under its own SHA-256 key
//  with TTL expiry and LRU eviction.
//

import Foundation
import CryptoKit

public enum ChannelEndpointClass: String, Codable, Sendable, Equatable {
    case cabinLAN = "lan"
    case relay = "relay"
    case publicDirect = "direct"
    case refused = "refused"
}

public enum ChannelEndpointPolicy {
    public static let relayHost = "relay.popopx.im"
    public static let relaySuffix = ".relay.popopx.im"

    public static func classify(_ raw: String) -> ChannelEndpointClass {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil else {
            return .refused
        }
        if isLANHost(host) { return .cabinLAN }
        if host == relayHost || host.hasSuffix(relaySuffix) { return .relay }
        return .publicDirect
    }

    public static func isLANHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") { return true }
        if let octets = ipv4(host) {
            let (a, b) = (octets[0], octets[1])
            if a == 10 || a == 127 { return true }
            if a == 192 && b == 168 { return true }
            if a == 169 && b == 254 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            return false
        }
        if host.contains(":") {
            if host == "::1" { return true }
            let prefix = String(host.prefix(4))
            if host.hasPrefix("fe8") || host.hasPrefix("fe9")
                || host.hasPrefix("fea") || host.hasPrefix("feb") { return true }
            if prefix.hasPrefix("fc") || prefix.hasPrefix("fd") { return true }
            return false
        }
        return false
    }

    /// A bare numeric IP that is not a LAN address: publishing one in an
    /// announcement would expose the owner's real public address.
    public static func isPublicLiteralIP(host rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if isLANHost(host) { return false }
        if ipv4(host) != nil { return true }
        return host.contains(":")
    }

    public static func host(of raw: String) -> String? {
        URLComponents(string: raw)?.host?.lowercased()
    }

    /// Picks the single endpoint a follower should try: same-LAN cabin first,
    /// then the relay, then (only with the explicit toggle) public direct.
    public static func selectEndpoint(
        from endpoints: [String], allowPublicDirect: Bool
    ) -> (endpoint: String, transport: String)? {
        var best: (rank: Int, endpoint: String, transport: String)?
        for endpoint in endpoints {
            let kind = classify(endpoint)
            let rank: Int
            switch kind {
            case .cabinLAN: rank = 0
            case .relay: rank = 1
            case .publicDirect:
                guard allowPublicDirect else { continue }
                rank = 2
            case .refused: continue
            }
            if best == nil || rank < best!.rank {
                best = (rank, endpoint, kind.rawValue)
            }
        }
        guard let best else { return nil }
        return (best.endpoint, best.transport)
    }

    static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var values: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, let value = Int(part), (0...255).contains(value),
                  String(value) == String(part) else { return nil }
            values.append(value)
        }
        return values
    }
}

/// Bounded ciphertext relay cache. Keys are the SHA-256 hex of the stored
/// bytes, so a entry can only ever hold the exact sealed segment it is named
/// for; TTL expiry and LRU eviction run on every mutation and on `sweep()`.
public actor ChannelRelayCache {
    public struct Stats: Codable, Sendable, Equatable {
        public var entries: Int
        public var bytes: Int
        public var hits: Int
        public var misses: Int
        public var evictions: Int
        public var expired: Int
    }

    private struct Entry: Codable, Sendable, Equatable {
        var key: String
        var bytes: Int
        var storedAt: Double
        var lastAccessAt: Double
        var accessSequence: Int
    }

    private struct Index: Codable, Sendable, Equatable {
        var entries: [String: Entry] = [:]
        var sequence: Int = 0
        var hits: Int = 0
        var misses: Int = 0
        var evictions: Int = 0
        var expired: Int = 0
    }

    private let root: URL
    private let maxBytes: Int
    private let ttlSeconds: TimeInterval
    private let now: @Sendable () -> Date
    private var index = Index()
    private var loaded = false

    public init(
        root: URL,
        maxBytes: Int = 64 * 1024 * 1024,
        ttlSeconds: TimeInterval = 6 * 60 * 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        self.maxBytes = max(1, maxBytes)
        self.ttlSeconds = max(1, ttlSeconds)
        self.now = now
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode(Index.self, from: data) else { return }
        index = decoded
    }

    private var indexURL: URL { root.appendingPathComponent("index.json") }

    private func fileURL(for key: String) -> URL {
        root.appendingPathComponent("\(key).bin")
    }

    private static func validKey(_ key: String) -> Bool {
        key.count == 64 && key.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 97 && scalar.value <= 102)
        }
    }

    private func ensureDirectory() throws {
        do {
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ChannelFailure.failed("the relay cache directory is unavailable")
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(index) else { return }
        try? ensureDirectory()
        do {
            try data.write(to: indexURL, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: indexURL.path
            )
        } catch {
            // The cache is best-effort; a failed index write never breaks media.
        }
    }

    private func purgeExpiredLocked(at date: Date) -> Int {
        let nowSeconds = date.timeIntervalSince1970
        var removed = 0
        for (key, entry) in index.entries where nowSeconds - entry.storedAt >= ttlSeconds {
            index.entries.removeValue(forKey: key)
            try? FileManager.default.removeItem(at: fileURL(for: key))
            removed += 1
        }
        if removed > 0 { index.expired += removed }
        return removed
    }

    private func evictLocked() {
        func total() -> Int { index.entries.values.reduce(0) { $0 + $1.bytes } }
        while index.entries.count > 1, total() > maxBytes {
            let victim = index.entries.values.min { left, right in
                if left.lastAccessAt != right.lastAccessAt {
                    return left.lastAccessAt < right.lastAccessAt
                }
                return left.accessSequence < right.accessSequence
            }
            guard let victim else { break }
            index.entries.removeValue(forKey: victim.key)
            try? FileManager.default.removeItem(at: fileURL(for: victim.key))
            index.evictions += 1
        }
    }

    /// Stores sealed ciphertext under its SHA-256 key. Refuses any payload
    /// whose digest does not equal the key, or that cannot fit the cache cap.
    public func store(key: String, data: Data) throws {
        ensureLoaded()
        guard Self.validKey(key) else {
            throw ChannelFailure.invalid("a relay cache key is a lowercase SHA-256 hex digest")
        }
        guard !data.isEmpty, Digest.sha256Hex(data) == key else {
            throw ChannelFailure.refused("the relay cache only accepts ciphertext matching its key")
        }
        guard data.count <= maxBytes else {
            throw ChannelFailure.tooLarge("the relayed segment exceeds the relay cache cap")
        }
        try ensureDirectory()
        let date = now()
        _ = purgeExpiredLocked(at: date)
        let url = fileURL(for: key)
        do {
            try data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
        } catch {
            throw ChannelFailure.failed("the relayed segment could not be cached")
        }
        index.sequence += 1
        index.entries[key] = Entry(
            key: key, bytes: data.count,
            storedAt: date.timeIntervalSince1970,
            lastAccessAt: date.timeIntervalSince1970,
            accessSequence: index.sequence
        )
        evictLocked()
        persist()
    }

    /// Returns the cached ciphertext, refreshing its LRU position. A missing
    /// or tampered file is dropped and counted as a miss.
    public func fetch(key: String) -> Data? {
        ensureLoaded()
        guard Self.validKey(key) else { return nil }
        let date = now()
        _ = purgeExpiredLocked(at: date)
        guard var entry = index.entries[key],
              let data = try? Data(contentsOf: fileURL(for: key)),
              data.count == entry.bytes,
              Digest.sha256Hex(data) == key else {
            if let entry = index.entries.removeValue(forKey: key) {
                try? FileManager.default.removeItem(at: fileURL(for: entry.key))
            }
            index.misses += 1
            persist()
            return nil
        }
        index.hits += 1
        index.sequence += 1
        entry.lastAccessAt = date.timeIntervalSince1970
        entry.accessSequence = index.sequence
        index.entries[key] = entry
        persist()
        return data
    }

    @discardableResult
    public func sweep() -> Int {
        ensureLoaded()
        let removed = purgeExpiredLocked(at: now())
        persist()
        return removed
    }

    public func stats() -> Stats {
        ensureLoaded()
        return Stats(
            entries: index.entries.count,
            bytes: index.entries.values.reduce(0) { $0 + $1.bytes },
            hits: index.hits, misses: index.misses,
            evictions: index.evictions, expired: index.expired
        )
    }
}
