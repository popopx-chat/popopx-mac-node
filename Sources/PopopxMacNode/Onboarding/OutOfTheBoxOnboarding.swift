import Foundation
import Darwin

// MARK: - Out-of-the-box onboarding
//
// The zero-terminal first run: identity in the Keychain, a safe default
// configuration, a loopback console port with fallback, hardware advice and a
// capability catalog that is honest about what runs before any model package
// is downloaded. Everything here is injected — the app passes the Keychain
// store, the system profiler and a port probe; tests pass fakes and temp
// paths — so no unit test touches the real Keychain or the real layout.

// MARK: Errors

public enum OnboardingError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    /// The persisted identity exists but cannot be used. Generating a new seed
    /// here would silently replace this install's identity; refuse instead.
    case unreadableSeed(String)
    /// Neither the Keychain nor a file could persist the seed. The caller runs
    /// memory-only and must say so rather than pretend a restart will find it.
    case keychainUnavailable(String)
    case persistence(String)
    case invalidPairingURI(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unreadableSeed: return .securityViolation
        case .keychainUnavailable: return .externalDependency
        case .persistence: return .retryable
        case .invalidPairingURI: return .userInput
        }
    }

    public var description: String {
        switch self {
        case let .unreadableSeed(detail): return "onboarding: \(detail)"
        case let .keychainUnavailable(detail): return "onboarding: \(detail)"
        case let .persistence(detail): return "onboarding: \(detail)"
        case let .invalidPairingURI(detail): return "onboarding: \(detail)"
        }
    }
}

// MARK: - Identity seed custody

/// Where the node identity seed lives. The Keychain implementation wraps
/// `HubSecretStoring`; tests use in-memory fakes. `isPersistent` is the honest
/// question "will the next launch find this again", not "did the write return".
public protocol NodeIdentitySeedStoring: Sendable {
    var backingName: String { get }
    var isPersistent: Bool { get }
    func hasSeed() -> Bool
    func loadSeed() -> Data?
    @discardableResult func saveSeed(_ seed: Data) -> Bool
    @discardableResult func deleteSeed() -> Bool
}

public struct SecretBackedNodeIdentitySeedStore: NodeIdentitySeedStoring {
    /// A reference, not a secret: it names the item inside the Keychain service.
    public static let reference = "node/identity/seed"

    private let secrets: any HubSecretStoring

    public init(secrets: any HubSecretStoring) {
        self.secrets = secrets
    }

    public var backingName: String { secrets.backingName }
    public var isPersistent: Bool { secrets.isPersistent }

    public func hasSeed() -> Bool {
        secrets.secret(for: Self.reference) != nil
    }

    public func loadSeed() -> Data? {
        guard let text = secrets.secret(for: Self.reference) else { return nil }
        return TextKit.base64URLDecode(text)
    }

    @discardableResult
    public func saveSeed(_ seed: Data) -> Bool {
        guard seed.count == 32 else { return false }
        return secrets.store(TextKit.base64URL(seed), for: Self.reference)
    }

    @discardableResult
    public func deleteSeed() -> Bool {
        secrets.delete(reference: Self.reference)
    }
}

/// Where the seed the bridge actually loaded came from. Reported by the
/// onboarding card so "identity in the Keychain" is a measured fact.
public enum NodeIdentitySource: String, Codable, Sendable, Equatable {
    case keychain
    case keychainMigrated
    case file
    case generatedKeychain
    case generatedFile
}

public struct NodeIdentityResolution: Sendable, Equatable {
    public var seed: Data
    public var source: NodeIdentitySource
    public var createdNew: Bool
    public var warning: String?

    public init(seed: Data, source: NodeIdentitySource, createdNew: Bool, warning: String? = nil) {
        self.seed = seed
        self.source = source
        self.createdNew = createdNew
        self.warning = warning
    }
}

/// One resolution order shared by the bridge and the first-run bootstrap:
/// persistent store → legacy file adoption → new seed. The legacy file is
/// adopted, never rewritten, and stays in place for rollback; a fresh
/// Keychain-only install never mints a seed file.
public enum NodeIdentityResolver {
    private enum LegacyRead {
        case absent
        case unreadable
        case invalid(Data)
        case seed(Data)
    }

    public static func resolve(
        store: (any NodeIdentitySeedStoring)?,
        legacyFile: URL,
        fileManager: FileManager = .default
    ) -> Result<NodeIdentityResolution, OnboardingError> {
        if let store, store.isPersistent {
            return resolveWithKeychain(store: store, legacyFile: legacyFile, fileManager: fileManager)
        }
        return resolveWithFile(legacyFile: legacyFile, fileManager: fileManager)
    }

    private static func resolveWithKeychain(
        store: any NodeIdentitySeedStoring,
        legacyFile: URL,
        fileManager: FileManager
    ) -> Result<NodeIdentityResolution, OnboardingError> {
        if store.hasSeed() {
            guard let seed = store.loadSeed(), seed.count == 32 else {
                return .failure(.unreadableSeed(
                    "钥匙串中的节点种子不可读 / the Keychain identity seed is unreadable; refusing to replace the existing identity"
                ))
            }
            return .success(NodeIdentityResolution(seed: seed, source: .keychain, createdNew: false))
        }
        switch readLegacy(legacyFile, fileManager: fileManager) {
        case .seed(let seed):
            if store.saveSeed(seed) {
                return .success(NodeIdentityResolution(seed: seed, source: .keychainMigrated, createdNew: false))
            }
            return .success(NodeIdentityResolution(
                seed: seed,
                source: .file,
                createdNew: false,
                warning: "钥匙串写入失败，继续使用 node.key / the Keychain write failed; pairing/node.key remains authoritative"
            ))
        case .unreadable:
            return .failure(.unreadableSeed(
                "无法读取 node.key，为避免覆盖现有身份已停止生成新密钥 / cannot read node.key; refusing to replace the existing identity"
            ))
        case .invalid(let data):
            let warning = quarantine(data, at: legacyFile, fileManager: fileManager)
            return generate(into: store, legacyFile: legacyFile, fileManager: fileManager, warning: warning)
        case .absent:
            return generate(into: store, legacyFile: legacyFile, fileManager: fileManager, warning: nil)
        }
    }

    private static func resolveWithFile(
        legacyFile: URL,
        fileManager: FileManager
    ) -> Result<NodeIdentityResolution, OnboardingError> {
        switch readLegacy(legacyFile, fileManager: fileManager) {
        case .seed(let seed):
            return .success(NodeIdentityResolution(seed: seed, source: .file, createdNew: false))
        case .unreadable:
            return .failure(.unreadableSeed(
                "无法读取 node.key，为避免覆盖现有身份已停止生成新密钥 / cannot read node.key; refusing to replace the existing identity"
            ))
        case .invalid(let data):
            let warning = quarantine(data, at: legacyFile, fileManager: fileManager)
            return generateWithoutStore(legacyFile: legacyFile, fileManager: fileManager, warning: warning)
        case .absent:
            return generateWithoutStore(legacyFile: legacyFile, fileManager: fileManager, warning: nil)
        }
    }

    private static func generate(
        into store: any NodeIdentitySeedStoring,
        legacyFile: URL,
        fileManager: FileManager,
        warning: String?
    ) -> Result<NodeIdentityResolution, OnboardingError> {
        guard let seed = SBSigning.generate()?.seed else {
            return .failure(.keychainUnavailable("CryptoKit Ed25519 不可用 / Ed25519 is unavailable"))
        }
        if store.saveSeed(seed) {
            return .success(NodeIdentityResolution(seed: seed, source: .generatedKeychain, createdNew: true, warning: warning))
        }
        guard writeLegacy(seed, to: legacyFile, fileManager: fileManager) else {
            return .failure(.keychainUnavailable(
                "无法持久化节点身份（钥匙串与文件均失败）/ could not persist the node identity (Keychain and file both failed)"
            ))
        }
        return .success(NodeIdentityResolution(
            seed: seed,
            source: .generatedFile,
            createdNew: true,
            warning: joined(warning, "钥匙串不可用，身份已写入 node.key / the Keychain was unavailable, so the identity was written to pairing/node.key")
        ))
    }

    private static func generateWithoutStore(
        legacyFile: URL,
        fileManager: FileManager,
        warning: String?
    ) -> Result<NodeIdentityResolution, OnboardingError> {
        guard let seed = SBSigning.generate()?.seed else {
            return .failure(.keychainUnavailable("CryptoKit Ed25519 不可用 / Ed25519 is unavailable"))
        }
        guard writeLegacy(seed, to: legacyFile, fileManager: fileManager) else {
            return .failure(.keychainUnavailable(
                "无法写入 node.key（权限或磁盘）/ could not persist the node key"
            ))
        }
        return .success(NodeIdentityResolution(seed: seed, source: .generatedFile, createdNew: true, warning: warning))
    }

    private static func readLegacy(_ url: URL, fileManager: FileManager) -> LegacyRead {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return fileManager.fileExists(atPath: url.path) ? .unreadable : .absent
        }
        guard !data.isEmpty else { return .absent }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if let decoded = TextKit.base64URLDecode(text), decoded.count == 32 {
            return .seed(decoded)
        }
        if data.count == 32 {
            return .seed(data)
        }
        return .invalid(data)
    }

    /// Moves a file we cannot parse aside instead of overwriting it, and says
    /// where it went without printing the home directory.
    private static func quarantine(_ data: Data, at url: URL, fileManager: FileManager) -> String {
        let discarded = url.deletingLastPathComponent()
            .appendingPathComponent("node.key.unreadable-\(Digest.short(data, length: 8))")
        try? fileManager.moveItem(at: url, to: discarded)
        return "node.key 不是可识别的 Ed25519 种子，已原样保留在 "
            + "\(AppPaths.anonymise(discarded.path)) 并重新生成 / unreadable key file preserved and a new one generated"
    }

    private static func writeLegacy(_ seed: Data, to url: URL, fileManager: FileManager) -> Bool {
        let encoded = TextKit.base64URL(seed).data(using: .utf8) ?? Data()
        return SBStore.writeRaw(encoded, to: url, fileProtection: true)
    }

    private static func joined(_ first: String?, _ second: String) -> String {
        guard let first, !first.isEmpty else { return second }
        return first + " · " + second
    }
}

// MARK: - Hardware advice

public enum OnboardingComputeTier: String, Codable, Sendable, Equatable, CaseIterable {
    /// ≤ 16 GB: a small 4-bit model or zero models.
    case lightweight
    /// 17–31 GB: a quantised 7–8B model.
    case balanced
    /// ≥ 32 GB: a larger quantised model.
    case highPerformance

    public static func advise(memoryGB: Int) -> OnboardingComputeTier {
        if memoryGB <= 16 { return .lightweight }
        if memoryGB >= 32 { return .highPerformance }
        return .balanced
    }

    public var titleZh: String {
        switch self {
        case .lightweight: return "轻量档"
        case .balanced: return "均衡档"
        case .highPerformance: return "高性能档"
        }
    }

    public var titleEn: String {
        switch self {
        case .lightweight: return "Lightweight"
        case .balanced: return "Balanced"
        case .highPerformance: return "High performance"
        }
    }
}

public struct OnboardingComputeAdvice: Codable, Sendable, Equatable {
    public var tier: OnboardingComputeTier
    public var memoryGB: Int
    public var quantization: String
    public var recommendedModel: String
    public var titleZh: String
    public var titleEn: String
    public var recommendationZh: String
    public var recommendationEn: String

    public static func advice(memoryGB: Int) -> OnboardingComputeAdvice {
        let tier = OnboardingComputeTier.advise(memoryGB: memoryGB)
        switch tier {
        case .lightweight:
            return OnboardingComputeAdvice(
                tier: tier,
                memoryGB: memoryGB,
                quantization: "4-bit",
                recommendedModel: "3B",
                titleZh: tier.titleZh,
                titleEn: tier.titleEn,
                recommendationZh: "16 GB 及以下：建议 4-bit 量化的 3B 级本地模型；不下载模型也能使用全部内置能力。",
                recommendationEn: "16 GB or less: a 4-bit quantised 3B-class local model is the recommendation; every built-in capability works without downloading any model."
            )
        case .balanced:
            return OnboardingComputeAdvice(
                tier: tier,
                memoryGB: memoryGB,
                quantization: "4-bit",
                recommendedModel: "7–8B",
                titleZh: tier.titleZh,
                titleEn: tier.titleEn,
                recommendationZh: "17–31 GB：建议 4-bit 量化的 7–8B 本地模型；重渲染任务仍按控制台的内存准入判断。",
                recommendationEn: "17–31 GB: a 4-bit quantised 7–8B local model; heavy rendering still follows the console's memory admission verdict."
            )
        case .highPerformance:
            return OnboardingComputeAdvice(
                tier: tier,
                memoryGB: memoryGB,
                quantization: "6/8-bit",
                recommendedModel: "13–14B",
                titleZh: tier.titleZh,
                titleEn: tier.titleEn,
                recommendationZh: "32 GB 及以上：建议 6/8-bit 量化的 13–14B 本地模型。",
                recommendationEn: "32 GB or more: a 6/8-bit quantised 13–14B local model."
            )
        }
    }
}

public struct NodeHardwareReading: Codable, Sendable, Equatable {
    public var chipName: String
    public var modelIdentifier: String
    public var cpuArchitecture: String
    public var isAppleSilicon: Bool
    public var memoryGB: Int
    public var freeDiskGB: Int

    public init(
        chipName: String,
        modelIdentifier: String,
        cpuArchitecture: String,
        memoryGB: Int,
        freeDiskGB: Int
    ) {
        self.chipName = chipName
        self.modelIdentifier = modelIdentifier
        self.cpuArchitecture = cpuArchitecture
        self.isAppleSilicon = cpuArchitecture.contains("arm") || chipName.hasPrefix("Apple ")
        self.memoryGB = memoryGB
        self.freeDiskGB = freeDiskGB
    }

    public var advice: OnboardingComputeAdvice { OnboardingComputeAdvice.advice(memoryGB: memoryGB) }
}

/// The brief's onboarding-facing profiler. `HardwareProfiler` remains the
/// console's fuller portrait; this one answers the three questions the
/// first-run window asks, through an injectable reader so tests can pin the
/// tier matrix without owning the machine they run on.
public struct NodeHardwareProfiler: Sendable {
    public typealias Reader = @Sendable () -> NodeHardwareReading

    private let reader: Reader

    public init(read: @escaping Reader = { NodeHardwareProfiler.systemReading() }) {
        self.reader = read
    }

    public func reading() -> NodeHardwareReading { reader() }

    public static func systemReading() -> NodeHardwareReading {
        let memoryGB = Int(Sysctl.memorySize / (1024 * 1024 * 1024))
        let architecture = Sysctl.string("hw.machine") ?? "unknown"
        let chip = Sysctl.chipName ?? architecture
        let freeBytes = (try? URL(fileURLWithPath: "/").resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage) ?? 0
        return NodeHardwareReading(
            chipName: chip,
            modelIdentifier: Sysctl.modelIdentifier ?? "unknown",
            cpuArchitecture: architecture,
            memoryGB: memoryGB,
            freeDiskGB: max(0, Int(freeBytes / 1_000_000_000))
        )
    }
}

// MARK: - Capability catalog

public struct OnboardingCapability: Codable, Sendable, Equatable, Identifiable {
    public enum Availability: String, Codable, Sendable {
        case ready
        case optionalPack
    }

    public var id: String
    public var titleZh: String
    public var titleEn: String
    public var detailZh: String
    public var detailEn: String
    public var availability: Availability

    public init(
        id: String,
        titleZh: String,
        titleEn: String,
        detailZh: String,
        detailEn: String,
        availability: Availability
    ) {
        self.id = id
        self.titleZh = titleZh
        self.titleEn = titleEn
        self.detailZh = detailZh
        self.detailEn = detailEn
        self.availability = availability
    }

    /// Capabilities that work on a fresh install with no model package and no
    /// network: they ride the system frameworks the node already links.
    public static let zeroDownload: [OnboardingCapability] = [
        OnboardingCapability(
            id: "document-text",
            titleZh: "文档文本抽取",
            titleEn: "Document text extraction",
            detailZh: "本地读取文本、PDF 与导入资料，零模型、零联网。",
            detailEn: "Reads text, PDFs and imported material locally — no model, no network.",
            availability: .ready
        ),
        OnboardingCapability(
            id: "image-processing",
            titleZh: "图片格式与尺寸处理",
            titleEn: "Image format and size processing",
            detailZh: "系统原生编解码与缩放，不经过任何外部服务。",
            detailEn: "Native system codecs and resizing; nothing leaves this Mac.",
            availability: .ready
        ),
        OnboardingCapability(
            id: "vision-ocr",
            titleZh: "系统原生 OCR",
            titleEn: "Native OCR",
            detailZh: "Vision 文字识别，随系统附带，无需下载。",
            detailEn: "Vision text recognition ships with macOS — nothing to download.",
            availability: .ready
        ),
        OnboardingCapability(
            id: "speech-transcription",
            titleZh: "语音转写",
            titleEn: "Speech transcription",
            detailZh: "本机语音识别管道，音频不上传。",
            detailEn: "On-device speech pipeline; audio is never uploaded.",
            availability: .ready
        ),
        OnboardingCapability(
            id: "solo-actions",
            titleZh: "安全 Solo 动作",
            titleEn: "Safe Solo actions",
            detailZh: "脚本与打包动作经统一运行时与哨兵审批，高危动作保持默认确认。",
            detailEn: "Script and packaging actions run through the shared runtime and sentinel approvals; high-risk actions still ask the owner.",
            availability: .ready
        ),
    ]

    /// Packs that extend the node but need a download or a toolchain.
    public static let optionalPacks: [OnboardingCapability] = [
        OnboardingCapability(
            id: "ollama-models",
            titleZh: "本地大模型包（Ollama）",
            titleEn: "Local LLM pack (Ollama)",
            detailZh: "由本机 Ollama 拉取，按内存档位选择量化；不安装时对话增强能力保持关闭。",
            detailEn: "Pulled by the local Ollama daemon; the quantisation follows the memory tier. Without it the conversational features stay off.",
            availability: .optionalPack
        ),
        OnboardingCapability(
            id: "ltx-video",
            titleZh: "LTX 视频渲染权重",
            titleEn: "LTX video weights",
            detailZh: "重渲染需要下载视频权重并满足内存准入。",
            detailEn: "Heavy rendering needs the video weights plus a passing memory-admission verdict.",
            availability: .optionalPack
        ),
        OnboardingCapability(
            id: "media-toolchain",
            titleZh: "媒体工具链（ffmpeg 等）",
            titleEn: "Media toolchain (ffmpeg and friends)",
            detailZh: "响度归一与渲染经由本机工具链；缺失时显式拒绝，不伪造成功。",
            detailEn: "Loudness normalisation and rendering use the local toolchain; when missing the step refuses instead of faking success.",
            availability: .optionalPack
        ),
    ]
}

// MARK: - Pairing URI and QR

/// `popopx://node/<node_id>?fp=<fingerprint>` — the stable identity URI the
/// onboarding window shows. It names the node; it is not a one-time pairing
/// offer and carries no credential.
public struct NodePairingURI: Sendable, Equatable {
    public static let scheme = "popopx"
    public static let host = "node"

    public var nodeID: String
    public var fingerprint: String

    public var string: String {
        "\(Self.scheme)://\(Self.host)/\(nodeID)?fp=\(fingerprint)"
    }

    public init?(nodeID: String, fingerprint: String) {
        let id = nodeID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !id.isEmpty, id.count <= 64,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        let fp = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (8...64).contains(fp.count),
              fp.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { return nil }
        self.nodeID = id
        self.fingerprint = fp
    }

    public init?(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == Self.scheme,
              components.host?.lowercased() == Self.host,
              components.user == nil, components.password == nil, components.port == nil,
              components.fragment == nil
        else { return nil }
        let path = components.path
        guard path.hasPrefix("/"), path.count > 1 else { return nil }
        let id = String(path.dropFirst())
        guard !id.contains("/") else { return nil }
        let items = components.queryItems ?? []
        guard items.count == 1, items[0].name == "fp", let fp = items[0].value else { return nil }
        self.init(nodeID: id, fingerprint: fp)
    }
}

public enum OnboardingQRCode {
    public static let defaultPixelSize = 512

    public static func render(uri: String, pixelSize: Int = OnboardingQRCode.defaultPixelSize) -> QRAsset? {
        let render = SBQRCode.render(uri, pixelSize: pixelSize)
        guard let png = render.png else { return nil }
        return QRAsset(png: png, pixelSize: render.pixelSize)
    }

    public static func svg(uri: String) -> String? {
        SBQRCode.svg(uri).svg
    }
}

// MARK: - Console port fallback

public enum ConsolePortSelector {
    /// true when the caller may bind this loopback port right now.
    public typealias Probe = @Sendable (_ host: String, _ port: UInt16) -> Bool

    /// Walks `preferred … preferred+span-1` and answers the first bindable
    /// port, or nil when every candidate is taken. nil is honest — the caller
    /// reports a bind failure instead of guessing again.
    public static func choose(
        preferred: UInt16,
        span: Int = 20,
        host: String = NodeWire.consoleHost,
        probe: Probe = { host, port in ConsolePortSelector.loopbackBindable(host: host, port: port) }
    ) -> UInt16? {
        guard preferred > 0 else { return nil }
        let count = min(max(span, 1), 200)
        for offset in 0..<count {
            guard let candidate = UInt16(exactly: Int(preferred) + offset) else { break }
            if probe(host, candidate) { return candidate }
        }
        return nil
    }

    /// A real bind probe on the loopback address, with the listener's own
    /// `SO_REUSEADDR` semantics, so "free" means "this listener could bind".
    public static func loopbackBindable(host: String, port: UInt16) -> Bool {
        guard port > 0 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return false }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}

// MARK: - Persisted onboarding state

public struct OnboardingState: Codable, Sendable, Equatable {
    public static let schemaVersion = 1

    public var schemaVersion: Int
    public var nodeName: String
    /// The local private mode is a statement of fact, not a preference: the
    /// console binds 127.0.0.1 and paired devices reach it through the hub.
    /// The flag is stored so the payload can say what the owner saw.
    public var localOnly: Bool
    public var consoleHost: String
    public var consolePort: Int
    public var completed: Bool
    public var skipped: Bool
    public var completedAt: Date?
    public var createdAt: Date
    public var identitySource: String
    public var lastOpenedStep: Int

    public init(
        nodeName: String,
        localOnly: Bool = true,
        consoleHost: String = NodeWire.consoleHost,
        consolePort: Int = Int(NodeWire.consolePort),
        completed: Bool = false,
        skipped: Bool = false,
        completedAt: Date? = nil,
        createdAt: Date = Date(),
        identitySource: String = "unknown",
        lastOpenedStep: Int = 1
    ) {
        self.schemaVersion = Self.schemaVersion
        self.nodeName = nodeName
        self.localOnly = localOnly
        self.consoleHost = consoleHost
        self.consolePort = consolePort
        self.completed = completed
        self.skipped = skipped
        self.completedAt = completedAt
        self.createdAt = createdAt
        self.identitySource = identitySource
        self.lastOpenedStep = lastOpenedStep
    }
}

public struct OnboardingStore: Sendable {
    public var fileURL: URL

    public init(fileURL: URL = AppPaths.onboardingFile) {
        self.fileURL = fileURL
    }

    /// nil for absent, corrupt or newer-schema documents; the bootstrap then
    /// writes a fresh, safe state instead of failing the launch.
    public func load() -> OnboardingState? {
        guard let data = try? Data(contentsOf: fileURL),
              let state = NodeJSON.decode(OnboardingState.self, from: data),
              state.schemaVersion <= OnboardingState.schemaVersion
        else { return nil }
        return state
    }

    @discardableResult
    public func save(_ state: OnboardingState) -> Bool {
        SBStore.write(state, to: fileURL, fileProtection: true)
    }

    /// Read-merge-write so a completion click never resurrects a stale name it
    /// did not see. Answers the persisted state, or nil when the write failed.
    @discardableResult
    public func update(_ transform: (inout OnboardingState) -> Void) -> OnboardingState? {
        guard var state = load() else { return nil }
        transform(&state)
        return save(state) ? state : nil
    }
}

// MARK: - First-run bootstrap

public struct FirstRunOutcome: Sendable, Equatable {
    public var state: OnboardingState
    public var consolePort: UInt16?
    public var identityCreated: Bool
    public var identityInKeychain: Bool
    public var warnings: [String]
}

public enum FirstRunBootstrap {
    /// The Mac's name, stripped of the Bonjour suffix; the onboarding field is
    /// pre-filled with it and the owner may keep it.
    public static func defaultNodeName() -> String {
        if let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        let process = ProcessInfo.processInfo.hostName
        let stripped = process.hasSuffix(".local") ? String(process.dropLast(6)) : process
        return stripped.isEmpty ? "POPOPX Node" : stripped
    }

    /// Idempotent and safe to call every launch: it resolves the identity
    /// through the shared resolver, picks a bindable console port and persists
    /// the onboarding state. The bridge later loads the same seed; nothing
    /// here starts a listener.
    public static func prepare(
        store: OnboardingStore = OnboardingStore(),
        identityStore: (any NodeIdentitySeedStoring)?,
        legacyKeyFile: URL = AppPaths.nodeKeyFile,
        preferredPort: UInt16 = NodeWire.consolePort,
        host: String = NodeWire.consoleHost,
        defaultNodeName: String = FirstRunBootstrap.defaultNodeName(),
        ensureLayout: () -> Void = { _ = try? AppPaths.ensureLayout() },
        portProbe: ConsolePortSelector.Probe = { host, port in ConsolePortSelector.loopbackBindable(host: host, port: port) }
    ) -> FirstRunOutcome {
        var warnings: [String] = []
        ensureLayout()
        guard let port = ConsolePortSelector.choose(preferred: preferredPort, host: host, probe: portProbe) else {
            warnings.append("控制台端口 \(preferredPort)…\(Int(preferredPort) + 19) 均被占用 / every candidate console port is taken")
            return finish(
                store: store,
                existing: store.load(),
                nodeName: defaultNodeName,
                host: host,
                port: nil,
                identityStore: identityStore,
                legacyKeyFile: legacyKeyFile,
                warnings: warnings
            )
        }
        return finish(
            store: store,
            existing: store.load(),
            nodeName: defaultNodeName,
            host: host,
            port: port,
            identityStore: identityStore,
            legacyKeyFile: legacyKeyFile,
            warnings: warnings
        )
    }

    private static func finish(
        store: OnboardingStore,
        existing: OnboardingState?,
        nodeName: String,
        host: String,
        port: UInt16?,
        identityStore: (any NodeIdentitySeedStoring)?,
        legacyKeyFile: URL,
        warnings: [String]
    ) -> FirstRunOutcome {
        var warnings = warnings
        var identityCreated = false
        var identityInKeychain = false
        var identitySource = "unknown"
        if let identityStore {
            switch NodeIdentityResolver.resolve(store: identityStore, legacyFile: legacyKeyFile) {
            case .success(let resolution):
                identityCreated = resolution.createdNew
                identitySource = resolution.source.rawValue
                identityInKeychain = identityStore.isPersistent
                    && (resolution.source == .keychain || resolution.source == .keychainMigrated
                        || resolution.source == .generatedKeychain)
                if let warning = resolution.warning { warnings.append(warning) }
            case .failure(let error):
                identitySource = "unreadable"
                warnings.append(error.description)
            }
        }
        var state = existing ?? OnboardingState(nodeName: nodeName)
        state.consoleHost = host
        if let port { state.consolePort = Int(port) }
        state.identitySource = identitySource
        if !store.save(state) {
            warnings.append("引导状态无法写入 \(AppPaths.anonymise(url: store.fileURL)) / the onboarding state could not be persisted")
        }
        return FirstRunOutcome(
            state: state,
            consolePort: port,
            identityCreated: identityCreated,
            identityInKeychain: identityInKeychain,
            warnings: warnings
        )
    }
}

// MARK: - Status payload (native window and web card share this)

public struct OnboardingStatusPayload: Codable, Sendable, Equatable {
    public var available: Bool
    public var completed: Bool
    public var skipped: Bool
    public var nodeName: String
    public var localOnly: Bool
    public var consoleHost: String
    public var consolePort: Int
    public var nodeID: String
    public var fingerprint: String
    public var pairingURI: String?
    public var chipName: String
    public var cpuArchitecture: String
    public var isAppleSilicon: Bool
    public var memoryGB: Int
    public var freeDiskGB: Int
    public var tier: String
    public var tierTitleZh: String
    public var tierTitleEn: String
    public var recommendationZh: String
    public var recommendationEn: String
    public var readyCapabilities: [OnboardingCapability]
    public var optionalPacks: [OnboardingCapability]
    public var identityInKeychain: Bool
    public var identitySource: String
    public var completedAt: Date?
    public var warnings: [String]
    public var generatedAt: Date

    public static let unavailable = OnboardingStatusPayload(
        available: false,
        completed: false,
        skipped: false,
        nodeName: "",
        localOnly: true,
        consoleHost: NodeWire.consoleHost,
        consolePort: Int(NodeWire.consolePort),
        nodeID: "",
        fingerprint: "",
        pairingURI: nil,
        chipName: "",
        cpuArchitecture: "",
        isAppleSilicon: false,
        memoryGB: 0,
        freeDiskGB: 0,
        tier: "",
        tierTitleZh: "",
        tierTitleEn: "",
        recommendationZh: "",
        recommendationEn: "",
        readyCapabilities: [],
        optionalPacks: [],
        identityInKeychain: false,
        identitySource: "unavailable",
        completedAt: nil,
        warnings: [],
        generatedAt: Date(timeIntervalSince1970: 0)
    )

    public init(
        available: Bool,
        completed: Bool,
        skipped: Bool,
        nodeName: String,
        localOnly: Bool,
        consoleHost: String,
        consolePort: Int,
        nodeID: String,
        fingerprint: String,
        pairingURI: String?,
        chipName: String,
        cpuArchitecture: String,
        isAppleSilicon: Bool,
        memoryGB: Int,
        freeDiskGB: Int,
        tier: String,
        tierTitleZh: String,
        tierTitleEn: String,
        recommendationZh: String,
        recommendationEn: String,
        readyCapabilities: [OnboardingCapability],
        optionalPacks: [OnboardingCapability],
        identityInKeychain: Bool,
        identitySource: String,
        completedAt: Date?,
        warnings: [String],
        generatedAt: Date = Date()
    ) {
        self.available = available
        self.completed = completed
        self.skipped = skipped
        self.nodeName = nodeName
        self.localOnly = localOnly
        self.consoleHost = consoleHost
        self.consolePort = consolePort
        self.nodeID = nodeID
        self.fingerprint = fingerprint
        self.pairingURI = pairingURI
        self.chipName = chipName
        self.cpuArchitecture = cpuArchitecture
        self.isAppleSilicon = isAppleSilicon
        self.memoryGB = memoryGB
        self.freeDiskGB = freeDiskGB
        self.tier = tier
        self.tierTitleZh = tierTitleZh
        self.tierTitleEn = tierTitleEn
        self.recommendationZh = recommendationZh
        self.recommendationEn = recommendationEn
        self.readyCapabilities = readyCapabilities
        self.optionalPacks = optionalPacks
        self.identityInKeychain = identityInKeychain
        self.identitySource = identitySource
        self.completedAt = completedAt
        self.warnings = warnings
        self.generatedAt = generatedAt
    }

    /// The short fingerprint the pairing URI carries: the first bytes of the
    /// raw Ed25519 public key. A decoded public key is preferred; anything
    /// odd falls back to a text digest so the URI still renders.
    public static func fingerprint(publicKeyBase64URL: String) -> String {
        if let raw = TextKit.base64URLDecode(publicKeyBase64URL), raw.count == 32 {
            return Digest.short(raw, length: 8)
        }
        return TextKit.fingerprint(publicKeyBase64URL, length: 8)
    }
}

/// One answer to a first-run write (`complete` / `skip`): whether it landed
/// and the status payload read back after the write.
public struct OnboardingActionResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var outcome: String
    public var detail: String
    public var onboarding: OnboardingStatusPayload

    public init(ok: Bool, outcome: String, detail: String, onboarding: OnboardingStatusPayload) {
        self.ok = ok
        self.outcome = outcome
        self.detail = detail
        self.onboarding = onboarding
    }
}

/// The 「一键运行演示任务」 answer: the task actually submitted through the
/// shared runtime, its state as observed, and the refreshed payload.
public struct OnboardingDemoReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var outcome: String
    public var detail: String
    public var taskID: String?
    public var engine: String
    public var action: String
    public var state: String
    public var onboarding: OnboardingStatusPayload

    public init(
        ok: Bool,
        outcome: String,
        detail: String,
        taskID: String?,
        engine: String,
        action: String,
        state: String,
        onboarding: OnboardingStatusPayload
    ) {
        self.ok = ok
        self.outcome = outcome
        self.detail = detail
        self.taskID = taskID
        self.engine = engine
        self.action = action
        self.state = state
        self.onboarding = onboarding
    }
}

/// Everything the console needs to answer `onboardingStatus()` without
/// reaching back into the app target. Built once by the composition root.
public struct OnboardingContext: Sendable {
    public var store: OnboardingStore
    public var hardware: NodeHardwareReading
    public var consoleHost: String
    public var recordedPort: Int
    public var identityStore: (any NodeIdentitySeedStoring)?

    public init(
        store: OnboardingStore,
        hardware: NodeHardwareReading,
        consoleHost: String = NodeWire.consoleHost,
        recordedPort: Int = Int(NodeWire.consolePort),
        identityStore: (any NodeIdentitySeedStoring)?
    ) {
        self.store = store
        self.hardware = hardware
        self.consoleHost = consoleHost
        self.recordedPort = recordedPort
        self.identityStore = identityStore
    }

    public func payload(
        nodeID: String,
        fingerprint: String,
        pairingURI: String?,
        consolePort: Int?,
        warnings: [String] = []
    ) -> OnboardingStatusPayload {
        let advice = hardware.advice
        let state = store.load() ?? OnboardingState(nodeName: FirstRunBootstrap.defaultNodeName())
        var mergedWarnings = warnings
        if let identityStore, !identityStore.isPersistent {
            mergedWarnings.append("钥匙串不可用，身份暂存于本机文件 / the Keychain is unavailable, so the identity lives in a local file")
        }
        return OnboardingStatusPayload(
            available: true,
            completed: state.completed,
            skipped: state.skipped,
            nodeName: state.nodeName,
            localOnly: state.localOnly,
            consoleHost: state.consoleHost,
            consolePort: consolePort ?? state.consolePort,
            nodeID: nodeID,
            fingerprint: fingerprint,
            pairingURI: pairingURI,
            chipName: hardware.chipName,
            cpuArchitecture: hardware.cpuArchitecture,
            isAppleSilicon: hardware.isAppleSilicon,
            memoryGB: hardware.memoryGB,
            freeDiskGB: hardware.freeDiskGB,
            tier: advice.tier.rawValue,
            tierTitleZh: advice.titleZh,
            tierTitleEn: advice.titleEn,
            recommendationZh: advice.recommendationZh,
            recommendationEn: advice.recommendationEn,
            readyCapabilities: OnboardingCapability.zeroDownload,
            optionalPacks: OnboardingCapability.optionalPacks,
            identityInKeychain: identityStore?.isPersistent == true,
            identitySource: state.identitySource,
            completedAt: state.completedAt,
            warnings: mergedWarnings
        )
    }
}
