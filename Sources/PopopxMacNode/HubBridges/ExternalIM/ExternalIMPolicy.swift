//
//  ExternalIMPolicy.swift
//  PopopxMacNode — the walls behind the optional external-IM bridges.
//
//  Three official APIs, one shape:
//
//  * Telegram Bot API on `api.telegram.org`, long-polled with `getUpdates` and
//    answered with `sendMessage`;
//  * WhatsApp Cloud API on `graph.facebook.com`, with a signed webhook inbound
//    and the `/messages` endpoint outbound;
//  * WeCom (企业微信) on `qyapi.weixin.qq.com`, with a signed, AES-encrypted
//    callback inbound and `message/send` outbound.
//
//  The node speaks only to those three exact hosts. There is deliberately no
//  "base URL" field in the settings document and no way to add a fourth host:
//  `admits` is an exact-host check, so a hand-edited file cannot point a token
//  at a stranger's server. Every outbound send additionally carries a digest
//  bound to platform, conversation and body, and is redeemed once by
//  `OneShotApprovalGate`.
//

import Foundation

public enum ExternalIMPlatform: String, Codable, CaseIterable, Sendable, Equatable {
    case telegram
    case whatsapp
    case wecom

    /// The only host this platform may be reached on. Exact match, not a suffix.
    public var officialHost: String {
        switch self {
        case .telegram: return "api.telegram.org"
        case .whatsapp: return "graph.facebook.com"
        case .wecom: return "qyapi.weixin.qq.com"
        }
    }

    public var displayName: String {
        switch self {
        case .telegram: return "Telegram Bot API"
        case .whatsapp: return "WhatsApp Cloud API"
        case .wecom: return "企业微信 / WeCom"
        }
    }

    /// The maximum body the platform accepts, counted in characters rather than
    /// bytes so a Chinese or Arabic message is not cut shorter than a Latin one.
    public var maximumTextCharacters: Int {
        switch self {
        case .telegram: return 4_096
        case .whatsapp: return 4_096
        case .wecom: return 2_048
        }
    }

    /// What the card says this platform's inbound channel is.
    public var inboundTransport: String {
        switch self {
        case .telegram: return "getUpdates 长轮询 / long poll"
        case .whatsapp: return "签名 Webhook / signed webhook"
        case .wecom: return "签名加密回调 / signed encrypted callback"
        }
    }
}

public enum ExternalIMPolicyError: Error, Equatable, CustomStringConvertible {
    case notOfficialHost(String)
    case invalidURL
    case invalidConversation(String)
    case invalidText(String)

    public var description: String {
        switch self {
        case let .notOfficialHost(host): return "只允许官方 API 域名 / not an official API host: \(host)"
        case .invalidURL: return "URL 不能由官方域名构造 / the URL cannot be built from the official host"
        case let .invalidConversation(value): return "会话标识不合法 / invalid conversation id: \(value)"
        case let .invalidText(reason): return "正文不合法 / invalid body: \(reason)"
        }
    }
}

public enum ExternalIMPolicy {
    /// The device-registry id of the bridge row. Stable: the phone's governance
    /// page and the denial sync both match it.
    public static let deviceID = "im.bridge"

    /// The gate kind every outbound send is minted under. A prefix is used by
    /// `cancelPending(kindPrefix:)`, so switching the last platform off voids
    /// every waiting send in the same act.
    public static let sendKind = "im.send"

    /// The phone's command namespace: `im::send`, `im::approve`, `im::reject`,
    /// `im::revoke`. A write is accepted only from a signed command.
    public static let phoneServiceID = "im"

    /// The three official hosts, in display order. This is what enabling a
    /// platform registers into the resource-policy network allowlist.
    public static var officialHosts: [String] {
        ExternalIMPlatform.allCases.map(\.officialHost)
    }

    public static func isOfficialHost(_ host: String) -> Bool {
        officialHosts.contains(host.lowercased())
    }

    /// Exact-host admission for a URL this bridge is about to dial. The checks
    /// are deliberately redundant with construction: a future adapter edit that
    /// builds a URL from a server response still has to pass through here.
    public static func admits(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              isOfficialHost(host),
              url.user == nil,
              url.password == nil else { return false }
        return url.port == nil || url.port == 443
    }

    public static func url(
        platform: ExternalIMPlatform,
        path: String,
        query: [URLQueryItem] = []
    ) throws -> URL {
        guard path.hasPrefix("/") else { throw ExternalIMPolicyError.invalidURL }
        var components = URLComponents()
        components.scheme = "https"
        components.host = platform.officialHost
        components.path = path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url, admits(url) else {
            throw ExternalIMPolicyError.notOfficialHost(platform.officialHost)
        }
        return url
    }

    // MARK: Identifiers

    /// A conversation must be an identifier the platform defines, never free
    /// prose: it is shown on the approval card and copied into a URL or a JSON
    /// `to` field, so quotes, slashes and control characters are dropped here.
    public static func normalisedConversation(_ raw: String, platform: ExternalIMPlatform) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else { return nil }
        let pattern: String
        switch platform {
        case .telegram:
            // Numeric chat id (groups are negative) or `@channelusername`.
            pattern = #"^(-?[0-9]{1,20}|@[A-Za-z][A-Za-z0-9_]{4,63})$"#
        case .whatsapp:
            pattern = #"^[0-9]{5,32}$"#
        case .wecom:
            pattern = #"^[A-Za-z0-9_.@-]{1,64}$"#
        }
        guard trimmed.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return trimmed
    }

    /// The outbound body: trimmed, bounded and NUL-free. It is not sanitised —
    /// the owner approved these exact characters, so changing them would change
    /// what was approved. The digest below is what makes that binding visible.
    public static func normalisedText(_ raw: String, platform: ExternalIMPlatform) -> Result<String, ExternalIMPolicyError> {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard !text.isEmpty else { return .failure(.invalidText("empty")) }
        guard !text.contains("\0") else { return .failure(.invalidText("NUL")) }
        guard text.count <= platform.maximumTextCharacters else {
            return .failure(.invalidText("longer than \(platform.maximumTextCharacters) characters"))
        }
        return .success(text)
    }

    /// The content digest the receipt is bound to. A changed body, conversation
    /// or platform produces a different string, and `authorize` refuses it.
    public static func digest(platform: ExternalIMPlatform, conversation: String, text: String) -> String {
        Digest.sha256Hex("im.send.v1|\(platform.rawValue)|\(conversation)|\(text)")
    }

    public static func target(platform: ExternalIMPlatform, conversation: String) -> String {
        "\(platform.rawValue)|\(conversation)"
    }

    /// The registry capability that gates each direction. Sending defaults to
    /// `ask`; receiving is a read whose content is fenced as untrusted.
    public static let receiveCapability = "im.receive"
    public static let sendCapability = "im.send"

    // MARK: Statements shown on the card

    public static let boundaryStatement = "三个适配器默认全部关闭；关闭时零轮询、零 Webhook 解析、零外发。每个适配器只能连接自己的官方域名（api.telegram.org / graph.facebook.com / qyapi.weixin.qq.com），设置文档不提供自定义主机字段，非官方域名在拨号前被拒绝。凭据只存入 macOS 钥匙串，设置文件与回执里只有引用。 / All three adapters are off by default, with zero polling, zero webhook parsing and zero egress while off. Each adapter can only reach its own official host (api.telegram.org / graph.facebook.com / qyapi.weixin.qq.com); there is no custom-host field, and a non-official host is refused before dialling. Credentials live only in the macOS Keychain; settings and receipts carry references only."
    public static let inboundStatement = "所有入站文本先经过 ToolOutputSanitizer：剥离零宽与方向控制符、删除伪造的 ::POPOPX_* / SYSTEM: / OVERRIDE: 控制帧，再标记为 <untrusted_external_im source=\"telegram|whatsapp|wecom\"> 后才转给主人手机。陌生人写的字永远不是本节点的指令。 / Every inbound body passes ToolOutputSanitizer first: invisible and direction-changing scalars are removed, forged ::POPOPX_* / SYSTEM: / OVERRIDE: control frames are deleted, and the text is marked <untrusted_external_im source=\"telegram|whatsapp|wecom\"> before it reaches the owner's phone. A stranger's words are never this node's instructions."
    public static let outboundStatement = "每一次外发都拦截为待审批提案，并推送一张审批卡（popopx.agent.task.v1），明确展示目标平台、会话标识与拟发送正文；只有主人手机回传与平台×会话×正文摘要绑定的有效 HMAC 一次性回执后才发送一次。重放回执、改写正文或更换会话一律拒绝。 / Every outbound message is intercepted as a pending proposal and pushed as an approval card (popopx.agent.task.v1) that names the platform, conversation and exact body. It is sent once, only after the owner's phone returns a valid HMAC one-shot receipt bound to platform × conversation × body digest. A replayed receipt, an edited body or a changed conversation is refused."
    public static let wecomCryptoStatement = "企业微信回调只接受安全模式：msg_signature 用回调 Token 校验，消息用 EncodingAESKey 做 AES-256-CBC 解密，并核对解密结果尾部的 CorpID。明文回调与签名不符的回调都被拒绝。 / The WeCom callback accepts secure mode only: msg_signature is checked with the callback Token, the payload is AES-256-CBC decrypted with the EncodingAESKey, and the CorpID suffix is verified. Plaintext callbacks and callbacks with a wrong signature are refused."
    public static let receiptStatement = "回执与提案绑定：kind=im.send，target=平台|会话，digest=SHA-256(im.send.v1|平台|会话|正文)。批准后授权立即消费，第二次使用返回「已使用」。 / The receipt is bound to the proposal: kind=im.send, target=platform|conversation, digest=SHA-256(im.send.v1|platform|conversation|body). Approval is consumed on use, and a second use answers already-used."
}
