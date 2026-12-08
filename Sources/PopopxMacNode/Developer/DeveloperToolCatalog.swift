import Foundation

/// P4-10: the developer metadata surface. Tool *registration* stays in-process
/// (boot bootstrap and tests) because the registry is a persisted, audited
/// catalog; this surface only lists what is registered and replays the exact
/// registration checks as a dry run. Nothing here executes, enables, or
/// registers a plugin — plugin execution stays blocked (R-36).
public struct ToolCatalogRequest: Codable, Sendable {
    public var verb: String
    public var descriptor: ToolDescriptor?
    public var limit: Int?

    public init(verb: String, descriptor: ToolDescriptor? = nil, limit: Int? = nil) {
        self.verb = verb
        self.descriptor = descriptor
        self.limit = limit
    }
}

/// One row of the catalog as the developer surface shows it: the descriptor's
/// contract, never its audit trail or argument values.
public struct ToolCatalogEntry: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var version: String
    public var summary: String
    public var risk: ToolRiskLevel
    public var engineScope: EngineKind
    public var engineAction: String
    public var availability: ToolAvailability
    public var owner: String
    public var builtIn: Bool
    public var timeoutSeconds: Int
    public var maxPayloadBytes: Int
    public var requiresOwnerApproval: Bool
    public var revoked: Bool

    public init(descriptor: ToolDescriptor) {
        id = descriptor.id
        name = descriptor.name
        version = descriptor.version
        summary = descriptor.summary
        risk = descriptor.risk
        engineScope = descriptor.engineScope
        engineAction = descriptor.engineAction
        availability = descriptor.availability
        owner = descriptor.owner
        builtIn = descriptor.builtIn
        timeoutSeconds = descriptor.timeoutSeconds
        maxPayloadBytes = descriptor.maxPayloadBytes
        requiresOwnerApproval = descriptor.risk.requiresOwnerApproval
        revoked = descriptor.revokedAt != nil || descriptor.availability == .revoked
    }
}

public struct ToolCatalogReport: Codable, Sendable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var tools: [ToolCatalogEntry]
    public var total: Int
    public var issues: [String]
    public var warning: String?
    public var readOnly: Bool

    public init(
        ok: Bool,
        verb: String,
        detail: String,
        tools: [ToolCatalogEntry] = [],
        total: Int = 0,
        issues: [String] = [],
        warning: String? = nil,
        readOnly: Bool = false
    ) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.tools = tools
        self.total = total
        self.issues = issues
        self.warning = warning
        self.readOnly = readOnly
    }

    public static func unavailable(verb: String) -> ToolCatalogReport {
        ToolCatalogReport(
            ok: false, verb: verb,
            detail: "本节点未装配工具目录 / the tool catalog is not assembled")
    }
}

public enum DeveloperToolCatalog {
    public static let defaultListLimit = 100

    /// The same clamp the route applies: a request may not widen the page past
    /// the registry's own catalog cap.
    public static func clampedLimit(_ raw: Int?) -> Int {
        min(max(raw ?? defaultListLimit, 1), ToolRegistry.toolLimit)
    }

    public static func listReport(
        tools: [ToolDescriptor],
        limit: Int,
        warning: String?,
        readOnly: Bool
    ) -> ToolCatalogReport {
        let sorted = tools.sorted { $0.id < $1.id }
        let shown = sorted.prefix(clampedLimit(limit)).map(ToolCatalogEntry.init(descriptor:))
        return ToolCatalogReport(
            ok: true,
            verb: "list",
            detail: "已注册工具 \(sorted.count) 个 / \(sorted.count) tool(s) registered",
            tools: Array(shown),
            total: sorted.count,
            warning: warning,
            readOnly: readOnly)
    }

    /// Dry run: runs the registry's own registration checks on a candidate
    /// descriptor and returns the issues. It writes nothing — no ledger entry,
    /// no audit event, no catalog change — so a failed submission cannot look
    /// like a registration.
    public static func verifyReport(descriptor: ToolDescriptor?) -> ToolCatalogReport {
        guard let descriptor else {
            return ToolCatalogReport(
                ok: false, verb: "verify",
                detail: "verify 需要 descriptor / verify requires a descriptor")
        }
        let issues = ToolRegistry.registrationIssues(for: descriptor)
        return ToolCatalogReport(
            ok: issues.isEmpty,
            verb: "verify",
            detail: issues.isEmpty
                ? "描述符通过注册检查（未注册）/ the descriptor passes the registration checks (not registered)"
                : "描述符未通过 \(issues.count) 项注册检查 / the descriptor fails \(issues.count) registration check(s)",
            issues: issues)
    }
}
