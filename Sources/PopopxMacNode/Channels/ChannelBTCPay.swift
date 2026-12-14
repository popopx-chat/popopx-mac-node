//
//  ChannelBTCPay.swift
//  PopopxMacNode — the zero-server BTCPay seam for channel payouts.
//
//  Everything here rides `ExternalIMTransport`: an ephemeral session with no
//  cache, no cookies and no redirects. The API key arrives from provisioning
//  and goes straight to the caller (Keychain); this file never persists it and
//  never puts it in an error message. Private key shapes are refused before any
//  request is built — only watch-only `zpub`/`xpub` material may pass.
//

import Foundation

/// What provisioning answers: a fresh isolated store and its scoped token.
public struct ChannelGreenfieldStore: Sendable, Equatable {
    public var storeID: String
    public var storeName: String
    public var apiKey: String

    public init(storeID: String, storeName: String, apiKey: String) {
        self.storeID = storeID
        self.storeName = storeName
        self.apiKey = apiKey
    }
}

/// One invoice as Greenfield reports it, normalised but not yet judged.
public struct ChannelGreenfieldInvoice: Sendable, Equatable {
    public var id: String
    public var status: String
    public var amountSats: Int
    public var currency: String
    public var createdTime: String
    public var settledTime: String?
    public var checkoutLink: String?
    public var metadata: [String: String]

    public init(id: String, status: String, amountSats: Int, currency: String,
                createdTime: String, settledTime: String? = nil,
                checkoutLink: String? = nil, metadata: [String: String] = [:]) {
        self.id = id
        self.status = status
        self.amountSats = amountSats
        self.currency = currency
        self.createdTime = createdTime
        self.settledTime = settledTime
        self.checkoutLink = checkoutLink
        self.metadata = metadata
    }
}

/// The slice of Greenfield the channel engine needs. Store creation is a
/// POPOPX server extension (`POST {server}/api/v1/stores/provision`) because
/// stock Greenfield has no anonymous store creation; everything else is the
/// documented Greenfield route.
public struct ChannelGreenfieldClient: Sendable {
    public let transport: any ExternalIMTransport

    public init(transport: any ExternalIMTransport) {
        self.transport = transport
    }

    // MARK: Requests

    public func provision(
        server: String, storeName: String, walletScheme: String
    ) async throws -> ChannelGreenfieldStore {
        let body: [String: Any] = ["name": storeName, "derivationScheme": walletScheme]
        let raw = try await send(
            server: server, method: "POST", path: "/api/v1/stores/provision",
            apiKey: nil, body: body, action: "store provisioning")
        let json = try Self.object(raw, action: "store provisioning")
        guard let storeID = json["storeId"] as? String ?? json["id"] as? String,
              let apiKey = json["apiKey"] as? String, !apiKey.isEmpty,
              let name = json["name"] as? String ?? json["storeName"] as? String ?? Optional(storeName) else {
            throw ChannelFailure.unavailable(
                "BTCPay provisioning answered without a store id and an API key")
        }
        return ChannelGreenfieldStore(storeID: storeID, storeName: name, apiKey: apiKey)
    }

    public func replaceWallet(
        server: String, storeID: String, apiKey: String, walletScheme: String
    ) async throws {
        _ = try await send(
            server: server, method: "PUT",
            path: "/api/v1/stores/\(escaped(storeID))/payment-methods/onchain/BTC/wallet",
            apiKey: apiKey, body: ["derivationScheme": walletScheme], action: "wallet replacement")
    }

    /// One call derives and burns one address preview. Three calls in a row
    /// yield the first three addresses the store will hand out.
    public func previewAddress(
        server: String, storeID: String, apiKey: String
    ) async throws -> String {
        let raw = try await send(
            server: server, method: "GET",
            path: "/api/v1/stores/\(escaped(storeID))/payment-methods/onchain/BTC/wallet/preview",
            apiKey: apiKey, body: nil, action: "address preview")
        let json = try Self.object(raw, action: "address preview")
        guard let address = json["address"] as? String, !address.isEmpty else {
            throw ChannelFailure.unavailable("BTCPay answered the address preview without an address")
        }
        return address
    }

    public func createInvoice(
        server: String, storeID: String, apiKey: String,
        amountSats: Int, metadata: [String: String]
    ) async throws -> ChannelGreenfieldInvoice {
        let body: [String: Any] = [
            "amount": String(amountSats),
            "currency": "SATS",
            "metadata": metadata
        ]
        let raw = try await send(
            server: server, method: "POST", path: "/api/v1/stores/\(escaped(storeID))/invoices",
            apiKey: apiKey, body: body, action: "invoice creation")
        let json = try Self.object(raw, action: "invoice creation")
        return try ChannelGreenfieldInvoice.parse(json)
    }

    public func listInvoices(
        server: String, storeID: String, apiKey: String, take: Int = 50
    ) async throws -> [ChannelGreenfieldInvoice] {
        let json = try await send(
            server: server, method: "GET",
            path: "/api/v1/stores/\(escaped(storeID))/invoices?take=\(max(1, min(take, 100)))",
            apiKey: apiKey, body: nil, action: "invoice listing")
        let rows: [[String: Any]]
        if let object = json as? [String: Any], let list = object["invoices"] as? [[String: Any]] {
            rows = list
        } else if let list = json as? [[String: Any]] {
            rows = list
        } else {
            throw ChannelFailure.unavailable("BTCPay answered the invoice listing in an unknown shape")
        }
        return rows.compactMap { try? ChannelGreenfieldInvoice.parse($0) }
    }

    // MARK: Plumbing

    private func send(
        server: String, method: String, path: String, apiKey: String?,
        body: [String: Any]?, action: String
    ) async throws -> Any {
        guard let url = URL(string: server + path) else {
            throw ChannelFailure.invalid("the BTCPay server origin does not form a URL")
        }
        var headers = ["Accept": "application/json"]
        var payload: Data?
        if let body {
            headers["Content-Type"] = "application/json"
            payload = try JSONSerialization.data(withJSONObject: body)
        }
        if let apiKey {
            headers["Authorization"] = "token \(apiKey)"
        }
        let request = ExternalIMHTTPRequest(
            method: method, url: url, headers: headers, body: payload)
        let response: ExternalIMHTTPResponse
        do {
            response = try await transport.perform(request)
        } catch let failure as ExternalIMHTTPError {
            throw Self.mapExternal(failure, action: action)
        } catch {
            throw ChannelFailure.unavailable("BTCPay \(action) failed: \(error)")
        }
        guard (200..<300).contains(response.status) else {
            throw Self.mapStatus(response.status, action: action)
        }
        guard let json = try? JSONSerialization.jsonObject(with: response.body) else {
            throw ChannelFailure.unavailable(
                "BTCPay answered \(action) with something that is not JSON")
        }
        return json
    }

    private static func object(_ json: Any, action: String) throws -> [String: Any] {
        guard let object = json as? [String: Any] else {
            throw ChannelFailure.unavailable(
                "BTCPay answered \(action) with something that is not a JSON object")
        }
        return object
    }

    static func mapStatus(_ status: Int, action: String) -> ChannelFailure {
        switch status {
        case 401, 403:
            return .refused(
                "BTCPay refused the store API key during \(action); re-bind the store or paste a key with the store's invoices and wallet scopes")
        case 404:
            return .notFound("the BTCPay store behind this binding no longer exists on the server")
        case 400, 409, 422:
            return .invalid("BTCPay rejected \(action) (HTTP \(status))")
        case 429:
            return .unavailable("BTCPay is rate-limiting \(action); retry in a minute")
        default:
            return .unavailable("BTCPay answered \(action) with HTTP \(status)")
        }
    }

    static func mapExternal(_ failure: ExternalIMHTTPError, action: String) -> ChannelFailure {
        switch failure {
        case .timedOut:
            return .unavailable("BTCPay did not answer \(action) in time")
        case .connectFailed:
            return .unavailable("the Mac node cannot reach BTCPay for \(action)")
        case .httpStatus(let status):
            return mapStatus(status, action: action)
        case .responseTooLarge:
            return .tooLarge("the BTCPay answer to \(action) exceeded the response ceiling")
        case .transport:
            return .unavailable("the network failed during BTCPay \(action)")
        }
    }

    private func escaped(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? component
    }
}

// MARK: - Invoice normalisation

public extension ChannelGreenfieldInvoice {
    static func parse(_ json: [String: Any]) throws -> ChannelGreenfieldInvoice {
        guard let id = json["id"] as? String, !id.isEmpty else {
            throw ChannelFailure.unavailable("a BTCPay invoice arrived without an id")
        }
        let currency = (json["currency"] as? String) ?? "SATS"
        guard let sats = sats(from: json["amount"], currency: currency) else {
            throw ChannelFailure.unavailable(
                "invoice \(id) carries an amount this node cannot read")
        }
        let status = (json["status"] as? String) ?? "New"
        var metadata: [String: String] = [:]
        if let raw = json["metadata"] as? [String: Any] {
            for (key, value) in raw {
                if let string = value as? String {
                    metadata[key] = string
                } else if let number = value as? NSNumber {
                    metadata[key] = number.stringValue
                }
            }
        }
        return ChannelGreenfieldInvoice(
            id: id,
            status: status,
            amountSats: sats,
            currency: currency,
            createdTime: isoString(from: json["createdTime"]) ?? isoString(from: json["created"]) ?? "",
            settledTime: isoString(from: json["settledTime"]),
            checkoutLink: json["checkoutLink"] as? String,
            metadata: metadata
        )
    }

    /// SATS numbers pass through; BTC decimal strings are scaled by 1e8 with
    /// banker-free rounding (nearest satoshi).
    static func sats(from raw: Any?, currency: String) -> Int? {
        let upper = currency.uppercased()
        if upper == "SATS" || upper == "SAT" {
            if let number = raw as? Int { return number }
            if let number = raw as? NSNumber { return number.intValue }
            if let text = raw as? String { return Int(text) }
            return nil
        }
        guard upper == "BTC" else { return nil }
        let decimal: Decimal?
        if let text = raw as? String {
            decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
        } else if let number = raw as? NSNumber {
            decimal = number.decimalValue
        } else {
            decimal = nil
        }
        guard var value = decimal else { return nil }
        var scaled = Decimal()
        var source = value
        NSDecimalMultiplyByPowerOf10(&scaled, &source, 8, .plain)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        value = rounded
        return NSDecimalNumber(decimal: value).intValue
    }

    /// Greenfield timestamps are epoch seconds; some deployments echo ISO
    /// strings. Both come back as UTC ISO-8601.
    static func isoString(from raw: Any?) -> String? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let text = raw as? String {
            if let date = formatter.date(from: text) {
                return formatter.string(from: date)
            }
            if let seconds = TimeInterval(text) {
                return formatter.string(from: Date(timeIntervalSince1970: seconds))
            }
            return nil
        }
        if let number = raw as? NSNumber {
            return formatter.string(from: Date(timeIntervalSince1970: number.doubleValue))
        }
        return nil
    }
}
