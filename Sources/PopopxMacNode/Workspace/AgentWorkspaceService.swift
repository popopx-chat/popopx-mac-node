import Foundation

/// P4-01: the agent workspace's server-side logic — registry management,
/// grant issuance, the Task Center projection and the template catalog.
///
/// It composes the *existing* stores (capability registry, tool registry,
/// task store); it never evaluates capabilities and never executes anything.
/// Every mutation goes through the registry's audited write path, and grant
/// issuance validates engines against `EngineKind` and tools against the live
/// registry — the page cannot issue a capability the node would not enforce.
public actor AgentWorkspaceService {
    private let capabilities: AgentCapabilityRegistry
    private let tools: ToolRegistry
    private let tasks: AgentTaskStore
    /// When this process built the pipeline. Non-terminal tasks created before
    /// this stamp have no live executor and are flagged `needsAttention`.
    public let bootAt: Date

    public init(
        capabilities: AgentCapabilityRegistry,
        tools: ToolRegistry,
        tasks: AgentTaskStore,
        bootAt: Date = Date()
    ) {
        self.capabilities = capabilities
        self.tools = tools
        self.tasks = tasks
        self.bootAt = bootAt
    }

    // MARK: Registry

    private func registrySnapshot() async -> [AgentRegistryEntry] {
        let grants = await capabilities.allGrants()
        return await capabilities.allAgents().map { record in
            AgentRegistryEntry(
                id: record.id,
                name: record.name,
                version: record.version,
                status: record.status.rawValue,
                registeredAt: record.registeredAt,
                suspendedReason: record.suspendedReason,
                revokedAt: record.revokedAt,
                capabilityVersion: record.capabilityVersion,
                grantCount: grants.filter { $0.agentID == record.id && $0.revokedAt == nil }.count
            )
        }
    }

    public func registryControl(_ request: AgentRegistryRequest) async -> AgentRegistryReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let agentID = (request.agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            switch verb {
            case "list":
                break
            case "register":
                let name = (request.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try await capabilities.registerAgent(id: agentID, name: name, source: "console")
            case "suspend":
                let reason = (request.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try await capabilities.setAgentStatus(
                    id: agentID, status: .suspended,
                    reason: reason.isEmpty ? nil : reason, source: "console"
                )
            case "activate":
                _ = try await capabilities.setAgentStatus(id: agentID, status: .active, source: "console")
            case "revoke":
                _ = try await capabilities.setAgentStatus(id: agentID, status: .revoked, source: "console")
            default:
                return AgentRegistryReport(
                    ok: false, verb: verb,
                    detail: "未知 Agent 指令 / unknown agent verb",
                    agents: await registrySnapshot()
                )
            }
            return AgentRegistryReport(ok: true, verb: verb, detail: "ok", agents: await registrySnapshot())
        } catch {
            return AgentRegistryReport(
                ok: false, verb: verb, detail: "\(error)",
                agents: await registrySnapshot()
            )
        }
    }

    // MARK: Grants

    private func grantSnapshot() async -> [AgentGrantEntry] {
        await capabilities.allGrants().map { grant in
            AgentGrantEntry(
                id: grant.id,
                agentID: grant.agentID,
                deviceFingerprint: grant.deviceFingerprint,
                leaseID: grant.leaseID,
                capabilityVersion: grant.capability.version,
                engines: grant.capability.engines.map(\.rawValue),
                tools: grant.capability.tools,
                operations: grant.capability.operations,
                maxRunsPerHour: grant.capability.budget.maxRunsPerHour,
                maxRuntimeSeconds: grant.capability.budget.maxRuntimeSeconds,
                maxPayloadBytes: grant.capability.budget.maxPayloadBytes,
                requiresOwnerApprovalFor: grant.capability.requiresOwnerApprovalFor,
                issuedAt: grant.issuedAt,
                expiresAt: grant.capability.expiresAt,
                revokedAt: grant.revokedAt
            )
        }
    }

    public func grantControl(_ request: AgentGrantRequest) async -> AgentGrantReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        do {
            switch verb {
            case "list":
                break
            case "issue":
                let agentID = (request.agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let fingerprint = (request.deviceFingerprint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let lease = (request.leaseId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var kinds: [EngineKind] = []
                for raw in request.engines ?? [] {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let kind = EngineKind(rawValue: trimmed) else {
                        return AgentGrantReport(
                            ok: false, verb: verb,
                            detail: "未知引擎 / unknown engine: \(trimmed)",
                            grants: await grantSnapshot()
                        )
                    }
                    if !kinds.contains(kind) { kinds.append(kind) }
                }
                let available = await tools.availableTools()
                let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
                var declaredTools: [String] = []
                var approvalFor: [String] = []
                for raw in request.tools ?? [] {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let descriptor = byID[trimmed] else {
                        return AgentGrantReport(
                            ok: false, verb: verb,
                            detail: "工具未注册或不可用 / tool is not registered or available: \(trimmed)",
                            grants: await grantSnapshot()
                        )
                    }
                    if !kinds.contains(descriptor.engineScope) {
                        return AgentGrantReport(
                            ok: false, verb: verb,
                            detail: "工具 \(trimmed) 需要声明引擎 \(descriptor.engineScope.rawValue) / tool \(trimmed) needs engine \(descriptor.engineScope.rawValue) declared",
                            grants: await grantSnapshot()
                        )
                    }
                    declaredTools.append(trimmed)
                    if descriptor.risk.requiresOwnerApproval {
                        approvalFor.append(trimmed)
                    }
                }
                let capability = AgentCapability(
                    engines: kinds,
                    tools: declaredTools,
                    budget: AgentResourceBudget(
                        maxRunsPerHour: request.maxRunsPerHour ?? 60,
                        maxRuntimeSeconds: request.maxRuntimeSeconds ?? 300,
                        maxPayloadBytes: request.maxPayloadBytes ?? 1_048_576
                    ),
                    requiresOwnerApprovalFor: approvalFor,
                    expiresAt: request.expiresInHours.map { Date().addingTimeInterval(TimeInterval($0) * 3600) }
                )
                _ = try await capabilities.issueGrant(
                    agentID: agentID,
                    deviceFingerprint: fingerprint,
                    leaseID: lease,
                    capability: capability,
                    source: "console"
                )
            case "revoke":
                let grantID = (request.grantId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try await capabilities.revokeGrant(id: grantID, source: "console")
            default:
                return AgentGrantReport(
                    ok: false, verb: verb,
                    detail: "未知授权指令 / unknown grant verb",
                    grants: await grantSnapshot()
                )
            }
            return AgentGrantReport(ok: true, verb: verb, detail: "ok", grants: await grantSnapshot())
        } catch {
            return AgentGrantReport(
                ok: false, verb: verb, detail: "\(error)",
                grants: await grantSnapshot()
            )
        }
    }

    // MARK: Task Center

    public func taskCenter(_ request: AgentTaskCenterRequest) async -> AgentTaskCenterReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard verb == "list" else {
            return AgentTaskCenterReport(
                ok: false, verb: verb,
                detail: "任务中心只读 / the task center is read-only",
                tasks: []
            )
        }
        let limit = min(max(request.limit ?? 50, 1), AgentTaskStore.taskLimit)
        var records = await tasks.allTasks()
        let agentFilter = (request.agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !agentFilter.isEmpty {
            records = records.filter { $0.agentID == agentFilter }
        }
        let entries = records.suffix(limit).map { AgentTaskEntry(record: $0, bootAt: bootAt) }
        return AgentTaskCenterReport(ok: true, verb: verb, detail: "ok", tasks: entries)
    }

    // MARK: Templates

    public func templateList() async -> [AgentTaskTemplate] {
        let available = Set(await tools.availableTools().map(\.id))
        return AgentTaskCatalog.templates.filter { available.contains($0.toolID) }
    }
}
