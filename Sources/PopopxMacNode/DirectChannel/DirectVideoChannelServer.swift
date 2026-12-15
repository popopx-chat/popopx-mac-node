//
//  DirectVideoChannelServer.swift
//  PopopxMacNode — minimal POSIX HTTP/1.1 front for DirectVideoChannelService.
//
//  One thread accepts on the LAN port, one bounded task per connection parses
//  one request (Connection: close) and writes one reply. Query strings never
//  enter logs; the service itself owns all authentication and routing.
//

import Foundation
import Darwin

public final class DirectVideoChannelServer: @unchecked Sendable {
    public static let maximumHeaderBytes = 32 * 1024
    public static let maximumBodyBytes = 8 * 1024 * 1024

    private let service: DirectVideoChannelService
    private let host: String
    private let requestedPort: UInt16
    private let logger: (@Sendable (String) -> Void)?
    private let acceptQueue = DispatchQueue(label: "popopx.direct-channel.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(
        label: "popopx.direct-channel.workers",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var boundPort: UInt16 = 0
    private var running = false

    public init(
        service: DirectVideoChannelService,
        host: String = "0.0.0.0",
        port: UInt16 = 18_920,
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        self.service = service
        self.host = host
        self.requestedPort = port
        self.logger = logger
    }

    deinit {
        stop()
    }

    public var actualPort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return boundPort
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// Binds and starts accepting. Returns the actual bound port (useful when
    /// the caller passed port 0 for an ephemeral test port).
    @discardableResult
    public func start() throws -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        if running { return boundPort }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ChannelFailure.unavailable("direct channel server socket() failed (errno \(errno))")
        }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requestedPort.bigEndian
        guard Self.resolveIPv4(host: host, into: &address.sin_addr) else {
            close(fd)
            throw ChannelFailure.invalid("direct channel bind host is not an IPv4 address: \(host)")
        }
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            throw ChannelFailure.unavailable("direct channel server bind \(host):\(requestedPort) failed (errno \(code))")
        }
        guard listen(fd, 64) == 0 else {
            let code = errno
            close(fd)
            throw ChannelFailure.unavailable("direct channel server listen failed (errno \(code))")
        }
        var bound = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(fd, sockaddrPointer, &boundLength)
            }
        }
        let resolvedPort = nameResult == 0 ? UInt16(bigEndian: bound.sin_port) : requestedPort
        listenFD = fd
        boundPort = resolvedPort
        running = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop(fd)
        }
        logger?("direct channel listening on \(host):\(resolvedPort)")
        return resolvedPort
    }

    public func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        let wasRunning = running
        running = false
        lock.unlock()
        guard wasRunning || fd >= 0 else { return }
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        logger?("direct channel stopped")
    }

    // MARK: Accept / serve

    private func acceptLoop(_ fd: Int32) {
        while true {
            var peer = sockaddr_in()
            var peerLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &peer) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    accept(fd, sockaddrPointer, &peerLength)
                }
            }
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            guard isRunning else {
                close(client)
                break
            }
            configureClientSocket(client)
            workerQueue.async { [weak self] in
                self?.serve(client)
            }
            if !isRunning { break }
        }
    }

    private func configureClientSocket(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        let request: HTTPRequest
        do {
            request = try readRequest(client)
        } catch let failure as HTTPParseFailure {
            let reply = DirectHTTPReply.error(
                failure.status,
                failure.code,
                detail: failure.detail,
                headers: failure.headers
            )
            writeReply(reply, method: "", to: client)
            return
        } catch {
            return
        }
        let semaphore = DispatchSemaphore(value: 0)
        let box = ReplyBox()
        Task {
            let reply = await self.service.handle(
                method: request.method,
                target: request.target,
                headers: request.headers,
                body: request.body
            )
            box.set(reply)
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 20) == .timedOut {
            let timeoutReply = DirectHTTPReply.error(504, "direct_channel_timeout")
            writeReply(timeoutReply, method: request.method, to: client)
            return
        }
        guard let reply = box.get() else {
            let failureReply = DirectHTTPReply.error(500, "direct_channel_unavailable")
            writeReply(failureReply, method: request.method, to: client)
            return
        }
        writeReply(reply, method: request.method, to: client)
    }

    private final class ReplyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: DirectHTTPReply?

        func set(_ reply: DirectHTTPReply) {
            lock.lock()
            value = reply
            lock.unlock()
        }

        func get() -> DirectHTTPReply? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    // MARK: Request parsing

    private struct HTTPRequest {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data
    }

    private struct HTTPParseFailure: Error {
        let status: Int
        let code: String
        let detail: String
        let headers: [String: String]

        init(status: Int, code: String, detail: String = "", headers: [String: String] = [:]) {
            self.status = status
            self.code = code
            self.detail = detail
            self.headers = headers
        }
    }

    private func readRequest(_ fd: Int32) throws -> HTTPRequest {
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while headerEnd == nil {
            if buffer.count > Self.maximumHeaderBytes {
                throw HTTPParseFailure(status: 431, code: "headers_too_large")
            }
            let count = recv(fd, &chunk, chunk.count, 0)
            if count < 0 {
                if errno == EINTR { continue }
                throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "read failed")
            }
            if count == 0 {
                throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "connection closed before headers")
            }
            buffer.append(contentsOf: chunk[0..<count])
            headerEnd = buffer.range(of: Data("\r\n\r\n".utf8))
            if headerEnd == nil, buffer.count > Self.maximumHeaderBytes {
                throw HTTPParseFailure(status: 431, code: "headers_too_large")
            }
        }
        guard let headerRange = headerEnd else {
            throw HTTPParseFailure(status: 400, code: "invalid_request")
        }
        if headerRange.lowerBound > Self.maximumHeaderBytes {
            throw HTTPParseFailure(status: 431, code: "headers_too_large")
        }
        let headerData = buffer.subdata(in: 0..<headerRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "headers are not UTF-8")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "missing request line")
        }
        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard requestParts.count == 3 else {
            throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "malformed request line")
        }
        let method = String(requestParts[0])
        let target = String(requestParts[1])
        let version = String(requestParts[2])
        guard !method.isEmpty, method.count <= 16,
              method.unicodeScalars.allSatisfy({ $0.value >= 0x41 && $0.value <= 0x5A }),
              version == "HTTP/1.1" || version == "HTTP/1.0",
              !target.isEmpty, target.count <= 4_096,
              !target.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "unsupported request line")
        }
        var headers: [String: String] = [:]
        if lines.count > 1 {
            for line in lines.dropFirst() {
                if line.isEmpty { continue }
                if line.hasPrefix(" ") || line.hasPrefix("\t") {
                    throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "folded headers are refused")
                }
                guard let colon = line.firstIndex(of: ":") else {
                    throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "malformed header")
                }
                let name = String(line[..<colon])
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, name.count <= 128,
                      !name.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F || $0 == ":" }) else {
                    throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "malformed header name")
                }
                if value.unicodeScalars.contains(where: { $0.value == 0x0D || $0.value == 0x0A || $0.value == 0x00 }) {
                    throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "malformed header value")
                }
                if headers.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                    throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "duplicate header")
                }
                headers[name] = value
            }
        }
        if headers.keys.contains(where: { $0.caseInsensitiveCompare("Transfer-Encoding") == .orderedSame }) {
            throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "chunked request bodies are not accepted")
        }
        var contentLength = 0
        if let lengthName = headers.keys.first(where: { $0.caseInsensitiveCompare("Content-Length") == .orderedSame }),
           let rawLength = headers[lengthName] {
            guard let parsed = Int(rawLength), parsed >= 0 else {
                throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "invalid Content-Length")
            }
            guard parsed <= Self.maximumBodyBytes else {
                throw HTTPParseFailure(status: 413, code: "payload_too_large")
            }
            contentLength = parsed
        }
        let bodyStart = headerRange.upperBound
        var body = buffer.count > bodyStart ? buffer.subdata(in: bodyStart..<buffer.count) : Data()
        if body.count > contentLength {
            body = body.subdata(in: 0..<contentLength)
        }
        while body.count < contentLength {
            let needed = min(chunk.count, contentLength - body.count)
            let count = recv(fd, &chunk, needed, 0)
            if count < 0 {
                if errno == EINTR { continue }
                throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "body read failed")
            }
            if count == 0 { break }
            body.append(contentsOf: chunk[0..<count])
        }
        if body.count != contentLength {
            throw HTTPParseFailure(status: 400, code: "invalid_request", detail: "incomplete request body")
        }
        return HTTPRequest(method: method, target: target, headers: headers, body: body)
    }

    // MARK: Reply writing

    private func writeReply(_ reply: DirectHTTPReply, method: String, to fd: Int32) {
        var headers = reply.headers
        headers["Content-Length"] = "\(reply.body.count)"
        headers["Connection"] = "close"
        var head = "HTTP/1.1 \(reply.status) \(Self.reasonPhrase(reply.status))\r\n"
        for key in headers.keys.sorted() {
            let cleanKey = key.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            let cleanValue = (headers[key] ?? "")
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
            head += "\(cleanKey): \(cleanValue)\r\n"
        }
        head += "\r\n"
        var payload = Data(head.utf8)
        if method.uppercased() != "HEAD" {
            payload.append(reply.body)
        }
        writeAll(fd, payload)
    }

    private func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let count = send(fd, base.advanced(by: written), raw.count - written, 0)
                if count < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if count == 0 { return }
                written += count
            }
        }
    }

    private static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 410: return "Gone"
        case 413: return "Payload Too Large"
        case 416: return "Range Not Satisfiable"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return "Response"
        }
    }

    private static func resolveIPv4(host: String, into address: inout in_addr) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "0.0.0.0" {
            address = in_addr(s_addr: INADDR_ANY)
            return true
        }
        if trimmed == "localhost" {
            address = in_addr(s_addr: inet_addr("127.0.0.1"))
            return true
        }
        if inet_pton(AF_INET, trimmed, &address) == 1 {
            return true
        }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(trimmed, nil, &hints, &result)
        guard status == 0, let first = result else { return false }
        defer { freeaddrinfo(result) }
        var found = false
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            if current.pointee.ai_family == AF_INET, let sockaddrPointer = current.pointee.ai_addr {
                let sinPointer = UnsafeRawPointer(sockaddrPointer).assumingMemoryBound(to: sockaddr_in.self)
                address = sinPointer.pointee.sin_addr
                found = true
                break
            }
            cursor = current.pointee.ai_next
        }
        return found
    }
}
