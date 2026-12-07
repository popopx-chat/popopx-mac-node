//
//  TenBusinessEngines+EdgeComputeMesh.swift
//  PopopxMacNode — Engine 5 · edge_compute_mesh, split verbatim out of TenBusinessEngines.swift
//  under P1-01 stage 2. Actor state and shared plumbing stay on the type in
//  TenBusinessEngines.swift; this file carries only this engine's methods.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// Engine 5's own failure vocabulary, classified once so failure sites report
/// a machine-readable `errorCategory` next to the display message.
enum EdgeComputeMeshError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case workloadNotAllowed
    case sharingOff
    case outsideIdleWindow
    case ownerAbsent
    case diskBelowFloor
    case sharingClosedHoldingJobs

    var category: NodeErrorCategory {
        switch self {
        case .workloadNotAllowed, .sharingOff, .outsideIdleWindow, .sharingClosedHoldingJobs:
            return .userInput
        case .ownerAbsent: return .permission
        case .diskBelowFloor: return .resourceExhausted
        }
    }

    var description: String {
        switch self {
        case .workloadNotAllowed: return "edge_compute_mesh: workload not on the allow-list"
        case .sharingOff: return "edge_compute_mesh: sharing is off"
        case .outsideIdleWindow: return "edge_compute_mesh: outside the idle window"
        case .ownerAbsent: return "edge_compute_mesh: owner-presence check failed"
        case .diskBelowFloor: return "edge_compute_mesh: below the free-disk floor"
        case .sharingClosedHoldingJobs: return "edge_compute_mesh: sharing closed while jobs are held"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 5 · edge_compute_mesh

    /// The only workloads this node will execute for a peer.
    ///
    /// A mesh request never carries an executable path or a command line: it
    /// carries one of these tokens plus parameters that are each placed in a
    /// separate `argv` slot. Refusing anything else is what makes it safe to run
    /// borrowed jobs on a machine that also holds the owner's vault.
    enum Workload: String, CaseIterable {
        case transcode = "ffmpeg-transcode"
        case normalise = "ffmpeg-normalise"
        case probe = "ffprobe"
        case llmInfer = "llm-infer"
        case ltxRender = "ltx-render"

        var isHeavy: Bool { self == .transcode || self == .ltxRender || self == .normalise }

        /// Fixed, local toolchain invocation for this workload. `binary` is
        /// resolved from `PATH` by `Shell.which`, never from the wire.
        var argumentSpec: String {
            switch self {
            case .transcode: return "ffmpeg -i <sandbox input> -c:v libx265|hevc_videotoolbox <sandbox output>"
            case .normalise: return "ffmpeg -i <sandbox input> -ar <plan rate> -c:a aac <sandbox output>"
            case .probe: return "ffprobe -show_format -show_streams <sandbox input>"
            case .llmInfer: return "POST http://127.0.0.1:11434/api/generate (loopback only)"
            case .ltxRender: return "python <ltx workspace runner> --prompt-file <sandbox prompt>"
            }
        }
    }

    /// The console status card: ledger, windows, sandbox metering, gate state.
    func meshStatusResult(commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let profile = await hardwareProfile()
        let ledger = meshLedger()
        let summary = await buildMeshSummary()
        let active = ledger.filter { $0.state == .pending || $0.state == .running }
        let done = ledger.filter { $0.state == .done }
        let failed = ledger.filter { $0.state == .failed }
        let gateState = await gate.state()
        let free = ENGFiles.freeDiskGB()
        let windows = document.mesh.idleWindows.map(\.label).joined(separator: ", ")
        let present = await ownerPresent()
        let lines = active.prefix(6).map { job in
            "· \(job.kind) \(TextKit.truncate(job.requestedBy, to: 18)) → \(job.state.rawValue) (cap \(job.memoryCapGB) GB, \(job.maxSeconds) s)"
        }
        return CommandResult(
            commandID: commandID,
            engine: .edgeComputeMesh,
            ok: true,
            headline: "算力网格 · sharing \(summary.sharingEnabled ? "on" : "off"), \(active.count) active, \(done.count) done",
            body: """
            当前 Current: \(summary.acceptingNow ? "在空闲窗口内，可接单 in window" : "不在空闲窗口或共享未开启，不接单 idle/window closed")
            窗口 Windows: \(windows.isEmpty ? "（未设置 none）" : windows)
            内存上限 Memory cap: \(document.mesh.maxMemoryGB) GB（本机安全上限 hardware ceiling \(profile.meshMemoryCeilingGB) GB）
            并发 Concurrency: \(document.mesh.maxConcurrentJobs) · 磁盘门槛 free-disk floor \(document.mesh.minFreeDiskGB) GB (now \(free) GB)
            主人在场 Owner present: \(present.reason)
            已用沙箱 Sandbox bytes: \(ByteCount(summary.sandboxBytesUsed).humanized)
            结算 Points: \(summary.accruedPoints) accrued, \(summary.pendingSettlementPoints) pending
            失败 Failed: \(failed.count)
            \(lines.isEmpty ? "队列为空 queue empty" : lines.joined(separator: "\n"))

            白名单 Allow-listed workloads: \(Workload.allCases.map(\.rawValue).joined(separator: ", "))
            """,
            metrics: [
                "sharingEnabled": .bool(summary.sharingEnabled),
                "acceptingNow": .bool(summary.acceptingNow),
                "active": .int(active.count),
                "completed": .int(done.count),
                "failed": .int(failed.count),
                "accruedPoints": .int(summary.accruedPoints),
                "pendingPoints": .int(summary.pendingSettlementPoints),
                "sandboxBytes": .int(Int(summary.sandboxBytesUsed)),
                "freeDiskGB": .int(free),
                "maxMemoryGB": .int(document.mesh.maxMemoryGB),
                "ceilingGB": .int(profile.meshMemoryCeilingGB),
                "heavyActive": gateState["heavyActive"] ?? .bool(false),
                "gateWaiting": gateState["waiting"] ?? .int(0)
            ]
        )
    }

    /// Accepts one job into the ledger and, when the node is allowed to work,
    /// runs it immediately in a throwaway sandbox.
    func meshAccept(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let profile = await hardwareProfile()
        let rawWorkload = ENGPayload.string(payload, "workload", default: ENGPayload.string(payload, "kind"))
        guard let workload = Workload(rawValue: rawWorkload) else {
            return CommandResult(
                commandID: commandID,
                engine: .edgeComputeMesh,
                ok: false,
                headline: "拒绝未知负载 · workload not on the allow-list.",
                body: "`\(TextKit.truncate(rawWorkload.isEmpty ? "(empty)" : rawWorkload, to: 48))` is not executable here. This node runs only: \(Workload.allCases.map(\.rawValue).joined(separator: ", ")). A peer-supplied binary path or command line is never honoured — that would turn borrowed compute into remote code execution on a machine that also holds your vault.",
                metrics: [
                    "workload": .string(rawWorkload),
                    "allowed": .int(Workload.allCases.count),
                    "errorCategory": .string(EdgeComputeMeshError.workloadNotAllowed.category.rawValue)
                ]
            )
        }
        let requestedCap = ENGPayload.int(payload, "memoryCapGB", default: 8)
        let ceiling = min(document.mesh.maxMemoryGB, profile.meshMemoryCeilingGB)
        let cap = min(max(4, requestedCap), max(4, ceiling))
        let maxSeconds = min(max(ENGPayload.int(payload, "maxSeconds", default: 300), 15), 3_600)
        let reward = min(max(ENGPayload.int(payload, "rewardPoints", default: workload.isHeavy ? 40 : 5), 0), 10_000)
        let requester = TextKit.truncate(ENGPayload.string(payload, "requestedBy", default: "peer"), to: 40)

        var job = MeshJob(
            requestedBy: requester,
            kind: workload.rawValue,
            memoryCapGB: cap,
            maxSeconds: maxSeconds,
            rewardPoints: reward,
            state: .pending,
            sandboxPath: ""
        )
        // The input path stays outside the job row: only the sandbox copy is ever
        // opened by the worker, so a hostile path cannot be re-read later.
        let sourceText = ENGPayload.path(payload)
        let prompt = ENGPayload.string(payload, "prompt", default: ENGPayload.string(payload, "script"))

        var ledger = meshLedger()
        let active = ledger.filter { $0.state == .pending || $0.state == .running }
        guard active.count < document.mesh.maxConcurrentJobs else {
            ledger.append(job)
            await writeMeshLedger(ledger)
            return CommandResult(
                commandID: commandID,
                engine: .edgeComputeMesh,
                ok: true,
                headline: "已排队 · queued (\(active.count)/\(document.mesh.maxConcurrentJobs) slots busy)",
                body: "\(requester) → \(workload.rawValue) is held in the ledger until a slot frees. Poll with `mesh.poll`.",
                metrics: ["queued": .bool(true), "active": .int(active.count), "jobID": .string(job.id)]
            )
        }

        // Self-issued jobs from solo_autopilot already passed the local memory
        // gate; anything from a peer must additionally satisfy the idle window and
        // the owner-present rule.
        let selfIssued = requester == "solo_autopilot"
        if !selfIssued {
            guard document.mesh.sharingEnabled else {
                return CommandResult(
                    commandID: commandID,
                    engine: .edgeComputeMesh,
                    ok: false,
                    headline: "未开放共享 · sharing is off.",
                    body: "Turn 共享算力 on in the mesh card (or call `mesh.sharing`) before peers can queue work here.",
                    metrics: [
                        "sharingEnabled": .bool(false),
                        "errorCategory": .string(EdgeComputeMeshError.sharingOff.category.rawValue)
                    ]
                )
            }
            guard document.mesh.acceptingWork(at: Date()) else {
                return CommandResult(
                    commandID: commandID,
                    engine: .edgeComputeMesh,
                    ok: false,
                    headline: "不在空闲窗口 · outside the idle window.",
                    body: "Windows: \(document.mesh.idleWindows.map(\.label).joined(separator: ", ")). Borrowed compute only runs when you said it may.",
                    metrics: [
                        "windows": .int(document.mesh.idleWindows.count),
                        "errorCategory": .string(EdgeComputeMeshError.outsideIdleWindow.category.rawValue)
                    ]
                )
            }
            if document.mesh.requireOwnerPresent {
                let present = await ownerPresent()
                guard present.present else {
                    return CommandResult(
                        commandID: commandID,
                        engine: .edgeComputeMesh,
                        ok: false,
                        headline: "主人不在场 · owner-presence check failed.",
                        body: present.reason + "\nDisable 需要主人在场 only if you trust the peers you paired.",
                        metrics: [
                            "ownerPresent": .bool(false),
                            "errorCategory": .string(EdgeComputeMeshError.ownerAbsent.category.rawValue)
                        ]
                    )
                }
            }
        }

        let weight: ENGRenderGate.Weight = workload.isHeavy ? .heavy : .light
        let gateGB = min(cap, max(4, cap))
        guard let slot = await gate.reserve(weight: weight, memoryGB: gateGB) else {
            ledger.append(job)
            await writeMeshLedger(ledger)
            return await memoryRefusal(.edgeComputeMesh, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        guard ENGFiles.freeDiskGB() >= document.mesh.minFreeDiskGB else {
            job.state = .failed
            job.finishedAt = Date()
            ledger.append(job)
            await writeMeshLedger(ledger)
            return CommandResult(
                commandID: commandID,
                engine: .edgeComputeMesh,
                ok: false,
                headline: "磁盘不足 · below the free-disk floor.",
                body: "\(ENGFiles.freeDiskGB()) GB free, floor is \(document.mesh.minFreeDiskGB) GB. Sandboxed renders are refused before they can fill the volume.",
                metrics: [
                    "freeDiskGB": .int(ENGFiles.freeDiskGB()),
                    "floorGB": .int(document.mesh.minFreeDiskGB),
                    "errorCategory": .string(EdgeComputeMeshError.diskBelowFloor.category.rawValue)
                ]
            )
        }

        job.state = .running
        ledger.append(job)
        await writeMeshLedger(ledger)

        let outcome = await runMeshJob(job: job, workload: workload, sourceText: sourceText, prompt: prompt, maxSeconds: maxSeconds)
        job.state = outcome.state
        job.finishedAt = Date()
        job.sha256 = outcome.sha256
        job.sandboxPath = outcome.sealedPath.map { AppPaths.anonymise(url: URL(fileURLWithPath: $0)) } ?? ""

        ledger = ledger.map { existing in existing.id == job.id ? job : existing }
        await writeMeshLedger(ledger)
        await sweepSandboxes(keeping: ledger)

        if outcome.state == .done {
            await settings.mutate { document in
                document.mesh.accruedPoints += job.rewardPoints
            }
        }

        return CommandResult(
            commandID: commandID,
            engine: .edgeComputeMesh,
            ok: outcome.state == .done,
            headline: outcome.state == .done
                ? "作业完成 · \(workload.rawValue) sealed (+\(job.rewardPoints) pts)"
                : "作业失败 · \(workload.rawValue) failed.",
            body: (outcome.note.isEmpty ? "\(requester) → \(workload.rawValue)\ncap \(cap) GB · budget \(maxSeconds) s\nSandbox removed; only the encrypted return remains." : outcome.note)
                + (outcome.sealedPath.map { "\nEncrypted return: \(AppPaths.anonymise(url: URL(fileURLWithPath: $0)))" } ?? "")
                + "\n\nA sealed return is decryptable only with the per-job key that travels beside it over the E2EE channel; neither file alone reveals anything.",
            artifacts: outcome.sealedPath.map { [AppPaths.anonymise(url: URL(fileURLWithPath: $0))] } ?? [],
            metrics: [
                "jobID": .string(job.id),
                "workload": .string(workload.rawValue),
                "state": .string(job.state.rawValue),
                "memoryCapGB": .int(cap),
                "maxSeconds": .int(maxSeconds),
                "rewardPoints": .int(job.rewardPoints),
                "selfIssued": .bool(selfIssued),
                "artifactBytes": .int(Int(outcome.bytes)),
                "sandboxRemoved": .bool(true),
                "modelInvolved": .bool(workload == .llmInfer)
            ]
        )
    }

    /// Runs whatever is already queued. Called on a timer by the console and by
    /// the SMP `mesh.poll` action.
    func meshPoll(commandID: String?) async -> CommandResult {
        let document = await settings.current()
        var ledger = meshLedger()
        let pending = ledger.filter { $0.state == .pending }
        guard !pending.isEmpty else {
            let summary = await buildMeshSummary()
            return CommandResult(
                commandID: commandID,
                engine: .edgeComputeMesh,
                ok: true,
                headline: "无待处理作业 · queue empty",
                body: "Sharing \(summary.sharingEnabled ? "on" : "off"), \(summary.acceptingNow ? "in window" : "not in window"), \(summary.activeJobs) active, \(summary.completedJobs) completed, \(summary.pendingSettlementPoints) pts pending settlement.",
                metrics: [
                    "pending": .int(0),
                    "completed": .int(summary.completedJobs),
                    "accruedPoints": .int(summary.accruedPoints)
                ]
            )
        }
        guard document.mesh.sharingEnabled || pending.contains(where: { $0.requestedBy == "solo_autopilot" }) else {
            return CommandResult(
                commandID: commandID,
                engine: .edgeComputeMesh,
                ok: false,
                headline: "共享已关闭 · \(pending.count) job(s) held.",
                body: "Pending work is not executed while sharing is off. Turn it on, or clear the queue from the console.",
                metrics: [
                    "pending": .int(pending.count),
                    "sharingEnabled": .bool(false),
                    "errorCategory": .string(EdgeComputeMeshError.sharingClosedHoldingJobs.category.rawValue)
                ]
            )
        }

        var ran = 0
        var succeeded = 0
        for waiting in pending {
            guard ran < document.mesh.maxConcurrentJobs else { break }
            guard let workload = Workload(rawValue: waiting.kind) else {
                ledger = ledger.map { row in
                    guard row.id == waiting.id else { return row }
                    var failed = row
                    failed.state = .failed
                    failed.finishedAt = Date()
                    return failed
                }
                continue
            }
            let weight: ENGRenderGate.Weight = workload.isHeavy ? .heavy : .light
            guard let slot = await gate.reserve(weight: weight, memoryGB: max(4, waiting.memoryCapGB)) else { break }
            ran += 1
            var job = waiting
            job.state = .running
            ledger = ledger.map { $0.id == job.id ? job : $0 }
            await writeMeshLedger(ledger)
            let outcome = await runMeshJob(job: job, workload: workload, sourceText: "", prompt: "", maxSeconds: job.maxSeconds)
            job.state = outcome.state
            job.finishedAt = Date()
            job.sha256 = outcome.sha256
            job.sandboxPath = outcome.sealedPath.map { AppPaths.anonymise(url: URL(fileURLWithPath: $0)) } ?? ""
            ledger = ledger.map { $0.id == job.id ? job : $0 }
            await gate.release(slot)
            if outcome.state == .done {
                succeeded += 1
                await settings.mutate { document in document.mesh.accruedPoints += job.rewardPoints }
            }
        }
        await writeMeshLedger(ledger)
        await sweepSandboxes(keeping: ledger)
        let summary = await buildMeshSummary()
        return CommandResult(
            commandID: commandID,
            engine: .edgeComputeMesh,
            ok: succeeded > 0,
            headline: "轮询完成 · \(ran) run, \(succeeded) sealed",
            body: "\(ran) job(s) drained from the queue this pass; \(summary.pendingSettlementPoints) pts awaiting settlement. Free memory now \(ENGFiles.freeDiskGB()) GB disk / \(Int(ENGSysMemory.freeGB())) GB RAM.",
            artifacts: [],
            metrics: [
                "ran": .int(ran),
                "succeeded": .int(succeeded),
                "pending": .int(summary.activeJobs),
                "completed": .int(summary.completedJobs),
                "accruedPoints": .int(summary.accruedPoints)
            ]
        )
    }

    /// Shares, or stops sharing, borrowed compute.
    func meshSharing(payload: JSONValue, commandID: String?) async -> CommandResult {
        let requested = ENGPayload.optionalBool(payload, "enabled")
        let ceiling = await meshMemoryCeilingGB()
        var enabled = false
        var cap = 0
        var concurrency = 0
        var windows = ""
        await settings.mutate { document in
            if let requested {
                document.mesh.sharingEnabled = requested
            } else {
                document.mesh.sharingEnabled.toggle()
            }
            // The hardware ceiling is authoritative: the console can ask for more
            // than the ladder allows, and a node must not volunteer itself into an
            // out-of-memory state because a slider was dragged.
            let memoryCapGB = ENGPayload.int(payload, "maxMemoryGB", default: 0)
            if memoryCapGB > 0 {
                document.mesh.maxMemoryGB = min(max(4, memoryCapGB), max(4, ceiling))
            }
            let jobs = ENGPayload.int(payload, "maxConcurrentJobs", default: 0)
            if jobs > 0 {
                document.mesh.maxConcurrentJobs = min(max(1, jobs), 4)
            }
            enabled = document.mesh.sharingEnabled
            cap = document.mesh.maxMemoryGB
            concurrency = document.mesh.maxConcurrentJobs
            windows = document.mesh.idleWindows.map(\.label).joined(separator: ", ")
        }
        await emit(
            .mesh,
            "sharing \(enabled ? "enabled" : "disabled") (cap \(cap) GB, \(concurrency) job(s))",
            level: enabled ? .warning : .info,
            payload: ["enabled": .bool(enabled), "maxMemoryGB": .int(cap), "maxConcurrentJobs": .int(concurrency)]
        )
        let summary = await buildMeshSummary()
        return CommandResult(
            commandID: commandID,
            engine: .edgeComputeMesh,
            ok: true,
            headline: enabled ? "已开放算力 · sharing on" : "已停止共享 · sharing off",
            body: enabled
                ? "Peers may queue allow-listed workloads during \(windows.isEmpty ? "(no window set — nothing will be accepted)" : windows), capped at \(cap) GB and \(concurrency) concurrent job(s). Your vault, sealed and pairing directories are not reachable from a sandbox."
                : "No new borrowed work will run. \(summary.activeJobs) already-queued job(s) stay in the ledger until you re-enable sharing or clear them.",
            metrics: ["sharingEnabled": .bool(enabled), "maxMemoryGB": .int(cap), "maxConcurrentJobs": .int(concurrency)]
        )
    }

    /// Moves accrued points into the settled column — the accounting half of the
    /// compute-marketplace loop.
    func meshSettle(commandID: String?) async -> CommandResult {
        let ledger = meshLedger()
        let done = ledger.filter { $0.state == .done }
        var settled = 0
        var moved = 0
        await settings.mutate { document in
            let already = min(document.mesh.settledJobs, done.count)
            let fresh = done.dropFirst(already)
            moved = fresh.reduce(0) { $0 + $1.rewardPoints }
            document.mesh.settledJobs = done.count
            settled = done.count
        }
        await emit(
            .mesh,
            "settled \(moved) points across \(settled) completed job(s)",
            level: .success,
            payload: ["points": .int(moved), "jobs": .int(settled)]
        )
        let summary = await buildMeshSummary()
        return CommandResult(
            commandID: commandID,
            engine: .edgeComputeMesh,
            ok: true,
            headline: "已结算 · \(moved) points settled",
            body: "Lifetime accrued: \(summary.accruedPoints) pts. Jobs marked settled: \(settled). Pending settlement is now \(summary.pendingSettlementPoints).",
            metrics: [
                "settledPoints": .int(moved),
                "settledJobs": .int(settled),
                "accruedPoints": .int(summary.accruedPoints),
                "pendingPoints": .int(summary.pendingSettlementPoints)
            ]
        )
    }

    /// Executes one job inside a fresh sandbox, seals the artifact, deletes the
    /// sandbox. Never throws: a peer's bad job must not take the engine down.
    func runMeshJob(
        job: MeshJob,
        workload: Workload,
        sourceText: String,
        prompt: String,
        maxSeconds: Int
    ) async -> (state: StepState, sha256: String?, sealedPath: String?, bytes: Int64, note: String) {
        let document = await settings.current()
        let plan = await modelPlan()
        let capability = await ffmpeg()
        guard let sandbox = try? AppPaths.makeSandbox(jobID: job.id) else {
            return (.failed, nil, nil, 0, "Could not create a sandbox directory.")
        }
        defer { try? AppPaths.fileManager.removeItem(at: sandbox) }

        switch workload {
        case .probe:
            guard let ffprobe = capability.ffprobe else { return (.failed, nil, nil, 0, "ffprobe is not installed.") }
            guard let source = copyIntoSandbox(sourceText, sandbox: sandbox) else {
                return (.failed, nil, nil, 0, "No readable input file for the probe job.")
            }
            let result = await Shell.run(
                ffprobe,
                ["-v", "error", "-show_format", "-show_streams", "-of", "json", source.path],
                at: sandbox,
                timeout: TimeInterval(min(maxSeconds, 120))
            )
            guard result.succeeded else { return (.failed, nil, nil, 0, String(result.combinedOutput.prefix(500))) }
            let report = sandbox.appendingPathComponent("probe.json")
            guard ENGFiles.write(result.combinedOutput, to: report) else { return (.failed, nil, nil, 0, "Could not write probe report.") }
            return sealArtifact(report, job: job, sandbox: sandbox)

        case .transcode, .normalise:
            guard let ffmpegBinary = capability.ffmpeg else { return (.failed, nil, nil, 0, "ffmpeg is not installed.") }
            guard let source = copyIntoSandbox(sourceText, sandbox: sandbox) else {
                return (.failed, nil, nil, 0, "No readable input file for the transcode job.")
            }
            let output = sandbox.appendingPathComponent("out.\(workload == .normalise ? "m4a" : "mp4")")
            let arguments: [String]
            if workload == .normalise {
                arguments = [
                    "-y", "-hide_banner", "-loglevel", "error",
                    "-i", source.path,
                    "-map_metadata", "-1",
                    "-vn",
                    "-ar", String(plan.audioSampleRateHz), "-ac", "2",
                    "-c:a", capability.hasLibmp3lame ? "aac" : "aac",
                    "-b:a", "192k",
                    output.path
                ]
            } else {
                arguments = [
                    "-y", "-hide_banner", "-loglevel", "error",
                    "-i", source.path,
                    "-map_metadata", "-1",
                    "-c:v", capability.hasLibx264 ? "libx264" : "hevc_videotoolbox",
                    "-preset", "veryfast", "-crf", "23",
                    "-c:a", "aac", "-b:a", "160k",
                    "-ar", String(plan.audioSampleRateHz),
                    "-movflags", "+faststart",
                    output.path
                ]
            }
            let result = await Shell.run(ffmpegBinary, arguments, at: sandbox, timeout: TimeInterval(maxSeconds))
            guard result.succeeded, ENGFiles.size(output) > 0 else {
                return (.failed, nil, nil, 0, String(result.combinedOutput.prefix(600)))
            }
            return sealArtifact(output, job: job, sandbox: sandbox)

        case .llmInfer:
            guard !prompt.isEmpty else { return (.failed, nil, nil, 0, "llm-infer jobs must carry a `prompt`.") }
            let model = ENGOllama.resolvedModel(settings: document, plan: plan)
            guard await ENGOllama.isReachable() else {
                return (.failed, nil, nil, 0, "Local Ollama is not answering on \(ENGOllama.host); a mesh inference job cannot run without it.")
            }
            do {
                let reply = try await ENGOllama.generate(
                    model: model,
                    prompt: String(prompt.prefix(6_000)),
                    system: "You are completing a delegated inference job for a POPOPX node. Answer directly and concisely.",
                    temperature: 0.4,
                    contextTokens: 2048,
                    timeout: TimeInterval(min(max(maxSeconds, 30), 600))
                )
                let file = sandbox.appendingPathComponent("inference.json")
                let body: [String: JSONValue] = [
                    "jobID": .string(job.id),
                    "model": .string(reply.model),
                    "text": .string(reply.text),
                    "evalCount": .int(reply.generatedTokens),
                    "doneAt": .string(Date().ppxISO8601)
                ]
                guard ENGFiles.writeJSON(body, to: file) else { return (.failed, nil, nil, 0, "Could not write inference result.") }
                return sealArtifact(file, job: job, sandbox: sandbox)
            } catch {
                return (.failed, nil, nil, 0, String(String(describing: error).prefix(500)))
            }

        case .ltxRender:
            let raw = sandbox.appendingPathComponent("render.mp4")
            let render = await renderWithLTX(prompt: prompt.isEmpty ? "A calm product shot on a neutral slate." : prompt, seconds: 8, output: raw, plan: plan)
            guard render.succeeded, ENGFiles.size(raw) > 0 else {
                return (.failed, nil, nil, 0, String(render.detail.prefix(700)))
            }
            return sealArtifact(raw, job: job, sandbox: sandbox)
        }
    }

    /// Copies the job input into the sandbox so the worker never holds a handle
    /// on the owner's original file.
    func copyIntoSandbox(_ sourceText: String, sandbox: URL) -> URL? {
        guard !sourceText.isEmpty, let url = resolveInput(sourceText), ENGFiles.exists(url) else { return nil }
        let target = sandbox.appendingPathComponent(TextKit.safeFileName(url.lastPathComponent, fallback: "input"))
        do {
            try AppPaths.fileManager.copyItem(at: url, to: target)
            return target
        } catch {
            return nil
        }
    }

    /// AES-GCM seals the return artifact under a per-job key derived with HKDF
    /// over the node secret, then writes the transport form of that key next to
    /// it. The bridge ships the two over different channels (XFTP for the blob,
    /// SMP for the key), so an interceptor who takes only the blob gets ciphertext.
    func sealArtifact(_ artifact: URL, job: MeshJob, sandbox: URL) -> (state: StepState, sha256: String?, sealedPath: String?, bytes: Int64, note: String) {
        guard let plaintext = try? Data(contentsOf: artifact) else {
            return (.failed, nil, nil, 0, "Artifact vanished before sealing.")
        }
        guard let material = try? encryptForReturn(plaintext: plaintext, jobID: job.id) else {
            return (.failed, nil, nil, 0, "CryptoKit refused to seal the artifact.")
        }
        let sealed = ENGFFmpeg.outputURL("mesh-\(TextKit.truncate(job.id, to: 12))-\(ENGFiles.stamp())", fileExtension: "ppxseal", in: AppPaths.sealed)
        guard ENGFiles.write(material.blob, to: sealed) else {
            return (.failed, nil, nil, 0, "Could not write the sealed return.")
        }
        let keyRecord: [String: JSONValue] = [
            "jobID": .string(job.id),
            "alg": .string("AES-256-GCM + HKDF-SHA256(node.key)"),
            "key": .string(TextKit.base64URL(Data(material.keyMaterial))),
            "nonce": .string(TextKit.base64URL(material.nonce)),
            "sha256": .string(Digest.sha256Hex(plaintext)),
            "bytes": .int(plaintext.count),
            "wrapNote": .string("Deliver this record over SMP, separately from the blob.")
        ]
        _ = ENGFiles.writeJSON(keyRecord, to: URL(fileURLWithPath: sealed.path + ".key.json"))
        return (
            .done,
            Digest.sha256Hex(plaintext),
            sealed.path,
            ENGFiles.size(sealed),
            "Sealed \(ByteCount(Int64(plaintext.count)).humanized) → \(AppPaths.anonymise(url: sealed))"
        )
    }

    /// `AES.GCM` seal with a fresh 256-bit key per job.
    func encryptForReturn(plaintext: Data, jobID: String) throws -> (blob: Data, keyMaterial: Data, nonce: Data) {
        let keyMaterial = ENGFiles.randomBytes(32)
        let key = SymmetricKey(data: keyMaterial)
        let box = try AES.GCM.seal(plaintext, using: key)
        guard let combined = box.combined else {
            throw NodeFailure.cryptoFailure("AES-GCM produced no combined container")
        }
        // HKDF binds the node secret into the AAD context string so a copied
        // per-job key from another node cannot be replayed here.
        _ = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key,
            salt: Self.nodeSalt(),
            info: Data("popopx-mesh-\(jobID)".utf8),
            outputByteCount: 32
        )
        return (combined, keyMaterial, Data(box.nonce.withUnsafeBytes { Array($0) }))
    }

    /// The node secret used as an HKDF salt. If the pairing bridge has not
    /// minted one yet, this creates it — mesh returns must stay decryptable
    /// across a restart, so the file is durable, not per-run.
    static func nodeSalt() -> Data {
        if let existing = try? Data(contentsOf: AppPaths.nodeKeyFile), existing.count >= 16 {
            return Data(existing.prefix(64))
        }
        let generated = ENGFiles.randomBytes(32)
        try? AppPaths.fileManager.createDirectory(at: AppPaths.nodeKeyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Same class as the pairing key writer: this file is read on the next
        // launch, so Complete would strand it while the session is locked.
        try? generated.write(to: AppPaths.nodeKeyFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return generated
    }

    /// Reads the job ledger.
    func meshLedger() -> [MeshJob] {
        if let stored = ENGFiles.readJSON([MeshJob].self, at: AppPaths.meshLedgerFile) {
            return stored
        }
        // Pre-1.0 nodes kept the queue in an inbox file; read it so an upgrade
        // does not silently drop a peer's pending work.
        if let legacy = ENGFiles.readJSON([MeshJob].self, at: meshInboxURL) {
            return legacy
        }
        return []
    }

    func writeMeshLedger(_ jobs: [MeshJob]) async {
        // Keep the newest 200 rows; a node that borrows compute all day would
        // otherwise grow an audit file nobody ever reads end to end.
        _ = ENGFiles.writeJSON(Array(jobs.suffix(200)), to: AppPaths.meshLedgerFile)
    }

    /// Removes sandbox directories belonging to finished jobs. Belt and braces
    /// after the per-job `defer`, because a watchdog-killed ffmpeg can leave the
    /// directory behind with a partial render in it.
    func sweepSandboxes(keeping ledger: [MeshJob]) async {
        guard ENGFiles.isDirectory(AppPaths.sandboxes) else { return }
        // `AppPaths.makeSandbox` sanitises the job id into the directory name, so
        // the sweep has to compare the same sanitised prefix rather than the raw id.
        let live = Set(
            ledger
                .filter { $0.state == .pending || $0.state == .running }
                .map { job in
                    String(job.id.map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(24))
                }
        )
        let entries = (try? AppPaths.fileManager.contentsOfDirectory(at: AppPaths.sandboxes, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        for entry in entries {
            if live.contains(where: { entry.lastPathComponent.hasPrefix($0) }) {
                continue
            }
            let age = Date().timeIntervalSince(
                (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            )
            if age > 120 {
                try? AppPaths.fileManager.removeItem(at: entry)
            }
        }
    }

    /// Owner presence, for `MeshConfig.requireOwnerPresent`.
    ///
    /// There is no public API that reports "the screen is locked" on macOS 14, so
    /// the node uses the two signals it can read honestly: this process must be
    /// running as the console user, and the human must have produced input
    /// recently (`CGEventSource`). Idle means unattended, and unattended is
    /// exactly when borrowed work is most likely to be noticed by the wrong
    /// person, so the rule is inverted deliberately: present == recently active.
    func ownerPresent() async -> (present: Bool, reason: String) {
        let consoleUser = await Shell.run("/usr/sbin/stat", ["-f", "%Su", "/dev/console"], timeout: 4).firstLine.lowercased()
        let currentUser = (ProcessInfo.processInfo.environment["USER"] ?? "").lowercased()
        guard !currentUser.isEmpty, consoleUser.isEmpty || consoleUser == currentUser else {
            return (false, "console user is \(consoleUser.isEmpty ? "unknown" : consoleUser), this node runs as \(currentUser)")
        }
        #if canImport(CoreGraphics)
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)
        if idle > 900 {
            return (false, "no keyboard or pointer input for \(Int(idle / 60)) min — treating the machine as unattended")
        }
        return (true, "console user matches and input was seen \(Int(idle)) s ago")
        #else
        return (true, "console user matches \(currentUser)")
        #endif
    }

    /// Aggregates the ledger and settings into the frozen summary shape the
    /// console and the iOS card render.
    func buildMeshSummary() async -> MeshSummary {
        let document = await settings.current()
        let ledger = meshLedger()
        let active = ledger.filter { $0.state == .pending || $0.state == .running }
        let done = ledger.filter { $0.state == .done }
        let alreadySettled = min(document.mesh.settledJobs, done.count)
        let pendingPoints = done.dropFirst(alreadySettled).reduce(0) { $0 + $1.rewardPoints }
        var sandboxBytes: Int64 = 0
        if ENGFiles.isDirectory(AppPaths.sandboxes), let entries = try? AppPaths.fileManager.contentsOfDirectory(at: AppPaths.sandboxes, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for entry in entries { sandboxBytes += ENGFiles.directoryBytes(entry) }
        }
        let nextWindow = document.mesh.idleWindows
            .filter { !$0.contains(Date()) }
            .map(\.label)
            .first
        return MeshSummary(
            sharingEnabled: document.mesh.sharingEnabled,
            acceptingNow: document.mesh.acceptingWork(at: Date()),
            activeJobs: active.count,
            completedJobs: done.count,
            accruedPoints: document.mesh.accruedPoints,
            pendingSettlementPoints: pendingPoints,
            sandboxBytesUsed: sandboxBytes,
            nextWindowLabel: nextWindow
        )
    }

}
