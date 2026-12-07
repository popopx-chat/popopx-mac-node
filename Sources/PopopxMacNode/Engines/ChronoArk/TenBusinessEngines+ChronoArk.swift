//
//  TenBusinessEngines+ChronoArk.swift
//  PopopxMacNode — Engine 8 · chrono_ark, split verbatim out of TenBusinessEngines.swift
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

/// Engine 8's own failure vocabulary, classified once so failure sites report
/// a machine-readable `errorCategory` next to the display message. The GCM
/// authentication failure is a security violation on purpose: it is the only
/// signal that the capsule, the metadata or the machine key changed.
enum ChronoArkError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case inputRefusedOrUnreadable
    case archiveFailed
    case inputEmpty
    case inputTooLarge
    case inputUnreadable
    case gcmSealRefused
    case capsuleWriteFailed
    case metadataWriteFailed
    case envelopeNotFound
    case stillLocked
    case metadataMissing
    case capsuleUnreadable
    case gcmAuthFailed
    case recoveredWriteFailed

    var category: NodeErrorCategory {
        switch self {
        case .inputRefusedOrUnreadable, .inputEmpty, .inputTooLarge, .envelopeNotFound, .stillLocked:
            return .userInput
        case .archiveFailed:
            return .externalDependency
        case .gcmAuthFailed:
            return .securityViolation
        case .inputUnreadable, .capsuleWriteFailed, .metadataWriteFailed, .recoveredWriteFailed:
            return .retryable
        case .gcmSealRefused, .metadataMissing, .capsuleUnreadable:
            return .nonRetryable
        }
    }

    var description: String {
        switch self {
        case .inputRefusedOrUnreadable: return "chrono_ark: input refused or unreadable"
        case .archiveFailed: return "chrono_ark: could not archive the directory"
        case .inputEmpty: return "chrono_ark: input is empty"
        case .inputTooLarge: return "chrono_ark: input too large to seal in one pass"
        case .inputUnreadable: return "chrono_ark: could not read the input"
        case .gcmSealRefused: return "chrono_ark: AES-GCM refused to seal the payload"
        case .capsuleWriteFailed: return "chrono_ark: could not write the capsule"
        case .metadataWriteFailed: return "chrono_ark: could not write the envelope metadata"
        case .envelopeNotFound: return "chrono_ark: no such envelope"
        case .stillLocked: return "chrono_ark: envelope is still locked"
        case .metadataMissing: return "chrono_ark: envelope metadata is missing"
        case .capsuleUnreadable: return "chrono_ark: capsule is unreadable or truncated"
        case .gcmAuthFailed: return "chrono_ark: GCM authentication failed"
        case .recoveredWriteFailed: return "chrono_ark: could not write the recovered file"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 8 · chrono_ark

    /// Seals a file or directory behind a calibrated hash-chain lock plus a
    /// calendar lock, with heartbeat succession.
    ///
    /// The arithmetic, stated plainly because it is the part most time-lock
    /// implementations fudge: a sequential SHA-256 chain can only be *issued* with
    /// as much wall-clock work as the sealer is willing to spend in one call, so
    /// the node computes `rounds = measuredRate × min(requested, sealBudget)`,
    /// with the seal budget capped by the caller. That chain is a genuine CPU floor
    /// the beneficiary must redo before the key material appears — but it is
    /// **CPU-bound and therefore parallelisable**: SHA-256 over a fixed 32-byte
    /// block is precisely the workload a GPU farm or an ASIC array is built for, so
    /// an attacker with enough hardware compresses the floor. The chain buys time,
    /// not certainty. Long horizons are carried by the calendar lock plus custody
    /// of the seed: the node refuses to open a capsule before `earliestOpenAt`, and
    /// hands the seed to the beneficiary queue only once heartbeat succession
    /// fires.
    func arkSeal(payload: JSONValue, commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let inputText = ENGPayload.path(payload)
        guard !inputText.isEmpty else { return ENGPayload.missing("input", engine: .chronoArk, commandID: commandID) }
        guard let input = resolveInput(inputText) else {
            return CommandResult.failure(
                .chronoArk,
                "Refused or unreadable input: \(AppPaths.anonymise(inputText))",
                commandID: commandID,
                category: ChronoArkError.inputRefusedOrUnreadable.category
            )
        }
        let label = ENGPayload.string(payload, "label", default: input.deletingPathExtension().lastPathComponent)
        let requested = max(60, ENGPayload.int(payload, "seconds", default: document.ark.timelockSeconds))
        let sealBudgetSeconds = min(max(60, ENGPayload.int(payload, "sealBudgetSeconds", default: 180)), 900)

        var staging: URL?
        let source: URL
        if ENGFiles.isDirectory(input) {
            let archive = prepared(AppPaths.quarantine).appendingPathComponent("ark-\(ENGFiles.stamp()).zip")
            // `ditto -c -k` with the path passed as its own argv slot: a directory
            // called "My Trip 2024" is one argument, never a shell string.
            let zipped = await Shell.run("ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", input.path, archive.path], timeout: 600)
            guard zipped.succeeded, ENGFiles.size(archive) > 0 else {
                return CommandResult(
                    commandID: commandID,
                    engine: .chronoArk,
                    ok: false,
                    headline: "打包失败 · could not archive the directory.",
                    body: String(zipped.combinedOutput.prefix(500)),
                    metrics: [
                        "directory": .bool(true),
                        "errorCategory": .string(ChronoArkError.archiveFailed.category.rawValue)
                    ]
                )
            }
            staging = archive
            source = archive
        } else {
            source = input
        }
        defer { if let staging { try? AppPaths.fileManager.removeItem(at: staging) } }

        let size = ENGFiles.size(source)
        guard size > 0 else {
            return CommandResult.failure(
                .chronoArk,
                "Input is empty.",
                commandID: commandID,
                category: ChronoArkError.inputEmpty.category
            )
        }
        guard size < 4_000_000_000 else {
            return CommandResult(
                commandID: commandID,
                engine: .chronoArk,
                ok: false,
                headline: "输入过大 · input too large to seal in one pass.",
                body: "\(ByteCount(size).humanized) exceeds the 4 GB ceiling. Seal the entries individually rather than growing the buffer.",
                metrics: [
                    "bytes": .int(Int(size)),
                    "errorCategory": .string(ChronoArkError.inputTooLarge.category.rawValue)
                ]
            )
        }
        guard let plaintext = try? Data(contentsOf: source) else {
            return CommandResult.failure(
                .chronoArk,
                "Could not read the input.",
                commandID: commandID,
                category: ChronoArkError.inputUnreadable.category
            )
        }

        let rate = await hashRate()
        let rounds = ENGHashChain.rounds(seconds: Double(min(requested, sealBudgetSeconds)), rate: rate, capSeconds: Double(sealBudgetSeconds))
        let cpuSeconds = ENGHashChain.representedSeconds(rounds: rounds, rate: rate)
        let seed = ENGFiles.randomBytes(32)
        let envelopeID = TextKit.fingerprint("\(label)|\(Date().timeIntervalSince1970)|\(Digest.short(plaintext, length: 12))", length: 12)

        let gateGB = requirementGB(for: .light, plan: await modelPlan())
        guard let slot = await gate.reserve(weight: .light, memoryGB: gateGB) else {
            return await memoryRefusal(.chronoArk, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        await emit(
            .engine,
            "chrono ark: deriving \(rounds) rounds for envelope \(envelopeID) (≈\(Int(cpuSeconds)) s of hashing)",
            payload: ["envelope": .string(envelopeID), "rounds": .int(rounds)]
        )
        let sealWatch = Stopwatch()
        let tail = await ENGHashChain.derive(seed: seed, rounds: rounds)
        let deriveMs = sealWatch.elapsedMs

        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: tail),
            salt: Self.nodeSalt(),
            info: Data("popopx-ark-\(envelopeID)".utf8),
            outputByteCount: 32
        )
        let box = try? AES.GCM.seal(plaintext, using: key)
        guard let sealed = box?.combined else {
            return CommandResult.failure(
                .chronoArk,
                "AES-GCM refused to seal the payload.",
                commandID: commandID,
                category: ChronoArkError.gcmSealRefused.category
            )
        }
        let capsule = prepared(AppPaths.sealed).appendingPathComponent("ark-\(envelopeID).ppxark")
        guard ENGFiles.write(sealed, to: capsule) else {
            return CommandResult.failure(
                .chronoArk,
                "Could not write the capsule.",
                commandID: commandID,
                category: ChronoArkError.capsuleWriteFailed.category
            )
        }

        let sealedAt = Date()
        let earliest = sealedAt.addingTimeInterval(TimeInterval(requested))
        let meta: [String: JSONValue] = [
            "id": .string(envelopeID),
            "label": .string(label),
            "capsule": .string(capsule.lastPathComponent),
            "seed": .string(TextKit.base64URL(seed)),
            "rounds": .int(rounds),
            "roundsPerSecondAtSeal": .double(rate.roundsPerSecond),
            "cpuSecondsAtSealRate": .double(cpuSeconds),
            "sourceBytes": .int(Int(size)),
            "sourceSHA256": .string(Digest.sha256Hex(plaintext)),
            "sealedAt": .string(sealedAt.ppxISO8601),
            "earliestOpenAt": .string(earliest.ppxISO8601),
            "custody": .string("The seed is stored only in this file. The node enforces earliestOpenAt by policy; the chain enforces cpuSeconds of sequential hashing once the policy lifts.")
        ]
        guard ENGFiles.writeJSON(meta, to: Self.vaultMetaURL(envelopeID)) else {
            return CommandResult.failure(
                .chronoArk,
                "Could not write the envelope metadata.",
                commandID: commandID,
                category: ChronoArkError.metadataWriteFailed.category
            )
        }

        let envelope = TimelockEnvelope(
            id: envelopeID,
            label: label,
            path: AppPaths.anonymise(url: capsule),
            rounds: rounds,
            derivedKeyFingerprint: Digest.short(tail, length: 12),
            sealedAt: sealedAt,
            earliestOpenAt: earliest,
            released: false
        )
        var vaults = readVaultLedger(limit: 5_000)
        vaults.append(envelope)
        _ = ENGFiles.writeJSON(Array(vaults.suffix(500)), to: vaultLedgerURL)
        let capsulePath = AppPaths.anonymise(url: capsule)
        await settings.mutate { document in
            if !document.ark.sealedArchives.contains(capsulePath) {
                document.ark.sealedArchives = (document.ark.sealedArchives + [capsulePath]).sorted()
            }
        }

        return CommandResult(
            commandID: commandID,
            engine: .chronoArk,
            ok: true,
            headline: "时间舱已封存 · \(label) sealed until \(earliest.ppxClock)",
            body: """
            信封 Envelope: \(envelopeID) · 密钥指纹 key fingerprint \(Digest.short(tail, length: 12))
            密码学 Crypto: AES-256-GCM, key = HKDF-SHA256(SHA256^\(rounds)(seed), node salt)
            CPU 下限 Work floor: \(String(format: "%.1f", cpuSeconds)) s of sequential hashing (measured \(deriveMs) ms here at \(Int(rate.roundsPerSecond)) rounds/s).
            日历锁 Calendar lock: opens \(earliest.ppxISO8601)
            继承 Succession: after \(document.ark.heartbeatIntervalHours) h × \(document.ark.missedHeartbeatsBeforeRelease) missed heartbeats the seed is published to outbox/ for \(document.ark.beneficiaryName.isEmpty ? "the beneficiary queue" : document.ark.beneficiaryName).

            Honest limit: the work floor is CPU-bound and SHA-256 is exactly what a GPU farm parallelises, so the chain slows a determined attacker down rather than stopping them. The year-scale guarantee is custody of the seed plus the calendar gate, not mathematics.
            """,
            artifacts: [AppPaths.anonymise(url: capsule), AppPaths.anonymise(url: Self.vaultMetaURL(envelopeID))],
            metrics: [
                "envelope": .string(envelopeID),
                "rounds": .int(rounds),
                "cpuSeconds": .int(Int(cpuSeconds)),
                "deriveMs": .int(deriveMs),
                "requestedSeconds": .int(requested),
                "sealedBytes": .int(Int(size)),
                "keyFingerprint": .string(Digest.short(tail, length: 12)),
                "modelInvolved": .bool(false),
                "networkUsed": .bool(false)
            ]
        )
    }

    /// Shows the capsule directory in Finder.
    ///
    /// The path is not taken from the payload: a paired phone can already ask
    /// this engine to seal and read files, so the one thing it must not get to
    /// choose is which folder the owner's Finder window opens. `AppPaths.sealed`
    /// is the same directory `arkSeal` writes into, so what the console promises
    /// and what the node reveals cannot drift apart.
    func arkReveal(commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let directory = prepared(AppPaths.sealed)
        let count = readVaultLedger(limit: 5_000).count
        #if canImport(AppKit)
        let shown = await MainActor.run {
            // The call has no failure path to report: `activateFileViewerSelecting`
            // asks Finder and returns nothing, so the path is always printed as
            // the fallback text if the workspace never comes up.
            NSWorkspace.shared.activateFileViewerSelecting([directory])
            return true
        }
        #else
        let shown = false
        #endif
        let path = AppPaths.anonymise(url: directory)
        return CommandResult(
            commandID: commandID,
            engine: .chronoArk,
            ok: true,
            headline: shown
                ? bi(document, zh: "存档目录已在访达中打开 · \(path)", en: "Archive folder opened in Finder · \(path)")
                : bi(document, zh: "存档目录 · \(path)", en: "Archive folder · \(path)"),
            body: bi(
                document,
                zh: "\(count) 个时间舱记录。胶囊文件名为 `ark-<id>.ppxark`，每个的种子只存在同名 `.ppxmeta` 边车文件里：移动这个文件夹，等于移动整个金库。",
                en: "\(count) envelope record(s) in the ledger. Capsules are `ark-<id>.ppxark`, and each seed lives only in its matching `.ppxmeta` sidecar: moving this folder moves the vault."
            ),
            metrics: [
                "directory": .string(path),
                "envelopes": .int(count),
                "revealed": .bool(shown),
                "modelInvolved": .bool(false),
                "networkUsed": .bool(false)
            ]
        )
    }

    /// The vault table, with the remaining lock on every row.
    func arkList(commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let vaults = readVaultLedger(limit: 64)
        let now = Date()
        let rows = vaults.reversed().map { envelope -> String in
            let remaining = max(0, envelope.earliestOpenAt.timeIntervalSince(now))
            let state = envelope.released
                ? "released"
                : (envelope.isUnlockable(at: now)
                    ? "ready (chain still must be ground)"
                    : "locked \(Int(remaining / 3600))h\(Int(remaining.truncatingRemainder(dividingBy: 3600) / 60))m")
            return "· \(envelope.id) \(TextKit.truncate(envelope.label, to: 26)) · \(envelope.rounds) rounds · \(state) · \(envelope.path)"
        }
        return CommandResult(
            commandID: commandID,
            engine: .chronoArk,
            ok: true,
            headline: "时间舱 · \(vaults.count) envelope(s)",
            body: (rows.isEmpty ? "还没有封存内容。Seal something with `seal` first." : rows.joined(separator: "\n"))
                + "\n\n心跳 Heartbeat: last \(document.ark.lastHeartbeatAt?.ppxISO8601 ?? "never"), every \(document.ark.heartbeatIntervalHours) h, release after \(document.ark.missedHeartbeatsBeforeRelease) misses"
                + "\n到期 Release deadline: \(document.ark.releaseDeadline?.ppxISO8601 ?? "not armed")"
                + "\n受益人 Beneficiary: \(document.ark.beneficiaryName.isEmpty ? "(unset)" : document.ark.beneficiaryName) / \(document.ark.beneficiaryQueue.isEmpty ? "(unset)" : document.ark.beneficiaryQueue)",
            metrics: [
                "envelopes": .int(vaults.count),
                "released": .int(vaults.filter(\.released).count),
                "unlockable": .int(vaults.filter { $0.isUnlockable(at: now) }.count),
                "heartbeatArmed": .bool(document.ark.lastHeartbeatAt != nil),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// Re-derives the chain and opens a capsule.
    func arkUnseal(payload: JSONValue, commandID: String?) async -> CommandResult {
        let now = Date()
        let id = ENGPayload.string(payload, "envelope", default: ENGPayload.string(payload, "id", default: ENGPayload.string(payload, "label")))
        var vaults = readVaultLedger(limit: 5_000)
        guard let index = vaults.firstIndex(where: { $0.id == id || $0.label == id }) else {
            return CommandResult(
                commandID: commandID,
                engine: .chronoArk,
                ok: false,
                headline: "找不到信封 · no such envelope.",
                body: id.isEmpty
                    ? "Pass `envelope` (the id or the label). `list` shows what is sealed."
                    : "Nothing sealed as “\(TextKit.truncate(id, to: 40))”.",
                metrics: [
                    "vaults": .int(vaults.count),
                    "errorCategory": .string(ChronoArkError.envelopeNotFound.category.rawValue)
                ]
            )
        }
        let envelope = vaults[index]
        guard envelope.released || envelope.isUnlockable(at: now) else {
            let remaining = envelope.earliestOpenAt.timeIntervalSince(now)
            return CommandResult(
                commandID: commandID,
                engine: .chronoArk,
                ok: false,
                headline: "尚未到期 · still locked.",
                body: "Opens at \(envelope.earliestOpenAt.ppxISO8601), i.e. in \(Int(remaining / 3600)) h \(Int(remaining.truncatingRemainder(dividingBy: 3600) / 60)) m. The node enforces that by policy, and the chain enforces \(envelope.rounds) sequential hashes after the policy lifts. There is no shortcut in this code path — reporting one would make the vault a lie.",
                metrics: [
                    "remainingSeconds": .int(Int(remaining)),
                    "rounds": .int(envelope.rounds),
                    "errorCategory": .string(ChronoArkError.stillLocked.category.rawValue)
                ]
            )
        }
        guard let meta: [String: JSONValue] = ENGFiles.readJSON([String: JSONValue].self, at: Self.vaultMetaURL(envelope.id)),
              let seedText = meta["seed"]?.stringValue,
              let seed = TextKit.base64URLDecode(seedText) else {
            return CommandResult.failure(
                .chronoArk,
                "Envelope metadata for \(envelope.id) is missing, so the chain cannot be re-derived. Check vault/ark-\(envelope.id).json.",
                commandID: commandID,
                category: ChronoArkError.metadataMissing.category
            )
        }
        let capsule = AppPaths.sealed.appendingPathComponent(meta["capsule"]?.stringValue ?? "ark-\(envelope.id).ppxark")
        guard let combined = try? Data(contentsOf: capsule), let box = Self.gcmBox(combined) else {
            return CommandResult.failure(
                .chronoArk,
                "Capsule is unreadable or truncated: \(AppPaths.anonymise(url: capsule))",
                commandID: commandID,
                category: ChronoArkError.capsuleUnreadable.category
            )
        }

        let rate = await hashRate()
        let gateGB = requirementGB(for: .light, plan: await modelPlan())
        guard let slot = await gate.reserve(weight: .light, memoryGB: gateGB) else {
            return await memoryRefusal(.chronoArk, neededGB: gateGB, commandID: commandID)
        }
        defer { Task { await self.gate.release(slot) } }

        let watch = Stopwatch()
        let rounds = max(1, envelope.rounds)
        let envelopeID = envelope.id
        let tail = await ENGHashChain.derive(seed: seed, rounds: rounds) { fraction in
            // The progress closure runs on the derivation task's executor, so it
            // hands the publish back to the actor instead of touching it directly.
            let percent = Int(fraction * 100)
            Task { await self.emit(.engine, "chrono ark unlocking \(envelopeID): \(percent)%", payload: ["envelope": .string(envelopeID), "percent": .int(percent)]) }
        }
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: tail),
            salt: Self.nodeSalt(),
            info: Data("popopx-ark-\(envelope.id)".utf8),
            outputByteCount: 32
        )
        guard let plaintext = try? AES.GCM.open(box, using: key) else {
            return CommandResult(
                commandID: commandID,
                engine: .chronoArk,
                ok: false,
                headline: "密钥不匹配 · GCM authentication failed.",
                body: "The chain finished in \(watch.elapsedMs) ms but the derived key does not open the capsule. Either the envelope metadata was edited, the capsule was tampered with, or the node salt (`pairing/node.key`) changed since sealing — in which case every vault on this machine is unreadable, and that is worth investigating before retrying.",
                metrics: [
                    "deriveMs": .int(watch.elapsedMs),
                    "rounds": .int(rounds),
                    "expectedFingerprint": .string(envelope.derivedKeyFingerprint),
                    "errorCategory": .string(ChronoArkError.gcmAuthFailed.category.rawValue)
                ]
            )
        }
        // The capsule does not remember the original extension (metadata is
        // attacker-writable once it leaves the machine), so the recovered file is
        // written with a neutral suffix and named by envelope.
        let opened = ENGFFmpeg.outputURL(
            "\(TextKit.safeFileName(envelope.label, fallback: "vault"))-\(envelope.id)",
            fileExtension: "recovered.bin",
            in: AppPaths.output
        )
        guard ENGFiles.write(plaintext, to: opened) else {
            return CommandResult.failure(
                .chronoArk,
                "Could not write the recovered file.",
                commandID: commandID,
                category: ChronoArkError.recoveredWriteFailed.category
            )
        }
        vaults[index].released = true
        _ = ENGFiles.writeJSON(Array(vaults.suffix(500)), to: vaultLedgerURL)
        // A recovered envelope no longer needs a succession offer sitting in outbox.
        try? AppPaths.fileManager.removeItem(at: AppPaths.outbox.appendingPathComponent("ark-\(envelope.id).json"))

        let calibratedSeconds = ENGHashChain.representedSeconds(rounds: rounds, rate: rate)
        let digestMatch = Digest.matches(Digest.sha256Hex(plaintext), meta["sourceSHA256"]?.stringValue ?? Digest.sha256Hex(plaintext))
        return CommandResult(
            commandID: commandID,
            engine: .chronoArk,
            ok: true,
            headline: "时间舱已开启 · \(envelope.label) recovered",
            body: """
            信封 Envelope: \(envelope.id) · \(ByteCount(Int64(plaintext.count)).humanized)
            实际耗时 Actual grind: \(watch.elapsedMs) ms for \(rounds) rounds (calibrated floor was \(String(format: "%.1f", calibratedSeconds)) s on this hardware).
            校验 Integrity: \(digestMatch ? "SHA-256 matches the seal-time digest" : "DIFFERS from the seal-time digest — inspect before trusting it")
            输出 Recovered to: \(AppPaths.anonymise(url: opened))
            """,
            artifacts: [AppPaths.anonymise(url: opened)],
            metrics: [
                "envelope": .string(envelope.id),
                "rounds": .int(rounds),
                "grindMs": .int(watch.elapsedMs),
                "bytes": .int(plaintext.count),
                "calibratedSeconds": .int(Int(calibratedSeconds)),
                "digestMatches": .bool(digestMatch),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// Proves the owner is alive and resets the succession countdown.
    func arkHeartbeat(commandID: String?) async -> CommandResult {
        let now = Date()
        var interval = 0
        var misses = 0
        var deadline: Date?
        await settings.mutate { document in
            document.ark.lastHeartbeatAt = now
            document.ark.releasedAt = nil
            interval = document.ark.heartbeatIntervalHours
            misses = document.ark.missedHeartbeatsBeforeRelease
            deadline = document.ark.releaseDeadline
        }
        // The heartbeat log is itself a hash chain, so a forged "I was alive on
        // that date" record cannot be spliced into the past without breaking every
        // digest after it.
        var history = ENGFiles.readJSON([[String: JSONValue]].self, at: Self.heartbeatURL) ?? []
        let previous = history.last?["digest"]?.stringValue ?? "genesis"
        let record: [String: JSONValue] = [
            "at": .string(now.ppxISO8601),
            "previous": .string(previous),
            "intervalHours": .int(interval),
            "digest": .string(Digest.sha256Hex(Data("\(now.ppxISO8601)|\(previous)".utf8)))
        ]
        history.append(record)
        _ = ENGFiles.writeJSON(Array(history.suffix(2_000)), to: Self.heartbeatURL)
        await emit(
            .engine,
            "chrono ark heartbeat accepted; succession timer reset",
            payload: ["beats": .int(history.count), "releaseAt": .string(deadline?.ppxISO8601 ?? "unknown")]
        )
        return CommandResult(
            commandID: commandID,
            engine: .chronoArk,
            ok: true,
            headline: "心跳已记录 · heartbeat logged, release timer reset",
            body: """
            下一次到期 Next release deadline: \(deadline?.ppxISO8601 ?? "unknown")
            节奏 Cadence: every \(interval) h, \(misses) missed beats before anything reaches the beneficiary.
            链 Chain: \(history.count) record(s), head \(String((record["digest"]?.stringValue ?? "").prefix(12)))
            """,
            metrics: [
                "heartbeatAt": .string(now.ppxISO8601),
                "intervalHours": .int(interval),
                "missesAllowed": .int(misses),
                "historyLength": .int(history.count),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// The watchdog half: has the owner gone quiet long enough for succession?
    func arkCheck(commandID: String?) async -> CommandResult {
        let document = await settings.current()
        let now = Date()
        guard let deadline = document.ark.releaseDeadline else {
            return CommandResult(
                commandID: commandID,
                engine: .chronoArk,
                ok: true,
                headline: "无计时器 · no heartbeat on record yet.",
                body: "Succession is anchored to the first heartbeat rather than to the seal date, so nothing can fire until you beat once. Run `heartbeat`.",
                metrics: ["armed": .bool(false)]
            )
        }
        let vaults = readVaultLedger(limit: 5_000)
        let outstanding = vaults.filter { !$0.released }
        guard now >= deadline else {
            let remaining = deadline.timeIntervalSince(now)
            return CommandResult(
                commandID: commandID,
                engine: .chronoArk,
                ok: true,
                headline: "监护中 · succession armed, \(Int(remaining / 3600)) h left",
                body: "Last heartbeat \(document.ark.lastHeartbeatAt?.ppxISO8601 ?? "never"); release would fire at \(deadline.ppxISO8601). \(outstanding.count) envelope(s) still sealed.",
                metrics: [
                    "armed": .bool(true),
                    "remainingHours": .int(Int(remaining / 3600)),
                    "sealedEnvelopes": .int(outstanding.count),
                    "modelInvolved": .bool(false)
                ]
            )
        }
        guard !outstanding.isEmpty else {
            return CommandResult(
                commandID: commandID,
                engine: .chronoArk,
                ok: true,
                headline: "已到期但无待交付内容 · nothing outstanding.",
                body: "Every envelope is already released.",
                metrics: ["armed": .bool(false), "released": .int(vaults.count)]
            )
        }
        var published: [String] = []
        for envelope in outstanding {
            guard var offer: [String: JSONValue] = ENGFiles.readJSON([String: JSONValue].self, at: Self.vaultMetaURL(envelope.id)) else { continue }
            offer["offerKind"] = .string("popopx.ark.succession")
            offer["offeredAt"] = .string(now.ppxISO8601)
            offer["beneficiary"] = .string(document.ark.beneficiaryName)
            offer["beneficiaryQueue"] = .string(document.ark.beneficiaryQueue)
            offer["note"] = .string("Deliver over the paired E2EE channel only. The seed alone still requires `rounds` sequential hashes before AES-GCM opens the capsule.")
            if ENGFiles.writeJSON(offer, to: AppPaths.outbox.appendingPathComponent("ark-\(envelope.id).json")) {
                published.append(envelope.id)
            }
        }
        let releasedAt = now
        await settings.mutate { document in
            document.ark.releasedAt = releasedAt
        }
        await emit(
            .sentinel,
            "chrono ark: heartbeat lapse — succession offer written for \(published.count) envelope(s)",
            level: .warning,
            payload: ["envelopes": .int(published.count), "at": .string(now.ppxISO8601)]
        )
        return CommandResult(
            commandID: commandID,
            engine: .chronoArk,
            ok: !published.isEmpty,
            headline: "继承已触发 · succession fired for \(published.count) envelope(s)",
            body: "Missed \(document.ark.missedHeartbeatsBeforeRelease) beat(s) of \(document.ark.heartbeatIntervalHours) h each; the deadline was \(deadline.ppxISO8601).\nOffers written to outbox/ for \(document.ark.beneficiaryQueue.isEmpty ? "the configured beneficiary queue" : document.ark.beneficiaryQueue): \(published.joined(separator: ", "))\n\nWhat lapsed is custody of the seed, not the cipher: the capsules stay AES-256-GCM and a beneficiary still has to grind the chain.",
            artifacts: published.map { AppPaths.anonymise(url: AppPaths.outbox.appendingPathComponent("ark-\($0).json")) },
            metrics: [
                "releasedEnvelopes": .int(published.count),
                "sealedTotal": .int(vaults.count),
                "deadlinePassedHours": .int(Int(now.timeIntervalSince(deadline) / 3600)),
                "modelInvolved": .bool(false)
            ]
        )
    }

    static var heartbeatURL: URL { AppPaths.vault.appendingPathComponent("heartbeats.json") }

    static func vaultMetaURL(_ id: String) -> URL {
        AppPaths.vault.appendingPathComponent("ark-\(TextKit.safeFileName(id, fallback: "envelope")).json")
    }

}
