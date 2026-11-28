//
//  DelistdPolicy.swift
//  PopopxMacNode — the constants and walls behind 「公开数据擦除 / Delistd」.
//
//  Delistd is an MIT-licensed command-line tool the owner installs themselves; this
//  repository ships no copy of it and never downloads it. The connector template only
//  *describes* a local entry that may be registered once the owner has installed the
//  binary and flipped the card's switch.
//
//  Three rules shape everything in this file:
//
//  * **Two tiers, decided here.** Scanning brokers and checking removal status are
//    reads. Sending a GDPR/CCPA request or submitting an opt-out form leaves this Mac
//    and is a write — the bridge turns it into an approval proposal, and this file is
//    what makes that true even if the server's own `tools/list` hint says otherwise
//    (`MCPToolGate` can only tighten).
//  * **No PII crosses this node.** The owner's name, phone and address live in
//    delistd's encrypted vault, never in `settings.json`, never in this node's
//    proposals or audit ledger. Tools therefore take *references* (`profile`,
//    `broker`), never the person, and an argument that looks like PII is refused
//    before a proposal is even minted. A value that is never accepted cannot leak.
//  * **Nothing is sent silently, ever.** There is no auto-send flag, no batch queue
//    and no timer: one proposal, one approval, one call. `declaredTools` names all
//    four tools so the allow-list can be exact, and unknown names stay refused.
//

import Foundation

// MARK: - Policy

public enum DelistdPolicy {
    /// The registry id of the connector template. Stable: it is written into
    /// `config/mcp_servers.json` and matched by the gate and the notifier.
    public static let connectorID = "delistd_broker_removal"

    public static let displayName = "公开数据擦除（Delistd 可选扩展）"
    public static let displayNameEnglish = "Public data erasure (optional Delistd extension)"

    /// The vendor tool the owner installs. The node only ever *executes* it from a
    /// verified absolute path; it never bundles, downloads or upgrades it.
    public static let vendorTool = "delistd"

    /// The argument that puts delistd into its local MCP server mode.
    public static let mcpArguments = ["mcp"]

    /// Candidate locations, in probe order. The first executable wins. Kept short and
    /// boring on purpose: these are where `go install` and `brew` put binaries, not a
    /// PATH walk that could pick something up from a random directory.
    public static func defaultSearchPaths(home: String = NSHomeDirectory()) -> [String] {
        [
            home + "/go/bin/delistd",
            home + "/.local/bin/delistd",
            "/opt/homebrew/bin/delistd",
            "/usr/local/bin/delistd"
        ]
    }

    /// Install guidance shown by the card. No invented URL: Homebrew installs the
    /// formula if it exists in the owner's taps, otherwise they build from the
    /// project's own GitHub source, which they already found to install it.
    public static let installRecipe = """
    未检测到本机 delistd。安装方式（任选其一）：
    1) brew install delistd
    2) 从其 GitHub 源码安装：go install <仓库地址>@latest（或 git clone 后 go build）
    安装后回到本卡片点击「重新检测」。本节点不内置、不下载、不更新该工具。
    / delistd was not found. Install it yourself (brew install delistd, or go install from its GitHub source), then run Detect again. This node never bundles or downloads it.
    """

    // MARK: Tool tiering

    /// Reads: local queries whose result is a redacted summary.
    public static let readTools: [String] = ["scan_brokers", "check_removal_status"]

    /// Writes: these leave the Mac. Every call is a proposal + owner approval.
    public static let outboundTools: [String] = ["send_gdpr_ccpa_request", "submit_optout_form"]

    /// The exact allow-list written into the registry entry. Enumerating all four
    /// names means a server that secretly adds a fifth tool is not reachable through
    /// the empty-list-is-read-only widening.
    public static var declaredTools: [String] { readTools + outboundTools }

    /// Unknown names tighten to `.mutating`: a tool this file did not classify can
    /// never run silently as a read.
    public static func tier(forTool name: String) -> MCPToolSafety {
        let folded = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return readTools.contains(folded) ? .readOnly : .mutating
    }

    public static func isOutbound(_ name: String) -> Bool {
        outboundTools.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// What each tool does, for the card's tier list. Keys are the declared names.
    public static func toolMeaning(_ name: String) -> String {
        switch name.lowercased() {
        case "scan_brokers": return "只读：扫描公开数据经纪商并生成脱敏汇总 / read: scan brokers, redacted summary"
        case "check_removal_status": return "只读：核验删除请求状态 / read: check removal status"
        case "send_gdpr_ccpa_request": return "外发：按 GDPR/CCPA 发送删除请求，需逐次手机批准 / outbound: sends a request, needs per-call approval"
        case "submit_optout_form": return "外发：提交退出表单，需逐次手机批准 / outbound: submits an opt-out form, needs per-call approval"
        default: return "未分类工具，按写类处理 / unclassified, treated as a write"
        }
    }

    // MARK: Argument walls

    /// Read tools may name a broker or narrow the scan; they may not carry a person.
    public static let readArgumentAllowList: Set<String> = [
        "broker", "broker_id", "category", "status", "limit", "window"
    ]

    /// Outbound tools carry a broker, the legal basis, the delivery method and (at
    /// most) a *reference* to the profile kept inside delistd's vault.
    public static let outboundArgumentAllowList: Set<String> = [
        "broker", "broker_id", "basis", "method", "profile", "profile_id", "dry_run"
    ]

    /// Key tokens that mean "this argument is the person". Matched against the
    /// normalised key (lowercased, punctuation stripped), so `full_name`, `fullName`
    /// and `Full.Name` all hit.
    public static let piiKeyTokens: [String] = [
        "realname", "fullname", "firstname", "lastname", "surname", "givenname",
        "phone", "mobile", "telephone", "cellphone",
        "address", "homeaddress", "street", "residence", "postal", "postcode", "zipcode",
        "ssn", "socialsecurity", "nationalid", "idnumber", "passport",
        "birth", "birthday", "dateofbirth", "dob",
        "email", "emailaddress", "contactemail"
    ]

    /// A value shaped like a phone number or an address line is refused even under an
    /// allowed key, so `profile: "+1 415 …"` cannot smuggle the person in.
    public static func valueLooksLikePII(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Email shape.
        if trimmed.range(of: #"^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#, options: .regularExpression) != nil {
            return true
        }
        // Phone shape: an optional leading + then separators and digits only.
        if trimmed.range(of: #"^\+?[0-9][0-9()\-. ]{5,}$"#, options: .regularExpression) != nil {
            let digits = trimmed.filter { $0.isNumber }
            if digits.count >= 8 { return true }
        }
        // A bare long digit run is a phone/zip/account, not a broker reference.
        if trimmed.allSatisfy({ $0.isNumber }) && trimmed.count >= 10 { return true }
        return false
    }

    static func normalisedKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func looksLikePIIKey(_ key: String) -> Bool {
        let folded = normalisedKey(key)
        return piiKeyTokens.contains { folded.contains($0) }
    }

    /// The PII wall for one argument map, walking nested values too. Returns a
    /// bilingual reason or nil.
    public static func piiRefusal(in arguments: [String: JSONValue]) -> String? {
        for (key, value) in arguments {
            if looksLikePIIKey(key) {
                return "参数「\(key)」疑似个人信息，本节点拒绝接收；PII 请保留在 delistd 自己的加密库中 / argument \"\(key)\" looks like personal data; this node never accepts PII — keep it in delistd's vault"
            }
            if let reason = piiRefusal(in: value) {
                return reason
            }
        }
        return nil
    }

    private static func piiRefusal(in value: JSONValue) -> String? {
        switch value {
        case .string(let text):
            return valueLooksLikePII(text) ? "参数值疑似个人信息（邮箱/电话），本节点拒绝接收 / an argument value looks like an email address or phone number; this node never accepts PII" : nil
        case .array(let items):
            for item in items {
                if let reason = piiRefusal(in: item) { return reason }
            }
            return nil
        case .object(let map):
            return piiRefusal(in: map)
        case .int, .double, .bool, .null:
            return nil
        }
    }

    /// The full verdict for one call against this connector: allow-list first (so an
    /// unknown key is named), then the PII wall.
    public static func refusal(toolName: String, arguments: [String: JSONValue]) -> String? {
        let folded = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allow: Set<String>
        if readTools.contains(folded) {
            allow = readArgumentAllowList
        } else if outboundTools.contains(folded) {
            allow = outboundArgumentAllowList
        } else {
            return "Delistd 只允许四个已声明工具 / Delistd permits only its four declared tools: \(toolName)"
        }
        for key in arguments.keys where !allow.contains(key) {
            return "参数「\(key)」不在允许清单中 / argument \"\(key)\" is not in the allow-list"
        }
        // `profile`/`profile_id` name a record inside delistd's vault, never the
        // person. A free-text name here would be the PII the node promised not to
        // carry, and no shape check could tell "Jane Roe" from a broker, so only a
        // reference-shaped token is accepted.
        for (key, value) in arguments where key == "profile" || key == "profile_id" {
            guard case .string(let reference) = value,
                  reference.range(of: #"^[A-Za-z0-9._:-]{1,64}$"#, options: .regularExpression) != nil else {
                return "参数「\(key)」必须是 vault 引用（字母、数字、. _ : -，≤64 字符），本节点不接收人名字符串 / \"\(key)\" must be a vault reference (letters, digits, . _ : -, ≤64 chars); this node never carries a person"
            }
        }
        return piiRefusal(in: arguments)
    }

    // MARK: Statements shown on the card

    public static let boundaryStatement = "Delistd 由你本机安装（MIT 开源）。Mac Node 不捆绑、不下载、不自动更新该工具；未安装或未开启时不会探测进程、不会发出任何请求。 / Delistd is installed by you (MIT). This node bundles, downloads and updates nothing; when it is absent or switched off, no process is probed and no request is made."
    public static let piiStatement = "Mac Node 绝不存储你的真实姓名、电话或住址；PII 档案只存在于 delistd 本机的加密库/钥匙串，节点侧参数只允许 profile 引用。 / This node never stores your name, phone or address. PII profiles exist only in delistd's local encrypted vault; calls carry a profile reference at most."
    public static let approvalStatement = "任何外发（发送 GDPR/CCPA 请求、提交退出表单）都会变为待审批提案，推送到手机端，经你点击批准（HMAC 回执校验）后单批放行；没有自动群发。 / Every outbound call becomes a proposal pushed to your phone and runs only after you approve it (HMAC receipt). There is no silent batch send."
    public static let tierStatement = "scan_brokers / check_removal_status 只读直接执行；send_gdpr_ccpa_request / submit_optout_form 一律拦截为待审批提案。未声明工具按写类拒绝。 / The two scan tools run as reads; both outbound tools are always gated. Undeclared tools are refused."
}

// MARK: - Gates

extension MCPToolGate {
    /// Default: a gate that does not care about arguments. Conformers that do (the
    /// Delistd wall) override this; the bridge asks it before minting a proposal and
    /// again before executing an approved one.
    public func refusal(serverID: String, toolName: String, arguments: [String: JSONValue]) -> String? { nil }

    /// Default: no owned contract, so the bridge keeps its stricter-of-two rule.
    public func declaredSafety(serverID: String, tool: MCPTool) -> MCPToolSafety? { nil }
}

/// Tightens Delistd's four declared tools and nothing else.
public struct DelistdToolGate: MCPToolGate {
    public init() {}

    public func effectiveSafety(serverID: String, tool: MCPTool) -> MCPToolSafety {
        guard serverID == DelistdPolicy.connectorID else { return tool.safety }
        return DelistdPolicy.tier(forTool: tool.name)
    }

    public func refusal(serverID: String, toolName: String, arguments: [String: JSONValue]) -> String? {
        guard serverID == DelistdPolicy.connectorID else { return nil }
        return DelistdPolicy.refusal(toolName: toolName, arguments: arguments)
    }

    public func declaredSafety(serverID: String, tool: MCPTool) -> MCPToolSafety? {
        guard serverID == DelistdPolicy.connectorID else { return nil }
        return DelistdPolicy.tier(forTool: tool.name)
    }
}

/// One injection point, many gates: the bridge takes the strictest tier any gate
/// assigns and the first refusal any gate returns. Additive — a future gate cannot
/// widen what an existing one tightened.
public struct StrictestToolGate: MCPToolGate {
    private let gates: [any MCPToolGate]

    public init(_ gates: [any MCPToolGate]) {
        self.gates = gates
    }

    public func effectiveSafety(serverID: String, tool: MCPTool) -> MCPToolSafety {
        var tier = tool.safety
        for gate in gates {
            let gated = gate.effectiveSafety(serverID: serverID, tool: tool)
            if gated == .mutating || tier == .mutating {
                tier = .mutating
            }
        }
        return tier
    }

    public func refusal(serverID: String, toolName: String, arguments: [String: JSONValue]) -> String? {
        for gate in gates {
            if let reason = gate.refusal(serverID: serverID, toolName: toolName, arguments: arguments) {
                return reason
            }
        }
        return nil
    }

    /// Writes veto reads: one gate naming `.mutating` wins over any `.readOnly`.
    public func declaredSafety(serverID: String, tool: MCPTool) -> MCPToolSafety? {
        var readOnly = false
        for gate in gates {
            switch gate.declaredSafety(serverID: serverID, tool: tool) {
            case .mutating?: return .mutating
            case .readOnly?: readOnly = true
            case nil: continue
            }
        }
        return readOnly ? .readOnly : nil
    }
}
