//
//  ResourcePolicyCenter.swift
//  PopopxMacNode — three independent allowlists for the three ways an agent can
//  leave its sandbox: the filesystem, the shell, and the network.
//
//  Each list has a minimal default:
//
//      file scope      the current task workspace only
//      command prefix  a short list of inspection commands
//      network domain  loopback and the private LAN only
//
//  Anything outside a list does not run: an `ask` verdict blocks and mints a
//  one-shot approval card, a `deny` verdict answers before a card exists. The
//  lists are independent on purpose — widening the network allowlist must not
//  quietly widen the command allowlist.
//

import Foundation

public enum ResourcePolicyKind: String, Codable, Sendable, CaseIterable, Equatable {
    case fileScope = "file.scope"
    case command = "command.run"
    case network = "network.domain"

    public var titleZh: String {
        switch self {
        case .fileScope: return "文件范围"
        case .command: return "命令前缀"
        case .network: return "网络域名"
        }
    }

    public var titleEn: String {
        switch self {
        case .fileScope: return "file scope"
        case .command: return "command prefix"
        case .network: return "network domain"
        }
    }
}

public enum ResourcePolicyOutcome: String, Codable, Sendable, Equatable {
    case allow
    case ask
    case deny
}

public struct ResourcePolicyDecision: Codable, Sendable, Equatable {
    public var outcome: ResourcePolicyOutcome
    public var rule: String
    public var reason: String

    public init(outcome: ResourcePolicyOutcome, rule: String, reason: String) {
        self.outcome = outcome
        self.rule = rule
        self.reason = reason
    }

    public static func allow(_ rule: String, _ reason: String) -> ResourcePolicyDecision {
        ResourcePolicyDecision(outcome: .allow, rule: rule, reason: reason)
    }

    public static func ask(_ rule: String, _ reason: String) -> ResourcePolicyDecision {
        ResourcePolicyDecision(outcome: .ask, rule: rule, reason: reason)
    }

    public static func deny(_ rule: String, _ reason: String) -> ResourcePolicyDecision {
        ResourcePolicyDecision(outcome: .deny, rule: rule, reason: reason)
    }
}

// MARK: - File scope

public struct FileScopePolicy: Sendable, Equatable {
    /// Canonical absolute roots. An empty list fails closed.
    public var roots: [String]

    public init(roots: [String]) {
        self.roots = roots.map { Self.canonical($0) }.filter { !$0.isEmpty }
    }

    public static func canonical(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
    }

    public func evaluate(path: String) -> ResourcePolicyDecision {
        let raw = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return .deny("file.empty", "路径为空 / empty path")
        }
        guard !raw.contains("\0") else {
            return .deny("file.nul", "路径含 NUL 字节 / path contains a NUL byte")
        }
        guard raw.hasPrefix("/") else {
            return .deny("file.relative", "文件访问必须使用绝对路径 / file access must use an absolute path")
        }
        guard !roots.isEmpty else {
            return .deny("file.no_root", "未配置任何允许的根目录 / no permitted root is configured")
        }
        let resolved = Self.canonical(raw)
        guard !resolved.isEmpty else {
            return .deny("file.invalid", "路径无法解析 / the path cannot be resolved")
        }
        for root in roots where Self.contains(root: root, path: resolved) {
            return .allow("file.root", "位于允许根目录内 / inside a permitted root: \(root)")
        }
        return .ask("file.outside", "超出允许根目录，需要主人逐次授权 / outside every permitted root; needs one-shot owner approval")
    }

    public static func contains(root: String, path: String) -> Bool {
        if root == "/" { return path.hasPrefix("/") }
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

// MARK: - Command prefix

public struct CommandPrefixPolicy: Sendable, Equatable {
    /// Commands that may run without a card. Matching is by whole prefix plus a
    /// word boundary, never a substring, so `/bin/ls` does not admit `/bin/lsof`.
    public var prefixes: [String]

    /// Read-only inspection commands. Everything that writes, installs or
    /// escalates needs an approval even when its name is familiar.
    public static let defaultPrefixes: [String] = [
        "/bin/ls", "/usr/bin/stat", "/usr/bin/file",
        "/usr/bin/shasum", "/usr/bin/wc",
        "/usr/bin/swift", "/usr/bin/git", "/usr/bin/env"
    ]

    /// Constructions that are refused outright, never carded: shell composition,
    /// privilege escalation and system-directory deletion. Carding these would
    /// hand the owner a button that authors an unbounded command from a bounded
    /// prefix.
    private static let metacharacters = CharacterSet(charactersIn: ";|&$`<>()\n\r")
    private static let escalation = try! NSRegularExpression(
        pattern: "(?i)(^|[\\s/])(sudo|doas|su|mkfs|shutdown|reboot)(\\s|$)"
    )
    private static let systemDelete = try! NSRegularExpression(
        pattern: "(?i)(^|[\\s;])rm\\s+(-[a-z]+\\s+)*(/|/System|/usr|/etc|/bin|/sbin|/private|~|\\.\\.)(\\s|$)"
    )
    private static let shellPipe = try! NSRegularExpression(
        pattern: "(?i)(curl|wget)[^\\n]*\\|"
    )

    public init(prefixes: [String]) {
        self.prefixes = prefixes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public func evaluate(command: String) -> ResourcePolicyDecision {
        let raw = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return .deny("command.empty", "命令为空 / empty command")
        }
        guard raw.count <= 2_000 else {
            return .deny("command.long", "命令过长 / command too long")
        }
        if let scalar = raw.unicodeScalars.first(where: { Self.metacharacters.contains($0) }) {
            return .deny("command.metacharacter", "拒绝 shell 拼接与重定向（含 \(scalar)）/ shell composition and redirection are refused")
        }
        if Self.escalation.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil {
            return .deny("command.escalation", "拒绝提权或系统级命令 / privilege escalation and system-level commands are refused")
        }
        if Self.systemDelete.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil {
            return .deny("command.system_delete", "拒绝删除系统目录或根目录 / deleting a system directory or the root is refused")
        }
        if Self.shellPipe.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil {
            return .deny("command.download_pipe", "拒绝下载后直接执行 / piping a download into an interpreter is refused")
        }
        for prefix in prefixes where Self.matches(prefix: prefix, command: raw) {
            return .allow("command.prefix", "命中白名单前缀 / permitted prefix: \(prefix)")
        }
        return .ask("command.unlisted", "不在允许前缀内，需要主人逐次授权 / not in the command allowlist; needs one-shot owner approval")
    }

    public static func matches(prefix: String, command: String) -> Bool {
        command == prefix || command.hasPrefix(prefix + " ")
    }
}

// MARK: - Network domain

public struct NetworkDomainPolicy: Sendable, Equatable {
    /// Exact hosts or `*.suffix` patterns. Loopback and RFC1918/link-local
    /// literals are always permitted; everything else public needs a row here or
    /// a one-shot approval.
    public var allowedDomains: [String]

    public init(allowedDomains: [String]) {
        self.allowedDomains = allowedDomains
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    public func evaluate(target: String) -> ResourcePolicyDecision {
        guard let host = Self.normalizedHost(target) else {
            return .deny("network.invalid", "目标不是合法的主机或 URL / the target is not a valid host or URL")
        }
        if host.hasSuffix(".local") || host == "localhost" || host == "::1" {
            return .allow("network.loopback", "本机回环，无需审批 / loopback, no approval needed")
        }
        if Self.isPrivateIPv4(host) || Self.isPrivateIPv6(host) {
            return .allow("network.private", "局域网地址，无需审批 / private network address, no approval needed")
        }
        for domain in allowedDomains where Self.matches(domain: domain, host: host) {
            return .allow("network.allowlist", "命中网络白名单 / permitted domain: \(domain)")
        }
        return .ask("network.external", "外网域名在白名单之外，需要主人逐次授权 / external domain outside the allowlist; needs one-shot owner approval")
    }

    /// Returns nil for anything not http(s), for userinfo in a URL, and for hosts
    /// with characters a DNS name cannot contain — a caller cannot smuggle
    /// credentials or a shell metacharacter through a "host".
    public static func normalizedHost(_ target: String) -> String? {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512 else { return nil }
        var host = trimmed.lowercased()
        if trimmed.contains("://") {
            guard let components = URLComponents(string: trimmed),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  components.user == nil, components.password == nil,
                  var parsedHost = components.host?.lowercased()
            else { return nil }
            if parsedHost.hasPrefix("[") && parsedHost.hasSuffix("]") {
                parsedHost = String(parsedHost.dropFirst().dropLast())
            }
            host = parsedHost
        } else {
            if host.hasPrefix("[") && host.hasSuffix("]") {
                host = String(host.dropFirst().dropLast())
            } else if host.filter({ $0 == ":" }).count == 1, !isPrivateIPv6(host) {
                host = String(host.split(separator: ":").first ?? "")
            }
        }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.count <= 253 else { return nil }
        if host.contains(":") {
            // Bracketed or bare IPv6 literal: hex digits and colons only, so a
            // metacharacter can never hide in a "host".
            let hex = CharacterSet(charactersIn: "0123456789abcdef:")
            guard host.unicodeScalars.allSatisfy({ hex.contains($0) }) else { return nil }
            return host
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        guard !host.hasPrefix("-"), !host.hasSuffix("-") else { return nil }
        return host
    }

    public static func matches(domain: String, host: String) -> Bool {
        let clean = domain.lowercased()
        if clean.hasPrefix("*.") {
            let suffix = String(clean.dropFirst(2))
            return host == suffix || host.hasSuffix("." + suffix)
        }
        return host == clean
    }

    public static func isPrivateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (parts[0], parts[1]) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        default: return false
        }
    }

    public static func isPrivateIPv6(_ host: String) -> Bool {
        if host == "::1" { return true }
        let lowered = host.lowercased()
        if lowered.hasPrefix("fe80:") || lowered.hasPrefix("fc") || lowered.hasPrefix("fd") { return true }
        return false
    }
}

// MARK: - Center

public struct ResourcePolicyDocument: Codable, Sendable, Equatable {
    public var schema: String
    public var fileRoots: [String]
    public var commandPrefixes: [String]
    public var networkDomains: [String]

    public init(schema: String = ResourcePolicyCenter.schemaIdentifier, fileRoots: [String], commandPrefixes: [String], networkDomains: [String]) {
        self.schema = schema
        self.fileRoots = fileRoots
        self.commandPrefixes = commandPrefixes
        self.networkDomains = networkDomains
    }
}

public struct ResourcePolicySnapshot: Codable, Sendable, Equatable {
    public var schema: String
    public var fileRoots: [String]
    public var commandPrefixes: [String]
    public var networkDomains: [String]
    public var pendingApprovals: [OneShotApprovalCard]
    public var generatedAt: String
    public var boundary: String

    public init(
        schema: String = ResourcePolicyCenter.schemaIdentifier,
        fileRoots: [String],
        commandPrefixes: [String],
        networkDomains: [String],
        pendingApprovals: [OneShotApprovalCard] = [],
        generatedAt: String = "",
        boundary: String = ResourcePolicySnapshot.boundaryText
    ) {
        self.schema = schema
        self.fileRoots = fileRoots
        self.commandPrefixes = commandPrefixes
        self.networkDomains = networkDomains
        self.pendingApprovals = pendingApprovals
        self.generatedAt = generatedAt
        self.boundary = boundary
    }

    public static let boundaryText =
        "越界即刻阻断并生成一次性审批卡；shell 拼接、提权与系统目录删除直接拒绝，不给审批选项 / out-of-bounds access blocks and mints a one-shot card; shell composition, escalation and system deletion are refused without a card"

    public static let disabled = ResourcePolicySnapshot(fileRoots: [], commandPrefixes: [], networkDomains: [])
}

public actor ResourcePolicyCenter {
    public static let schemaIdentifier = "popopx.node.resource_policy.v1"

    private var filePolicy: FileScopePolicy
    private var commandPolicy: CommandPrefixPolicy
    private var networkPolicy: NetworkDomainPolicy
    private let gate: OneShotApprovalGate
    private let configURL: URL?
    private let clock: AssistantClock

    public init(
        gate: OneShotApprovalGate,
        workspaceRoot: String,
        configURL: URL? = nil,
        clock: AssistantClock = SystemAssistantClock(),
        loadFromDisk: Bool = true
    ) {
        self.gate = gate
        self.configURL = configURL
        self.clock = clock
        var document = ResourcePolicyDocument(
            fileRoots: [FileScopePolicy.canonical(workspaceRoot)],
            commandPrefixes: CommandPrefixPolicy.defaultPrefixes,
            networkDomains: []
        )
        if loadFromDisk, let url = configURL, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode(ResourcePolicyDocument.self, from: data) {
            document = saved
        }
        self.filePolicy = FileScopePolicy(roots: document.fileRoots)
        self.commandPolicy = CommandPrefixPolicy(prefixes: document.commandPrefixes)
        self.networkPolicy = NetworkDomainPolicy(allowedDomains: document.networkDomains)
    }

    public func evaluateFile(path: String) -> ResourcePolicyDecision {
        filePolicy.evaluate(path: path)
    }

    public func evaluateCommand(_ command: String) -> ResourcePolicyDecision {
        commandPolicy.evaluate(command: command)
    }

    public func evaluateNetwork(_ target: String) -> ResourcePolicyDecision {
        networkPolicy.evaluate(target: target)
    }

    public func snapshot() async -> ResourcePolicySnapshot {
        ResourcePolicySnapshot(
            fileRoots: filePolicy.roots,
            commandPrefixes: commandPolicy.prefixes,
            networkDomains: networkPolicy.allowedDomains,
            pendingApprovals: await gate.pending(),
            generatedAt: PrivacyStamp.iso(clock.now)
        )
    }

    /// Replaces any subset of the three lists. Tightening wins over a pending
    /// card: every access approval waiting when the owner edits the lists is
    /// cancelled rather than left redeemable under the old policy.
    @discardableResult
    public func update(fileRoots: [String]? = nil, commandPrefixes: [String]? = nil, networkDomains: [String]? = nil) async -> ResourcePolicySnapshot {
        if let roots = fileRoots {
            filePolicy = FileScopePolicy(roots: roots.filter { $0.hasPrefix("/") })
        }
        if let prefixes = commandPrefixes {
            commandPolicy = CommandPrefixPolicy(prefixes: prefixes)
        }
        if let domains = networkDomains {
            networkPolicy = NetworkDomainPolicy(allowedDomains: domains)
        }
        for kind in ResourcePolicyKind.allCases {
            await gate.cancelPending(kindPrefix: kind.rawValue)
        }
        persist()
        return await snapshot()
    }

    /// Widens the network allowlist by appending hosts. Unlike `update`, it
    /// does not cancel pending approvals: an optional bridge registering its
    /// official API hosts is an addition the owner already turned on, and it
    /// must not void an unrelated access card that happens to be waiting.
    @discardableResult
    public func addNetworkDomains(_ domains: [String]) async -> ResourcePolicySnapshot {
        var merged = networkPolicy.allowedDomains
        for domain in domains {
            let normalised = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalised.isEmpty, !merged.contains(normalised) {
                merged.append(normalised)
            }
        }
        guard merged.count != networkPolicy.allowedDomains.count else { return await snapshot() }
        networkPolicy = NetworkDomainPolicy(allowedDomains: merged)
        persist()
        return await snapshot()
    }

    public static func accessDigest(kind: ResourcePolicyKind, target: String) -> String {
        Digest.sha256Hex("resource.v1|\(kind.rawValue)|\(target)")
    }

    /// The normalized target the digest is computed over. File paths canonicalize
    /// here so requesting with `~/x` and authorizing with the expanded path hash
    /// the same string — and so a symlink cannot be re-pointed between the two.
    public func normalizedTarget(kind: ResourcePolicyKind, target: String) -> String {
        switch kind {
        case .fileScope: return FileScopePolicy.canonical(target)
        case .command: return target.trimmingCharacters(in: .whitespacesAndNewlines)
        case .network: return NetworkDomainPolicy.normalizedHost(target) ?? ""
        }
    }

    /// Mints a card for an `ask` verdict. Callers should have evaluated first; a
    /// direct call is the console's "request anyway" path, so the gate stays the
    /// only authority over what may be redeemed.
    public func requestAccess(kind: ResourcePolicyKind, target: String, reason: String = "") async throws -> OneShotApprovalTicket {
        let normalized = normalizedTarget(kind: kind, target: target)
        guard !normalized.isEmpty else { throw OneShotApprovalError.invalidRequest("target") }
        let digest = Self.accessDigest(kind: kind, target: normalized)
        let title = "\(kind.titleZh) · \(kind.titleEn)"
        let detail = reason.isEmpty
            ? "资源越界访问，批准后仅可使用一次 / out-of-scope resource access, redeemable once"
            : reason
        return try await gate.request(kind: kind.rawValue, target: normalized, digest: digest, title: title, detail: detail)
    }

    /// Redeems an approved out-of-scope access. Consumes the approval.
    public func authorizeAccess(kind: ResourcePolicyKind, target: String, approvalID: String, receipt: String) async throws -> OneShotAuthorization {
        let normalized = normalizedTarget(kind: kind, target: target)
        guard !normalized.isEmpty else { throw OneShotApprovalError.invalidRequest("target") }
        return try await gate.authorize(
            id: approvalID,
            receipt: receipt,
            kind: kind.rawValue,
            target: normalized,
            digest: Self.accessDigest(kind: kind, target: normalized)
        )
    }

    public func decideAccess(id: String, verb: String, receipt: String) async throws -> ResourcePolicySnapshot {
        try await gate.decide(id: id, verb: verb, receipt: receipt)
        return await snapshot()
    }

    private func persist() {
        guard let url = configURL else { return }
        let document = ResourcePolicyDocument(
            fileRoots: filePolicy.roots,
            commandPrefixes: commandPolicy.prefixes,
            networkDomains: networkPolicy.allowedDomains
        )
        guard let data = try? JSONEncoder().encode(document) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - Console control payloads

public struct ResourcePolicyControlRequest: Codable, Sendable, Equatable {
    public var fileRoots: [String]?
    public var commandPrefixes: [String]?
    public var networkDomains: [String]?
    public var approvalID: String?
    public var receipt: String?
    public var verb: String?

    public init(
        fileRoots: [String]? = nil,
        commandPrefixes: [String]? = nil,
        networkDomains: [String]? = nil,
        approvalID: String? = nil,
        receipt: String? = nil,
        verb: String? = nil
    ) {
        self.fileRoots = fileRoots
        self.commandPrefixes = commandPrefixes
        self.networkDomains = networkDomains
        self.approvalID = approvalID
        self.receipt = receipt
        self.verb = verb
    }
}

public struct ResourcePolicyControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var outcome: String
    public var detail: String
    public var policy: ResourcePolicySnapshot

    public init(ok: Bool, outcome: String, detail: String, policy: ResourcePolicySnapshot) {
        self.ok = ok
        self.outcome = outcome
        self.detail = detail
        self.policy = policy
    }
}
