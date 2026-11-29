//
//  ExternalIMConfig.swift
//  PopopxMacNode — the settings document and console snapshot behind
//  「外部 IM 官方桥接 / external IM bridges」.
//
//  Like every optional feature document, the whole thing is absent from an
//  older node's settings file and reads as off. It stores references, never
//  credentials: the token, app secret, verify token, callback token and
//  EncodingAESKey each live in the Keychain under `im/<platform>/<kind>`.
//
//  There is no host field. The platform enum owns the only three hosts the
//  adapters may dial, so a hand-edited JSON document has nothing to redirect.
//

import Foundation

public enum ExternalIMSecretKind: String, Codable, CaseIterable, Sendable, Equatable {
    /// Telegram bot token, WhatsApp Cloud API access token, WeCom corp secret.
    case token
    /// WhatsApp app secret, used only to verify `X-Hub-Signature-256`.
    case appSecret
    /// WhatsApp webhook verify token, compared during `hub.challenge`.
    case verifyToken
    /// WeCom callback Token, used to verify `msg_signature`.
    case callbackToken
    /// WeCom EncodingAESKey (43 characters, Base64 of 32 bytes).
    case encodingAESKey

    public var labelZh: String {
        switch self {
        case .token: return "访问令牌"
        case .appSecret: return "应用密钥"
        case .verifyToken: return "Webhook 验证令牌"
        case .callbackToken: return "回调 Token"
        case .encodingAESKey: return "回调加密密钥"
        }
    }

    public var labelEn: String {
        switch self {
        case .token: return "access token"
        case .appSecret: return "app secret"
        case .verifyToken: return "webhook verify token"
        case .callbackToken: return "callback token"
        case .encodingAESKey: return "callback AES key"
        }
    }
}

/// One platform's stored references and non-secret identifiers.
public struct ExternalIMPlatformConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var tokenRef: String
    public var appSecretRef: String
    public var verifyTokenRef: String
    public var callbackTokenRef: String
    public var encodingAESKeyRef: String
    /// WhatsApp phone-number id or WeCom CorpID. Telegram needs none: the token
    /// itself names the bot.
    public var accountID: String
    /// WeCom self-built-app agent id.
    public var agentID: String
    /// Optional default conversation for the phone's send card.
    public var defaultConversation: String

    public init(
        enabled: Bool = false,
        tokenRef: String = "",
        appSecretRef: String = "",
        verifyTokenRef: String = "",
        callbackTokenRef: String = "",
        encodingAESKeyRef: String = "",
        accountID: String = "",
        agentID: String = "",
        defaultConversation: String = ""
    ) {
        self.enabled = enabled
        self.tokenRef = tokenRef
        self.appSecretRef = appSecretRef
        self.verifyTokenRef = verifyTokenRef
        self.callbackTokenRef = callbackTokenRef
        self.encodingAESKeyRef = encodingAESKeyRef
        self.accountID = accountID
        self.agentID = agentID
        self.defaultConversation = defaultConversation
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, tokenRef, appSecretRef, verifyTokenRef, callbackTokenRef, encodingAESKeyRef,
             accountID, agentID, defaultConversation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.tokenRef = try container.decodeIfPresent(String.self, forKey: .tokenRef) ?? ""
        self.appSecretRef = try container.decodeIfPresent(String.self, forKey: .appSecretRef) ?? ""
        self.verifyTokenRef = try container.decodeIfPresent(String.self, forKey: .verifyTokenRef) ?? ""
        self.callbackTokenRef = try container.decodeIfPresent(String.self, forKey: .callbackTokenRef) ?? ""
        self.encodingAESKeyRef = try container.decodeIfPresent(String.self, forKey: .encodingAESKeyRef) ?? ""
        self.accountID = try container.decodeIfPresent(String.self, forKey: .accountID) ?? ""
        self.agentID = try container.decodeIfPresent(String.self, forKey: .agentID) ?? ""
        self.defaultConversation = try container.decodeIfPresent(String.self, forKey: .defaultConversation) ?? ""
    }

    public func ref(for kind: ExternalIMSecretKind) -> String {
        switch kind {
        case .token: return tokenRef
        case .appSecret: return appSecretRef
        case .verifyToken: return verifyTokenRef
        case .callbackToken: return callbackTokenRef
        case .encodingAESKey: return encodingAESKeyRef
        }
    }

    public mutating func setRef(_ value: String, for kind: ExternalIMSecretKind) {
        switch kind {
        case .token: tokenRef = value
        case .appSecret: appSecretRef = value
        case .verifyToken: verifyTokenRef = value
        case .callbackToken: callbackTokenRef = value
        case .encodingAESKey: encodingAESKeyRef = value
        }
    }

    public func normalised(platform: ExternalIMPlatform) -> ExternalIMPlatformConfig {
        var copy = self
        for kind in ExternalIMSecretKind.allCases {
            let value = copy.ref(for: kind).trimmingCharacters(in: .whitespacesAndNewlines)
            copy.setRef(HubSecrets.isSafeReference(value) ? value : "", for: kind)
        }
        copy.accountID = ExternalIMConfig.normalisedAccountID(copy.accountID, platform: platform)
        copy.agentID = ExternalIMConfig.normalisedAgentID(copy.agentID)
        copy.defaultConversation = ExternalIMPolicy
            .normalisedConversation(copy.defaultConversation, platform: platform) ?? ""
        return copy
    }

    /// The non-secret facts an adapter needs before it can dial at all.
    public func missingFields(platform: ExternalIMPlatform) -> [String] {
        switch platform {
        case .telegram:
            return tokenRef.isEmpty ? ["token"] : []
        case .whatsapp:
            var missing: [String] = []
            if tokenRef.isEmpty { missing.append("token") }
            if accountID.isEmpty { missing.append("phoneNumberID") }
            return missing
        case .wecom:
            var missing: [String] = []
            if tokenRef.isEmpty { missing.append("token") }
            if accountID.isEmpty { missing.append("corpID") }
            if agentID.isEmpty { missing.append("agentID") }
            return missing
        }
    }

    /// The secrets the inbound channel still needs. Kept separate from
    /// `missingFields` so the card can say "outbound ready, inbound not yet".
    public func missingInboundFields(platform: ExternalIMPlatform) -> [String] {
        switch platform {
        case .telegram:
            return tokenRef.isEmpty ? ["token"] : []
        case .whatsapp:
            var missing: [String] = []
            if appSecretRef.isEmpty { missing.append("appSecret") }
            if verifyTokenRef.isEmpty { missing.append("verifyToken") }
            if accountID.isEmpty { missing.append("phoneNumberID") }
            return missing
        case .wecom:
            var missing: [String] = []
            if callbackTokenRef.isEmpty { missing.append("callbackToken") }
            if encodingAESKeyRef.isEmpty { missing.append("encodingAESKey") }
            if accountID.isEmpty { missing.append("corpID") }
            return missing
        }
    }
}

public struct ExternalIMConfig: Codable, Sendable, Equatable {
    /// Pinned true by `normalised`. The field exists so the console can show
    /// the policy; it is not a switch.
    public var approvalRequired: Bool
    public var telegram: ExternalIMPlatformConfig
    public var whatsapp: ExternalIMPlatformConfig
    public var wecom: ExternalIMPlatformConfig

    public init(
        approvalRequired: Bool = true,
        telegram: ExternalIMPlatformConfig = ExternalIMPlatformConfig(),
        whatsapp: ExternalIMPlatformConfig = ExternalIMPlatformConfig(),
        wecom: ExternalIMPlatformConfig = ExternalIMPlatformConfig()
    ) {
        self.approvalRequired = approvalRequired
        self.telegram = telegram
        self.whatsapp = whatsapp
        self.wecom = wecom
    }

    public static let disabled = ExternalIMConfig()

    private enum CodingKeys: String, CodingKey {
        case approvalRequired, telegram, whatsapp, wecom
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.approvalRequired = try container.decodeIfPresent(Bool.self, forKey: .approvalRequired) ?? true
        self.telegram = try container.decodeIfPresent(ExternalIMPlatformConfig.self, forKey: .telegram)
            ?? ExternalIMPlatformConfig()
        self.whatsapp = try container.decodeIfPresent(ExternalIMPlatformConfig.self, forKey: .whatsapp)
            ?? ExternalIMPlatformConfig()
        self.wecom = try container.decodeIfPresent(ExternalIMPlatformConfig.self, forKey: .wecom)
            ?? ExternalIMPlatformConfig()
    }

    public func config(for platform: ExternalIMPlatform) -> ExternalIMPlatformConfig {
        switch platform {
        case .telegram: return telegram
        case .whatsapp: return whatsapp
        case .wecom: return wecom
        }
    }

    public mutating func setConfig(_ value: ExternalIMPlatformConfig, for platform: ExternalIMPlatform) {
        switch platform {
        case .telegram: telegram = value
        case .whatsapp: whatsapp = value
        case .wecom: wecom = value
        }
    }

    public var normalised: ExternalIMConfig {
        var copy = self
        copy.approvalRequired = true
        for platform in ExternalIMPlatform.allCases {
            copy.setConfig(copy.config(for: platform).normalised(platform: platform), for: platform)
        }
        return copy
    }

    public var enabledPlatforms: [ExternalIMPlatform] {
        ExternalIMPlatform.allCases.filter { config(for: $0).enabled }
    }

    public var isEnabled: Bool { !enabledPlatforms.isEmpty }

    /// The hosts that enabling this document puts into the resource-policy
    /// network allowlist. Disabling a platform leaves the other enabled hosts
    /// registered; the adapters themselves are off either way.
    public var enabledOfficialHosts: [String] {
        enabledPlatforms.map(\.officialHost)
    }

    public static func normalisedAccountID(_ raw: String, platform: ExternalIMPlatform) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch platform {
        case .telegram:
            return ""
        case .whatsapp:
            guard trimmed.count <= 32,
                  trimmed.range(of: #"^[0-9]{5,32}$"#, options: .regularExpression) != nil else { return "" }
            return trimmed
        case .wecom:
            guard trimmed.count <= 64,
                  trimmed.range(of: #"^[A-Za-z0-9]{1,64}$"#, options: .regularExpression) != nil else { return "" }
            return trimmed
        }
    }

    public static func normalisedAgentID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 20,
              trimmed.range(of: #"^[0-9]{1,20}$"#, options: .regularExpression) != nil else { return "" }
        return trimmed
    }
}

// MARK: - Snapshot

public struct ExternalIMPlatformSnapshot: Codable, Sendable, Equatable {
    public var platform: String
    public var displayName: String
    public var enabled: Bool
    public var configured: Bool
    public var inboundReady: Bool
    public var missing: [String]
    public var missingInbound: [String]
    public var officialHost: String
    public var inboundTransport: String
    public var tokenDisplay: String
    public var appSecretDisplay: String
    public var verifyTokenDisplay: String
    public var callbackTokenDisplay: String
    public var encodingAESKeyDisplay: String
    public var accountID: String
    public var agentID: String
    public var defaultConversation: String
    public var pending: Int
    public var inboundCount: Int
    public var lastError: String
    public var maximumTextCharacters: Int

    public init(
        platform: ExternalIMPlatform,
        enabled: Bool = false,
        configured: Bool = false,
        inboundReady: Bool = false,
        missing: [String] = [],
        missingInbound: [String] = [],
        tokenDisplay: String = "—",
        appSecretDisplay: String = "—",
        verifyTokenDisplay: String = "—",
        callbackTokenDisplay: String = "—",
        encodingAESKeyDisplay: String = "—",
        accountID: String = "",
        agentID: String = "",
        defaultConversation: String = "",
        pending: Int = 0,
        inboundCount: Int = 0,
        lastError: String = ""
    ) {
        self.platform = platform.rawValue
        self.displayName = platform.displayName
        self.enabled = enabled
        self.configured = configured
        self.inboundReady = inboundReady
        self.missing = missing
        self.missingInbound = missingInbound
        self.officialHost = platform.officialHost
        self.inboundTransport = platform.inboundTransport
        self.tokenDisplay = tokenDisplay
        self.appSecretDisplay = appSecretDisplay
        self.verifyTokenDisplay = verifyTokenDisplay
        self.callbackTokenDisplay = callbackTokenDisplay
        self.encodingAESKeyDisplay = encodingAESKeyDisplay
        self.accountID = accountID
        self.agentID = agentID
        self.defaultConversation = defaultConversation
        self.pending = pending
        self.inboundCount = inboundCount
        self.lastError = lastError
        self.maximumTextCharacters = platform.maximumTextCharacters
    }
}

public struct ExternalIMSnapshot: Codable, Sendable, Equatable {
    public var approvalRequired: Bool
    public var approvalPolicyLocked: Bool
    public var enabledCount: Int
    public var pendingCount: Int
    public var inboundCount: Int
    public var platforms: [ExternalIMPlatformSnapshot]
    public var networkDomains: [String]
    public var detail: String
    public var boundary: String
    public var inboundPolicy: String
    public var outboundPolicy: String
    public var wecomPolicy: String
    public var receiptPolicy: String

    public init(
        approvalRequired: Bool = true,
        approvalPolicyLocked: Bool = true,
        enabledCount: Int = 0,
        pendingCount: Int = 0,
        inboundCount: Int = 0,
        platforms: [ExternalIMPlatformSnapshot] = ExternalIMPlatform.allCases.map {
            ExternalIMPlatformSnapshot(platform: $0)
        },
        networkDomains: [String] = [],
        detail: String = "",
        boundary: String = ExternalIMPolicy.boundaryStatement,
        inboundPolicy: String = ExternalIMPolicy.inboundStatement,
        outboundPolicy: String = ExternalIMPolicy.outboundStatement,
        wecomPolicy: String = ExternalIMPolicy.wecomCryptoStatement,
        receiptPolicy: String = ExternalIMPolicy.receiptStatement
    ) {
        self.approvalRequired = approvalRequired
        self.approvalPolicyLocked = approvalPolicyLocked
        self.enabledCount = enabledCount
        self.pendingCount = pendingCount
        self.inboundCount = inboundCount
        self.platforms = platforms
        self.networkDomains = networkDomains
        self.detail = detail
        self.boundary = boundary
        self.inboundPolicy = inboundPolicy
        self.outboundPolicy = outboundPolicy
        self.wecomPolicy = wecomPolicy
        self.receiptPolicy = receiptPolicy
    }

    public static let disabled = ExternalIMSnapshot()
}

// MARK: - Console control

public struct ExternalIMControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var platform: String?
    public var secretKind: String?
    public var secret: String?
    public var accountID: String?
    public var agentID: String?
    public var defaultConversation: String?

    public init(
        verb: String,
        platform: String? = nil,
        secretKind: String? = nil,
        secret: String? = nil,
        accountID: String? = nil,
        agentID: String? = nil,
        defaultConversation: String? = nil
    ) {
        self.verb = verb
        self.platform = platform
        self.secretKind = secretKind
        self.secret = secret
        self.accountID = accountID
        self.agentID = agentID
        self.defaultConversation = defaultConversation
    }
}

public struct ExternalIMControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var outcome: String
    public var detail: String
    public var externalIM: ExternalIMSnapshot

    public init(
        ok: Bool,
        verb: String,
        outcome: String,
        detail: String = "",
        externalIM: ExternalIMSnapshot
    ) {
        self.ok = ok
        self.verb = verb
        self.outcome = outcome
        self.detail = detail
        self.externalIM = externalIM
    }

    public static func refused(_ verb: String, _ detail: String) -> ExternalIMControlReport {
        ExternalIMControlReport(ok: false, verb: verb, outcome: "refused", detail: detail, externalIM: .disabled)
    }
}
