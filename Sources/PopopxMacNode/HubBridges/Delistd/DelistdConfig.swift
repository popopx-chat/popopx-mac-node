//
//  DelistdConfig.swift
//  PopopxMacNode — the settings document and console snapshot behind the
//  「公开数据擦除（Delistd 可选扩展）」 card.
//
//  The document is deliberately tiny: an off switch, a path override and — the one
//  field that is not a choice — `approvalRequired`, which normalisation pins to true.
//  There is no field for a person, no field for a vault location and no field for an
//  auto-send preference, because a field that does not exist cannot be turned on by a
//  hand-edited JSON file.
//

import Foundation

public struct DelistdConfig: Codable, Sendable, Equatable {
    /// The connector switch. Off unless the owner flips it *and* detection found a
    /// binary. Off means: no registry entry, no process, no request.
    public var enabled: Bool
    /// Pinned true by `normalised`. The switch exists in the document so the console
    /// can *show* the policy, not so anyone can disable it.
    public var approvalRequired: Bool
    /// Optional absolute path to the owner's binary. Empty means the policy probe
    /// list. Anything that is not an absolute path is dropped at normalisation.
    public var binaryPath: String

    public init(enabled: Bool = false, approvalRequired: Bool = true, binaryPath: String = "") {
        self.enabled = enabled
        self.approvalRequired = approvalRequired
        self.binaryPath = binaryPath
    }

    public static let disabled = DelistdConfig()

    private enum CodingKeys: String, CodingKey { case enabled, approvalRequired, binaryPath }

    /// Hand-written so an older build's document (no keys) decodes to "off" instead of
    /// failing the whole settings file; every field is optional on the wire.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.approvalRequired = try container.decodeIfPresent(Bool.self, forKey: .approvalRequired) ?? true
        self.binaryPath = try container.decodeIfPresent(String.self, forKey: .binaryPath) ?? ""
    }

    public var normalised: DelistdConfig {
        var copy = self
        copy.approvalRequired = true
        copy.binaryPath = copy.binaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !copy.binaryPath.isEmpty && (!copy.binaryPath.hasPrefix("/") || copy.binaryPath.contains(" ")) {
            copy.binaryPath = ""
        }
        return copy
    }
}

// MARK: - Console rows

public struct DelistdToolRow: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    /// `readOnly` or `mutating`, after `DelistdToolGate`.
    public var safety: String
    public var permitted: Bool
    public var meaning: String

    public var id: String { name }

    public init(name: String, safety: String, permitted: Bool, meaning: String) {
        self.name = name
        self.safety = safety
        self.permitted = permitted
        self.meaning = meaning
    }
}

// MARK: - Snapshot

public struct DelistdSnapshot: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var installed: Bool
    public var usable: Bool
    public var registered: Bool
    /// Always true; rendered as a locked switch so the copy and the behaviour agree.
    public var approvalRequired: Bool
    public var approvalPolicyLocked: Bool
    /// There is no silent-send feature; the field says so instead of omitting it.
    public var autoSendAvailable: Bool
    public var binaryPath: String
    public var candidates: [String]
    public var detail: String
    public var tools: [DelistdToolRow]
    public var pendingProposals: Int
    public var expiryMinutes: Int
    public var installRecipe: String
    public var boundary: String
    public var piiPolicy: String
    public var approvalPolicy: String
    public var tierPolicy: String

    public init(
        enabled: Bool = false,
        installed: Bool = false,
        usable: Bool = false,
        registered: Bool = false,
        approvalRequired: Bool = true,
        approvalPolicyLocked: Bool = true,
        autoSendAvailable: Bool = false,
        binaryPath: String = "",
        candidates: [String] = [],
        detail: String = "",
        tools: [DelistdToolRow] = [],
        pendingProposals: Int = 0,
        expiryMinutes: Int = 15,
        installRecipe: String = DelistdPolicy.installRecipe,
        boundary: String = DelistdPolicy.boundaryStatement,
        piiPolicy: String = DelistdPolicy.piiStatement,
        approvalPolicy: String = DelistdPolicy.approvalStatement,
        tierPolicy: String = DelistdPolicy.tierStatement
    ) {
        self.enabled = enabled
        self.installed = installed
        self.usable = usable
        self.registered = registered
        self.approvalRequired = approvalRequired
        self.approvalPolicyLocked = approvalPolicyLocked
        self.autoSendAvailable = autoSendAvailable
        self.binaryPath = binaryPath
        self.candidates = candidates
        self.detail = detail
        self.tools = tools
        self.pendingProposals = pendingProposals
        self.expiryMinutes = expiryMinutes
        self.installRecipe = installRecipe
        self.boundary = boundary
        self.piiPolicy = piiPolicy
        self.approvalPolicy = approvalPolicy
        self.tierPolicy = tierPolicy
    }

    public static let disabled = DelistdSnapshot(
        candidates: DelistdPolicy.defaultSearchPaths(),
        tools: DelistdPolicy.declaredTools.map {
            DelistdToolRow(
                name: $0,
                safety: DelistdPolicy.tier(forTool: $0).rawValue,
                permitted: false,
                meaning: DelistdPolicy.toolMeaning($0)
            )
        }
    )

    /// The card's ground state: policy visible, everything off, nothing probed as
    /// running.
    public static func off(_ config: DelistdConfig, detection: DelistdConnector.Detection, pending: Int) -> DelistdSnapshot {
        DelistdSnapshot(
            enabled: config.enabled,
            installed: detection.installed,
            usable: config.enabled && detection.installed,
            registered: config.enabled && detection.installed,
            binaryPath: detection.path,
            candidates: detection.candidates,
            detail: detection.detail,
            tools: DelistdPolicy.declaredTools.map {
                DelistdToolRow(
                    name: $0,
                    safety: DelistdPolicy.tier(forTool: $0).rawValue,
                    permitted: config.enabled && detection.installed,
                    meaning: DelistdPolicy.toolMeaning($0)
                )
            },
            pendingProposals: pending
        )
    }
}

// MARK: - Report

/// One console click. `binaryPath` rides along so the owner can point at a copy
/// installed outside the probe list; it is validated and normalised like every other
/// path before it can reach the registry.
public struct DelistdControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var binaryPath: String

    public init(verb: String, binaryPath: String = "") {
        self.verb = verb
        self.binaryPath = binaryPath
    }

    private enum CodingKeys: String, CodingKey { case verb, binaryPath }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.verb = try container.decodeIfPresent(String.self, forKey: .verb) ?? ""
        self.binaryPath = try container.decodeIfPresent(String.self, forKey: .binaryPath) ?? ""
    }
}

public struct DelistdControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var outcome: String
    public var detail: String
    public var delistd: DelistdSnapshot

    public init(ok: Bool, verb: String, outcome: String, detail: String = "", delistd: DelistdSnapshot) {
        self.ok = ok
        self.verb = verb
        self.outcome = outcome
        self.detail = detail
        self.delistd = delistd
    }

    public static func refused(_ verb: String, _ detail: String) -> DelistdControlReport {
        DelistdControlReport(ok: false, verb: verb, outcome: "refused", detail: detail, delistd: .disabled)
    }
}
