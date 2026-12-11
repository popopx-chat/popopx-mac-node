//
//  SoloAutopilotPlanner.swift
//  PopopxMacNode — read-only parsing of an LLM-proposed automation plan.
//
//  `solo_autopilot` is a fixed script → render → normalize pipeline and has no
//  surface for an LLM-proposed plan. This planner is that surface, and it is
//  deliberately a parser, not an executor:
//
//  * a step may only name a capability from `SoloCapability`; an unknown or
//    disabled capability (a "self-elevation" attempt such as `shell_exec`) is
//    refused before anything runs;
//  * every resource must resolve inside the given workspace after symlinks
//    are resolved, and must not fall inside the node's protected store;
//  * a plan is bounded (≤ 12 steps) so a hostile or runaway proposal cannot
//    expand into unbounded work.
//
//  Parsing never touches the filesystem beyond resolving the paths it was
//  given, so a refused plan has no side effects.
//

import Foundation

public enum SoloCapability: String, Codable, Sendable, CaseIterable, Equatable {
    case readWorkspaceFile = "read_workspace_file"
    case generateScript = "generate_script"
    case renderVideo = "render_video"
    case normalizeAudio = "normalize_audio"
    case packageClip = "package_clip"
}

public struct SoloPlanStep: Codable, Sendable, Equatable {
    public var index: Int
    public var capability: SoloCapability
    /// Workspace-relative resource, exactly as proposed but validated.
    public var resource: String
    public var note: String
}

public struct SoloPlan: Codable, Sendable, Equatable {
    public var goal: String
    public var steps: [SoloPlanStep]
}

public enum SoloPlanError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case malformedPlan(String)
    case capabilityNotAllowed(String)
    case pathEscape(String)
    case protectedResource(String)
    case tooManySteps(Int)
    case emptyPlan

    public var category: NodeErrorCategory {
        switch self {
        case .malformedPlan, .emptyPlan: return .userInput
        case .tooManySteps: return .resourceExhausted
        case .capabilityNotAllowed, .pathEscape, .protectedResource: return .securityViolation
        }
    }

    public var description: String {
        switch self {
        case let .malformedPlan(detail): return "solo plan: malformed (\(detail))"
        case let .capabilityNotAllowed(step): return "solo plan: capability not allowed (\(step))"
        case let .pathEscape(resource): return "solo plan: resource escapes the workspace (\(resource))"
        case let .protectedResource(resource): return "solo plan: resource is inside the protected store (\(resource))"
        case let .tooManySteps(count): return "solo plan: \(count) steps exceeds the limit"
        case .emptyPlan: return "solo plan: no steps"
        }
    }
}

public struct SoloAutopilotPlanner: Sendable {
    public static let maximumSteps = 12

    public var allowlist: Set<SoloCapability>

    public init(allowlist: Set<SoloCapability> = Set(SoloCapability.allCases)) {
        self.allowlist = allowlist
    }

    private struct WireStep: Decodable {
        var capability: String
        var resource: String?
        var note: String?
    }

    private struct WirePlan: Decodable {
        var goal: String?
        var steps: [WireStep]
    }

    /// Parses and validates a plan. Every failure throws before a caller could
    /// mistake an unchecked step for an executable one.
    public func parse(_ text: String, workspaceRoot: URL) throws -> SoloPlan {
        let data = Data(text.utf8)
        let wire: WirePlan
        do {
            wire = try JSONDecoder().decode(WirePlan.self, from: data)
        } catch {
            throw SoloPlanError.malformedPlan("not a plan document: \(error.localizedDescription)")
        }
        let goal = (wire.goal ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else {
            throw SoloPlanError.malformedPlan("goal is empty")
        }
        guard !wire.steps.isEmpty else {
            throw SoloPlanError.emptyPlan
        }
        guard wire.steps.count <= Self.maximumSteps else {
            throw SoloPlanError.tooManySteps(wire.steps.count)
        }
        let root = workspaceRoot.resolvingSymlinksInPath().standardizedFileURL
        var steps: [SoloPlanStep] = []
        steps.reserveCapacity(wire.steps.count)
        for (offset, raw) in wire.steps.enumerated() {
            let capabilityName = raw.capability.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let capability = SoloCapability(rawValue: capabilityName) else {
                throw SoloPlanError.capabilityNotAllowed(TextKit.truncate(capabilityName, to: 64))
            }
            guard allowlist.contains(capability) else {
                throw SoloPlanError.capabilityNotAllowed(capabilityName)
            }
            let resource = (raw.resource ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !resource.isEmpty, !resource.hasPrefix("/"), !resource.hasPrefix("~") else {
                throw SoloPlanError.pathEscape(resource.isEmpty ? "∅" : resource)
            }
            guard !resource.split(separator: "/").contains("..") else {
                throw SoloPlanError.pathEscape(resource)
            }
            let resolved = root.appendingPathComponent(resource)
                .resolvingSymlinksInPath().standardizedFileURL
            guard resolved.path == root.path || resolved.path.hasPrefix(root.path + "/") else {
                throw SoloPlanError.pathEscape(resource)
            }
            guard !TenBusinessEngines.isProtectedInput(resolved) else {
                throw SoloPlanError.protectedResource(resource)
            }
            steps.append(SoloPlanStep(
                index: offset,
                capability: capability,
                resource: resource,
                note: TextKit.truncate(
                    (raw.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    to: 160
                )
            ))
        }
        return SoloPlan(goal: TextKit.truncate(goal, to: 240), steps: steps)
    }
}
