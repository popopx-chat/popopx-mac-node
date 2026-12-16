//
//  TipGatewayModels.swift
//  PopopxMacNode — the white-label, node-hosted tipping domain.
//
//  Every type here is either public payment metadata (order ids, subaddresses,
//  exact amounts, public signing keys) or a local configuration value. The
//  engine credential never appears in any of these types: it lives in the
//  credential vault and is only handed to the loopback engine client and to the
//  container runtime process environment.
//

import Foundation
import CryptoKit

// MARK: - Brand

/// One product name, in one place, with no third-party branding anywhere.
public enum TipGatewayBrand {
    public static let displayName = "打赏收款"
    public static let cardLabel = "打赏收款 / Tips"
    public static let shortName = "打赏收款"
}

/// SMP service id and action names for the tipping order flow.
public enum TippingCommand {
    public static let serviceID = "tipping"
    public static let createActions: Set<String> = ["tip", "create", "invoice", "create_invoice", "create_order"]
    public static let statusActions: Set<String> = ["status", "order", "receipt", "order_status"]
}

// MARK: - Failure

public enum TipGatewayFailure: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case unavailable(String)
    case invalid(String)
    case refused(String)
    case notFound(String)
    case conflict(String)
    case failed(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unavailable: return .externalDependency
        case .invalid, .notFound: return .userInput
        case .refused: return .permission
        case .conflict: return .nonRetryable
        case .failed: return .retryable
        }
    }

    public var message: String {
        switch self {
        case let .unavailable(detail), let .invalid(detail), let .refused(detail),
             let .notFound(detail), let .conflict(detail), let .failed(detail):
            return detail
        }
    }

    public var description: String { message }

    public var channelFailure: ChannelFailure {
        switch self {
        case let .unavailable(detail): return .unavailable(detail)
        case let .invalid(detail): return .invalid(detail)
        case let .refused(detail): return .refused(detail)
        case let .notFound(detail): return .notFound(detail)
        case let .conflict(detail): return .conflict(detail)
        case let .failed(detail): return .failed(detail)
        }
    }
}

// MARK: - JSON coding

enum TipJSON {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try decoder().decode(type, from: data)
    }

    static func dateString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

// MARK: - Coins

public enum TipCoin: String, Codable, CaseIterable, Sendable, Identifiable {
    case usdtTRC20 = "USDT-TRC20"
    case usdtPolygon = "USDT-POLYGON"
    case ltc = "LTC"
    case btc = "BTC"

    public var id: String { rawValue }

    public var ticker: String {
        switch self {
        case .usdtTRC20, .usdtPolygon: return "USDT"
        case .ltc: return "LTC"
        case .btc: return "BTC"
        }
    }

    public var decimals: Int {
        switch self {
        case .usdtTRC20, .usdtPolygon: return 6
        case .ltc, .btc: return 8
        }
    }

    public var networkName: String {
        switch self {
        case .usdtTRC20: return "TRON"
        case .usdtPolygon: return "Polygon"
        case .ltc: return "Litecoin"
        case .btc: return "Bitcoin"
        }
    }

    public var defaultAutoCollectLimit: String {
        switch self {
        case .usdtTRC20, .usdtPolygon: return "100"
        case .ltc: return "1"
        case .btc: return "0.01"
        }
    }

    /// Neutral compose service / profile name for the on-demand coin module.
    public var moduleName: String {
        "coin-" + rawValue.lowercased()
    }

    public static func parse(_ raw: String) -> TipCoin? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return TipCoin(rawValue: clean)
    }

    public static func parseList(_ raw: [String]) -> [TipCoin]? {
        var seen = Set<TipCoin>()
        var result: [TipCoin] = []
        for entry in raw {
            guard let coin = TipCoin.parse(entry) else { return nil }
            if seen.insert(coin).inserted { result.append(coin) }
        }
        return result.isEmpty ? nil : result
    }

    public func validateAddress(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 128 else { return false }
        switch self {
        case .usdtTRC20:
            guard let bytes = TipBase58Check.decode(text), bytes.count == 25 else { return false }
            return bytes.first == 0x41
        case .usdtPolygon:
            let body = text.hasPrefix("0x") || text.hasPrefix("0X") ? String(text.dropFirst(2)) : ""
            return body.count == 40 && body.unicodeScalars.allSatisfy { TipAddressValidation.isHex($0) }
        case .ltc:
            if let bytes = TipBase58Check.decode(text), bytes.count == 25 {
                return bytes.first == 0x30 || bytes.first == 0x32
            }
            return TipAddressValidation.isBech32(text, prefix: "ltc")
        case .btc:
            if let bytes = TipBase58Check.decode(text), bytes.count == 25 {
                return bytes.first == 0x00 || bytes.first == 0x05
            }
            return TipAddressValidation.isBech32(text, prefix: "bc")
        }
    }
}

enum TipBase58Check {
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")

    static func decode(_ text: String) -> Data? {
        guard !text.isEmpty else { return nil }
        var number = [UInt8]()
        for character in text {
            guard let index = alphabet.firstIndex(of: character) else { return nil }
            var carry = index
            for position in 0..<number.count {
                carry += Int(number[position]) * 58
                number[position] = UInt8(carry & 0xff)
                carry >>= 8
            }
            while carry > 0 {
                number.append(UInt8(carry & 0xff))
                carry >>= 8
            }
        }
        var leadingZeros = 0
        for character in text {
            if character == "1" { leadingZeros += 1 } else { break }
        }
        var bytes = Data(repeating: 0, count: leadingZeros)
        bytes.append(contentsOf: number.reversed())
        guard bytes.count >= 5 else { return nil }
        let payload = bytes.dropLast(4)
        let checksum = Data(SHA256.hash(data: Data(SHA256.hash(data: Data(payload)))))
        guard Data(bytes.suffix(4)) == checksum.prefix(4) else { return nil }
        return Data(bytes)
    }

    static func encode(version: UInt8, payload: Data) -> String {
        var body = Data([version])
        body.append(payload)
        let checksum = Data(SHA256.hash(data: Data(SHA256.hash(data: body)))).prefix(4)
        body.append(checksum)
        var leadingZeros = 0
        for byte in body {
            if byte == 0 { leadingZeros += 1 } else { break }
        }
        var digits = [Int]()
        for byte in body {
            var carry = Int(byte)
            for position in 0..<digits.count {
                carry += digits[position] * 256
                digits[position] = carry % 58
                carry /= 58
            }
            while carry > 0 {
                digits.append(carry % 58)
                carry /= 58
            }
        }
        var output = String(repeating: "1", count: leadingZeros)
        for digit in digits.reversed() {
            output.append(alphabet[digit])
        }
        return output
    }
}

enum TipAddressValidation {
    static func isHex(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 48...57, 65...70, 97...102: return true
        default: return false
        }
    }

    /// Bech32 (v0) shape check with the BIP-173 polymod. Segwit witnesses are
    /// validated for shape and checksum; deeper script semantics belong to the
    /// engine. Mixed case is refused, as the specification requires.
    static func isBech32(_ text: String, prefix: String) -> Bool {
        let lower = text.lowercased()
        guard text == lower || text == text.uppercased() else { return false }
        guard lower.hasPrefix(prefix + "1") else { return false }
        guard lower.count >= prefix.count + 7, lower.count <= 90 else { return false }
        let separator = prefix.count
        guard separator >= 1 else { return false }
        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        var values = [Int]()
        for character in lower.dropFirst(separator + 1) {
            guard let index = charset.firstIndex(of: character) else { return false }
            values.append(index)
        }
        let expanded = Array(prefix.unicodeScalars.map { Int($0.value) >> 5 })
            + [0]
            + Array(prefix.unicodeScalars.map { Int($0.value) & 31 })
        let generator: [Int] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        func polymod(_ values: [Int]) -> Int {
            var checksum = 1
            for value in values {
                let top = checksum >> 25
                checksum = ((checksum & 0x1ffffff) << 5) ^ value
                for index in 0..<5 where ((top >> index) & 1) == 1 {
                    checksum ^= generator[index]
                }
            }
            return checksum
        }
        return polymod(expanded + values) == 1
    }
}

// MARK: - Exact amounts

/// Exact decimal string arithmetic for invoice amounts and on-chain paid
/// amounts. No binary floating point ever touches a comparison.
public struct TipAmount: Equatable, Comparable, Sendable, CustomStringConvertible {
    public let whole: UInt64
    public let fraction: String

    public init?(whole: UInt64, fraction: String = "") {
        guard fraction.allSatisfy({ $0.isNumber }) else { return nil }
        var trimmed = fraction
        while trimmed.hasSuffix("0") { trimmed.removeLast() }
        self.whole = whole
        self.fraction = trimmed
    }

    public init?(_ raw: String, maxFractionDigits: Int? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 64 else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let wholeText = parts[0]
        let fractionText = parts.count == 2 ? String(parts[1]) : ""
        guard !wholeText.isEmpty || !fractionText.isEmpty else { return nil }
        guard wholeText.allSatisfy({ $0.isASCII && $0.isNumber }),
              fractionText.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard let whole = UInt64(wholeText.isEmpty ? "0" : String(wholeText)) else { return nil }
        var trimmed = fractionText
        while trimmed.hasSuffix("0") { trimmed.removeLast() }
        if let limit = maxFractionDigits, trimmed.count > limit { return nil }
        guard trimmed.count <= 30 else { return nil }
        self.whole = whole
        self.fraction = trimmed
    }

    public static let zero = TipAmount(whole: 0)!
    public var isZero: Bool { whole == 0 && fraction.isEmpty }
    public var isPositive: Bool { !isZero }

    public var description: String {
        fraction.isEmpty ? String(whole) : "\(whole).\(fraction)"
    }

    /// Canonical decimal string padded/truncated is never done: the value
    /// either fits the scale exactly or the caller sees nil.
    public func scaledString(decimals: Int) -> String? {
        guard fraction.count <= decimals else { return nil }
        if decimals == 0 { return fraction.isEmpty ? String(whole) : nil }
        return "\(whole).\(fraction.padding(toLength: decimals, withPad: "0", startingAt: 0))"
    }

    /// Integer base units for wallet URIs, built as a decimal string so large
    /// values never pass through binary floating point.
    public func baseUnits(decimals: Int) -> String? {
        guard decimals >= 0, fraction.count <= decimals else { return nil }
        let padded = fraction.padding(toLength: decimals, withPad: "0", startingAt: 0)
        let digits = String(whole) + padded
        let trimmed = digits.drop(while: { $0 == "0" })
        return trimmed.isEmpty ? "0" : String(trimmed)
    }

    public static func < (lhs: TipAmount, rhs: TipAmount) -> Bool {
        if lhs.whole != rhs.whole { return lhs.whole < rhs.whole }
        return lhs.fraction < rhs.fraction
    }

    public static func == (lhs: TipAmount, rhs: TipAmount) -> Bool {
        lhs.whole == rhs.whole && lhs.fraction == rhs.fraction
    }

    /// Exact decimal addition, bounded to the coin scales the gateway deals
    /// with. Overflow or an unsupported scale refuses rather than rounding.
    public func adding(_ other: TipAmount) -> TipAmount? {
        let scale = max(fraction.count, other.fraction.count)
        guard scale <= 12 else { return nil }
        var factor: UInt64 = 1
        for _ in 0..<scale { factor *= 10 }
        let lhsFraction = fraction.padding(toLength: scale, withPad: "0", startingAt: 0)
        let rhsFraction = other.fraction.padding(toLength: scale, withPad: "0", startingAt: 0)
        guard let lhsFrac = UInt64(lhsFraction.isEmpty ? "0" : lhsFraction),
              let rhsFrac = UInt64(rhsFraction.isEmpty ? "0" : rhsFraction) else { return nil }
        let lhsWhole = whole.multipliedReportingOverflow(by: factor)
        let rhsWhole = other.whole.multipliedReportingOverflow(by: factor)
        guard !lhsWhole.overflow, !rhsWhole.overflow else { return nil }
        let lhsTotal = lhsWhole.partialValue.addingReportingOverflow(lhsFrac)
        let rhsTotal = rhsWhole.partialValue.addingReportingOverflow(rhsFrac)
        guard !lhsTotal.overflow, !rhsTotal.overflow else { return nil }
        let total = lhsTotal.partialValue.addingReportingOverflow(rhsTotal.partialValue)
        guard !total.overflow else { return nil }
        let resultWhole = total.partialValue / factor
        let resultFraction = total.partialValue % factor
        let fractionText = String(resultFraction)
        let padded = String(repeating: "0", count: max(0, scale - fractionText.count)) + fractionText
        return TipAmount(whole: resultWhole, fraction: padded)
    }
}

// MARK: - Order state

public enum TipOrderStatus: String, Codable, Sendable, CaseIterable {
    case unpaid = "UNPAID"
    case partial = "PARTIAL"
    case paid = "PAID"
    case expired = "EXPIRED"

    public static func canTransition(from: TipOrderStatus, to: TipOrderStatus) -> Bool {
        switch (from, to) {
        case (.unpaid, .unpaid), (.unpaid, .partial), (.unpaid, .paid), (.unpaid, .expired):
            return true
        case (.partial, .partial), (.partial, .paid), (.partial, .expired):
            return true
        case (.paid, .paid), (.expired, .expired):
            return true
        default:
            return false
        }
    }

    public static func transition(from: TipOrderStatus, to: TipOrderStatus) -> TipOrderStatus? {
        canTransition(from: from, to: to) ? to : nil
    }
}

public enum TipDeliveryStatus: String, Codable, Sendable {
    case none = "NONE"
    case pending = "PENDING"
    case delivered = "DELIVERED"
    case failed = "FAILED"
}

// MARK: - Configuration and ledger

public struct TipWalletInput: Codable, Sendable, Equatable {
    public var coin: String
    public var address: String
    public var limit: String
    public var autoCollect: Bool?

    public init(coin: String, address: String, limit: String, autoCollect: Bool? = nil) {
        self.coin = coin
        self.address = address
        self.limit = limit
        self.autoCollect = autoCollect
    }
}

public struct TipCoinConfig: Codable, Sendable, Equatable {
    public var coin: TipCoin
    public var enabled: Bool
    public var address: String
    public var limit: String
    /// Always true once configured; kept explicit so every surface reads the
    /// same forced value instead of re-deriving it.
    public var autoCollect: Bool

    public init(coin: TipCoin, enabled: Bool = false, address: String = "", limit: String = "", autoCollect: Bool = true) {
        self.coin = coin
        self.enabled = enabled
        self.address = address
        self.limit = limit
        self.autoCollect = true
    }

    public var isConfigured: Bool {
        enabled && coin.validateAddress(address) && (TipAmount(limit, maxFractionDigits: coin.decimals)?.isPositive ?? false)
    }
}

public struct TipGatewayConfig: Codable, Sendable, Equatable {
    public var coins: [TipCoinConfig]
    public var configured: Bool
    public var updatedAt: Date?

    public init(coins: [TipCoinConfig] = TipCoin.allCases.map { TipCoinConfig(coin: $0) }, configured: Bool = false, updatedAt: Date? = nil) {
        self.coins = coins
        self.configured = configured
        self.updatedAt = updatedAt
    }

    public var enabledCoins: [TipCoin] {
        coins.filter(\.enabled).map(\.coin)
    }

    public var readyCoins: [TipCoin] {
        coins.filter(\.isConfigured).map(\.coin)
    }

    public func config(for coin: TipCoin) -> TipCoinConfig? {
        coins.first { $0.coin == coin }
    }
}

public struct TipQuote: Codable, Sendable, Equatable, Identifiable {
    public var coin: TipCoin
    public var address: String
    public var amountDue: String
    public var amountPaid: String
    public var status: TipOrderStatus
    public var engineInvoiceID: String
    public var updatedAt: Date
    public var paymentURI: String

    public var id: String { coin.rawValue }

    public init(coin: TipCoin, address: String, amountDue: String, amountPaid: String = "0",
                status: TipOrderStatus = .unpaid, engineInvoiceID: String, updatedAt: Date,
                paymentURI: String? = nil) {
        self.coin = coin
        self.address = address
        self.amountDue = amountDue
        self.amountPaid = amountPaid
        self.status = status
        self.engineInvoiceID = engineInvoiceID
        self.updatedAt = updatedAt
        self.paymentURI = paymentURI ?? TipPaymentURI.uri(coin: coin, address: address, amountDue: amountDue)
    }

    private enum CodingKeys: String, CodingKey {
        case coin, address, amountDue, amountPaid, status, engineInvoiceID, updatedAt, paymentURI
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        coin = try container.decode(TipCoin.self, forKey: .coin)
        address = try container.decode(String.self, forKey: .address)
        amountDue = try container.decode(String.self, forKey: .amountDue)
        amountPaid = try container.decode(String.self, forKey: .amountPaid)
        status = try container.decode(TipOrderStatus.self, forKey: .status)
        engineInvoiceID = try container.decode(String.self, forKey: .engineInvoiceID)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        paymentURI = try container.decodeIfPresent(String.self, forKey: .paymentURI)
            ?? TipPaymentURI.uri(coin: coin, address: address, amountDue: amountDue)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(coin, forKey: .coin)
        try container.encode(address, forKey: .address)
        try container.encode(amountDue, forKey: .amountDue)
        try container.encode(amountPaid, forKey: .amountPaid)
        try container.encode(status, forKey: .status)
        try container.encode(engineInvoiceID, forKey: .engineInvoiceID)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(paymentURI, forKey: .paymentURI)
    }
}

public struct TipReceipt: Codable, Sendable, Equatable {
    public var receiptID: String
    public var orderID: String
    public var coin: String
    public var amountDue: String
    public var amountPaid: String
    public var address: String
    public var paidAt: Date
    public var signerPublicKey: String
    public var signature: String

    public static let protocolVersion = "popopx.tip.receipt.v1"

    public static func signingBody(receiptID: String, orderID: String, coin: String,
                                   amountDue: String, amountPaid: String, address: String,
                                   paidAt: Date) -> String {
        MeshCrypto.signingBody([
            ("v", protocolVersion),
            ("receipt", receiptID),
            ("order", orderID),
            ("coin", coin),
            ("due", amountDue),
            ("paid", amountPaid),
            ("address", address),
            ("paidAt", TipJSON.dateString(paidAt))
        ])
    }

    public var signingBody: String {
        Self.signingBody(receiptID: receiptID, orderID: orderID, coin: coin,
                         amountDue: amountDue, amountPaid: amountPaid,
                         address: address, paidAt: paidAt)
    }

    public var verifies: Bool {
        MeshCrypto.verify(body: signingBody, signatureBase64URL: signature, publicKeyBase64URL: signerPublicKey)
    }
}

public struct TipOrder: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var createdAt: Date
    public var expiresAt: Date
    public var memo: String
    public var requestedAmount: String
    public var payer: String
    public var originServiceID: String
    public var originCommandID: String?
    public var status: TipOrderStatus
    public var quotes: [TipQuote]
    public var paidCoin: String?
    public var paidAmount: String?
    public var paidAt: Date?
    public var receiptID: String?
    public var receipt: TipReceipt?
    public var deliveryStatus: TipDeliveryStatus

    public var cardQuotes: [TipCardQuote] {
        quotes.map {
            TipCardQuote(coin: $0.coin.rawValue, address: $0.address,
                         amountDue: $0.amountDue, paymentURI: $0.paymentURI)
        }
    }

    public var card: TipInvoiceCard {
        TipInvoiceCard(orderID: id, createdAt: createdAt, expiresAt: expiresAt, memo: memo,
                       status: status.rawValue, quotes: cardQuotes,
                       displayName: TipGatewayBrand.displayName)
    }
}

public enum TipPaymentURI {
    public static let polygonUSDTContract = "0xc2132D05D31c914a87C6611C10748AEb04B58e8F"
    public static let polygonChainID = 137
    public static let tronUSDTContract = "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t"

    /// Wallet payment URI for one coin quote. Native coins use BIP-21; the
    /// TRON token uses a tron: URI carrying the token contract; Polygon USDT
    /// uses EIP-681 with base units at chain id 137.
    public static func uri(coin: TipCoin, address: String, amountDue: String) -> String {
        let amount = amountDue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch coin {
        case .btc:
            return "bitcoin:\(address)?amount=\(amount)"
        case .ltc:
            return "litecoin:\(address)?amount=\(amount)"
        case .usdtTRC20:
            return "tron:\(address)?amount=\(amount)&token=USDT&contract=\(tronUSDTContract)"
        case .usdtPolygon:
            let units = TipAmount(amount, maxFractionDigits: coin.decimals)?.baseUnits(decimals: coin.decimals) ?? "0"
            return "ethereum:\(polygonUSDTContract)@\(polygonChainID)/transfer?address=\(address)&uint256=\(units)"
        }
    }
}

public struct TipCardQuote: Codable, Sendable, Equatable {
    public var coin: String
    public var address: String
    public var amountDue: String
    public var paymentURI: String

    public init(coin: String, address: String, amountDue: String, paymentURI: String? = nil) {
        self.coin = coin
        self.address = address
        self.amountDue = amountDue
        if let paymentURI {
            self.paymentURI = paymentURI
        } else if let parsed = TipCoin.parse(coin) {
            self.paymentURI = TipPaymentURI.uri(coin: parsed, address: address, amountDue: amountDue)
        } else {
            self.paymentURI = ""
        }
    }

    private enum CodingKeys: String, CodingKey {
        case coin, address, amountDue, paymentURI
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        coin = try container.decode(String.self, forKey: .coin)
        address = try container.decode(String.self, forKey: .address)
        amountDue = try container.decode(String.self, forKey: .amountDue)
        if let stored = try container.decodeIfPresent(String.self, forKey: .paymentURI) {
            paymentURI = stored
        } else if let parsed = TipCoin.parse(coin) {
            paymentURI = TipPaymentURI.uri(coin: parsed, address: address, amountDue: amountDue)
        } else {
            paymentURI = ""
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(coin, forKey: .coin)
        try container.encode(address, forKey: .address)
        try container.encode(amountDue, forKey: .amountDue)
        try container.encode(paymentURI, forKey: .paymentURI)
    }
}

public struct TipInvoiceCard: Codable, Sendable, Equatable {
    public var orderID: String
    public var createdAt: Date
    public var expiresAt: Date
    public var memo: String
    public var status: String
    public var quotes: [TipCardQuote]
    public var displayName: String
}

public struct TipOrderRequest: Codable, Sendable, Equatable {
    public var amount: String
    public var memo: String?
    public var expiresInSeconds: Int?
    public var coins: [String]?

    public init(amount: String, memo: String? = nil, expiresInSeconds: Int? = nil, coins: [String]? = nil) {
        self.amount = amount
        self.memo = memo
        self.expiresInSeconds = expiresInSeconds
        self.coins = coins
    }
}

// MARK: - Reports

public struct TipCoinTotal: Codable, Sendable, Equatable {
    public var coin: TipCoin
    public var amount: String

    public init(coin: TipCoin, amount: String) {
        self.coin = coin
        self.amount = amount
    }
}

public struct TipGatewayStats: Codable, Sendable, Equatable {
    public var totalPaidOrders: Int = 0
    public var pendingOrders: Int = 0
    public var partialOrders: Int = 0
    public var deliveredReceipts: Int = 0
    public var totalByCoin: [TipCoinTotal] = []

    public init(totalPaidOrders: Int = 0, pendingOrders: Int = 0, partialOrders: Int = 0,
                deliveredReceipts: Int = 0, totalByCoin: [TipCoinTotal] = []) {
        self.totalPaidOrders = totalPaidOrders
        self.pendingOrders = pendingOrders
        self.partialOrders = partialOrders
        self.deliveredReceipts = deliveredReceipts
        self.totalByCoin = totalByCoin
    }
}

public struct TipGatewayRecord: Codable, Sendable, Equatable {
    public var orderID: String
    public var createdAt: Date
    public var paidAt: Date?
    public var coin: String
    public var amount: String
    public var chainStatus: String
    public var deliveryStatus: String
    public var receiptID: String?
    public var memo: String

    public init(orderID: String, createdAt: Date, paidAt: Date?, coin: String, amount: String,
                chainStatus: String, deliveryStatus: String, receiptID: String?, memo: String) {
        self.orderID = orderID
        self.createdAt = createdAt
        self.paidAt = paidAt
        self.coin = coin
        self.amount = amount
        self.chainStatus = chainStatus
        self.deliveryStatus = deliveryStatus
        self.receiptID = receiptID
        self.memo = memo
    }
}

public struct TipCoinReadinessReport: Codable, Sendable, Equatable {
    public var coin: TipCoin
    public var readiness: TipCoinReadiness
    public var badge: String
    public var detail: String

    public init(coin: TipCoin, readiness: TipCoinReadiness, detail: String = "") {
        self.coin = coin
        self.readiness = readiness
        switch readiness {
        case .ready: badge = "收款通道就绪"
        case .syncing: badge = "正在接通"
        case .offline: badge = "暂时离线"
        }
        self.detail = detail
    }
}

public enum TipCoinReadiness: String, Codable, Sendable, CaseIterable {
    case ready
    case syncing
    case offline
}

public struct TipSelfCheckReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var engineHealthy: Bool
    public var checkedAt: Date
    public var coins: [TipCoinReadinessReport]
    public var detail: String
    public var credentialMasked: String

    public init(ok: Bool = false, engineHealthy: Bool = false, checkedAt: Date = Date(),
                coins: [TipCoinReadinessReport] = [], detail: String = "", credentialMasked: String = "—") {
        self.ok = ok
        self.engineHealthy = engineHealthy
        self.checkedAt = checkedAt
        self.coins = coins
        self.detail = detail
        self.credentialMasked = credentialMasked
    }
}

public struct TipScheduleReport: Codable, Sendable, Equatable {
    public var orderID: String
    public var from: TipOrderStatus
    public var to: TipOrderStatus
    public var coin: String?
    public var amount: String?

    public init(orderID: String, from: TipOrderStatus, to: TipOrderStatus, coin: String? = nil, amount: String? = nil) {
        self.orderID = orderID
        self.from = from
        self.to = to
        self.coin = coin
        self.amount = amount
    }
}

public struct TipSettlementReport: Codable, Sendable, Equatable {
    public var orderID: String
    public var receiptID: String
    public var coin: String
    public var amountPaid: String
    public var delivered: Bool

    public init(orderID: String, receiptID: String, coin: String, amountPaid: String, delivered: Bool) {
        self.orderID = orderID
        self.receiptID = receiptID
        self.coin = coin
        self.amountPaid = amountPaid
        self.delivered = delivered
    }
}

public struct TipPollReport: Codable, Sendable, Equatable {
    public var slept: Bool
    public var activeOrders: Int
    public var checkedQuotes: Int
    public var errors: Int
    public var transitions: [TipScheduleReport]
    public var settlements: [TipSettlementReport]
    public var expiredOrders: Int

    public init(slept: Bool = true, activeOrders: Int = 0, checkedQuotes: Int = 0, errors: Int = 0,
                transitions: [TipScheduleReport] = [], settlements: [TipSettlementReport] = [],
                expiredOrders: Int = 0) {
        self.slept = slept
        self.activeOrders = activeOrders
        self.checkedQuotes = checkedQuotes
        self.errors = errors
        self.transitions = transitions
        self.settlements = settlements
        self.expiredOrders = expiredOrders
    }
}

public struct TipCollectRow: Codable, Sendable, Equatable {
    public var coin: TipCoin
    public var ok: Bool
    public var detail: String

    public init(coin: TipCoin, ok: Bool, detail: String) {
        self.coin = coin
        self.ok = ok
        self.detail = detail
    }
}

public struct TipCollectReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var rows: [TipCollectRow]
    public var detail: String

    public init(ok: Bool, rows: [TipCollectRow], detail: String) {
        self.ok = ok
        self.rows = rows
        self.detail = detail
    }
}

public enum TipSetupPhase: String, Codable, Sendable, CaseIterable {
    case idle
    case preparing
    case activating
    case ready
    case failed
}

public struct TipSetupProgress: Codable, Sendable, Equatable {
    public var active: Bool
    public var phase: TipSetupPhase
    public var step: Int
    public var totalSteps: Int
    public var requiresAdminAuthorization: Bool
    public var detail: String
    public var updatedAt: Date?

    public init(active: Bool = false,
                phase: TipSetupPhase = .idle,
                step: Int = 0,
                totalSteps: Int = 3,
                requiresAdminAuthorization: Bool = false,
                detail: String = "",
                updatedAt: Date? = nil) {
        self.active = active
        self.phase = phase
        self.step = step
        self.totalSteps = totalSteps
        self.requiresAdminAuthorization = requiresAdminAuthorization
        self.detail = detail
        self.updatedAt = updatedAt
    }

    public static let idle = TipSetupProgress()
}

public struct TipGatewaySnapshot: Codable, Sendable, Equatable {
    public var available: Bool
    public var displayName: String
    public var gateway: TipGatewayStatus
    public var coins: [TipCoinConfig]
    public var stats: TipGatewayStats
    public var recent: [TipGatewayRecord]
    public var selfCheck: TipSelfCheckReport
    public var setup: TipSetupProgress?
    public var updatedAt: Date?

    public init(available: Bool = false,
                displayName: String = TipGatewayBrand.displayName,
                gateway: TipGatewayStatus = TipGatewayStatus(),
                coins: [TipCoinConfig] = TipCoin.allCases.map { TipCoinConfig(coin: $0) },
                stats: TipGatewayStats = TipGatewayStats(),
                recent: [TipGatewayRecord] = [],
                selfCheck: TipSelfCheckReport = TipSelfCheckReport(),
                setup: TipSetupProgress? = .idle,
                updatedAt: Date? = nil) {
        self.available = available
        self.displayName = displayName
        self.gateway = gateway
        self.coins = coins
        self.stats = stats
        self.recent = recent
        self.selfCheck = selfCheck
        self.setup = setup
        self.updatedAt = updatedAt
    }
}

// MARK: - Control plane

public struct TipGatewayControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var coins: [String]?
    public var wallets: [TipWalletInput]?
    public var coin: String?
    public var amount: String?
    public var memo: String?
    public var expiresInSeconds: Int?
    public var orderId: String?
    public var payer: String?

    public init(verb: String, coins: [String]? = nil, wallets: [TipWalletInput]? = nil,
                coin: String? = nil, amount: String? = nil, memo: String? = nil,
                expiresInSeconds: Int? = nil, orderId: String? = nil, payer: String? = nil) {
        self.verb = verb
        self.coins = coins
        self.wallets = wallets
        self.coin = coin
        self.amount = amount
        self.memo = memo
        self.expiresInSeconds = expiresInSeconds
        self.orderId = orderId
        self.payer = payer
    }
}

public struct TipGatewayControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var outcome: String
    public var detail: String
    public var snapshot: TipGatewaySnapshot?
    public var runtimeScan: TipRuntimeScan?
    public var selfCheck: TipSelfCheckReport?
    public var order: TipOrder?
    public var card: TipInvoiceCard?
    public var collect: TipCollectReport?
    public var poll: TipPollReport?

    public init(ok: Bool, verb: String, outcome: String, detail: String,
                snapshot: TipGatewaySnapshot? = nil, runtimeScan: TipRuntimeScan? = nil,
                selfCheck: TipSelfCheckReport? = nil, order: TipOrder? = nil,
                card: TipInvoiceCard? = nil, collect: TipCollectReport? = nil,
                poll: TipPollReport? = nil) {
        self.ok = ok
        self.verb = verb
        self.outcome = outcome
        self.detail = detail
        self.snapshot = snapshot
        self.runtimeScan = runtimeScan
        self.selfCheck = selfCheck
        self.order = order
        self.card = card
        self.collect = collect
        self.poll = poll
    }

    public static func refused(_ verb: String, _ detail: String) -> TipGatewayControlReport {
        TipGatewayControlReport(ok: false, verb: verb, outcome: "refused", detail: detail)
    }
}

// MARK: - Settlement delivery

public struct TipSettlementNotice: Codable, Sendable, Equatable {
    public var order: TipOrder
    public var receipt: TipReceipt

    public init(order: TipOrder, receipt: TipReceipt) {
        self.order = order
        self.receipt = receipt
    }
}

// MARK: - White-label text surfaces

public enum TipGatewayText {
    public static func invoiceBody(order: TipOrder) -> String {
        var lines = [
            TipGatewayBrand.displayName,
            "订单编号 / Order: \(order.id)",
            "应付金额 / Amount: \(order.requestedAmount)",
            "有效期至 / Expires: \(TipJSON.dateString(order.expiresAt))"
        ]
        if !order.memo.isEmpty {
            lines.append("备注 / Memo: \(order.memo)")
        }
        lines.append("请使用以下任一币种支付精确金额 / Pay with any listed coin using the exact amount:")
        for quote in order.quotes {
            lines.append("- \(quote.coin.rawValue): \(quote.amountDue) -> \(quote.address)")
            lines.append("  付款链接 / Payment link: \(quote.paymentURI)")
        }
        lines.append("付款后系统会自动确认并发送签名回执 / After payment, the system confirms automatically and sends a signed receipt.")
        return lines.joined(separator: "\n")
    }

    public static func settlementBody(order: TipOrder, receipt: TipReceipt) -> String {
        [
            "感谢打赏 / Thank you for your tip",
            TipGatewayBrand.displayName,
            "订单编号 / Order: \(order.id)",
            "币种 / Coin: \(receipt.coin)",
            "应付 / Due: \(receipt.amountDue)",
            "实付 / Paid: \(receipt.amountPaid)",
            "回执编号 / Receipt: \(receipt.receiptID)",
            "验证信息 / Verification: \(receipt.signerPublicKey)",
            "回执已签名，可使用上方验证信息核验 / This receipt is signed and can be verified with the details above."
        ].joined(separator: "\n")
    }

    public static func statusBody(order: TipOrder) -> String {
        var lines = [
            TipGatewayBrand.displayName,
            "订单编号 / Order: \(order.id)",
            "状态 / Status: \(statusLabel(order.status))",
            "应付金额 / Amount: \(order.requestedAmount)",
            "有效期至 / Expires: \(TipJSON.dateString(order.expiresAt))"
        ]
        if let coin = order.paidCoin, let paid = order.paidAmount {
            lines.append("已付 / Paid: \(paid) \(coin)")
        }
        if let receipt = order.receipt {
            lines.append("回执编号 / Receipt: \(receipt.receiptID)")
        }
        return lines.joined(separator: "\n")
    }

    private static func statusLabel(_ status: TipOrderStatus) -> String {
        switch status {
        case .unpaid: return "待支付 / Awaiting payment"
        case .partial: return "部分到账 / Partially received"
        case .paid: return "已到账 / Received"
        case .expired: return "已过期 / Expired"
        }
    }
}
