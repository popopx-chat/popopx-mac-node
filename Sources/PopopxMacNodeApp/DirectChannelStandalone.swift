//
//  DirectChannelStandalone.swift
//  PopopxMacNodeApp — isolated direct video channel host for LAN/device
//  integration runs. It deliberately never builds the Keychain-backed signalling
//  stack or touches the owner's Application Support root: every file lives
//  under `--root` (or POPOPX_MACNODE_ROOT), so a test run can publish, approve
//  a watermark, mint an invite + QR and keep serving the signed HLS endpoints
//  on the LAN port without a GUI.
//

import Foundation
import Darwin
import PopopxMacNode

enum DirectChannelStandaloneError: Error, CustomStringConvertible {
    case invalidArgument(String)
    case missingValue(String)
    case failed(String)

    var description: String {
        switch self {
        case let .invalidArgument(detail): return "invalid argument: \(detail)"
        case let .missingValue(flag): return "missing value for \(flag)"
        case let .failed(detail): return "standalone failed: \(detail)"
        }
    }
}

struct DirectChannelStandaloneOptions {
    var host = "0.0.0.0"
    var port: UInt16 = 18_920
    var mode: VideoChannelDeliveryMode?
    var gatewayOrigin: String?
    var channelName: String?
    var displayName: String?

    var publishSource: String?
    var publishVideo: String?
    var publishTitle: String?
    var publishDescription: String?
    var publishChannel: String?

    var watermarkSource: String?
    var watermarkVideo: String?
    var watermarkTitle: String?
    var watermarkDescription: String?
    var watermarkChannel: String?
    var watermarkQueueID: Int?
    var watermarkQueueName: String?
    var watermarkApprove = false
    var watermarkPublish = false

    var makeInvite = false
    var singleUse = false
    var inviteTTL: Int?
    var inviteLabel = ""
    var qrOut: String?
    var linkOut: String?
    var qrSize = 720
    var listVideos = false
    var listInvites = false
    var once = false

    static func parse(_ arguments: [String]) throws -> DirectChannelStandaloneOptions {
        var options = DirectChannelStandaloneOptions()
        var index = 0
        if let first = arguments.first, !first.hasPrefix("--") {
            index = 1
        }

        func value(_ flag: String) throws -> String {
            guard index + 1 < arguments.count else { throw DirectChannelStandaloneError.missingValue(flag) }
            index += 1
            return arguments[index]
        }

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--direct-channel-standalone":
                break
            case "--root":
                _ = try value(argument)
            case "--host":
                options.host = try value(argument)
            case "--port":
                let raw = try value(argument)
                guard let port = UInt16(raw) else {
                    throw DirectChannelStandaloneError.invalidArgument("--port must be 1...65535")
                }
                options.port = port
            case "--mode":
                let raw = try value(argument)
                guard let mode = VideoChannelDeliveryMode(rawValue: raw) else {
                    throw DirectChannelStandaloneError.invalidArgument("--mode must be directOnly, suiteBridgeOnly or dualHybrid")
                }
                options.mode = mode
            case "--gateway-origin":
                options.gatewayOrigin = try value(argument)
            case "--channel-name":
                options.channelName = try value(argument)
            case "--display-name":
                options.displayName = try value(argument)
            case "--publish-source":
                options.publishSource = try value(argument)
            case "--publish-video":
                options.publishVideo = try value(argument)
            case "--publish-title":
                options.publishTitle = try value(argument)
            case "--publish-description":
                options.publishDescription = try value(argument)
            case "--publish-channel":
                options.publishChannel = try value(argument)
            case "--watermark-source":
                options.watermarkSource = try value(argument)
            case "--watermark-video":
                options.watermarkVideo = try value(argument)
            case "--watermark-title":
                options.watermarkTitle = try value(argument)
            case "--watermark-description":
                options.watermarkDescription = try value(argument)
            case "--watermark-channel":
                options.watermarkChannel = try value(argument)
            case "--watermark-queue-id":
                let raw = try value(argument)
                guard let id = Int(raw), id >= 0 else {
                    throw DirectChannelStandaloneError.invalidArgument("--watermark-queue-id must be a non-negative integer")
                }
                options.watermarkQueueID = id
            case "--watermark-queue-name":
                options.watermarkQueueName = try value(argument)
            case "--watermark-approve":
                options.watermarkApprove = true
            case "--watermark-publish":
                options.watermarkPublish = true
            case "--invite":
                options.makeInvite = true
            case "--single-use":
                options.singleUse = true
            case "--invite-ttl":
                let raw = try value(argument)
                guard let ttl = Int(raw), ttl > 0 else {
                    throw DirectChannelStandaloneError.invalidArgument("--invite-ttl must be a positive integer")
                }
                options.inviteTTL = ttl
            case "--invite-label":
                options.inviteLabel = try value(argument)
            case "--qr-out":
                options.qrOut = try value(argument)
            case "--link-out":
                options.linkOut = try value(argument)
            case "--qr-size":
                let raw = try value(argument)
                guard let size = Int(raw), size >= 128, size <= 2048 else {
                    throw DirectChannelStandaloneError.invalidArgument("--qr-size must be 128...2048")
                }
                options.qrSize = size
            case "--list-videos":
                options.listVideos = true
            case "--list-invites":
                options.listInvites = true
            case "--once":
                options.once = true
            default:
                throw DirectChannelStandaloneError.invalidArgument("unknown flag \(argument)")
            }
            index += 1
        }
        return options
    }
}

enum DirectChannelStandalone {
    static func run(arguments: [String]) async -> Int32 {
        func emit(_ line: String) {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
        do {
            let options = try DirectChannelStandaloneOptions.parse(arguments)
            let hub = ConsoleEventHub.shared
            try AppPaths.ensureLayout()
            let settings = SettingsStore(fileURL: AppPaths.settingsFile)
            var document = await settings.current()
            if let mode = options.mode {
                if document.resolvedVideoChannelDeliveryMode != mode {
                    document = document.withVideoChannelDeliveryMode(mode)
                    document = await settings.apply(document)
                }
            }
            let mode = options.mode ?? document.resolvedVideoChannelDeliveryMode
            let directEnabled = document.isDirectChannelEnabled
            let gateway = DirectChannelWire.normalizeOrigin(options.gatewayOrigin)
                ?? DirectChannelNetwork.gatewayOrigin(port: options.port)
            let config = RuntimeConfig(
                mode: mode,
                directChannelEnabled: directEnabled,
                bindHost: options.host,
                bindPort: options.port,
                gatewayOrigin: gateway,
                serviceId: nil,
                channelName: options.channelName ?? options.displayName ?? document.nodeName,
                suiteBridgeOrigin: nil
            )
            let engines = TenBusinessEngines(
                settings: settings,
                hub: hub,
                ledgerDirectory: AppPaths.ledger
            )
            let direct = DirectVideoChannelService(
                root: AppPaths.directChannel,
                ledgerURL: AppPaths.directChannelLedgerFile,
                keyDirectory: AppPaths.directChannelKeyDirectory,
                mediaDirectory: AppPaths.directChannelMediaDirectory,
                stagingDirectory: AppPaths.directChannelStagingDirectory,
                serviceId: config.serviceId,
                displayName: config.channelName,
                enabled: config.directActive
            )
            let runtime = ChannelDeliveryRuntime(config: config, directChannel: direct)
            _ = await runtime.apply(config)
            let signer = OneShotApprovalSigner.loadOrCreate(at: AppPaths.oneShotApprovalKeyFile)
            let gate = OneShotApprovalGate(signer: signer)
            let channels = ChannelService(
                root: AppPaths.channels,
                sink: nil,
                nodeID: "direct-standalone",
                verifyWorkspace: AppPaths.sandboxes,
                secrets: nil,
                transport: nil,
                relayCache: nil,
                directChannel: direct
            )
            let defaultChannelTitle = options.channelName ?? options.displayName ?? document.nodeName
            func ensureChannelExists(_ channelID: String) async throws {
                let existing = await channels.snapshot().channels.contains(where: { $0.id == channelID })
                if existing { return }
                var request = ChannelControlRequest(verb: "create_channel")
                request.channel = channelID
                request.title = defaultChannelTitle
                request.access = "free"
                _ = try await channels.control(request)
            }
            let workflow = DirectChannelWatermarkWorkflow(
                gate: gate,
                direct: direct,
                outputDirectory: AppPaths.output,
                embed: { payload in
                    await engines.invoke(.zeroTrustWarroom, action: "embed", payload: payload)
                },
                publish: { sourceURL, channelID, title, description, requestedVideo, watermark in
                    try await channels.publishExternalSource(
                        sourceURL: sourceURL,
                        channelID: channelID,
                        requestedVideo: requestedVideo,
                        title: title,
                        description: description,
                        deleteSource: false,
                        watermark: watermark
                    )
                }
            )

            let initialStatus = await direct.status()
            print("SERVICE_ID=\(initialStatus.serviceId ?? "")")
            print("FINGERPRINT=\(initialStatus.fingerprint ?? "")")
            print("MODE=\(config.mode.rawValue)")

            if let source = options.publishSource {
                let sourceURL = URL(fileURLWithPath: (source as NSString).expandingTildeInPath).standardizedFileURL
                try await ensureChannelExists(options.publishChannel ?? "direct")
                let report = try await channels.publishExternalSource(
                    sourceURL: sourceURL,
                    channelID: options.publishChannel ?? "direct",
                    requestedVideo: options.publishVideo,
                    title: options.publishTitle,
                    description: options.publishDescription ?? "",
                    deleteSource: false,
                    watermark: nil
                )
                print("PUBLISH_OK=\(report.ok)")
                print("PUBLISH_VIDEO=\(report.video ?? "")")
                print("PUBLISH_DETAIL=\(report.detail)")
            }

            if let watermarkSource = options.watermarkSource {
                try await ensureChannelExists(options.watermarkChannel ?? "direct")
                let request = try await workflow.requestEmbed(
                    inputPath: watermarkSource,
                    queueID: options.watermarkQueueID ?? 1,
                    queueName: options.watermarkQueueName,
                    channelID: options.watermarkChannel ?? "direct",
                    title: options.watermarkTitle ?? "Watermarked video",
                    description: options.watermarkDescription ?? "",
                    requestedVideoID: options.watermarkVideo
                )
                print("WATERMARK_APPROVAL_ID=\(request.approvalId ?? "")")
                print("WATERMARK_APPROVAL_STATUS=\(request.approvalStatus ?? "")")
                if options.watermarkApprove || options.watermarkPublish {
                    let approved = try await workflow.approve(approvalId: request.approvalId ?? "")
                    print("WATERMARK_APPROVED_STATUS=\(approved.approvalStatus ?? "")")
                }
                if options.watermarkPublish {
                    let published = try await workflow.publishApproved(approvalId: request.approvalId ?? "")
                    print("WATERMARK_PUBLISH_OK=\(published.ok)")
                    print("WATERMARK_VIDEO=\(published.videoId ?? "")")
                    print("WATERMARK_DETAIL=\(published.detail)")
                    if let watermark = published.watermark {
                        print("WATERMARK_QUEUE_ID=\(watermark.queueId)")
                        print("WATERMARK_APPROVAL_ID=\(watermark.approvalId ?? "")")
                    }
                }
            }

            if options.makeInvite {
                let invite = try await direct.createInvite(
                    singleUse: options.singleUse,
                    ttlSeconds: options.inviteTTL,
                    label: options.inviteLabel,
                    gatewayOrigin: gateway
                )
                print("INVITE_ID=\(invite.inviteId ?? "")")
                if let link = invite.link {
                    print("CONNECT_URI=\(link)")
                    if let linkOut = options.linkOut {
                        let url = URL(fileURLWithPath: linkOut)
                        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try Data((link + "\n").utf8).write(to: url, options: .atomic)
                        print("CONNECT_URI_FILE=\(url.path)")
                    }
                    if let qrOut = options.qrOut {
                        guard let asset = DirectVideoChannelService.renderQR(link: link, pixelSize: options.qrSize) else {
                            throw DirectChannelStandaloneError.failed("QR rendering failed")
                        }
                        let url = URL(fileURLWithPath: qrOut)
                        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try asset.png.write(to: url, options: .atomic)
                        print("QR_PNG=\(url.path)")
                    }
                }
            }

            if options.listVideos {
                let listing = try await direct.listVideos()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                if let data = try? encoder.encode(listing.videos ?? []),
                   let text = String(data: data, encoding: .utf8) {
                    print("VIDEOS=\(text)")
                }
            }
            if options.listInvites {
                let listing = try await direct.listInvites()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                if let data = try? encoder.encode(listing.invites ?? []),
                   let text = String(data: data, encoding: .utf8) {
                    print("INVITES=\(text)")
                }
            }

            let server = DirectVideoChannelServer(service: direct, host: options.host, port: options.port)
            guard config.directActive else {
                print("DIRECT_CHANNEL_DISABLED=1")
                fflush(stdout)
                return 0
            }
            let bound = try server.start()
            print("LISTENING=\(options.host):\(bound)")
            print("GATEWAY_ORIGIN=\(gateway)")
            fflush(stdout)
            if options.once {
                server.stop()
                return 0
            }
            await waitForSignal(server: server)
            return 0
        } catch {
            emit("direct-channel standalone error: \(error)")
            fflush(stdout)
            fflush(stderr)
            return 1
        }
    }

    private final class SignalLatch: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if fired { return false }
            fired = true
            return true
        }
    }

    private final class SignalResources: @unchecked Sendable {
        private let lock = NSLock()
        private var sources: [DispatchSourceSignal] = []

        func append(_ source: DispatchSourceSignal) {
            lock.lock()
            sources.append(source)
            lock.unlock()
        }

        func cancelAll() {
            lock.lock()
            let current = sources
            sources = []
            lock.unlock()
            for source in current { source.cancel() }
        }
    }

    private static func waitForSignal(server: DirectVideoChannelServer) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let latch = SignalLatch()
            let resources = SignalResources()
            let queue = DispatchQueue(label: "popopx.direct-channel.standalone.signals")
            for sig in [SIGINT, SIGTERM] {
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
                source.setEventHandler {
                    guard latch.claim() else { return }
                    server.stop()
                    continuation.resume()
                    resources.cancelAll()
                }
                resources.append(source)
                source.resume()
            }
        }
    }
}
