//
//  ENGNet.swift
//  PopopxMacNode — shared engine support, extracted from
//  TenBusinessEngines.swift (P1-01). Behaviour is unchanged.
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

// MARK: - Plain HTTP for non-model traffic

/// The only network path in this file that is not a model call.
///
/// Two things are enforced here rather than at each call site: the scheme must be
/// `http`/`https` (a `file://` or `ftp://` string arriving from a feed list or a
/// webhook config must not become a local read), and the response is capped so a
/// hostile or misconfigured endpoint cannot exhaust the node's memory. The
/// sentinel path uses `post` and is deliberately time-bounded — a lockdown must
/// not wait on somebody's home-automation server.
public enum ENGNet {
    public struct Response: Sendable {
        public let status: Int
        public let data: Data
        public let mime: String?
    }

    public enum NetError: Error, Equatable {
        case unsupportedScheme(String)
        case server(Int)
        case transport(String)
        case tooLarge(Int)
    }

    private static func session(timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 2
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = ["User-Agent": "POPOPX-Mac-Node/\(NodeVersion.current.semanticString)"]
        return URLSession(configuration: configuration, delegate: nil, delegateQueue: nil)
    }

    static func url(_ text: String) -> URL? {
        guard let candidate = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = candidate.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              candidate.host != nil else { return nil }
        return candidate
    }

    public static func get(_ text: String, timeout: TimeInterval = 10, accept: String = "application/rss+xml, application/xml, text/xml, */*", maxBytes: Int = 3_000_000) async -> Result<Response, NetError> {
        guard let target = url(text) else { return .failure(.unsupportedScheme(String(text.prefix(60)))) }
        var request = URLRequest(url: target)
        request.timeoutInterval = timeout
        request.setValue(accept, forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session(timeout: timeout).data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.transport("no HTTP response"))
            }
            guard (200...299).contains(http.statusCode) else { return .failure(.server(http.statusCode)) }
            guard data.count <= maxBytes else { return .failure(.tooLarge(data.count)) }
            return .success(Response(status: http.statusCode, data: data, mime: http.mimeType))
        } catch let error as NetError {
            return .failure(error)
        } catch {
            return .failure(.transport(String(describing: error).prefix(160).description))
        }
    }

    public static func post(
        _ text: String,
        body: Data,
        headers: [String: String],
        timeout: TimeInterval = 1.5
    ) async -> Result<Response, NetError> {
        guard let target = url(text) else { return .failure(.unsupportedScheme(String(text.prefix(60)))) }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        do {
            let (data, response) = try await session(timeout: timeout).data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.transport("no HTTP response"))
            }
            return .success(Response(status: http.statusCode, data: data, mime: http.mimeType))
        } catch {
            return .failure(.transport(String(describing: error).prefix(160).description))
        }
    }
}
