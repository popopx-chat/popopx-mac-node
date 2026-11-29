//
//  ExternalIMTransport.swift
//  PopopxMacNode — the I/O seam for the three official IM adapters.
//
//  Same discipline as `CalDavTransport`: an ephemeral session with no cache, no
//  cookies, no credential storage and no redirect, and a byte ceiling enforced
//  while the body arrives. A fake conforming to `ExternalIMTransport` can drive
//  every adapter in a test without a socket.
//

import Foundation

public struct ExternalIMHTTPRequest: Sendable, Equatable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    public var timeout: TimeInterval

    public init(
        method: String,
        url: URL,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 15
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }
}

public struct ExternalIMHTTPResponse: Sendable, Equatable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }

    public var text: String { String(data: body, encoding: .utf8) ?? "" }

    public func jsonObject() -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

public enum ExternalIMHTTPError: Error, Equatable, CustomStringConvertible {
    case timedOut
    case connectFailed(Int32)
    case httpStatus(Int)
    case responseTooLarge(Int)
    case transport(Int32)

    public var description: String {
        switch self {
        case .timedOut: return "官方 API 超时 / the official API timed out"
        case let .connectFailed(code): return "无法连接官方 API / cannot reach the official API (\(code))"
        case let .httpStatus(code): return "官方 API 返回 HTTP \(code)"
        case let .responseTooLarge(limit): return "响应超过 \(limit) 字节上限 / the response exceeded \(limit) bytes"
        case let .transport(code): return "网络错误 / network error (\(code))"
        }
    }
}

public protocol ExternalIMTransport: Sendable {
    func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse
}

public struct URLSessionExternalIMTransport: ExternalIMTransport, @unchecked Sendable {
    public static let maximumResponseBytes = 1024 * 1024

    private let session: URLSession
    private let reader: ExternalIMReadDelegate

    public init(timeout: TimeInterval = 15, maximumResponseBytes: Int = URLSessionExternalIMTransport.maximumResponseBytes) {
        let ceiling = max(4 * 1024, maximumResponseBytes)
        let seconds = max(1, timeout)
        let reader = ExternalIMReadDelegate(ceiling: ceiling)
        self.reader = reader
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = seconds
        configuration.timeoutIntervalForResource = seconds
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpAdditionalHeaders = nil
        configuration.urlCredentialStorage = nil
        configuration.httpMaximumConnectionsPerHost = 2
        self.session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
    }

    public func perform(_ request: ExternalIMHTTPRequest) async throws -> ExternalIMHTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = request.timeout
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        do {
            return try await reader.load(urlRequest, using: session)
        } catch let failure as ExternalIMHTTPError {
            throw failure
        } catch {
            throw Self.classify(error)
        }
    }

    public func invalidate() {
        session.finishTasksAndInvalidate()
    }

    static func classify(_ error: Error) -> ExternalIMHTTPError {
        let failure = error as NSError
        guard failure.domain == NSURLErrorDomain else { return .transport(Int32(failure.code)) }
        switch failure.code {
        case NSURLErrorCancelled: return .transport(Int32(failure.code))
        case NSURLErrorTimedOut: return .timedOut
        case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
             NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed,
             NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
            return .connectFailed(Int32(failure.code))
        default:
            return .transport(Int32(failure.code))
        }
    }
}

private final class ExternalIMReadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Load {
        var body = Data()
        var overflowed = false
        var status = 0
    }

    private let ceiling: Int
    private let lock = NSLock()
    private var loads: [Int: Load] = [:]
    private var waiters: [Int: CheckedContinuation<ExternalIMHTTPResponse, Error>] = [:]

    init(ceiling: Int) {
        self.ceiling = ceiling
        super.init()
    }

    func load(_ request: URLRequest, using session: URLSession) async throws -> ExternalIMHTTPResponse {
        let task = session.dataTask(with: request)
        let identifier = task.taskIdentifier
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ExternalIMHTTPResponse, Error>) in
                lock.lock()
                loads[identifier] = Load()
                waiters[identifier] = continuation
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        var load = loads[dataTask.taskIdentifier] ?? Load()
        load.status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if response.expectedContentLength > Int64(ceiling) { load.overflowed = true }
        loads[dataTask.taskIdentifier] = load
        lock.unlock()
        completionHandler(load.overflowed ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard var load = loads[dataTask.taskIdentifier] else { return }
        if load.body.count + data.count > ceiling {
            load.overflowed = true
            loads[dataTask.taskIdentifier] = load
            dataTask.cancel()
            return
        }
        load.body.append(data)
        loads[dataTask.taskIdentifier] = load
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let load = loads.removeValue(forKey: task.taskIdentifier) ?? Load()
        let waiter = waiters.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let waiter else { return }
        if load.overflowed {
            waiter.resume(throwing: ExternalIMHTTPError.responseTooLarge(ceiling))
            return
        }
        if let error {
            waiter.resume(throwing: URLSessionExternalIMTransport.classify(error))
            return
        }
        waiter.resume(returning: ExternalIMHTTPResponse(status: load.status, body: load.body))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
