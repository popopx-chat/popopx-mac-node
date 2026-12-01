//
//  DeviceCapabilityRegistry.swift
//  PopopxMacNode — one actor that answers "what is mounted, and may it be used
//  right now?" for every bridge at once.
//
//  Permissions are the owner's: defaults come from `DeviceCapabilities`, explicit
//  decisions are persisted per `device|capability` as an override document with
//  0600 permissions. Nothing here captures anything — the registry only refuses or
//  authorizes. A `sensor.capture` use under the default `ask` policy mints a
//  `OneShotApprovalGate` card; the same approval cannot be redeemed twice, and
//  revoking the capability denies every approval still waiting for that pair.
//

import Foundation

public actor DeviceCapabilityRegistry {
    public static let schemaIdentifier = "popopx.node.device_registry.v1"

    private struct OverrideDocument: Codable {
        var schema: String
        var permissions: [String: String]
    }

    private let gate: OneShotApprovalGate
    private let overridesURL: URL?
    private let clock: AssistantClock
    private var overrides: [String: DeviceCapabilityPermission] = [:]
    private var descriptors: [String: DeviceCapabilityDescriptor] = [:]
    private var order: [String] = []
    /// Approval id → the device|capability pair it was minted for, so revocation
    /// cancels exactly that pair and not another bridge sharing the capability id.
    private var captureApprovals: [String: String] = [:]
    /// The content fingerprint of the last summary frame handed out, and when that
    /// content last changed. `generatedAt` is pinned to the change rather than to
    /// the read, so a directory that did not change stamps the same frame again
    /// and a 20-second poll cannot manufacture a new card.
    private var lastSummaryFingerprint: String?
    private var lastSummaryChangedAt: Date?

    public init(
        gate: OneShotApprovalGate,
        overridesURL: URL? = nil,
        clock: AssistantClock = SystemAssistantClock(),
        loadFromDisk: Bool = true
    ) {
        self.gate = gate
        self.overridesURL = overridesURL
        self.clock = clock
        if loadFromDisk, let url = overridesURL, let data = try? Data(contentsOf: url) {
            if let document = try? JSONDecoder().decode(OverrideDocument.self, from: data) {
                for (key, raw) in document.permissions {
                    if let permission = DeviceCapabilityPermission(rawValue: raw) {
                        overrides[key] = permission
                    }
                }
            }
        }
    }

    public static func overrideKey(deviceID: String, capability: String) -> String {
        "\(deviceID)|\(capability)"
    }

    // MARK: - Registration

    /// Replaces the full device set in one call. An id that disappears from
    /// `incoming` disappears from the registry, and its overrides are kept so a
    /// bridge that comes back keeps the owner's decision.
    @discardableResult
    public func apply(_ incoming: [DeviceCapabilityDescriptor]) async -> DeviceRegistrySnapshot {
        var next: [DeviceCapabilityDescriptor] = []
        var seen = Set<String>()
        for raw in incoming {
            let deviceID = raw.deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !deviceID.isEmpty, seen.insert(deviceID).inserted else { continue }
            let entries = raw.capabilities.reduce(into: [DeviceCapabilityEntry]()) { rows, entry in
                guard !rows.contains(where: { $0.id == entry.id }) else { return }
                var normalized = entry
                normalized.permissions = DeviceCapabilities.defaultPermission(for: entry.id)
                normalized.sensitive = DeviceCapabilities.isSensitive(entry.id)
                rows.append(normalized)
            }
            next.append(DeviceCapabilityDescriptor(
                deviceID: deviceID,
                deviceType: raw.deviceType,
                label: raw.label,
                connection: raw.connection,
                capabilities: entries
            ))
        }
        descriptors = Dictionary(uniqueKeysWithValues: next.map { ($0.deviceID, $0) })
        order = next.map { $0.deviceID }
        return await snapshot()
    }

    public func descriptor(_ deviceID: String) -> DeviceCapabilityDescriptor? {
        descriptors[deviceID].map(effective)
    }

    public func permission(deviceID: String, capability: String) -> DeviceCapabilityPermission? {
        guard let descriptor = descriptors[deviceID], descriptor.capability(capability) != nil else {
            return nil
        }
        return overrides[Self.overrideKey(deviceID: deviceID, capability: capability)]
            ?? DeviceCapabilities.defaultPermission(for: capability)
    }

    // MARK: - Owner decisions

    @discardableResult
    public func setPermission(
        deviceID: String,
        capability: String,
        permission: DeviceCapabilityPermission
    ) async -> DeviceRegistrySnapshot {
        guard let descriptor = descriptors[deviceID], descriptor.capability(capability) != nil else {
            return await snapshot()
        }
        overrides[Self.overrideKey(deviceID: deviceID, capability: capability)] = permission
        if permission == .deny {
            await cancelApprovals(deviceID: deviceID, capability: capability)
        }
        persistOverrides()
        return await snapshot()
    }

    /// Revocation is a specific `deny` override plus the cancellation of anything
    /// already waiting for that pair — a card approved after the phone pressed
    /// 「撤销」 must not still be redeemable.
    @discardableResult
    public func revoke(deviceID: String, capability: String) async -> DeviceRegistrySnapshot {
        await setPermission(deviceID: deviceID, capability: capability, permission: .deny)
    }

    public func decideApproval(id: String, verb: String, receipt: String) async throws -> DeviceRegistrySnapshot {
        try await gate.decide(id: id, verb: verb, receipt: receipt)
        return await snapshot()
    }

    // MARK: - Capture flow

    public static func captureDigest(deviceID: String, capability: String, target: String) -> String {
        Digest.sha256Hex("capture.v1|\(deviceID)|\(capability)|\(target)")
    }

    /// The only entry point a bridge needs before capturing. Under `deny` it
    /// returns `.denied` without minting anything; under `ask` it mints one card
    /// and returns the ticket; under an explicit `allow` override it returns a
    /// standing authorization.
    public func requestCapture(
        deviceID: String,
        capability: String,
        target: String,
        reason: String = ""
    ) async -> SensorCaptureRequest {
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let descriptor = descriptors[deviceID],
              let entry = descriptor.capability(capability),
              !cleanTarget.isEmpty
        else {
            return .denied(OneShotApprovalError.invalidRequest("device_capability_target").description)
        }
        let permission = overrides[Self.overrideKey(deviceID: deviceID, capability: capability)]
            ?? entry.permissions
        switch permission {
        case .deny:
            return .denied(OneShotApprovalError.denied.description)
        case .allow:
            return .allowed(SensorCaptureAuthorization(
                deviceID: deviceID,
                capability: capability,
                target: cleanTarget,
                authorizedAt: clock.now,
                singleUse: false,
                approvalID: ""
            ))
        case .ask:
            let digest = Self.captureDigest(deviceID: deviceID, capability: capability, target: cleanTarget)
            let title = "\(descriptor.label) · \(entry.title)"
            let detail = reason.isEmpty
                ? "单次采集授权，批准后仅可使用一次 / one-shot capture approval, redeemable once"
                : reason
            do {
                let ticket = try await gate.request(
                    kind: capability,
                    target: cleanTarget,
                    digest: digest,
                    title: title,
                    detail: detail
                )
                captureApprovals[ticket.id] = Self.overrideKey(deviceID: deviceID, capability: capability)
                return .pending(ticket)
            } catch {
                let description = (error as? OneShotApprovalError)?.description ?? String(describing: error)
                return .denied(description)
            }
        }
    }

    /// Redeems an approved capture. The digest is recomputed from the arguments,
    /// so a target edited between card and execution fails as a binding mismatch.
    public func consumeCapture(
        deviceID: String,
        capability: String,
        target: String,
        approvalID: String,
        receipt: String
    ) async throws -> SensorCaptureAuthorization {
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let descriptor = descriptors[deviceID], descriptor.capability(capability) != nil else {
            throw OneShotApprovalError.invalidRequest("device_capability")
        }
        let permission = overrides[Self.overrideKey(deviceID: deviceID, capability: capability)]
            ?? DeviceCapabilities.defaultPermission(for: capability)
        guard permission != .deny else { throw OneShotApprovalError.denied }
        let digest = Self.captureDigest(deviceID: deviceID, capability: capability, target: cleanTarget)
        let authorization = try await gate.authorize(
            id: approvalID,
            receipt: receipt,
            kind: capability,
            target: cleanTarget,
            digest: digest
        )
        captureApprovals.removeValue(forKey: approvalID)
        return SensorCaptureAuthorization(
            deviceID: deviceID,
            capability: capability,
            target: cleanTarget,
            authorizedAt: authorization.authorizedAt,
            singleUse: true,
            approvalID: authorization.id
        )
    }

    // MARK: - Snapshots

    public func snapshot() async -> DeviceRegistrySnapshot {
        DeviceRegistrySnapshot(
            devices: order.compactMap { descriptors[$0] }.map(effective),
            pendingApprovals: await gate.pending(),
            generatedAt: PrivacyStamp.iso(clock.now)
        )
    }

    /// The frame the paired phone may receive: ids, status and policy only.
    ///
    /// The stamp is held, not re-sampled: `generatedAt` names the moment the
    /// directory content last changed, so two polls over an unchanged set produce
    /// the same frame byte for byte.
    public func summaryFrame() -> DeviceRegistrySummaryFrame {
        let summaries = order.compactMap { descriptors[$0] }.map(effective).map { descriptor in
            var permissions: [String: String] = [:]
            for entry in descriptor.capabilities {
                permissions[entry.id] = entry.permissions.rawValue
            }
            return DeviceRegistrySummaryFrame.DeviceSummary(
                deviceID: descriptor.deviceID,
                deviceType: descriptor.deviceType,
                connection: descriptor.connection.status,
                capabilities: descriptor.capabilities.map { $0.id },
                permissions: permissions
            )
        }
        let fingerprint = DeviceRegistrySummaryFrame.contentFingerprint(devices: summaries)
        let now = clock.now
        if fingerprint != lastSummaryFingerprint {
            lastSummaryFingerprint = fingerprint
            lastSummaryChangedAt = now
        }
        return DeviceRegistrySummaryFrame(
            generatedAt: PrivacyStamp.iso(lastSummaryChangedAt ?? now),
            devices: summaries
        )
    }

    // MARK: - Internals

    private func effective(_ descriptor: DeviceCapabilityDescriptor) -> DeviceCapabilityDescriptor {
        var copy = descriptor
        copy.capabilities = descriptor.capabilities.map { entry in
            var row = entry
            row.permissions = overrides[Self.overrideKey(deviceID: descriptor.deviceID, capability: entry.id)]
                ?? entry.permissions
            return row
        }
        return copy
    }

    /// `pending()` lives on the gate actor; `snapshot()` awaits it directly rather
    /// than blocking this actor's thread on a semaphore.
    private func cancelApprovals(deviceID: String, capability: String) async {
        let key = Self.overrideKey(deviceID: deviceID, capability: capability)
        let ids = captureApprovals.filter { $0.value == key }.map { $0.key }
        for id in ids {
            await gate.cancel(id: id)
            captureApprovals.removeValue(forKey: id)
        }
    }

    private func persistOverrides() {
        guard let url = overridesURL else { return }
        var document = OverrideDocument(schema: Self.schemaIdentifier, permissions: [:])
        for (key, permission) in overrides {
            document.permissions[key] = permission.rawValue
        }
        guard let data = try? JSONEncoder().encode(document) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
