//
//  CctvQLConfig.swift
//  PopopxMacNode — the settings document and console snapshot behind the
//  「私人视觉与安防连接器 / Frigate / cctvQL」 card.
//
//  The document is deliberately tiny: an off switch, a transport (the binary or
//  the loopback endpoint), the Frigate base URL and the camera allowlist — plus
//  `approvalRequired`, which normalisation pins to true, and `allowPTZ`, which
//  exists precisely so it can read *off*. There is no field for biometrics,
//  because a field that does not exist cannot be turned on by a hand-edited
//  JSON file.
//

import Foundation

public struct CctvQLConfig: Codable, Sendable, Equatable {
    /// Hard ceiling on the camera allowlist. Thirty-two covers a home Frigate
    /// install several times over and keeps the review surface finite.
    public static let maximumCameras = 32

    /// The connector switch. Off unless the owner flips it *and* a transport was
    /// found. Off means: no registry entry, no process, no request.
    public var enabled: Bool
    /// Pinned true by `normalised`. The switch exists so the console can *show*
    /// the policy, not so anyone can disable it.
    public var approvalRequired: Bool
    /// PTZ is a separate decision from "this connector may read". Default false.
    public var allowPTZ: Bool
    /// Streamable-HTTP endpoint of a cctvQL server the owner runs. Loopback only.
    public var endpoint: String
    /// Optional absolute path to the owner's cctvql binary (stdio transport).
    /// Empty means the policy probe list.
    public var binaryPath: String
    /// Frigate base URL, private network only. Passed to cctvql as `--frigate`,
    /// never dialled by this node itself.
    public var frigateURL: String
    /// The owner's camera allowlist. Every camera-scoped call must name one of
    /// these; an empty list admits no camera-scoped call at all.
    public var cameras: [String]

    public init(
        enabled: Bool = false,
        approvalRequired: Bool = true,
        allowPTZ: Bool = false,
        endpoint: String = "",
        binaryPath: String = "",
        frigateURL: String = "",
        cameras: [String] = []
    ) {
        self.enabled = enabled
        self.approvalRequired = approvalRequired
        self.allowPTZ = allowPTZ
        self.endpoint = endpoint
        self.binaryPath = binaryPath
        self.frigateURL = frigateURL
        self.cameras = cameras
    }

    public static let disabled = CctvQLConfig()

    private enum CodingKeys: String, CodingKey {
        case enabled, approvalRequired, allowPTZ, endpoint, binaryPath, frigateURL, cameras
    }

    /// Hand-written so an older build's document (no keys) decodes to "off"
    /// instead of failing the whole settings file; every field is optional on
    /// the wire.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.approvalRequired = try container.decodeIfPresent(Bool.self, forKey: .approvalRequired) ?? true
        self.allowPTZ = try container.decodeIfPresent(Bool.self, forKey: .allowPTZ) ?? false
        self.endpoint = try container.decodeIfPresent(String.self, forKey: .endpoint) ?? ""
        self.binaryPath = try container.decodeIfPresent(String.self, forKey: .binaryPath) ?? ""
        self.frigateURL = try container.decodeIfPresent(String.self, forKey: .frigateURL) ?? ""
        self.cameras = try container.decodeIfPresent([String].self, forKey: .cameras) ?? []
    }

    public var normalised: CctvQLConfig {
        var copy = self
        copy.approvalRequired = true

        copy.binaryPath = copy.binaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !copy.binaryPath.isEmpty && (!copy.binaryPath.hasPrefix("/") || copy.binaryPath.contains(" ") || copy.binaryPath.count > 512) {
            copy.binaryPath = ""
        }

        copy.endpoint = copy.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !copy.endpoint.isEmpty,
           copy.endpoint.count > 512 || (try? EdgeBoundary.resolve(url: copy.endpoint, policy: .loopbackOnly)) == nil {
            copy.endpoint = ""
        }

        copy.frigateURL = copy.frigateURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.frigateURL.hasSuffix("/") { copy.frigateURL.removeLast() }
        if !copy.frigateURL.isEmpty,
           copy.frigateURL.count > 512 || (try? EdgeBoundary.resolve(url: copy.frigateURL, policy: .privateNetworkOnly)) == nil {
            copy.frigateURL = ""
        }

        var seen = Set<String>()
        var cameras: [String] = []
        for raw in copy.cameras {
            guard let name = CctvQLPolicy.normalisedCameraName(raw) else { continue }
            let folded = name.lowercased()
            guard !seen.contains(folded) else { continue }
            seen.insert(folded)
            cameras.append(name)
            if cameras.count == CctvQLConfig.maximumCameras { break }
        }
        copy.cameras = cameras
        return copy
    }
}

// MARK: - Console rows

public struct CctvQLToolRow: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    /// `readOnly` or `mutating`, after `CctvQLToolGate`.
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

public struct CctvQLSnapshot: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var installed: Bool
    public var usable: Bool
    public var registered: Bool
    /// `stdio` or `http` once a transport is found; empty otherwise.
    public var transport: String
    public var endpoint: String
    public var binaryPath: String
    public var frigateURL: String
    public var cameras: [String]
    public var allowPTZ: Bool
    /// Always true; rendered as a locked switch so the copy and the behaviour agree.
    public var approvalRequired: Bool
    public var approvalPolicyLocked: Bool
    /// There is no biometrics feature in v1; the field says so instead of omitting it.
    public var biometricsEnabled: Bool
    public var candidates: [String]
    public var detail: String
    public var tools: [CctvQLToolRow]
    public var pendingProposals: Int
    public var expiryMinutes: Int
    public var installRecipe: String
    public var boundary: String
    public var biometricsPolicy: String
    public var approvalPolicy: String
    public var tierPolicy: String
    public var cameraPolicy: String

    public init(
        enabled: Bool = false,
        installed: Bool = false,
        usable: Bool = false,
        registered: Bool = false,
        transport: String = "",
        endpoint: String = "",
        binaryPath: String = "",
        frigateURL: String = "",
        cameras: [String] = [],
        allowPTZ: Bool = false,
        approvalRequired: Bool = true,
        approvalPolicyLocked: Bool = true,
        biometricsEnabled: Bool = false,
        candidates: [String] = [],
        detail: String = "",
        tools: [CctvQLToolRow] = [],
        pendingProposals: Int = 0,
        expiryMinutes: Int = 15,
        installRecipe: String = CctvQLPolicy.installRecipe,
        boundary: String = CctvQLPolicy.boundaryStatement,
        biometricsPolicy: String = CctvQLPolicy.biometricsStatement,
        approvalPolicy: String = CctvQLPolicy.approvalStatement,
        tierPolicy: String = CctvQLPolicy.tierStatement,
        cameraPolicy: String = CctvQLPolicy.cameraStatement
    ) {
        self.enabled = enabled
        self.installed = installed
        self.usable = usable
        self.registered = registered
        self.transport = transport
        self.endpoint = endpoint
        self.binaryPath = binaryPath
        self.frigateURL = frigateURL
        self.cameras = cameras
        self.allowPTZ = allowPTZ
        self.approvalRequired = approvalRequired
        self.approvalPolicyLocked = approvalPolicyLocked
        self.biometricsEnabled = biometricsEnabled
        self.candidates = candidates
        self.detail = detail
        self.tools = tools
        self.pendingProposals = pendingProposals
        self.expiryMinutes = expiryMinutes
        self.installRecipe = installRecipe
        self.boundary = boundary
        self.biometricsPolicy = biometricsPolicy
        self.approvalPolicy = approvalPolicy
        self.tierPolicy = tierPolicy
        self.cameraPolicy = cameraPolicy
    }

    public static let disabled = CctvQLSnapshot(
        candidates: CctvQLPolicy.defaultSearchPaths(),
        tools: CctvQLPolicy.declaredTools.map {
            CctvQLToolRow(
                name: $0,
                safety: CctvQLPolicy.tier(forTool: $0).rawValue,
                permitted: false,
                meaning: CctvQLPolicy.toolMeaning($0)
            )
        }
    )

    /// The card's ground state: policy visible, everything off, nothing probed.
    public static func off(_ config: CctvQLConfig, detection: CctvQLConnector.Detection, pending: Int) -> CctvQLSnapshot {
        CctvQLSnapshot(
            enabled: config.enabled,
            installed: detection.installed,
            usable: config.enabled && detection.installed,
            registered: config.enabled && detection.installed,
            transport: detection.transport,
            endpoint: config.endpoint,
            binaryPath: detection.path,
            frigateURL: config.frigateURL,
            cameras: config.cameras,
            allowPTZ: config.allowPTZ,
            candidates: detection.candidates,
            detail: detection.detail,
            tools: CctvQLPolicy.declaredTools.map {
                CctvQLToolRow(
                    name: $0,
                    safety: CctvQLPolicy.tier(forTool: $0).rawValue,
                    permitted: config.enabled && detection.installed,
                    meaning: CctvQLPolicy.toolMeaning($0)
                )
            },
            pendingProposals: pending
        )
    }
}

// MARK: - Report

/// One console click. Only the fields a verb needs; everything is validated and
/// normalised like the settings document itself before it can reach the
/// registry.
public struct CctvQLControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var binaryPath: String?
    public var endpoint: String?
    public var frigateURL: String?
    public var cameras: [String]?
    public var allowPTZ: Bool?
    /// One camera for `revoke_cameras`; nil means "every camera".
    public var camera: String?

    public init(
        verb: String,
        binaryPath: String? = nil,
        endpoint: String? = nil,
        frigateURL: String? = nil,
        cameras: [String]? = nil,
        allowPTZ: Bool? = nil,
        camera: String? = nil
    ) {
        self.verb = verb
        self.binaryPath = binaryPath
        self.endpoint = endpoint
        self.frigateURL = frigateURL
        self.cameras = cameras
        self.allowPTZ = allowPTZ
        self.camera = camera
    }
}

public struct CctvQLControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var outcome: String
    public var detail: String
    public var cctvql: CctvQLSnapshot

    public init(ok: Bool, verb: String, outcome: String, detail: String = "", cctvql: CctvQLSnapshot) {
        self.ok = ok
        self.verb = verb
        self.outcome = outcome
        self.detail = detail
        self.cctvql = cctvql
    }

    public static func refused(_ verb: String, _ detail: String) -> CctvQLControlReport {
        CctvQLControlReport(ok: false, verb: verb, outcome: "refused", detail: detail, cctvql: .disabled)
    }
}
