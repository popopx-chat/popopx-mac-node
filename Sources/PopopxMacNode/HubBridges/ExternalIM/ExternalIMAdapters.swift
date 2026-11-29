//
//  ExternalIMAdapters.swift
//  PopopxMacNode — one adapter per official IM API, with no shared "base URL".
//
//  Each adapter builds its URLs through `ExternalIMPolicy.url(platform:…)`, so
//  the host is a compile-time consequence of the platform and never a value the
//  settings document can supply. The transports are injectable, which is how the
//  test target drives a complete conversation without a socket.
//

import Foundation
import CryptoKit

public struct ExternalIMInboundMessage: Codable, Sendable, Equatable {
    public var platform: String
    public var conversation: String
    public var sender: String
    public var messageID: String
    public var text: String
    public var receivedAt: Date

    public init(
        platform: ExternalIMPlatform,
        conversation: String,
        sender: String,
        messageID: String,
        text: String,
        receivedAt: Date
    ) {
        self.platform = platform.rawValue
        self.conversation = conversation
        self.sender = sender
        self.messageID = messageID
        self.text = text
        self.receivedAt = receivedAt
    }
}

public enum ExternalIMAdapterError: Error, Equatable, CustomStringConvertible {
    case api(String)
    case malformed(String)
    case http(Int)
    case missingSecret(String)
    case refused(String)

    public var description: String {
        switch self {
        case let .api(reason): return "官方 API 拒绝 / the official API refused: \(reason)"
        case let .malformed(reason): return "响应格式不符 / malformed response: \(reason)"
        case let .http(code): return "HTTP \(code)"
        case let .missingSecret(name): return "缺少凭据 / missing credential: \(name)"
        case let .refused(reason): return "拒绝 / refused: \(reason)"
        }
    }
}

// MARK: - Shared helpers

enum ExternalIMWire {
    static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [])
    }

    static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// WeCom's callback body is XML with either plaintext fields or an `<Encrypt>`
/// envelope. One tiny collector is enough for both shapes.
final class ExternalIMXMLFields: NSObject, XMLParserDelegate {
    private(set) var fields: [String: String] = [:]
    private var current: String?
    private var buffer = ""

    static func parse(_ data: Data) -> [String: String]? {
        let collector = ExternalIMXMLFields()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        guard parser.parse() else { return nil }
        return collector.fields
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        current = elementName
        buffer = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        buffer += String(data: CDATABlock, encoding: .utf8) ?? ""
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard current == elementName else { return }
        fields[elementName] = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        current = nil
        buffer = ""
    }
}

// MARK: - Telegram

public struct TelegramBotAdapter: Sendable {
    public let transport: ExternalIMTransport
    public let clock: AssistantClock

    public init(transport: ExternalIMTransport, clock: AssistantClock = SystemAssistantClock()) {
        self.transport = transport
        self.clock = clock
    }

    public struct Poll: Sendable, Equatable {
        public var messages: [ExternalIMInboundMessage]
        public var nextOffset: Int

        public init(messages: [ExternalIMInboundMessage], nextOffset: Int) {
            self.messages = messages
            self.nextOffset = nextOffset
        }
    }

    public func getMe(token: String) async throws -> String {
        let url = try ExternalIMPolicy.url(platform: .telegram, path: "/bot\(token)/getMe")
        let response = try await perform(ExternalIMHTTPRequest(method: "POST", url: url, body: Data("{}".utf8)))
        let object = try payload(response)
        guard let result = object["result"] as? [String: Any] else {
            throw ExternalIMAdapterError.malformed("getMe.result")
        }
        return ExternalIMWire.string(result["username"]) ?? ExternalIMWire.string(result["id"]) ?? "telegram"
    }

    public func getUpdates(token: String, offset: Int, timeout: Int = 5) async throws -> Poll {
        let url = try ExternalIMPolicy.url(platform: .telegram, path: "/bot\(token)/getUpdates")
        let body = try ExternalIMWire.json([
            "offset": offset,
            "timeout": max(0, min(timeout, 50)),
            "limit": 50,
            "allowed_updates": ["message"]
        ])
        let response = try await perform(ExternalIMHTTPRequest(
            method: "POST",
            url: url,
            headers: ["Content-Type": "application/json"],
            body: body,
            timeout: TimeInterval(max(5, timeout) + 10)
        ))
        let object = try payload(response)
        let rows = object["result"] as? [[String: Any]] ?? []
        var messages: [ExternalIMInboundMessage] = []
        var next = offset
        for row in rows {
            if let updateID = ExternalIMWire.int(row["update_id"]) {
                next = max(next, updateID + 1)
            }
            guard let message = row["message"] as? [String: Any],
                  let chat = message["chat"] as? [String: Any],
                  let conversation = ExternalIMWire.string(chat["id"]),
                  let text = message["text"] as? String else { continue }
            let from = message["from"] as? [String: Any]
            let sender = ExternalIMWire.string(from?["username"])
                ?? ExternalIMWire.string(from?["id"])
                ?? conversation
            let messageID = ExternalIMWire.string(message["message_id"]) ?? UUID().uuidString
            let date = ExternalIMWire.int(message["date"]).map { Date(timeIntervalSince1970: TimeInterval($0)) }
                ?? clock.now
            messages.append(ExternalIMInboundMessage(
                platform: .telegram,
                conversation: conversation,
                sender: sender,
                messageID: messageID,
                text: text,
                receivedAt: date
            ))
        }
        return Poll(messages: messages, nextOffset: next)
    }

    public func sendMessage(token: String, chatID: String, text: String) async throws -> String {
        let url = try ExternalIMPolicy.url(platform: .telegram, path: "/bot\(token)/sendMessage")
        let body = try ExternalIMWire.json([
            "chat_id": chatID,
            "text": text,
            "disable_web_page_preview": true
        ])
        let response = try await perform(ExternalIMHTTPRequest(
            method: "POST",
            url: url,
            headers: ["Content-Type": "application/json"],
            body: body
        ))
        let object = try payload(response)
        let result = object["result"] as? [String: Any]
        return ExternalIMWire.string(result?["message_id"]) ?? "sent"
    }

    private func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse {
        let response = try await transport.perform(request)
        guard (200..<300).contains(response.status) else { throw ExternalIMAdapterError.http(response.status) }
        return response
    }

    private func payload(_ response: ExternalIMHTTPResponse) throws -> [String: Any] {
        guard let object = response.jsonObject() else {
            throw ExternalIMAdapterError.malformed("telegram response is not JSON")
        }
        if let ok = object["ok"] as? Bool, !ok {
            let reason = ExternalIMWire.string(object["description"]) ?? "ok=false"
            throw ExternalIMAdapterError.api(reason)
        }
        return object
    }
}

// MARK: - WhatsApp Cloud API

public struct WhatsAppCloudAdapter: Sendable {
    public static let graphVersion = "v22.0"
    public let transport: ExternalIMTransport
    public let clock: AssistantClock

    public init(transport: ExternalIMTransport, clock: AssistantClock = SystemAssistantClock()) {
        self.transport = transport
        self.clock = clock
    }

    /// The GET `/webhook` handshake. The challenge is echoed only when the mode
    /// is `subscribe` and the verify token matches in constant time.
    public static func verifyChallenge(
        mode: String?,
        token: String?,
        challenge: String?,
        expected: String
    ) -> String? {
        guard mode == "subscribe",
              let token, let challenge,
              Digest.matches(token, expected),
              !challenge.isEmpty,
              challenge.count <= 128,
              challenge.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        return challenge
    }

    public static func signature(body: Data, appSecret: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data(appSecret.utf8)))
        return "sha256=" + ExternalIMWire.hex(Data(mac))
    }

    public static func verifySignature(header: String?, body: Data, appSecret: String) -> Bool {
        guard let header, header.hasPrefix("sha256=") else { return false }
        return Digest.matches(header.lowercased(), signature(body: body, appSecret: appSecret))
    }

    public func getPhoneNumber(token: String, phoneNumberID: String) async throws -> String {
        let url = try ExternalIMPolicy.url(
            platform: .whatsapp,
            path: "/\(Self.graphVersion)/\(phoneNumberID)",
            query: [URLQueryItem(name: "fields", value: "display_phone_number,verified_name")]
        )
        let response = try await perform(ExternalIMHTTPRequest(
            method: "GET",
            url: url,
            headers: ["Authorization": "Bearer \(token)"]
        ))
        guard let object = response.jsonObject() else {
            throw ExternalIMAdapterError.malformed("whatsapp profile is not JSON")
        }
        return ExternalIMWire.string(object["display_phone_number"])
            ?? ExternalIMWire.string(object["verified_name"])
            ?? phoneNumberID
    }

    public func parseWebhook(_ body: Data) throws -> [ExternalIMInboundMessage] {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let entries = root["entry"] as? [[String: Any]] else {
            throw ExternalIMAdapterError.malformed("whatsapp webhook has no entry[]")
        }
        var messages: [ExternalIMInboundMessage] = []
        for entry in entries {
            for change in entry["changes"] as? [[String: Any]] ?? [] {
                guard let value = change["value"] as? [String: Any],
                      let rows = value["messages"] as? [[String: Any]] else { continue }
                for row in rows {
                    guard let from = ExternalIMWire.string(row["from"]),
                          let id = ExternalIMWire.string(row["id"]) else { continue }
                    let text: String?
                    if let body = (row["text"] as? [String: Any])?["body"] as? String {
                        text = body
                    } else if let button = (row["button"] as? [String: Any])?["text"] as? String {
                        text = button
                    } else {
                        text = nil
                    }
                    guard let text, !text.isEmpty else { continue }
                    let stamp = ExternalIMWire.int(row["timestamp"])
                        .map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? clock.now
                    messages.append(ExternalIMInboundMessage(
                        platform: .whatsapp,
                        conversation: from,
                        sender: from,
                        messageID: id,
                        text: text,
                        receivedAt: stamp
                    ))
                }
            }
        }
        return messages
    }

    public func sendMessage(token: String, phoneNumberID: String, to: String, text: String) async throws -> String {
        let url = try ExternalIMPolicy.url(
            platform: .whatsapp,
            path: "/\(Self.graphVersion)/\(phoneNumberID)/messages"
        )
        let body = try ExternalIMWire.json([
            "messaging_product": "whatsapp",
            "recipient_type": "individual",
            "to": to,
            "type": "text",
            "text": ["preview_url": false, "body": text]
        ])
        let response = try await perform(ExternalIMHTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Authorization": "Bearer \(token)",
                "Content-Type": "application/json"
            ],
            body: body
        ))
        guard let object = response.jsonObject() else {
            throw ExternalIMAdapterError.malformed("whatsapp send is not JSON")
        }
        if let error = object["error"] as? [String: Any] {
            throw ExternalIMAdapterError.api(ExternalIMWire.string(error["message"]) ?? "error")
        }
        let rows = object["messages"] as? [[String: Any]] ?? []
        return ExternalIMWire.string(rows.first?["id"]) ?? "sent"
    }

    private func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse {
        let response = try await transport.perform(request)
        guard (200..<300).contains(response.status) else { throw ExternalIMAdapterError.http(response.status) }
        return response
    }
}

// MARK: - WeCom (企业微信)

public struct WeComAdapter: Sendable {
    public let transport: ExternalIMTransport
    public let clock: AssistantClock

    public init(transport: ExternalIMTransport, clock: AssistantClock = SystemAssistantClock()) {
        self.transport = transport
        self.clock = clock
    }

    /// `sha1(sort(token, timestamp, nonce, encrypted).joined())`, lowercase hex.
    public static func callbackSignature(token: String, timestamp: String, nonce: String, encrypted: String) -> String {
        let joined = [token, timestamp, nonce, encrypted].sorted().joined()
        let digest = Insecure.SHA1.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func verifyCallbackSignature(
        token: String,
        timestamp: String,
        nonce: String,
        encrypted: String,
        signature: String
    ) -> Bool {
        Digest.matches(signature.lowercased(), callbackSignature(
            token: token, timestamp: timestamp, nonce: nonce, encrypted: encrypted
        ))
    }

    /// Decrypts one WeCom payload and checks the CorpID suffix.
    static func decryptPayload(_ encryptedBase64: String, encodingAESKey: String, corpID: String) throws -> String {
        guard let raw = Data(base64Encoded: encryptedBase64) else {
            throw ExternalIMAdapterError.malformed("Encrypt is not Base64")
        }
        let key: Data
        do { key = try ExternalIMAES.key(from: encodingAESKey) }
        catch { throw ExternalIMAdapterError.missingSecret("EncodingAESKey") }
        let padded: Data
        do { padded = try ExternalIMAES.decrypt(raw, key: key) }
        catch { throw ExternalIMAdapterError.refused("AES 解密失败 / AES decryption failed") }
        // WeCom pads the plaintext to a 32-byte boundary *after* the CorpID, so
        // the pad has to come off before the suffix can equal the CorpID.
        guard let plain = ExternalIMAES.unpad(padded), plain.count >= 20 else {
            throw ExternalIMAdapterError.malformed("payload shorter than its header")
        }
        let length = plain.dropFirst(16).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let start = 20
        let end = start + Int(length)
        guard end <= plain.count else { throw ExternalIMAdapterError.malformed("declared length exceeds payload") }
        let message = plain.subdata(in: start..<end)
        let suffix = plain.subdata(in: end..<plain.count)
        guard let receiveID = String(data: suffix, encoding: .utf8),
              Digest.matches(receiveID, corpID) else {
            throw ExternalIMAdapterError.refused("CorpID 与解密结果不符 / the decrypted CorpID does not match")
        }
        guard let text = String(data: message, encoding: .utf8) else {
            throw ExternalIMAdapterError.malformed("decrypted message is not UTF-8")
        }
        return text
    }

    /// URL verification. WeCom sends an encrypted `echostr`; the node answers
    /// its plaintext only after the same signature check a message would get.
    public static func verifiedEcho(
        query: [String: String],
        corpID: String,
        callbackToken: String,
        encodingAESKey: String
    ) throws -> String {
        guard let encrypted = query["echostr"],
              let timestamp = query["timestamp"],
              let nonce = query["nonce"],
              let signature = query["msg_signature"] else {
            throw ExternalIMAdapterError.refused("缺少回调签名参数 / callback signature parameters are missing")
        }
        guard verifyCallbackSignature(
            token: callbackToken, timestamp: timestamp, nonce: nonce,
            encrypted: encrypted, signature: signature
        ) else {
            throw ExternalIMAdapterError.refused("msg_signature 无效 / msg_signature is invalid")
        }
        return try decryptPayload(encrypted, encodingAESKey: encodingAESKey, corpID: corpID)
    }

    public func parseCallback(
        body: String,
        query: [String: String],
        corpID: String,
        callbackToken: String,
        encodingAESKey: String
    ) throws -> [ExternalIMInboundMessage] {
        guard let bodyData = body.data(using: .utf8),
              let envelope = ExternalIMXMLFields.parse(bodyData),
              let encrypted = envelope["Encrypt"], !encrypted.isEmpty else {
            throw ExternalIMAdapterError.refused("只接受安全模式加密回调 / only secure-mode encrypted callbacks are accepted")
        }
        guard let timestamp = query["timestamp"],
              let nonce = query["nonce"],
              let signature = query["msg_signature"] else {
            throw ExternalIMAdapterError.refused("缺少 msg_signature / msg_signature is missing")
        }
        guard Self.verifyCallbackSignature(
            token: callbackToken, timestamp: timestamp, nonce: nonce,
            encrypted: encrypted, signature: signature
        ) else {
            throw ExternalIMAdapterError.refused("msg_signature 无效 / msg_signature is invalid")
        }
        let decrypted = try Self.decryptPayload(encrypted, encodingAESKey: encodingAESKey, corpID: corpID)
        guard let data = decrypted.data(using: .utf8),
              let fields = ExternalIMXMLFields.parse(data) else {
            throw ExternalIMAdapterError.malformed("decrypted callback is not XML")
        }
        guard fields["MsgType"] == "text",
              let content = fields["Content"], !content.isEmpty,
              let from = fields["FromUserName"], !from.isEmpty else {
            return []
        }
        let stamp = Int(fields["CreateTime"] ?? "")
            .map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? clock.now
        return [ExternalIMInboundMessage(
            platform: .wecom,
            conversation: from,
            sender: from,
            messageID: fields["MsgId"] ?? UUID().uuidString,
            text: content,
            receivedAt: stamp
        )]
    }

    public func accessToken(corpID: String, corpSecret: String) async throws -> String {
        let url = try ExternalIMPolicy.url(
            platform: .wecom,
            path: "/cgi-bin/gettoken",
            query: [
                URLQueryItem(name: "corpid", value: corpID),
                URLQueryItem(name: "corpsecret", value: corpSecret)
            ]
        )
        let response = try await perform(ExternalIMHTTPRequest(method: "GET", url: url))
        guard let object = response.jsonObject() else {
            throw ExternalIMAdapterError.malformed("gettoken is not JSON")
        }
        let code = ExternalIMWire.int(object["errcode"]) ?? -1
        guard code == 0, let token = object["access_token"] as? String else {
            throw ExternalIMAdapterError.api(ExternalIMWire.string(object["errmsg"]) ?? "errcode \(code)")
        }
        return token
    }

    public func sendMessage(
        accessToken: String,
        agentID: String,
        to userID: String,
        text: String
    ) async throws -> String {
        let url = try ExternalIMPolicy.url(
            platform: .wecom,
            path: "/cgi-bin/message/send",
            query: [URLQueryItem(name: "access_token", value: accessToken)]
        )
        guard let agent = Int(agentID) else { throw ExternalIMAdapterError.missingSecret("agentID") }
        let body = try ExternalIMWire.json([
            "touser": userID,
            "msgtype": "text",
            "agentid": agent,
            "text": ["content": text],
            "safe": 0
        ])
        let response = try await perform(ExternalIMHTTPRequest(
            method: "POST",
            url: url,
            headers: ["Content-Type": "application/json"],
            body: body
        ))
        guard let object = response.jsonObject() else {
            throw ExternalIMAdapterError.malformed("message/send is not JSON")
        }
        let code = ExternalIMWire.int(object["errcode"]) ?? -1
        guard code == 0 else {
            throw ExternalIMAdapterError.api(ExternalIMWire.string(object["errmsg"]) ?? "errcode \(code)")
        }
        return ExternalIMWire.string(object["msgid"]) ?? "sent"
    }

    private func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse {
        let response = try await transport.perform(request)
        guard (200..<300).contains(response.status) else { throw ExternalIMAdapterError.http(response.status) }
        return response
    }
}
