//
//  TipEngineClient.swift
//  PopopxMacNode — loopback HTTP client for the node-hosted tip gateway.
//
//  Every request goes to http://127.0.0.1:<port>/... with the credential in an
//  Authorization header. Upstream error bodies are never surfaced: they can
//  contain internal stack traces, so callers only ever see a typed class.
//

import Foundation

public enum TipEngineInvoiceStatus: String, Codable, Sendable {
    case unpaid = "UNPAID"
    case partial = "PARTIAL"
    case paid = "PAID"
    case expired = "EXPIRED"
    case unknown = "UNKNOWN"

    public init(raw: String) {
        self = TipEngineInvoiceStatus(rawValue: raw.uppercased()) ?? .unknown
    }
}

public struct TipEngineCoinStatus: Codable, Sendable, Equatable {
    public var coin: String
    public var state: String
    public var blockHeight: Int?

    public init(coin: String, state: String, blockHeight: Int? = nil) {
        self.coin = coin
        self.state = state
        self.blockHeight = blockHeight
    }

    public var readiness: TipCoinReadiness {
        switch state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ready", "synced", "online", "node_ready", "ok":
            return .ready
        case "syncing", "sync", "block_sync", "catching_up", "syncing_blocks":
            return .syncing
        default:
            return .offline
        }
    }
}

public struct TipEngineInvoice: Codable, Sendable, Equatable {
    public var engineInvoiceID: String
    public var coin: TipCoin
    public var address: String
    public var amountDue: String

    public init(engineInvoiceID: String, coin: TipCoin, address: String, amountDue: String) {
        self.engineInvoiceID = engineInvoiceID
        self.coin = coin
        self.address = address
        self.amountDue = amountDue
    }
}

public struct TipEngineInvoiceState: Codable, Sendable, Equatable {
    public var status: TipEngineInvoiceStatus
    public var amountPaid: String

    public init(status: TipEngineInvoiceStatus, amountPaid: String) {
        self.status = status
        self.amountPaid = amountPaid
    }
}

public struct TipEngineHealth: Codable, Sendable, Equatable {
    public var healthy: Bool
    public var version: String

    public init(healthy: Bool, version: String = "") {
        self.healthy = healthy
        self.version = version
    }
}

public struct TipEngineWalletSync: Codable, Sendable, Equatable {
    public var coin: TipCoin
    public var autoCollect: Bool

    public init(coin: TipCoin, autoCollect: Bool) {
        self.coin = coin
        self.autoCollect = autoCollect
    }
}

public struct TipEngineClient: Sendable {
    public typealias PortProvider = @Sendable () async -> UInt16?
    public typealias TokenProvider = @Sendable () async -> String?

    private let portProvider: PortProvider
    private let tokenProvider: TokenProvider
    private let transport: any ExternalIMTransport
    private let timeout: TimeInterval

    public init(portProvider: @escaping PortProvider,
                tokenProvider: @escaping TokenProvider,
                transport: any ExternalIMTransport,
                timeout: TimeInterval = 8) {
        self.portProvider = portProvider
        self.tokenProvider = tokenProvider
        self.transport = transport
        self.timeout = timeout
    }

    public init(port: UInt16, token: String?, transport: any ExternalIMTransport, timeout: TimeInterval = 8) {
        self.init(portProvider: { port }, tokenProvider: { token }, transport: transport, timeout: timeout)
    }

    // MARK: Transport

    private func request(method: String, path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        guard let port = await portProvider() else {
            throw TipGatewayFailure.unavailable("收款服务暂时不可用，请稍后重试 / the payment service is temporarily unavailable. Please try again shortly.")
        }
        guard let token = await tokenProvider(), TipCredentialGenerator.isValid(token) else {
            throw TipGatewayFailure.unavailable("收款服务暂时不可用，请稍后重试 / the payment service is temporarily unavailable. Please try again shortly.")
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw TipGatewayFailure.failed("收款服务暂时不可用，请稍后重试 / the payment service is temporarily unavailable. Please try again shortly.")
        }
        var payload: Data?
        if let body {
            guard let encoded = try? JSONSerialization.data(withJSONObject: body, options: []) else {
                throw TipGatewayFailure.invalid("提交的内容暂时无法处理，请检查后重试 / the request could not be processed. Please check and try again.")
            }
            payload = encoded
        }
        let request = ExternalIMHTTPRequest(
            method: method,
            url: url,
            headers: [
                "Authorization": "Bearer \(token)",
                "Accept": "application/json",
                "Content-Type": "application/json"
            ],
            body: payload,
            timeout: timeout
        )
        let response: ExternalIMHTTPResponse
        do {
            response = try await transport.perform(request)
        } catch {
            throw TipGatewayFailure.unavailable("网络正在恢复，系统将自动重试 / the network is recovering and will retry automatically")
        }
        guard (200..<300).contains(response.status) else {
            throw Self.failure(forStatus: response.status)
        }
        guard let object = response.jsonObject() else {
            throw TipGatewayFailure.failed("收款服务响应暂时无法读取，请稍后重试 / the payment service response could not be read. Please try again shortly.")
        }
        return object
    }

    static func failure(forStatus status: Int) -> TipGatewayFailure {
        switch status {
        case 400, 422:
            return .invalid("请检查填写的内容后重试 / please check the details and try again")
        case 401, 403:
            return .refused("收款服务暂时无法确认，请稍后重试 / the payment service could not confirm this right now. Please try again shortly.")
        case 404:
            return .notFound("请求的内容暂时无法找到，请稍后重试 / the requested details could not be found. Please try again shortly.")
        case 409:
            return .conflict("当前收款状态已变化，请刷新后重试 / the payment status has changed. Please refresh and try again.")
        case 503:
            return .unavailable("收款服务暂时不可用，请稍后重试 / the payment service is temporarily unavailable. Please try again shortly.")
        default:
            return .failed("收款操作暂时未能完成，请稍后重试 / the payment operation could not be completed. Please try again shortly.")
        }
    }

    private static func safeInvoiceID(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 128 else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        guard text.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return text
    }

    // MARK: Endpoints

    public func health() async throws -> TipEngineHealth {
        let object = try await request(method: "GET", path: "/api/health")
        let healthy = (object["ok"] as? Bool) ?? true
        let version = TipSanitize.version(object["version"] as? String ?? "")
        return TipEngineHealth(healthy: healthy, version: version)
    }

    public func coinStatuses() async throws -> [TipEngineCoinStatus] {
        let object = try await request(method: "GET", path: "/api/coins/status")
        guard let rows = object["coins"] as? [[String: Any]] else {
            throw TipGatewayFailure.failed("收款服务响应暂时无法读取，请稍后重试 / the payment service response could not be read. Please try again shortly.")
        }
        var result: [TipEngineCoinStatus] = []
        for row in rows {
            guard let coin = row["coin"] as? String, let state = row["state"] as? String else { continue }
            let height = (row["blockHeight"] as? NSNumber)?.intValue
            result.append(TipEngineCoinStatus(coin: coin, state: state, blockHeight: height))
        }
        return result
    }

    public func createInvoice(orderID: String, coin: TipCoin, amount: String, expiresAt: Date) async throws -> TipEngineInvoice {
        let body: [String: Any] = [
            "orderId": orderID,
            "coin": coin.rawValue,
            "amount": amount,
            "expiresAt": TipJSON.dateString(expiresAt)
        ]
        let object = try await request(method: "POST", path: "/api/invoices", body: body)
        guard let id = object["id"] as? String, let safeID = Self.safeInvoiceID(id) else {
            throw TipGatewayFailure.failed("收款服务响应暂时无法读取，请稍后重试 / the payment service response could not be read. Please try again shortly.")
        }
        if let echoed = object["coin"] as? String, TipCoin.parse(echoed) != coin {
            throw TipGatewayFailure.failed("收款服务响应暂时无法确认，请稍后重试 / the payment service response could not be confirmed. Please try again shortly.")
        }
        guard let address = object["address"] as? String, coin.validateAddress(address) else {
            throw TipGatewayFailure.failed("收款信息暂时无法确认，请稍后重试 / the payment details could not be confirmed. Please try again shortly.")
        }
        let amountText = (object["amount"] as? String) ?? amount
        guard let due = TipAmount(amountText, maxFractionDigits: coin.decimals), due.isPositive else {
            throw TipGatewayFailure.failed("收款金额暂时无法确认，请稍后重试 / the payment amount could not be confirmed. Please try again shortly.")
        }
        return TipEngineInvoice(engineInvoiceID: safeID, coin: coin, address: address, amountDue: due.description)
    }

    public func invoiceStatus(engineInvoiceID: String, coin: TipCoin) async throws -> TipEngineInvoiceState {
        guard let safeID = Self.safeInvoiceID(engineInvoiceID) else {
            throw TipGatewayFailure.invalid("收款信息暂时无法处理，请稍后重试 / the payment details could not be processed. Please try again shortly.")
        }
        let object = try await request(method: "GET", path: "/api/invoices/\(safeID)")
        let statusText = (object["status"] as? String) ?? ""
        let paidText: String
        if let text = object["amountPaid"] as? String {
            paidText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let number = object["amountPaid"] as? NSNumber {
            paidText = number.stringValue
        } else {
            paidText = ""
        }
        _ = coin
        return TipEngineInvoiceState(status: TipEngineInvoiceStatus(raw: statusText), amountPaid: paidText)
    }

    public func syncWallet(coin: TipCoin, address: String, limit: String) async throws -> TipEngineWalletSync {
        let body: [String: Any] = [
            "coin": coin.rawValue,
            "address": address,
            "limit": limit,
            "autoCollect": true
        ]
        let object = try await request(method: "POST", path: "/api/wallets/sync", body: body)
        if let ok = object["ok"] as? Bool, !ok {
            throw TipGatewayFailure.failed("收款设置暂时未能保存，请稍后重试 / the payment settings could not be saved. Please try again.")
        }
        if let forced = object["autoCollect"] as? Bool, !forced {
            throw TipGatewayFailure.failed("自动转入暂时未能开启，请稍后重试 / auto-transfer could not be enabled. Please try again.")
        }
        return TipEngineWalletSync(coin: coin, autoCollect: true)
    }

    public func collect(coin: TipCoin) async throws {
        let object = try await request(method: "POST", path: "/api/wallets/collect", body: ["coin": coin.rawValue])
        if let ok = object["ok"] as? Bool, !ok {
            throw TipGatewayFailure.failed("提现暂时未能完成，请稍后重试 / the withdrawal could not be completed. Please try again.")
        }
    }
}
