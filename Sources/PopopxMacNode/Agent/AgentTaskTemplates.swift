import Foundation

/// The P4-01 template catalog: ten registered tools an operator can dispatch
/// from the console without hand-writing arguments.
///
/// A template is a form, not an authority. It names a tool and safe default
/// arguments; execution still passes the full pipeline (capability, approval,
/// dedup, receipt). Nothing here may bind a destructive tool — `lockdown` and
/// the other destructive actions deliberately have no template.
public enum AgentTaskCatalog {
    public static let templates: [AgentTaskTemplate] = [
        AgentTaskTemplate(
            id: "shadow_cos.briefing",
            titleZh: "Shadow COS 简报",
            titleEn: "Shadow COS briefing",
            toolID: "engine.shadow_cos.briefing",
            engine: EngineKind.shadowCos.rawValue,
            summaryZh: "围绕一个主题生成 COS 简报（本地模型）。",
            summaryEn: "Generate a COS briefing around one topic (local model).",
            requiredArguments: ["topic"],
            risk: "sensitive"
        ),
        AgentTaskTemplate(
            id: "morning_tv.digest",
            titleZh: "Morning TV 摘要",
            titleEn: "Morning TV digest",
            toolID: "engine.morning_tv.digest",
            engine: EngineKind.morningTv.rawValue,
            summaryZh: "抓取设置中配置的 RSS 源并生成每日摘要；未配置源会失败并说明原因。",
            summaryEn: "Fetch the RSS feeds from settings and build a Daily Brief; with no feeds it fails and says so.",
            risk: "sensitive"
        ),
        AgentTaskTemplate(
            id: "zerotrace_studio.strip",
            titleZh: "ZeroTrace 去元数据",
            titleEn: "ZeroTrace metadata strip",
            toolID: "engine.zerotrace_studio.strip",
            engine: EngineKind.zerotraceStudio.rawValue,
            summaryZh: "剥离本地文件的元数据，产物留在沙盒。",
            summaryEn: "Strip metadata from a local file; the artifact stays in the sandbox.",
            requiredArguments: ["input"],
            risk: "sensitive"
        ),
        AgentTaskTemplate(
            id: "zero_trust_warroom.trace",
            titleZh: "Warroom 线索追踪",
            titleEn: "Warroom trace",
            toolID: "engine.zero_trust_warroom.trace",
            engine: EngineKind.zeroTrustWarroom.rawValue,
            summaryZh: "对一段文本做本地线索提取与追踪。",
            summaryEn: "Extract and trace leads from a block of text, locally.",
            requiredArguments: ["input"],
            risk: "sensitive"
        ),
        AgentTaskTemplate(
            id: "solo_autopilot.script",
            titleZh: "Solo 脚本草稿",
            titleEn: "Solo script draft",
            toolID: "engine.solo_autopilot.script",
            engine: EngineKind.soloAutopilot.rawValue,
            summaryZh: "围绕一个主题生成短视频脚本草稿。",
            summaryEn: "Draft a short-video script around one topic.",
            requiredArguments: ["topic"],
            risk: "sensitive"
        ),
        AgentTaskTemplate(
            id: "health_sentinel.binaural",
            titleZh: "双耳节拍生成",
            titleEn: "Binaural tone",
            toolID: "engine.health_sentinel.binaural",
            engine: EngineKind.healthSentinel.rawValue,
            summaryZh: "按设置中的载波/差频/时长合成双耳节拍（纯本地数学）。",
            summaryEn: "Synthesise a binaural tone from the carrier/beat/duration in settings (pure local math).",
            risk: "sensitive"
        ),
        AgentTaskTemplate(
            id: "chrono_ark.list",
            titleZh: "Chrono Ark 保险库列表",
            titleEn: "Chrono Ark vault list",
            toolID: "engine.chrono_ark.list",
            engine: EngineKind.chronoArk.rawValue,
            summaryZh: "只读：列出本地时间保险库。",
            summaryEn: "Read-only: list the local time vaults.",
            risk: "readOnly"
        ),
        AgentTaskTemplate(
            id: "creator_paywall_hub.status",
            titleZh: "创作付费台状态",
            titleEn: "Creator paywall status",
            toolID: "engine.creator_paywall_hub.status",
            engine: EngineKind.creatorPaywallHub.rawValue,
            summaryZh: "只读：查看本地票券/发放台账状态。",
            summaryEn: "Read-only: the local ticket/grant ledger status.",
            risk: "readOnly"
        ),
        AgentTaskTemplate(
            id: "edge_compute_mesh.status",
            titleZh: "边缘网格状态",
            titleEn: "Edge mesh status",
            toolID: "engine.edge_compute_mesh.status",
            engine: EngineKind.edgeComputeMesh.rawValue,
            summaryZh: "只读：本节点网格发现状态（真实网络传输仍为 BLOCKED）。",
            summaryEn: "Read-only: this node's mesh discovery status (real network transport stays BLOCKED).",
            risk: "readOnly"
        ),
        AgentTaskTemplate(
            id: "phantom_sentinel.status",
            titleZh: "Sentinel 状态",
            titleEn: "Sentinel status",
            toolID: "engine.phantom_sentinel.status",
            engine: EngineKind.phantomSentinel.rawValue,
            summaryZh: "只读：哨兵状态探针。`lockdown` 没有模板——破坏性动作只走确定性审批门。",
            summaryEn: "Read-only probe. `lockdown` has no template — destructive actions only go through the deterministic approval gate.",
            risk: "readOnly"
        )
    ]
}
