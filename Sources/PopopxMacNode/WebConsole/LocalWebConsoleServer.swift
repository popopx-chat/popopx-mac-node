//
//  LocalWebConsoleServer.swift
//  PopopxMacNode — module 2: the loopback web console.
//
//  A hand-rolled HTTP/1.1 + Server-Sent-Events server on `Network.framework`
//  `NWListener`, bound to the loopback interface only, plus the complete
//  single-page wizard (Dark OLED glass, 中文 / EN) inlined as one Swift string
//  constant. Zero third-party dependencies, zero build steps, zero external
//  assets: the browser talks to this file and nothing else.
//
//  Design rules that hold the whole file together:
//
//  * The server owns no business state. Everything readable or mutable goes
//    through the frozen `NodeConsoleFacade` protocol, so the console can be
//    unit-tested against a fake facade and swapped without touching a route.
//  * The HTML is a static document. No Swift value is ever interpolated into it;
//    every number, label, path and QR payload arrives over the API. That keeps
//    the content-security-policy honest and keeps the template free of secrets.
//  * Parsing is incremental. TCP hands us arbitrary segments, so the request
//    parser is a state machine fed per `received` callback and never assumes one
//    read equals one request.
//  * Teardown is explicit. Every SSE connection owns a cancellable pump task and
//    an `AsyncStream.Continuation` that is `finish()`ed on drop, close or stop,
//    so the hub subscription (and its `onTermination` detach) can never leak.
//

import Foundation
import Network
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Console error surface

/// Errors the console can produce on its own, and the HTTP status each one maps
/// to. Facade errors are reported through the JSON `error` field instead,
/// because the browser never sees a Swift `Error`.
public enum WEBConsoleError: Error, Equatable, Sendable {
    case unauthorized
    /// Too many failed authentications in a row. `retryAfter` is whole seconds
    /// for the `Retry-After` header; the credential is not even evaluated
    /// while the window is open.
    case rateLimited(retryAfter: Int)
    /// A `Host` or `Origin` that is not a loopback name. The console serves
    /// 127.0.0.1 only, so any other authority reached it through a rewritten
    /// DNS answer (rebinding) or a hostile cross-origin request.
    case foreignAuthority(String)
    case notFound(String)
    case addressNotLoopback(String)
    case portOutOfRange
    case listenerFailed(String)
    case notListening
    case alreadyListening
    case payloadTooLarge(limitBytes: Int, neededBytes: Int)
    case missingContentLength
    case malformedHeaders
    case oversizedHead(limitBytes: Int)
    case unsupportedEncoding(String)
    case targetTooLong(limitBytes: Int)
    case emptyBody
    case undecodableBody(typeName: String)
    case unsupportedMethod(String)
    case noPairingOffer
    case unknownEngine(String)
    case badEngine(String)
    /// A configuration document the node refused to import — not an export of
    /// this format, a schema newer than this build supports, or a document that
    /// failed validation. Always 400: the uploaded body is the problem.
    case configurationRefused(String)
    /// An external Agent Host presented a lease that does not authorize this
    /// request. Always 403: expiry, revocation and an out-of-scope engine are
    /// distinct messages but the same wall.
    case leaseRefused(String)
    /// The P2 agent pipeline refused on a security gate: a denied or expired
    /// approval, a replay, a revoked grant or a read-only ledger. Always 403.
    case agentRefused(String)
    /// A session-cookie-authenticated mutation did not echo the synchronizer
    /// token embedded in the served page. Always 403: the cookie alone is
    /// ambient and a cross-site form can replay it; an explicit bearer
    /// credential is exempt.
    case csrfRefused(String)
    /// A keyed retry that is not safe to run again (in-flight duplicate, unsafe
    /// repeated side effect) or a rejected schedule. Always 409.
    case agentConflict(String)
    /// The engine itself failed or timed out under the pipeline. 502.
    case agentFailed(String)
    /// No agent pipeline is assembled in this build. 503.
    case agentUnavailable(String)
    /// No mesh runtime is assembled in this build. 503.
    case meshUnavailable(String)
    /// The mesh runtime or one of its security gates refused. 403.
    case meshRefused(String)
    /// The mesh request itself was malformed or named something unknown. 400.
    case meshInvalid(String)
    /// No PAP v1 worker is assembled in this build. 503.
    case papUnavailable(String)
    /// The PAP envelope or one of its security gates refused (bad signature,
    /// unregistered sender, refused callback URL). 403.
    case papRefused(String)
    /// The PAP envelope itself was malformed, replayed, or named a capability
    /// this node does not execute. 400.
    case papInvalid(String)
    /// No first-run onboarding context is assembled in this build. 503.
    case onboardingUnavailable(String)
    /// POPOPX Channels refused or failed. The channel service already
    /// classifies each failure, so status and message come straight from it
    /// (503/404/400/403/409/413/416/500).
    case channels(ChannelFailure)
    /// No WebSocket endpoint exists on this server. Any `Upgrade` request is
    /// refused before a route runs; always 400 after admission and recorded in
    /// the console security audit log.
    case websocketUnsupported(String)
    case sendFailed(String)
    case connectionClosed
    case writerClosed

    var httpStatus: Int {
        switch self {
        case .unauthorized: return 401
        case .rateLimited: return 429
        case .foreignAuthority: return 403
        case .notFound: return 404
        case .payloadTooLarge: return 413
        case .missingContentLength: return 411
        case .unsupportedEncoding: return 501
        case .targetTooLong: return 414
        case .oversizedHead: return 400
        case .malformedHeaders, .emptyBody, .undecodableBody, .unknownEngine, .badEngine,
             .configurationRefused, .websocketUnsupported: return 400
        case .unsupportedMethod: return 405
        case .notListening: return 503
        case .noPairingOffer, .alreadyListening: return 409
        case .leaseRefused: return 403
        case .agentRefused: return 403
        case .csrfRefused: return 403
        case .agentConflict: return 409
        case .agentFailed: return 502
        case .agentUnavailable: return 503
        case .meshUnavailable: return 503
        case .meshRefused: return 403
        case .meshInvalid: return 400
        case .papUnavailable: return 503
        case .papRefused: return 403
        case .papInvalid: return 400
        case .onboardingUnavailable: return 503
        case .channels(let failure): return failure.httpStatus
        case .addressNotLoopback, .portOutOfRange, .listenerFailed, .sendFailed,
             .connectionClosed, .writerClosed: return 500
        }
    }

    var clientMessage: String {
        switch self {
        case .unauthorized:
            return "Missing or expired console session. Open the console from the app's menu bar, or send the \(NodeWire.consoleTokenHeader) header."
        case .rateLimited(let retryAfter):
            return "Too many failed console authentications. Retry in \(retryAfter) seconds."
        case .foreignAuthority(let detail):
            return "Refusing a request for a non-loopback authority (\(detail))"
        case .notFound(let path):
            return "No console route at \(path)"
        case .addressNotLoopback(let detail):
            return "Refusing to serve outside loopback: \(detail)"
        case .portOutOfRange:
            return "Console port must be non-zero"
        case .listenerFailed(let detail):
            return "Console listener failed: \(detail)"
        case .notListening:
            return "Console is not listening yet"
        case .alreadyListening:
            return "Console is already listening"
        case .payloadTooLarge(let limit, let needed):
            return "Request body exceeds the \(limit) byte cap (declared \(needed))"
        case .missingContentLength:
            return "This request must carry a Content-Length header"
        case .malformedHeaders:
            return "Malformed HTTP request head"
        case .oversizedHead(let limit):
            return "Request head exceeds the \(limit) byte cap"
        case .unsupportedEncoding(let value):
            return "Transfer encoding \(value) is not supported: the console speaks identity only"
        case .targetTooLong(let limit):
            return "Request target exceeds the \(limit) byte cap"
        case .emptyBody:
            return "Request body is empty"
        case .undecodableBody(let typeName):
            return "Request body is not valid \(typeName) JSON"
        case .unsupportedMethod(let method):
            return "Method \(method) is not allowed on this route"
        case .noPairingOffer:
            return "The node has no pairing offer to serve yet"
        case .unknownEngine(let value):
            return "Unknown engine identifier: \(value)"
        case .badEngine(let detail):
            return "Malformed engine request: \(detail)"
        case .configurationRefused(let detail):
            return "Configuration import refused: \(detail)"
        case .leaseRefused(let detail):
            return "Lease refused (403): \(detail)"
        case .agentRefused(let detail):
            return "Agent pipeline refused (403): \(detail)"
        case .csrfRefused(let detail):
            return "Cookie session refused (403): \(detail). Reload the console page so it can embed a fresh synchronizer token."
        case .agentConflict(let detail):
            return "Agent pipeline conflict (409): \(detail)"
        case .agentFailed(let detail):
            return "Agent engine failed (502): \(detail)"
        case .agentUnavailable(let detail):
            return "Agent pipeline unavailable (503): \(detail)"
        case .meshUnavailable(let detail):
            return "Mesh runtime unavailable (503): \(detail)"
        case .meshRefused(let detail):
            return "Mesh refused (403): \(detail)"
        case .meshInvalid(let detail):
            return "Mesh request refused (400): \(detail)"
        case .papUnavailable(let detail):
            return "PAP worker unavailable (503): \(detail)"
        case .papRefused(let detail):
            return "PAP envelope refused (403): \(detail)"
        case .papInvalid(let detail):
            return "PAP envelope refused (400): \(detail)"
        case .onboardingUnavailable(let detail):
            return "First-run onboarding unavailable (503): \(detail)"
        case .channels(let failure):
            return failure.description
        case .websocketUnsupported(let detail):
            return "No WebSocket endpoint on this console (400): \(detail). The node-owned channel is the SSE stream at \(ConsoleRoute.events)."
        case .sendFailed(let detail):
            return "Write failed: \(detail)"
        case .connectionClosed, .writerClosed:
            return "Connection closed"
        }
    }
}

// MARK: - HTTP request value

/// One fully parsed request: head plus buffered body. Produced only by
/// `LocalWebConsoleServer.WEBWireParser`.
struct WEBHTTPRequest {
    let method: String
    let target: String
    let path: String
    let query: [URLQueryItem]
    let version: String
    let headers: [String: String]
    let body: Data

    /// `true` unless the client asked us to hang up, or is HTTP/1.0 without an
    /// explicit `Connection: keep-alive`.
    let keepAliveWanted: Bool

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    /// True when the client asks for a protocol switch (`Upgrade: …` with a
    /// non-empty value, or `Connection: upgrade`). This server has no
    /// WebSocket/HTTP2 endpoint, so every such request is refused before any
    /// route runs — see `LocalWebConsoleServer.refuseUpgrade(_:)`.
    var isUpgradeRequest: Bool {
        if let upgrade = header("Upgrade"), !upgrade.trimmingCharacters(in: .whitespaces).isEmpty {
            return true
        }
        let connection = header("Connection")?.lowercased() ?? ""
        return connection.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "upgrade" }
    }

    func queryValue(_ name: String) -> String? {
        query.first { $0.name == name }?.value
    }

    /// A request line longer than the cap cannot be echoed into a log, so this
    /// summary is deliberately method + path only.
    var summary: String {
        "\(method) \(path)"
    }
}

// MARK: - Response envelope

/// A response as it will go on the wire. Security headers are stamped by
/// `LocalWebConsoleServer.response(...)` so no route can forget one.
struct WEBHTTPResponse {
    let status: Int
    let reason: String
    let typeHeader: String?
    let headers: [(String, String)]
    let body: Data?

    /// `true` when the body must not be written (HEAD, 204, 304).
    var suppressBody: Bool {
        status == 204 || status == 304
    }

    var contentLength: Int { body?.count ?? 0 }

    static func empty(status: Int, reason: String, headers: [(String, String)] = []) -> WEBHTTPResponse {
        WEBHTTPResponse(status: status, reason: reason, typeHeader: nil, headers: headers, body: nil)
    }
}

// MARK: - Console SPA document

/// The entire wizard: HTML, CSS and vanilla ES2020 in one static document.
///
/// The literal is a raw multiline string (`#"""`), so JavaScript `$` + `{`,
/// regex backslashes and CSS escapes survive verbatim without a single Swift
/// escape sequence. The one substitution made on it is `/*PPX_LANGS*/[]`, and
/// its replacement is derived from `ConsoleLanguage.displayOrder` — a constant
/// of the binary, not of the machine — so the page is still byte-identical on
/// every launch, which is what makes the CSP below defensible.
enum WEBConsoleHTML {
    /// The console's language picker is generated rather than typed out again
    /// in JavaScript: `ConsoleLanguage` mirrors the POPOPX iOS app's
    /// `knownRegions`, and emitting it from Swift is what guarantees the phone
    /// and the node can never offer two different lists.
    /// `catalog` is computed by Swift rather than guessed in JavaScript, so the
    /// page and the node cannot disagree about which language reads which table.
    static let localeRegistryJavaScript: String = "[" + ConsoleLanguage.displayOrder.map { item in
        "{code:\"\(jsLiteral(item.rawValue))\",name:\"\(jsLiteral(item.nativeName))\",catalog:\"\(jsLiteral(item.catalogKey))\"}"
    }.joined(separator: ",") + "]"

    /// The model picker is generated from `ModelCatalog` rather than retyped in
    /// JavaScript, so the page can never offer a model the node will not resolve,
    /// and the copy travels as the same `Zh`/`Hant`/`En` triple the snapshot uses
    /// for engine names. Numbers stay numbers: the thresholds are the same integers
    /// `LLMModelOption.admission(memoryGB:)` compares against.
    static let modelRegistryJavaScript: String = {
        /// One object literal per entry. Joining the fields alone would emit
        /// `models:[a:1,b:2,...]`, which is a syntax error and takes the entire
        /// console script down with it.
        func entry(_ fields: [String]) -> String { "{" + fields.joined(separator: ",") + "}" }
        let models = ModelCatalog.options.map { option in
            entry([
                "id:\"\(jsLiteral(option.id))\"",
                "ref:\"\(jsLiteral(option.ollamaRef))\"",
                "name:\"\(jsLiteral(option.displayName))\"",
                "quant:\"\(jsLiteral(option.quantization))\"",
                "params:\(option.parameterBillions.map { String($0) } ?? "null")",
                "weight:\(option.weightGigabytes)",
                "ctx:\(option.contextOverheadGB)",
                "rec:\(option.recommendedMemoryGB)",
                "co:\(option.coResidentMemoryGB)",
                "swap:\(option.swapWarningMemoryGB)",
                "pull:\"\(jsLiteral(option.pullCommand(for: option.ollamaRef)))\"",
                "hint:\"\(jsLiteral(option.ggufCreateHint ?? ""))\"",
                "noteZh:\"\(jsLiteral(option.noteZh))\"",
                "noteHant:\"\(jsLiteral(TraditionalChinese.render(option.noteZh)))\"",
                "noteEn:\"\(jsLiteral(option.noteEn))\""
            ])
        }
        let admission = ModelAdmission.allCases.map { verdict in
            entry([
                "key:\"\(verdict.rawValue)\"",
                "zh:\"\(jsLiteral(verdict.titleZh))\"",
                "hant:\"\(jsLiteral(TraditionalChinese.render(verdict.titleZh)))\"",
                "en:\"\(jsLiteral(verdict.titleEn))\""
            ])
        }
        return "{models:[\(models.joined(separator: ","))],admission:[\(admission.joined(separator: ","))]}"
    }()

    /// The mail provider presets are generated from `MailProviderPresets` for the
    /// same reason the model list is: the page must not offer a template the node
    /// would refuse. Ports stay numbers, and the app-password hint and the honest
    /// port note travel in all three scripts.
    static let mailPresetRegistryJavaScript: String = {
        func entry(_ fields: [String]) -> String { "{" + fields.joined(separator: ",") + "}" }
        let rows = MailProviderPresets.all.map { preset in
            entry([
                "id:\"\(jsLiteral(preset.id))\"",
                "name:\"\(jsLiteral(preset.displayName))\"",
                "imapHost:\"\(jsLiteral(preset.imapHost))\"",
                "imapPort:\(preset.imapPort)",
                "smtpHost:\"\(jsLiteral(preset.smtpHost))\"",
                "smtpPort:\(preset.smtpPort)",
                "loopback:\(preset.loopbackOnly)",
                "officialSmtpPort:\(preset.officialSMTPPort.map(String.init) ?? "null")",
                "userZh:\"\(jsLiteral(preset.usernameHintZh))\"",
                "userHant:\"\(jsLiteral(TraditionalChinese.render(preset.usernameHintZh)))\"",
                "userEn:\"\(jsLiteral(preset.usernameHintEn))\"",
                "appZh:\"\(jsLiteral(preset.appPasswordZh))\"",
                "appHant:\"\(jsLiteral(TraditionalChinese.render(preset.appPasswordZh)))\"",
                "appEn:\"\(jsLiteral(preset.appPasswordEn))\"",
                "noteZh:\"\(jsLiteral(preset.noteZh))\"",
                "noteHant:\"\(jsLiteral(TraditionalChinese.render(preset.noteZh)))\"",
                "noteEn:\"\(jsLiteral(preset.noteEn))\""
            ])
        }
        return "[" + rows.joined(separator: ",") + "]"
    }()

    /// The Traditional Chinese console is the page's own Simplified column, run
    /// through Apple's `Hans-Hant` transform. One hand-written table per script
    /// would drift the moment a key were added to only one of them; deriving it
    /// here means a new `zh` row is Traditional automatically, and
    /// `MacNodeContractTests` pins that both tables hold the same keys.
    static let traditionalCatalogJavaScript: String =
        "{" + traditionalRows.map { "\(jsLiteral($0.key)):\"\(jsLiteral($0.text))\"" }.joined(separator: ",") + "}"

    static let traditionalRows: [(key: String, text: String)] = {
        guard let pattern = try? NSRegularExpression(
            pattern: "[ \\t]*([A-Za-z][A-Za-z0-9_]*): \\{ zh: \"([^\"]*)\", en: "
        ) else { return [] }
        let range = NSRange(rawDocument.startIndex..<rawDocument.endIndex, in: rawDocument)
        return pattern.matches(in: rawDocument, range: range).compactMap { match in
            guard match.numberOfRanges == 3,
                  let keyRange = Range(match.range(at: 1), in: rawDocument),
                  let textRange = Range(match.range(at: 2), in: rawDocument)
            else { return nil }
            let text = String(rawDocument[textRange])
            guard text.rangeOfCharacter(from: TraditionalChinese.hanzi) != nil else { return nil }
            return (String(rawDocument[keyRange]), TraditionalChinese.render(text))
        }
    }()

    /// The three console translations added 2026-11-27 are typed out in
    /// `ConsoleTranslations` — one hand-written catalog per language, pinned to
    /// the Simplified/English key set by `ConsoleLocalizationTests`, with the
    /// registry counts checked in `MacNodeContractTests` — and injected
    /// here the same way `HANT` is. Keeping them as side tables rather than
    /// extra fields on every `I18N` row is what lets the Traditional derivation
    /// above keep reading exactly `{ zh, en }` rows.
    static let portugueseCatalogJavaScript: String =
        ConsoleTranslations.javascript(ConsoleTranslations.portugueseRows)
    static let koreanCatalogJavaScript: String =
        ConsoleTranslations.javascript(ConsoleTranslations.koreanRows)
    static let arabicCatalogJavaScript: String =
        ConsoleTranslations.javascript(ConsoleTranslations.arabicRows)

    static let document: String = {
        rawDocument
            .replacingOccurrences(of: "/*PPX_GLASS*/", with: ConsoleGlass.stylesheet)
            .replacingOccurrences(of: "/*PPX_LANGS*/[]", with: localeRegistryJavaScript)
            .replacingOccurrences(of: "/*PPX_HANT*/{}", with: traditionalCatalogJavaScript)
            .replacingOccurrences(of: "/*PPX_PTBR*/{}", with: portugueseCatalogJavaScript)
            .replacingOccurrences(of: "/*PPX_KO*/{}", with: koreanCatalogJavaScript)
            .replacingOccurrences(of: "/*PPX_AR*/{}", with: arabicCatalogJavaScript)
            .replacingOccurrences(of: "/*PPX_MODELS*/{models: [],admission: []}", with: modelRegistryJavaScript)
            .replacingOccurrences(of: "/*PPX_MAIL*/[]", with: mailPresetRegistryJavaScript)
            // Last, so the generated Traditional rows carry the real scheme too.
            .replacingOccurrences(of: "/*PPX_SCHEME*/", with: NodeWire.invitationScheme)
    }()

    static func jsLiteral(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static let rawDocument = #"""
<!DOCTYPE html>
<html lang="en" data-lang="system" data-theme="dark">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark">
<meta name="referrer" content="no-referrer">
<title>POPOPX Mac Node</title>
<style nonce="__PPX_NONCE__">
/*PPX_GLASS*/
/* ---- design tokens ---------------------------------------------------- */
:root{
  --bg:#000;
  --panel:rgba(255,255,255,.035);
  --panel-strong:rgba(255,255,255,.06);
  --hair:rgba(255,255,255,.09);
  --hair-strong:rgba(255,255,255,.17);
  --ink:#f4f4f7;
  --dim:#a6a6b3;
  --mute:#7c7c89;
  --accent:#8b6cff;
  --accent-lift:#a892ff;
  --accent-deep:#5b3fd6;
  --ok:#3fd68f;
  --warn:#ffcc5c;
  --bad:#ff6b78;
  --info:#6cc5ff;
  --r-s:6px; --r-m:10px; --r-l:14px;
  --s1:4px; --s2:8px; --s3:12px; --s4:16px; --s5:24px; --s6:32px; --s7:48px;
  --fs-xs:11px; --fs-sm:12px; --fs-md:13px;
  --mono:ui-monospace,"SF Mono",SFMono-Regular,Menlo,monospace;
  --sans:-apple-system,BlinkMacSystemFont,"SF Pro Text","Helvetica Neue",sans-serif;
  --shadow:0 24px 60px -32px rgba(0,0,0,.95);
}
@media (min-width:760px){
  :root{--fs-xs:clamp(11px,.68vw,12px);--fs-sm:clamp(12px,.8vw,13.5px);--fs-md:clamp(13px,.92vw,15px)}
}
*,*::before,*::after{box-sizing:border-box}
html{-webkit-text-size-adjust:100%}
body{
  margin:0;min-height:100vh;
  background:var(--bg);color:var(--ink);
  font-family:var(--sans);font-size:var(--fs-md);line-height:1.5;
  font-variant-numeric:tabular-nums;
  -webkit-font-smoothing:antialiased;
}
/* The wallpaper is what the console's glass has to bend and frost. It keeps
   the OLED black base and adds four very low-alpha light pools, marked as the
   glisse backdrop so the material has something real behind it. */
.wallpaper{
  position:fixed;inset:0;z-index:-2;pointer-events:none;
  background:
    radial-gradient(52% 38% at 12% -6%,rgba(139,108,255,.30),transparent 68%),
    radial-gradient(46% 34% at 88% 2%,rgba(86,156,255,.19),transparent 70%),
    radial-gradient(42% 34% at 82% 86%,rgba(255,120,180,.10),transparent 72%),
    radial-gradient(36% 30% at 6% 92%,rgba(63,214,143,.08),transparent 74%),
    #000;
}
body::after{
  content:"";position:fixed;inset:0;z-index:-1;pointer-events:none;opacity:.04;
  background-image:repeating-linear-gradient(0deg,#fff 0 1px,transparent 1px 3px);
  background-size:100% 3px;
}
::selection{background:rgba(139,108,255,.35)}
:focus-visible{outline:2px solid var(--accent-lift);outline-offset:2px}
h1,h2,h3,h4{margin:0;font-weight:650;letter-spacing:-.015em}
h3{font-size:clamp(15px,1.15vw,18px)}
h4{font-size:var(--fs-md);color:var(--ink)}
p{margin:0}
button{font:inherit;color:inherit;background:none;border:0;padding:0;cursor:pointer}
input,select,textarea{font:inherit;color:var(--ink)}
input::placeholder{color:var(--mute)}
a{color:var(--accent-lift)}
.mono{font-family:var(--mono);font-size:.92em;letter-spacing:-.01em}
/* ---- bidi isolation ---------------------------------------------------
   Technical literals keep their internal order in every language. IPs, ports,
   routes, hashes and commands are LTR runs; without isolation the Arabic
   console's RTL base direction can pull their punctuation (a leading ":", a
   trailing "#") to the wrong end of the line. `isolate` keeps neighbours from
   changing the run, and `direction:ltr` pins the run itself. */
code,kbd,samp,.mono,.code,pre.raw,.term__body,.engine__ref,#cmd,#cmdout,[dir="ltr"]{
  direction:ltr;unicode-bidi:isolate;text-align:left;
}
.stat__v,.stat__n{unicode-bidi:isolate}
.dim{color:var(--dim)}
.mute{color:var(--mute)}
.sr{position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap}
[hidden]{display:none !important}
/* ---- surfaces --------------------------------------------------------- */
.panel{
  background:var(--panel);
  border:1px solid var(--hair);
  border-radius:var(--r-l);
  -webkit-backdrop-filter:blur(24px) saturate(155%);
  backdrop-filter:blur(24px) saturate(155%);
  padding:var(--s4);
}
.hair{height:1px;background:var(--hair);border:0;margin:var(--s3) 0}
.panel__head{display:flex;align-items:baseline;justify-content:space-between;gap:var(--s3);margin-bottom:var(--s3)}
.panel__sub{color:var(--mute);font-size:var(--fs-xs);margin-top:calc(var(--s2) * -1 + 2px);margin-bottom:var(--s3)}
/* ---- chrome ----------------------------------------------------------- */
.app{max-width:1180px;margin:0 auto;padding:var(--s4) var(--s4) var(--s7)}
.topbar{
  position:sticky;top:0;z-index:30;
  display:flex;flex-wrap:wrap;align-items:center;gap:var(--s3) var(--s4);
  padding:var(--s3) var(--s4);
  background:rgba(0,0,0,.55);
  border:1px solid var(--hair);
  border-radius:var(--r-l);
  -webkit-backdrop-filter:blur(30px) saturate(160%);
  backdrop-filter:blur(30px) saturate(160%);
  box-shadow:var(--shadow);
}
.brand{display:flex;align-items:center;gap:var(--s3);min-width:0;flex:1 1 auto}
.brand__mark{width:34px;height:34px;flex:0 0 auto;color:var(--accent-lift)}
.brand__mark svg{display:block;width:100%;height:100%}
.brand__text{display:flex;flex-direction:column;min-width:0}
.brand__name{font-size:clamp(15px,1.2vw,19px);font-weight:700;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.brand__sub{font-size:var(--fs-xs);color:var(--mute);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.brand__claim{font-size:var(--fs-xs);font-weight:600;letter-spacing:.01em;color:var(--accent-lift);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
/* Measured at 360px: the Simplified and Traditional claim needs 261px inside a
   248px box, so the ellipsis would cut the sentence's own full stop off the
   brand line. Wrapping costs one line of sticky header and loses nothing. */
@media (max-width:479px){.brand__claim{white-space:normal;line-height:1.35}}
.chip{
  display:inline-flex;align-items:center;gap:var(--s2);
  padding:3px var(--s2);border:1px solid var(--hair);border-radius:999px;
  background:rgba(255,255,255,.04);font-size:var(--fs-xs);color:var(--dim);
  white-space:nowrap;
}
.chip--ghost{background:none}
.topbar__right{display:flex;align-items:center;gap:var(--s2);flex:0 0 auto}
.dot{width:9px;height:9px;border-radius:50%;background:var(--mute);flex:0 0 auto;box-shadow:0 0 0 3px rgba(255,255,255,.05)}
.dot[data-state="live"]{background:var(--ok);box-shadow:0 0 0 3px rgba(63,214,143,.16)}
.dot[data-state="retry"]{background:var(--warn);box-shadow:0 0 0 3px rgba(255,204,92,.16)}
.dot[data-state="offline"]{background:var(--bad);box-shadow:0 0 0 3px rgba(255,107,120,.16)}
.dot[data-state="connecting"]{background:var(--accent-lift);box-shadow:0 0 0 3px rgba(139,108,255,.18)}
@media (prefers-reduced-motion:no-preference){
  .dot[data-state="live"]{animation:pulse 2.4s ease-in-out infinite}
  .dot[data-state="connecting"],.dot[data-state="retry"]{animation:pulse 1.4s ease-in-out infinite}
}
@keyframes pulse{0%,100%{opacity:1}50%{opacity:.4}}
#clock{font-family:var(--mono);font-size:var(--fs-sm);color:var(--dim);letter-spacing:.02em}
.lang{position:relative;display:flex;align-items:center}
.lang__select{
  appearance:none;-webkit-appearance:none;
  padding-block:var(--s1);padding-inline:10px 26px;
  font-family:var(--mono);font-size:var(--fs-xs);color:var(--dim);
  background:#0e0e12;border:1px solid var(--hair);border-radius:var(--r-s);
  cursor:pointer;max-width:176px
}
.lang__select:hover{color:var(--ink);border-color:var(--hair-strong)}
.lang__select:focus-visible{outline:2px solid var(--accent);outline-offset:1px}
.lang__caret{position:absolute;inset-inline-end:9px;pointer-events:none;color:var(--mute);font-size:var(--fs-xs)}
.lang__select option{background:#0e0e12;color:var(--ink)}
/* ---- step rail -------------------------------------------------------- */
.rail{display:flex;gap:var(--s2);margin:var(--s4) 0 var(--s3)}
.rail__btn{
  flex:1 1 0;min-width:0;text-align:start;
  display:flex;align-items:center;gap:var(--s2);
  padding:var(--s3);border:1px solid var(--hair);border-radius:var(--r-m);
  background:rgba(255,255,255,.02);color:var(--dim);
  transition:border-color .18s ease,background .18s ease,color .18s ease,transform .18s ease;
}
@media (prefers-reduced-motion:no-preference){.rail__btn:hover{transform:translateY(-1px)}}
.rail__btn.is-on{border-color:rgba(139,108,255,.5);background:rgba(139,108,255,.12);color:var(--ink)}
.rail__idx{font-family:var(--mono);font-size:var(--fs-xs);color:var(--mute)}
.rail__btn.is-on .rail__idx{color:var(--accent-lift)}
.rail__name{font-size:var(--fs-sm);font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.rail__badge{margin-inline-start:auto;width:18px;height:18px;flex:0 0 auto}
.rail__badge svg{display:block;width:18px;height:18px}
.rail__btn[data-status="done"] .rail__badge{color:var(--ok)}
.rail__btn[data-status="run"] .rail__badge{color:var(--accent-lift)}
.rail__btn[data-status="wait"] .rail__badge{color:var(--bad)}
.rail__btn[data-status="todo"] .rail__badge{color:var(--mute)}
/* ---- grids ------------------------------------------------------------ */
.grid{display:grid;gap:var(--s3)}
.grid--stats{grid-template-columns:repeat(auto-fit,minmax(196px,1fr))}
.grid--split{grid-template-columns:1fr}
.grid--log{grid-template-columns:1fr}
@media (min-width:880px){
  .grid--split{grid-template-columns:minmax(0,380px) minmax(0,1fr)}
  .grid--log{grid-template-columns:minmax(0,420px) minmax(0,1fr)}
}
.stack{display:flex;flex-direction:column;gap:var(--s3)}
.stat{
  padding:var(--s3);border:1px solid var(--hair);border-radius:var(--r-m);
  background:rgba(255,255,255,.025);
  display:flex;flex-direction:column;gap:var(--s1);min-width:0;
}
.stat__k{font-size:var(--fs-xs);color:var(--mute);text-transform:uppercase;letter-spacing:.08em}
.stat__v{font-size:clamp(19px,1.7vw,26px);font-weight:700;letter-spacing:-.02em;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.stat__n{font-size:var(--fs-xs);color:var(--mute);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.stat__v--sm{font-size:clamp(15px,1.2vw,19px)}
/* ---- buttons ---------------------------------------------------------- */
.btn{
  display:inline-flex;align-items:center;justify-content:center;gap:var(--s2);
  padding:9px 14px;border:1px solid var(--hair-strong);border-radius:var(--r-m);
  background:rgba(255,255,255,.06);color:var(--ink);font-size:var(--fs-sm);font-weight:600;
  transition:background .16s ease,border-color .16s ease,transform .16s ease,opacity .16s ease;
  white-space:nowrap;
}
@media (prefers-reduced-motion:no-preference){
  .btn:hover{background:rgba(255,255,255,.1)}
  .btn:active{transform:translateY(1px)}
}
.btn--primary{
  background:linear-gradient(180deg,var(--accent-lift),var(--accent-deep));
  border-color:transparent;color:#fff;
  box-shadow:0 10px 26px -12px rgba(139,108,255,.85);
  padding:12px 18px;font-size:var(--fs-md);
}
@media (prefers-reduced-motion:no-preference){
  .btn--primary:hover{filter:brightness(1.07)}
}
.btn--hero{padding:15px 26px;min-width:min(100%,260px);font-size:var(--fs-md)}
.btn--ghost{background:none;border-color:var(--hair);color:var(--dim);font-weight:500}
.btn--mini{padding:5px 9px;font-size:var(--fs-xs);font-weight:500;border-radius:var(--r-s)}
.btn--tiny{padding:3px 7px;font-size:var(--fs-xs);font-weight:500;border-radius:var(--r-s);color:var(--mute);border:1px solid var(--hair);background:none}
.btn[disabled],.btn.is-disabled{opacity:.45;pointer-events:none}
.btn-row{display:flex;flex-wrap:wrap;gap:var(--s2);align-items:center}
/* ---- pairing ---------------------------------------------------------- */
.pair-actions{margin:2px 0 14px}
/* The armed click of a two-step revoke: same button, danger colour, no dialog. */
.btn.is-armed,.btn.is-armed:hover{border-color:rgba(255,107,120,.55);color:var(--bad);background:rgba(255,107,120,.12)}
/* ---- forms ------------------------------------------------------------ */
.field{display:flex;flex-direction:column;gap:var(--s1);min-width:0}
.field__label{font-size:var(--fs-xs);color:var(--dim)}
.field__note{font-size:var(--fs-xs);color:var(--mute)}
.field__err{font-size:var(--fs-xs);color:var(--bad)}
input[type=text],input[type=password],input[type=number],input[type=url],select,textarea{
  width:100%;padding:8px 10px;
  background:rgba(255,255,255,.05);border:1px solid var(--hair);border-radius:var(--r-s);
  font-size:var(--fs-sm);
  transition:border-color .16s ease,background .16s ease;
}
input:focus,select:focus,textarea:focus{border-color:rgba(139,108,255,.6);background:rgba(139,108,255,.07);outline:none}
textarea{min-height:66px;resize:vertical;font-family:var(--mono);font-size:var(--fs-xs);line-height:1.6}
.fields{display:grid;gap:var(--s3);grid-template-columns:repeat(auto-fit,minmax(168px,1fr))}
.fields--wide{grid-template-columns:repeat(auto-fit,minmax(240px,1fr))}
.list{display:flex;flex-direction:column;gap:var(--s2)}
.list__row{display:flex;gap:var(--s2);align-items:center}
.list__row.is-target{outline:2px solid var(--accent-lift);outline-offset:-2px;border-radius:var(--r-s)}
.list__row input{flex:1 1 auto;min-width:0}
/* switch */
.switch{
  position:relative;width:46px;height:26px;flex:0 0 auto;
  border-radius:999px;border:1px solid var(--hair-strong);
  background:rgba(255,255,255,.08);transition:background .18s ease,border-color .18s ease;
}
.switch__knob{
  position:absolute;top:2px;inset-inline-start:2px;width:20px;height:20px;border-radius:50%;
  background:#e9e9ef;transition:transform .18s ease;
}
@media (prefers-reduced-motion:reduce){.switch,.switch__knob{transition:none}}
.switch[aria-checked="true"]{background:var(--accent);border-color:transparent}
.switch[aria-checked="true"] .switch__knob{transform:translateX(20px);background:#fff}
[dir="rtl"] .switch[aria-checked="true"] .switch__knob{transform:translateX(-20px)}
.switch.is-pending{opacity:.55}
/* checkbox */
.check{display:flex;align-items:center;gap:var(--s2);font-size:var(--fs-sm);color:var(--dim);cursor:pointer}
.check input{width:16px;height:16px;accent-color:var(--accent);flex:0 0 auto}
/* segmented weekday picker */
.weekdays{display:flex;gap:3px;flex-wrap:wrap}
.weekdays button{
  width:26px;height:24px;border:1px solid var(--hair);border-radius:var(--r-s);
  font-size:var(--fs-xs);color:var(--mute);background:rgba(255,255,255,.03);
}
.weekdays button.is-on{background:rgba(139,108,255,.22);border-color:rgba(139,108,255,.55);color:var(--ink);font-weight:650}
/* ---- tables ----------------------------------------------------------- */
.table{width:100%;border-collapse:collapse;font-size:var(--fs-sm)}
.table th{
  text-align:start;font-weight:600;color:var(--mute);font-size:var(--fs-xs);
  text-transform:uppercase;letter-spacing:.07em;padding:0 var(--s2) var(--s2);
  border-bottom:1px solid var(--hair);white-space:nowrap;
}
.table td{padding:var(--s2);border-bottom:1px solid rgba(255,255,255,.055);vertical-align:top;color:var(--dim)}
.table tr:last-child td{border-bottom:0}
.table tbody tr.is-active td{color:var(--ink);background:rgba(139,108,255,.1)}
.table tbody tr.is-active td:first-child{box-shadow:inset 2px 0 0 var(--accent-lift)}
[dir="rtl"] .table tbody tr.is-active td:first-child{box-shadow:inset -2px 0 0 var(--accent-lift)}
.table--rows td{color:var(--ink)}
.tscroll{overflow-x:auto;-webkit-overflow-scrolling:touch}
.cell-strong{color:var(--ink);font-weight:600}
.tag{display:inline-block;padding:2px 6px;border-radius:999px;border:1px solid var(--hair);font-size:var(--fs-xs);color:var(--dim)}
.tag--ok{border-color:rgba(63,214,143,.4);color:var(--ok)}
.tag--bad{border-color:rgba(255,107,120,.4);color:var(--bad)}
.tag--accent{border-color:rgba(139,108,255,.45);color:var(--accent-lift)}
.tag--warn{border-color:rgba(255,204,92,.4);color:var(--warn)}
.tag--off{color:var(--mute)}
/* ---- pills ------------------------------------------------------------ */
.pills{display:flex;flex-wrap:wrap;gap:var(--s2)}
.pill{
  display:inline-flex;align-items:center;gap:6px;
  padding:5px 9px;border-radius:999px;border:1px solid var(--hair);
  font-size:var(--fs-xs);color:var(--dim);background:rgba(255,255,255,.03);
}
.pill__led{width:7px;height:7px;border-radius:50%;background:var(--ok);flex:0 0 auto}
.pill.is-missing{color:var(--mute);border-style:dashed}
.pill.is-missing .pill__led{background:var(--bad)}
.pill__ver{font-family:var(--mono);color:var(--mute)}
/* ---- checklist -------------------------------------------------------- */
.checklist{list-style:none;margin:0;padding:0;display:flex;flex-direction:column;gap:2px}
.checklist li{display:flex;align-items:flex-start;gap:var(--s2);padding:var(--s2);border-radius:var(--r-s)}
.checklist li:nth-child(odd){background:rgba(255,255,255,.022)}
.checklist__ico{width:18px;height:18px;flex:0 0 auto;margin-top:1px;color:var(--mute)}
.checklist__ico svg{display:block;width:18px;height:18px}
.checklist li[data-state="done"] .checklist__ico{color:var(--ok)}
.checklist li[data-state="running"] .checklist__ico{color:var(--accent-lift)}
.checklist li[data-state="failed"] .checklist__ico{color:var(--bad)}
.checklist li[data-state="skipped"] .checklist__ico{color:var(--mute)}
.checklist__body{display:flex;flex-direction:column;gap:2px;min-width:0;flex:1 1 auto}
.checklist__title{font-size:var(--fs-sm);color:var(--ink)}
.checklist__detail{font-size:var(--fs-xs);color:var(--mute);word-break:break-word}
.checklist__bar{height:2px;border-radius:2px;background:rgba(255,255,255,.09);overflow:hidden;margin-top:3px}
.checklist__bar i{display:block;height:100%;background:var(--accent);transition:width .3s ease}
.pullbar{height:6px;border-radius:6px;background:rgba(255,255,255,.09);overflow:hidden;margin-top:8px}
.pullbar i{display:block;height:100%;width:0;background:var(--accent);transition:width .4s ease}
@media (prefers-reduced-motion:reduce){.checklist__bar i{transition:none}.pullbar i{transition:none}}
/* ---- terminal --------------------------------------------------------- */
.term{
  display:flex;flex-direction:column;
  height:clamp(260px,32vh,420px);
  border:1px solid var(--hair);border-radius:var(--r-m);
  background:rgba(0,0,0,.55);overflow:hidden;
}
.term__head{display:flex;align-items:center;gap:var(--s2);flex-wrap:wrap;padding:var(--s2) var(--s3);border-bottom:1px solid var(--hair)}
.term__title{font-family:var(--mono);font-size:var(--fs-xs);color:var(--mute);text-transform:uppercase;letter-spacing:.1em;margin-inline-end:auto}
.term select{width:auto;padding:3px 6px;font-size:var(--fs-xs)}
.term__body{flex:1 1 auto;overflow-y:auto;padding:var(--s2) var(--s3);font-family:var(--mono);font-size:var(--fs-xs);line-height:1.65;scrollbar-width:thin}
.term__body::-webkit-scrollbar{width:8px;height:8px}
.term__body::-webkit-scrollbar-thumb{background:rgba(255,255,255,.16);border-radius:4px}
.term__foot{display:flex;align-items:center;gap:var(--s2);padding:var(--s1) var(--s3);border-top:1px solid var(--hair);min-height:26px}
.term__foot .mute{font-size:var(--fs-xs)}
.line{display:flex;gap:var(--s2);white-space:pre-wrap;word-break:break-word}
.line__t{color:#4f4f5c;flex:0 0 auto}
.line__g{flex:0 0 auto;width:14px;text-align:center}
.line__c{color:#5a5a68;flex:0 0 auto}
.line__m{color:#d5d5dd;min-width:0}
.line[data-level="success"] .line__g{color:var(--ok)}
.line[data-level="info"] .line__g{color:var(--info)}
.line[data-level="notice"] .line__g{color:var(--dim)}
.line[data-level="debug"] .line__g{color:#5a5a68}
.line[data-level="warning"] .line__g,.line[data-level="warning"] .line__m{color:var(--warn)}
.line[data-level="error"] .line__g,.line[data-level="error"] .line__m{color:var(--bad)}
/* ---- gauge ------------------------------------------------------------ */
.gauge{position:relative;width:100%;max-width:236px;aspect-ratio:1;margin-inline:auto}
.gauge svg{display:block;width:100%;height:100%}
.gauge__ring{fill:none;stroke-width:12}
.gauge__bg{stroke:rgba(255,255,255,.07)}
.gauge__arc{stroke:var(--accent);stroke-linecap:round;transition:stroke-dashoffset .9s cubic-bezier(.22,.61,.36,1)}
@media (prefers-reduced-motion:reduce){.gauge__arc{transition:none}}
.gauge__arc--outer{stroke:rgba(139,108,255,.28)}
.gauge__label{position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px;pointer-events:none}
.gauge__pct{font-size:clamp(24px,2.4vw,34px);font-weight:700;letter-spacing:-.03em}
.gauge__cap{font-size:var(--fs-xs);color:var(--mute)}
.gauge__val{font-family:var(--mono);font-size:var(--fs-xs);color:var(--dim)}
/* ---- pairing ---------------------------------------------------------- */
.qr-wrap{display:flex;flex-direction:column;gap:var(--s2);align-items:center;width:100%;padding:var(--s2)}
.qr-box{
  position:relative;width:100%;max-width:288px;aspect-ratio:1;
  border:1px solid var(--hair-strong);border-radius:var(--r-m);
  background:rgba(255,255,255,.04);overflow:hidden;
  display:grid;place-items:center;
}
.qr-box img{width:100%;height:auto;aspect-ratio:1;object-fit:contain;background:#fff;border-radius:var(--r-s);display:block;image-rendering:pixelated}
.code{
  font-family:var(--mono);font-size:var(--fs-xs);line-height:1.7;
  padding:var(--s3);border:1px solid var(--hair);border-radius:var(--r-m);
  background:rgba(0,0,0,.45);word-break:break-all;user-select:all;-webkit-user-select:all;
  color:var(--ink);max-height:112px;overflow:auto;
}
.step{display:flex;flex-direction:column;gap:var(--s4)}
@media (prefers-reduced-motion:no-preference){.step{animation:step-in .32s cubic-bezier(.22,.61,.36,1) both}}
@keyframes step-in{from{opacity:0;transform:translateY(6px)}to{opacity:1;transform:none}}
.countdown{font-family:var(--mono);font-size:clamp(17px,1.5vw,22px);font-weight:650;color:var(--ink)}
.countdown.is-out{color:var(--bad)}
.pair-success{display:flex;flex-direction:column;gap:var(--s3);align-items:flex-start}
.pair-success__title{display:flex;align-items:center;gap:var(--s2);font-size:clamp(15px,1.2vw,19px);font-weight:700;color:var(--ok)}
.pair-success__title svg{width:20px;height:20px;flex:0 0 auto}
@media (prefers-reduced-motion:no-preference){
  .pair-root.is-done{animation:tunnel-in .55s cubic-bezier(.2,.8,.2,1) both}
}
@keyframes tunnel-in{
  from{opacity:.25;transform:scale(.985);box-shadow:0 0 0 0 rgba(63,214,143,0)}
  to{opacity:1;transform:scale(1);box-shadow:0 0 0 1px rgba(63,214,143,.28)}
}
/* ---- engines ---------------------------------------------------------- */
.engines{display:grid;gap:var(--s2);grid-template-columns:repeat(auto-fit,minmax(320px,1fr))}
.engine{
  display:flex;flex-direction:column;gap:var(--s2);
  padding:var(--s3);border:1px solid var(--hair);border-radius:var(--r-m);
  background:rgba(255,255,255,.025);
  transition:border-color .18s ease,background .18s ease;
}
.engine.is-on{border-color:rgba(139,108,255,.38);background:rgba(139,108,255,.07)}
.engine.is-busy{border-color:rgba(255,204,92,.4)}
.engine__top{display:flex;align-items:flex-start;gap:var(--s3)}
.engine__ico{width:30px;height:30px;flex:0 0 auto;color:var(--accent-lift)}
.engine__ico svg{display:block;width:100%;height:100%}
.engine__id{display:flex;flex-direction:column;gap:1px;min-width:0;flex:1 1 auto}
.engine__name{font-size:var(--fs-md);font-weight:650;color:var(--ink)}
.engine__alt{font-size:var(--fs-xs);color:var(--mute)}
.engine__tag{font-size:var(--fs-xs);color:var(--dim)}
.engine__meta{display:flex;flex-wrap:wrap;gap:var(--s2);align-items:center;font-family:var(--mono);font-size:var(--fs-xs);color:var(--mute)}
.engine__meta i{font-style:normal;color:var(--dim)}
.engine__foot{display:flex;align-items:center;gap:var(--s2);flex-wrap:wrap}
.engine__ref{font-family:var(--mono);font-size:var(--fs-xs);color:#4f4f5c;margin-inline-start:auto}
/* ---- privacy bridges -------------------------------------------------- */
/* One card per proposal: the left rule carries its state, because the thing an
   operator scans for on this page is "what is waiting for me right now". */
.pv{display:flex;flex-direction:column;gap:var(--s3)}
.pv-card{
  display:flex;flex-direction:column;gap:var(--s2);
  padding:var(--s3);border:1px solid var(--hair);border-inline-start:2px solid var(--accent);
  border-radius:var(--r-m);background:rgba(255,255,255,.025);
}
.pv-card.is-spent{border-inline-start-color:var(--hair-strong);opacity:.72}
.pv-card.is-live{border-inline-start-color:var(--ok)}
.pv-top{display:flex;align-items:center;gap:var(--s2);flex-wrap:wrap}
.pv-title{font-size:var(--fs-sm);font-weight:650;color:var(--ink)}
.pv-meta{font-family:var(--mono);font-size:var(--fs-xs);color:var(--mute)}
.pv-line{font-size:var(--fs-xs);color:var(--dim);word-break:break-word}
.pv-acts{display:flex;gap:var(--s2);flex-wrap:wrap;align-items:center}
.pv-ttl{margin-inline-start:auto;font-family:var(--mono);font-size:var(--fs-xs);color:var(--mute)}
.pv-ttl.is-soon{color:var(--warn)}
.pv-log{display:flex;flex-direction:column;gap:var(--s1);max-height:280px;overflow:auto;font-family:var(--mono);font-size:var(--fs-xs)}
.pv-log__row{display:flex;gap:var(--s2);align-items:baseline;border-bottom:1px solid var(--hair);padding-bottom:3px}
.pv-log__at{flex:0 0 auto;color:#4f4f5c}
.pv-log__tx{min-width:0;color:var(--dim);word-break:break-word}
.dot{width:8px;height:8px;border-radius:50%;flex:0 0 auto;background:var(--mute)}
.dot--ok{background:var(--ok)}
.dot--bad{background:var(--bad)}
.dot--off{background:var(--mute)}
.btn--ok{border-color:rgba(63,214,143,.45);color:var(--ok)}
.btn--bad{border-color:rgba(255,107,120,.4);color:var(--bad)}
/* The second click of the confirmation gate: an armed button says so, in the
   warning colour, and a poll that rebuilds the panel always drops the arm. */
.btn.is-arm{background:rgba(255,204,92,.16);border-color:rgba(255,204,92,.55);color:var(--warn)}
/* ---- states ----------------------------------------------------------- */
.empty,.error{
  display:flex;flex-direction:column;align-items:center;justify-content:center;gap:var(--s2);
  padding:var(--s5) var(--s3);text-align:center;color:var(--mute);
  border:1px dashed var(--hair);border-radius:var(--r-m);font-size:var(--fs-sm);
}
.error{border-color:rgba(255,107,120,.35);border-style:solid;color:var(--bad)}
.error .btn{margin-top:var(--s1)}
.skeleton{
  background:linear-gradient(90deg,rgba(255,255,255,.045),rgba(255,255,255,.1),rgba(255,255,255,.045));
  background-size:240% 100%;border-radius:var(--r-s);min-height:14px;
}
@media (prefers-reduced-motion:no-preference){.skeleton{animation:sh 1.5s linear infinite}}
@keyframes sh{from{background-position:130% 0}to{background-position:-130% 0}}
.skel-stack{display:flex;flex-direction:column;gap:var(--s2)}
.banner{
  display:flex;align-items:center;gap:var(--s2);flex-wrap:wrap;
  padding:var(--s2) var(--s3);border-radius:var(--r-m);
  border:1px solid rgba(255,204,92,.35);background:rgba(255,204,92,.08);color:var(--warn);
  font-size:var(--fs-sm);margin-bottom:var(--s3);
}
.banner--alert{
  border-color:rgba(255,107,120,.45);background:rgba(255,107,120,.10);color:var(--danger);
}
/* ---- save bar --------------------------------------------------------- */
.savebar{
  position:sticky;bottom:0;z-index:20;
  display:flex;align-items:center;gap:var(--s3);flex-wrap:wrap;
  margin-top:var(--s4);padding:var(--s3) var(--s4);
  background:rgba(0,0,0,.66);
  border:1px solid var(--hair-strong);border-radius:var(--r-l);
  -webkit-backdrop-filter:blur(28px) saturate(160%);
  backdrop-filter:blur(28px) saturate(160%);
  box-shadow:var(--shadow);
}
.savebar__state{display:flex;flex-direction:column;gap:1px;flex:1 1 auto;min-width:0}
.savebar__text{font-size:var(--fs-sm);color:var(--dim)}
.savebar__text.is-dirty{color:var(--warn)}
.savebar__rev{font-family:var(--mono);font-size:var(--fs-xs);color:var(--mute)}
/* ---- drawer ----------------------------------------------------------- */
.drawer{margin-top:var(--s4);border:1px solid var(--hair);border-radius:var(--r-l);background:rgba(255,255,255,.02);overflow:hidden}
.drawer__head{display:flex;align-items:center;gap:var(--s2);padding:var(--s3) var(--s4);cursor:pointer;width:100%;text-align:start}
.drawer__head h3{font-size:var(--fs-sm);font-weight:600;color:var(--dim);margin-inline-end:auto}
.drawer__head svg{width:16px;height:16px;color:var(--mute);transition:transform .18s ease}
@media (prefers-reduced-motion:reduce){.drawer__head svg{transition:none}}
.drawer.is-open .drawer__head svg{transform:rotate(90deg)}
[dir="rtl"] .drawer__head svg{transform:scaleX(-1)}
[dir="rtl"] .drawer.is-open .drawer__head svg{transform:scaleX(-1) rotate(90deg)}
.drawer__body{padding:0 var(--s4) var(--s4);display:grid;gap:var(--s3);grid-template-columns:1fr}
@media (min-width:900px){.drawer__body{grid-template-columns:minmax(0,1fr) minmax(0,1fr)}}
pre.raw{
  margin:0;padding:var(--s3);border:1px solid var(--hair);border-radius:var(--r-m);
  background:rgba(0,0,0,.5);font-family:var(--mono);font-size:var(--fs-xs);line-height:1.55;
  max-height:320px;overflow:auto;color:#c8c8d2;white-space:pre-wrap;word-break:break-word;
}
/* ---- toasts ----------------------------------------------------------- */
#toasts{position:fixed;inset-inline-end:var(--s4);bottom:var(--s4);z-index:50;display:flex;flex-direction:column;gap:var(--s2);max-width:min(380px,90vw)}
.toast{
  display:flex;align-items:flex-start;gap:var(--s2);
  padding:var(--s3);border:1px solid var(--hair-strong);border-radius:var(--r-m);
  background:rgba(16,16,20,.92);color:var(--ink);font-size:var(--fs-sm);
  -webkit-backdrop-filter:blur(20px) saturate(150%);
  backdrop-filter:blur(20px) saturate(150%);
  box-shadow:var(--shadow);
}
@media (prefers-reduced-motion:no-preference){.toast{animation:toast-in .22s ease-out both}}
@keyframes toast-in{from{opacity:0;transform:translateY(8px)}to{opacity:1;transform:none}}
.toast[data-kind="ok"]{border-color:rgba(63,214,143,.45)}
.toast[data-kind="err"]{border-color:rgba(255,107,120,.5)}
.toast[data-kind="warn"]{border-color:rgba(255,204,92,.45)}
.toast__x{margin-inline-start:auto;color:var(--mute);font-size:var(--fs-xs);padding:0 var(--s1)}
.brandnote{margin-top:var(--s5);padding:var(--s3) var(--s4);border:1px solid var(--hair);border-radius:var(--r-l);background:rgba(255,255,255,.02);display:flex;flex-direction:column;gap:var(--s2)}
.brandnote__head{display:flex;flex-wrap:wrap;align-items:baseline;gap:var(--s1) var(--s3);font-size:var(--fs-xs);line-height:1.5;color:var(--dim);overflow-wrap:anywhere}
.brandnote__pos{font-weight:600;color:var(--accent-lift);letter-spacing:.01em}
.brandnote__slogan::before{content:"·";margin-inline-end:var(--s2);color:var(--mute)}
.brandnote__mission,.brandnote__role{font-size:var(--fs-xs);line-height:1.6;color:var(--mute);overflow-wrap:anywhere}
footer.app__foot{margin-top:var(--s5);padding-top:var(--s3);border-top:1px solid var(--hair);display:flex;flex-wrap:wrap;gap:var(--s2) var(--s4);align-items:center;font-size:var(--fs-xs);color:var(--mute)}
/* =====================================================================
   Liquid Glass layer — glisse 1.0.2 (MIT). The material stylesheet is
   inlined above as ConsoleGlass.generated.swift; this layer applies it.
   Four materials, each where it belongs:
     regular      structural glass: panels, top bar, save bar, drawer
     clear        over the wallpaper: the QR stage, live tags
     tint         active state: the current rail step, an engine that is on
     interactive  controls only: buttons, switches, the segmented thumb
   Panels hold flat tinted cards (stat / engine / pv-card); controls never
   sit on a second sheet of glass.
   ===================================================================== */
:root{
  --lg-fill:var(--accent);
  --lg-on:var(--ok);
  --lg-off:rgba(236,236,245,.24);
  --lg-foreground:var(--ink);
  --lg-destructive:var(--bad);
  --lg-glass:rgb(32 32 38 / .52);
  --lg-glass-clear:rgb(255 255 255 / .07);
  --lg-edge:rgb(255 255 255 / .10);
  --lg-drop:rgb(0 0 0 / .38);
  --lg-field-glass:rgb(110 110 110 / .26);
  --lg-field-glass-active:rgb(150 150 150 / .34);
  --lg-segment-thumb:rgba(235,235,245,.34);
  --glass-rim:inset 0 1px 0 rgba(255,255,255,.10),inset 0 0 0 .5px rgba(255,255,255,.09);
  --glass-lift:0 20px 48px -28px rgba(0,0,0,.92);
}
.panel{
  background:
    linear-gradient(180deg,rgba(255,255,255,.05),rgba(255,255,255,.012) 42%,transparent),
    var(--lg-glass);
  border:0;border-radius:18px;
  -webkit-backdrop-filter:blur(22px) saturate(1.65) brightness(1.05);
  backdrop-filter:blur(22px) saturate(1.65) brightness(1.05);
  box-shadow:var(--glass-rim),var(--glass-lift);
}
.hair{background:rgba(255,255,255,.075)}
.topbar,.savebar{
  background:linear-gradient(180deg,rgba(255,255,255,.05),transparent 55%),rgb(20 20 25 / .60);
  border:0;border-radius:22px;
  -webkit-backdrop-filter:blur(30px) saturate(1.7) brightness(1.04);
  backdrop-filter:blur(30px) saturate(1.7) brightness(1.04);
  box-shadow:var(--glass-rim),var(--glass-lift);
}
.rail__btn{
  border:0;border-radius:14px;
  background:linear-gradient(180deg,rgba(255,255,255,.05),rgba(255,255,255,.01)),rgba(255,255,255,.028);
  box-shadow:inset 0 1px 0 rgba(255,255,255,.07),inset 0 0 0 .5px rgba(255,255,255,.06);
  transition:transform .22s cubic-bezier(.2,1.2,.4,1),background .2s ease,color .2s ease,box-shadow .2s ease;
}
.rail__btn.is-on{
  background:linear-gradient(180deg,rgba(255,255,255,.09),transparent 70%),color-mix(in srgb,var(--accent) 26%,transparent);
  box-shadow:inset 0 1px 0 rgba(255,255,255,.14),inset 0 0 0 .5px rgba(168,146,255,.45),0 8px 24px -16px rgba(139,108,255,.9);
  color:var(--ink);
}
.rail__btn:active{transform:scale(.97)}
/* Controls: the field's glass, lit along the rim, pressing like a spring. */
.btn{
  border:0;border-radius:999px;padding:8px 15px;
  background:linear-gradient(180deg,rgba(255,255,255,.07),rgba(255,255,255,.015)),var(--lg-field-glass);
  -webkit-backdrop-filter:blur(10px) brightness(1.12) saturate(1.7);
  backdrop-filter:blur(10px) brightness(1.12) saturate(1.7);
  box-shadow:inset 0 4px 10px rgba(0,0,0,.16),0 0 0 .5px rgba(0,0,0,.28),0 1px 3px rgba(0,0,0,.22);
  color:var(--ink);
  transition:background-color .2s ease,transform .24s cubic-bezier(.2,1.3,.4,1),box-shadow .2s ease;
}
@media (hover:hover) and (pointer:fine){
  .btn:hover{background-color:var(--lg-field-glass-active)}
}
.btn:active{transform:scale(.96)}
.btn--primary{
  background:linear-gradient(180deg,color-mix(in srgb,var(--accent-lift) 92%,#fff),var(--accent-deep));
  color:#fff;padding:11px 20px;font-size:var(--fs-md);
  box-shadow:inset 0 1px 0 rgba(255,255,255,.32),inset 0 0 0 .5px rgba(255,255,255,.18),0 12px 30px -14px rgba(139,108,255,.9);
}
.btn--primary:hover{filter:brightness(1.06)}
.btn--hero{padding:15px 26px;min-width:min(100%,260px);font-size:var(--fs-md)}
.btn--ghost{background:transparent;box-shadow:inset 0 0 0 .5px rgba(255,255,255,.12);color:var(--dim)}
.btn--mini{padding:5px 12px;font-size:var(--fs-xs)}
.btn--tiny{padding:3px 10px;background:rgba(255,255,255,.03);box-shadow:inset 0 0 0 .5px rgba(255,255,255,.09);color:var(--mute)}
/* Fields: macOS's field glass, with the rim lit along the top and bottom. */
input[type=text],input[type=password],input[type=number],input[type=url],select,textarea{
  border:0;border-radius:11px;
  background:var(--lg-field-glass);
  box-shadow:inset 0 4px 10px rgba(0,0,0,.18),0 0 0 .5px rgba(0,0,0,.35),0 1px 0 rgba(255,255,255,.05);
  -webkit-backdrop-filter:blur(8px) brightness(1.08) saturate(1.6);
  backdrop-filter:blur(8px) brightness(1.08) saturate(1.6);
  transition:box-shadow .2s ease,background-color .2s ease;
}
input:focus,select:focus,textarea:focus{
  background:var(--lg-field-glass-active);
  box-shadow:inset 0 4px 10px rgba(0,0,0,.16),0 0 0 1px color-mix(in srgb,var(--accent) 65%,transparent),0 0 0 4px color-mix(in srgb,var(--accent) 18%,transparent);
}
.chip{
  border:0;background:rgba(255,255,255,.05);
  box-shadow:inset 0 0 0 .5px rgba(255,255,255,.10),inset 0 1px 0 rgba(255,255,255,.10);
}
.chip--ghost{background:transparent}
.tag{border:0;background:rgba(255,255,255,.035);box-shadow:inset 0 0 0 .5px rgba(255,255,255,.12)}
.tag--accent{box-shadow:inset 0 0 0 .5px rgba(168,146,255,.45);background:color-mix(in srgb,var(--accent) 16%,transparent)}
.tag--ok{box-shadow:inset 0 0 0 .5px rgba(63,214,143,.42);background:rgba(63,214,143,.08)}
.tag--bad{box-shadow:inset 0 0 0 .5px rgba(255,107,120,.42);background:rgba(255,107,120,.08)}
.tag--warn{box-shadow:inset 0 0 0 .5px rgba(255,204,92,.4);background:rgba(255,204,92,.08)}
.pill{
  border:0;background:rgba(255,255,255,.045);
  box-shadow:inset 0 0 0 .5px rgba(255,255,255,.10),inset 0 1px 0 rgba(255,255,255,.08);
}
/* Flat tinted cards inside the panels: depth without a second sheet. */
.stat,.engine{
  border:0;border-radius:14px;
  background:linear-gradient(180deg,rgba(255,255,255,.05),rgba(255,255,255,.01)),rgba(255,255,255,.025);
  box-shadow:inset 0 1px 0 rgba(255,255,255,.08),inset 0 0 0 .5px rgba(255,255,255,.07);
}
.pv-card{
  border-block:0;border-inline-end:0;border-inline-start:2px solid var(--accent);
  border-radius:14px;
  background:linear-gradient(180deg,rgba(255,255,255,.05),rgba(255,255,255,.01)),rgba(255,255,255,.025);
  box-shadow:inset 0 1px 0 rgba(255,255,255,.08),0 0 0 .5px rgba(255,255,255,.06);
}
.pv-card.is-live{background:linear-gradient(180deg,rgba(63,214,143,.10),transparent 70%),rgba(255,255,255,.025)}
.engine.is-on{
  background:linear-gradient(180deg,rgba(255,255,255,.06),transparent 70%),color-mix(in srgb,var(--accent) 15%,rgba(255,255,255,.02));
  box-shadow:inset 0 1px 0 rgba(255,255,255,.10),inset 0 0 0 .5px rgba(168,146,255,.32);
}
/* Unified memory gauge: a lit arc on glass. */
.gauge{filter:drop-shadow(0 18px 30px rgba(139,108,255,.18))}
.gauge__bg{stroke:rgba(255,255,255,.09)}
.gauge__arc{filter:drop-shadow(0 0 6px rgba(139,108,255,.65))}
.gauge__arc--outer{stroke:rgba(139,108,255,.24)}
/* QR stage: clear glass over the wallpaper, the code itself on white. */
.qr-box{
  border:0;border-radius:18px;
  background:rgba(255,255,255,.06);
  -webkit-backdrop-filter:blur(14px) brightness(1.1) saturate(1.4);
  backdrop-filter:blur(14px) brightness(1.1) saturate(1.4);
  box-shadow:inset 0 1px 0 rgba(255,255,255,.16),inset 0 0 0 .5px rgba(255,255,255,.16),0 24px 50px -30px #000;
}
.qr-box img{border-radius:12px;box-shadow:0 10px 30px -18px rgba(0,0,0,.9)}
.code,.term,pre.raw{
  border:0;border-radius:12px;background:rgba(6,6,10,.58);
  box-shadow:inset 0 0 0 .5px rgba(255,255,255,.09),inset 0 1px 0 rgba(255,255,255,.05);
}
.drawer,.brandnote{
  border:0;border-radius:18px;
  background:linear-gradient(180deg,rgba(255,255,255,.04),transparent 60%),rgba(24,24,29,.5);
  -webkit-backdrop-filter:blur(18px) saturate(1.5);
  backdrop-filter:blur(18px) saturate(1.5);
  box-shadow:var(--glass-rim),var(--glass-lift);
}
.toast{
  border:0;border-radius:14px;
  background:linear-gradient(180deg,rgba(255,255,255,.06),transparent),rgba(22,22,27,.82);
  box-shadow:var(--glass-rim),var(--glass-lift);
}
.toast[data-kind="ok"]{box-shadow:inset 0 0 0 .5px rgba(63,214,143,.45),var(--glass-lift)}
.toast[data-kind="err"]{box-shadow:inset 0 0 0 .5px rgba(255,107,120,.5),var(--glass-lift)}
.toast[data-kind="warn"]{box-shadow:inset 0 0 0 .5px rgba(255,204,92,.45),var(--glass-lift)}
.banner{border:0;border-radius:14px;box-shadow:inset 0 0 0 .5px rgba(255,204,92,.38);background:rgba(255,204,92,.09)}
/* Glisse Switch, ported to vanilla: the stylesheet above draws the bed,
   track, fill and lens thumb; aria-checked drives the rest state. */
.switch-row{
  display:flex;align-items:center;justify-content:space-between;gap:12px;
  padding:9px 12px;border-radius:12px;
  background:linear-gradient(180deg,rgba(255,255,255,.04),rgba(255,255,255,.01));
  box-shadow:inset 0 0 0 .5px rgba(255,255,255,.07);
}
.switch-row__label{font-size:var(--fs-sm);color:var(--dim);min-width:0;overflow-wrap:anywhere}
.lg-switch{flex:0 0 auto}
.lg-switch .lg-switch-thumb{transition:transform .32s cubic-bezier(.22,1.4,.36,1)}
.lg-switch .lg-switch-fill{transition:opacity .24s ease}
.lg-switch:focus-visible{outline:2px solid var(--accent-lift);outline-offset:3px}
/* Glisse SegmentedControl, ported to vanilla: --lg-index slides the thumb;
   the lens elements exist only while a pointer holds the control, which the
   embedded console does not ship, so the thumb is the selection. */
.seg-field{display:flex;flex-direction:column;gap:var(--s2)}
.lg-segmented{
  --lg-tab-height:32px;--lg-tab-width:76px;
  direction:ltr;align-self:flex-start;
  box-shadow:0 0 0 .5px rgba(0,0,0,.3),0 1px 3px rgba(0,0,0,.2);
}
.lg-segmented .lg-tab{color:var(--dim);transition:color .2s ease}
.lg-segmented :is(.lg-tab,.lg-tab-copy)[data-selected]{color:var(--ink)}
.lg-segmented-thumb{transition:transform .3s cubic-bezier(.22,1.3,.36,1)}
.lg-segmented .lg-tab:focus-visible{outline:2px solid var(--accent-lift);outline-offset:2px}
/* Glass checkbox for dense rows (multi-select engine lists, credentials). */
.check input[type=checkbox]{
  appearance:none;-webkit-appearance:none;width:18px;height:18px;border-radius:6px;
  background:var(--lg-field-glass);box-shadow:inset 0 0 0 .5px rgba(255,255,255,.22);
  display:inline-grid;place-items:center;margin:0;
}
.check input[type=checkbox]:checked{
  background:var(--accent);
  box-shadow:inset 0 0 0 .5px rgba(255,255,255,.3),0 2px 8px -2px rgba(139,108,255,.8);
}
.check input[type=checkbox]:checked::after{
  content:"";width:9px;height:5px;margin-top:-2px;
  border-left:2px solid #fff;border-bottom:2px solid #fff;
  transform:rotate(-45deg);
}
.weekdays button{
  border:0;border-radius:8px;background:rgba(255,255,255,.045);
  box-shadow:inset 0 0 0 .5px rgba(255,255,255,.08);
}
.weekdays button.is-on{
  background:color-mix(in srgb,var(--accent) 30%,transparent);
  box-shadow:inset 0 0 0 .5px rgba(168,146,255,.5),0 4px 14px -10px rgba(139,108,255,.9);
}
@media (prefers-reduced-motion:reduce){
  .btn,.rail__btn,.lg-switch-thumb,.lg-switch-fill,.lg-segmented-thumb{transition:none}
}
@media (prefers-reduced-transparency:reduce){
  .panel,.topbar,.savebar,.drawer,.brandnote,.toast,.qr-box,input[type=text],input[type=password],input[type=number],input[type=url],select,textarea{
    -webkit-backdrop-filter:none;backdrop-filter:none;
    background:#151519;
  }
}
</style>
</head>
<body>
<div class="wallpaper" aria-hidden="true" data-glisse-backdrop=""></div>
<div class="app">

<header class="topbar">
  <div class="brand">
    <span class="brand__mark" aria-hidden="true">
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round">
        <path d="M12 2.6 4.6 5.4v6.1c0 4.4 3 8.2 7.4 9.9 4.4-1.7 7.4-5.5 7.4-9.9V5.4L12 2.6z"/>
        <path d="M8.6 13.4h2.2l1.1-3.1 1.6 5 1-1.9h2"/>
      </svg>
    </span>
    <span class="brand__text">
      <h1 class="brand__name" id="node-name">POPOPX Mac Node</h1>
      <span class="brand__claim" data-i18n="brandClaim"></span>
      <span class="brand__sub" data-i18n="brandSub"></span>
      <span class="brand__sub mono" id="node-ref"></span>
    </span>
  </div>
  <div class="chip" title="POPOPX-XXXX" id="chip-mem" data-i18n="loadingShort"></div>
  <div class="chip chip--ghost mono" id="serial-ref"></div>
  <div class="topbar__right">
    <span id="clock" aria-live="off">--:--:--</span>
    <button class="chip chip--ghost" id="conn" data-state="connecting" title="连接中">
      <span class="dot" id="dot" data-state="connecting"></span>
      <span id="conn-text" data-i18n="connecting"></span>
    </button>
    <div class="lang" role="group" data-i18n-aria="langGroup" aria-label="Console language">
      <select class="lang__select" id="lang-select" data-ppx-change="PPX.setLang(this.value)"></select>
      <span class="lang__caret" aria-hidden="true">▾</span>
    </div>
  </div>
</header>

<div id="offline" class="banner" hidden>
  <span data-i18n="offlineBanner"></span>
  <button class="btn btn--mini" data-ppx-click="PPX.retry()" data-i18n="retry"></button>
</div>

<div id="sec-alert" class="banner banner--alert" hidden>
  <span id="sec-alert-text"></span>
</div>

<nav class="rail" data-i18n-aria="railAria" aria-label="Setup steps">
  <button class="rail__btn is-on" id="rail-1" data-step="1" data-status="todo" data-ppx-click="PPX.step(1)">
    <span class="rail__idx">01</span>
    <span class="rail__name" data-i18n="s1"></span>
    <span class="rail__badge" id="railbadge-1"></span>
  </button>
  <button class="rail__btn" id="rail-2" data-step="2" data-status="todo" data-ppx-click="PPX.step(2)">
    <span class="rail__idx">02</span>
    <span class="rail__name" data-i18n="s2"></span>
    <span class="rail__badge" id="railbadge-2"></span>
  </button>
  <button class="rail__btn" id="rail-3" data-step="3" data-status="todo" data-ppx-click="PPX.step(3)">
    <span class="rail__idx">03</span>
    <span class="rail__name" data-i18n="s3"></span>
    <span class="rail__badge" id="railbadge-3"></span>
  </button>
  <button class="rail__btn" id="rail-4" data-step="4" data-status="todo" data-ppx-click="PPX.step(4)">
    <span class="rail__idx">04</span>
    <span class="rail__name" data-i18n="s4"></span>
    <span class="rail__badge" id="railbadge-4"></span>
  </button>
  <button class="rail__btn" id="rail-5" data-step="5" data-status="todo" data-ppx-click="PPX.step(5)">
    <span class="rail__idx">05</span>
    <span class="rail__name" data-i18n="s5"></span>
    <span class="rail__badge" id="railbadge-5"></span>
  </button>
</nav>

<main>
<section class="step" id="step-1">
  <div class="panel" id="ob-panel">
    <div class="panel__head">
      <h2><span data-i18n="obTitle"></span></h2>
      <span class="tag tag--off" id="ob-badge" data-i18n="loadingShort"></span>
    </div>
    <p class="panel__sub" data-i18n="obDesc"></p>
    <div class="grid grid--stats" id="ob-stats"></div>
    <p class="field__note" id="ob-advice" data-ppx-style="margin-top:8px"></p>
    <div class="grid grid--split" data-ppx-style="margin-top:12px">
      <div class="stack">
        <span class="field__label" data-i18n="obReady"></span>
        <div class="pills" id="ob-ready"></div>
        <span class="field__label" data-i18n="obOptional"></span>
        <div class="pills" id="ob-optional"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn" id="ob-refresh" data-ppx-click="PPX.obRefresh(true)"><span data-i18n="obRegenerate"></span></button>
        </div>
        <p class="field__note" id="ob-note"></p>
        <p class="field__note" data-i18n="obBoundary"></p>
      </div>
      <div class="stack">
        <div class="panel__head"><h4 data-i18n="obPairing"></h4><span class="tag" id="ob-id-tag">—</span></div>
        <div class="qr-box">
          <div class="qr-wrap" id="ob-qr-wrap">
            <img id="ob-qr" class="qr-img" alt="">
          </div>
        </div>
        <div class="code" id="ob-uri"></div>
        <div class="pv-line" id="ob-status"></div>
      </div>
    </div>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h2><span data-i18n="s1Title"></span></h2>
      <span class="tag tag--off" id="install-badge" data-i18n="loadingShort"></span>
    </div>
    <p class="panel__sub" data-i18n="s1Desc"></p>
    <div class="grid grid--stats" id="stats"></div>
  </div>

  <div class="grid grid--split" data-ppx-style="margin-top:12px">
    <div class="stack">
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="memTitle"></h3><span class="tag" id="tier-tag">—</span></div>
        <div id="gauge"></div>
        <hr class="hair">
        <div class="btn-row">
          <button class="btn btn--primary" id="btn-deploy" data-ppx-click="PPX.installStart()">
            <span data-i18n="deploy"></span>
          </button>
          <button class="btn" id="btn-cancel" data-ppx-click="PPX.installCancel()" hidden><span data-i18n="cancelInstall"></span></button>
        </div>
        <p class="field__note" id="deploy-hint" data-i18n="idleHint" data-ppx-style="margin-top:8px"></p>
      </section>

      <section class="panel">
        <div class="panel__head"><h3 data-i18n="toolchainTitle"></h3></div>
        <div class="pills" id="toolchain"></div>
      </section>
    </div>

    <div class="stack">
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="planTitle"></h3><span class="tag tag--accent" id="plan-llm">—</span></div>
        <div class="tscroll"><table class="table" id="ladder"></table></div>
        <p class="field__note" data-i18n="planScopeNote"></p>
        <p class="field__note" id="plan-note" data-ppx-style="margin-top:8px"></p>
        <hr class="hair">
        <span class="field__label" data-i18n="modelTitle"></span>
        <select id="model-select" data-ppx-change="PPX.modelPick()"></select>
        <div class="engine__meta" id="model-live"></div>
        <p class="field__note" id="model-note"></p>
        <button class="btn btn--mini" id="model-copy" data-ppx-click="PPX.modelCopy()" hidden></button>
        <hr class="hair">
        <div class="panel__head">
          <h4 data-i18n="modelCardTitle"></h4>
          <span class="tag" id="model-mode-tag">—</span>
        </div>
        <p class="field__note" id="model-mode-head"></p>
        <div class="pills" id="model-features"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--primary" id="model-pull-btn" data-ppx-click="PPX.modelPull()"><span id="model-pull-label" data-i18n="modelPullBtn"></span></button>
          <button class="btn" id="model-cancel-btn" data-ppx-click="PPX.modelCancel()" hidden><span data-i18n="modelCancelBtn"></span></button>
          <button class="btn" id="model-lite-btn" data-ppx-click="PPX.modelLightweight()"><span id="model-lite-label"></span></button>
        </div>
        <div class="pullbar" id="model-barwrap" hidden><i id="model-bar"></i></div>
        <p class="field__note" id="model-pull-note"></p>
        <p class="field__note" data-i18n="modelBoundary"></p>
      </section>

      <section class="panel">
        <div class="panel__head"><h3 data-i18n="stepsTitle"></h3></div>
        <ul class="checklist" id="checklist"></ul>
      </section>

      <section class="panel">
        <div class="panel__head"><h3 data-i18n="logTitle"></h3></div>
        <div class="term">
          <div class="term__head">
            <span class="term__title">node · install.log</span>
            <label class="sr" for="log-filter" data-i18n="levelFilter"></label>
            <select id="log-filter" data-ppx-change="PPX.logFilter()">
              <option value="all" data-i18n="filterAll"></option>
              <option value="info" data-i18n="filterInfo"></option>
              <option value="notice" data-i18n="filterNotice"></option>
              <option value="warning" data-i18n="filterWarning"></option>
              <option value="error" data-i18n="filterError"></option>
            </select>
            <button class="btn btn--mini" data-ppx-click="PPX.logCopy()" data-i18n="copyLog"></button>
            <button class="btn btn--mini" data-ppx-click="PPX.logClear()" data-i18n="clearLog"></button>
          </div>
          <div class="term__body" id="log"></div>
          <div class="term__foot">
            <button class="btn btn--tiny" id="lockbtn" data-ppx-click="PPX.logUnlock()" hidden><span data-i18n="logUnlock"></span></button>
            <span class="mute" id="logcount"></span>
          </div>
        </div>
      </section>
    </div>
  </div>
</section>

<section class="step" id="step-2" hidden>
  <div class="grid grid--split">
    <div class="stack">
      <div class="panel pair-root" id="pair-root">
        <div class="panel__head">
          <h2 data-ppx-style="font-size:clamp(15px,1.15vw,18px)" data-i18n="qrTitle"></h2>
          <span class="tag" id="pair-badge" data-i18n="loadingShort"></span>
        </div>
        <p class="panel__sub" data-i18n="qrSub"></p>
        <div class="btn-row pair-actions">
          <button class="btn btn--primary" id="pair-generate" data-ppx-click="PPX.generatePairing()"><span data-i18n="generateQR"></span></button>
          <button class="btn btn--ghost" id="pair-copy-link" data-ppx-click="PPX.copyPairLink()" data-i18n="copyPairLink"></button>
        </div>
        <div id="pair-body"></div>
      </div>

      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="devices"></h3>
          <span class="tag" id="devices-count">0</span>
        </div>
        <div id="devices"></div>
      </section>
    </div>

    <div class="stack">
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="bridgeTitle"></h3><span class="tag" id="daemon-tag">—</span></div>
        <div class="grid grid--stats" id="bridge"></div>
        <p class="field__note mono" id="bridge-binary" data-ppx-style="margin-top:8px"></p>
        <p class="field__note mono" id="bridge-install" data-ppx-style="margin-top:6px"></p>
      </section>
    </div>
  </div>
</section>

<section class="step" id="step-3" hidden>
  <div class="panel">
    <div class="panel__head"><h2 data-i18n="s3Title"></h2><span class="tag" id="engines-badge">—</span></div>
    <p class="panel__sub" data-i18n="s3Desc"></p>
    <div class="engines" id="engines"></div>
  </div>

  <section class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head"><h3 data-i18n="ehTitle"></h3><span class="tag" id="eh-badge">—</span></div>
    <p class="panel__sub" data-i18n="ehDesc"></p>
    <div class="btn-row">
      <button class="btn btn--ghost" id="eh-refresh" data-ppx-click="PPX.engineHistory(true)" data-i18n="ehRefresh"></button>
    </div>
    <p class="field__note" id="eh-warning" hidden></p>
    <div id="eh-history"></div>
  </section>

  <section class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head"><h3 data-i18n="wfTitle"></h3><span class="tag" id="wf-badge">—</span></div>
    <p class="panel__sub" data-i18n="wfDesc"></p>
    <div class="btn-row">
      <button class="btn btn--ghost" id="wf-refresh" data-ppx-click="PPX.workflowList(true)" data-i18n="wfRefresh"></button>
    </div>
    <p class="field__note" id="wf-warning" hidden></p>
    <div id="wf-defs"></div>
    <hr class="hair">
    <span class="field__label" data-i18n="wfRunsTitle"></span>
    <div id="wf-runs"></div>
  </section>

  <section class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head"><h3 data-i18n="knTitle"></h3><span class="tag" id="kn-badge">—</span></div>
    <p class="panel__sub" data-i18n="knDesc"></p>
    <div class="btn-row">
      <button class="btn btn--ghost" id="kn-refresh" data-ppx-click="PPX.knowledgeList(true)" data-i18n="knRefresh"></button>
    </div>
    <p class="field__note" id="kn-warning" hidden></p>
    <div class="grid grid--split">
      <div class="stack">
        <span class="field__label" data-i18n="knCollections"></span>
        <div id="kn-collections"></div>
        <hr class="hair">
        <span class="field__label" data-i18n="knNewCollection"></span>
        <label class="field">
          <span class="field__label" data-i18n="knCollectionID"></span>
          <input id="kn-cid" type="text" dir="ltr" spellcheck="false" maxlength="64" placeholder="manuals">
        </label>
        <label class="field">
          <span class="field__label" data-i18n="knCollectionName"></span>
          <input id="kn-cname" type="text" maxlength="80">
        </label>
        <label class="field">
          <span class="field__label" data-i18n="knCollectionSummary"></span>
          <input id="kn-csummary" type="text" maxlength="400">
        </label>
        <div class="btn-row">
          <button class="btn btn--mini" data-ppx-click="PPX.knowledgeCreate()" data-i18n="knCreate"></button>
        </div>
        <hr class="hair">
        <span class="field__label" data-i18n="knImport"></span>
        <label class="field">
          <span class="field__label" data-i18n="knTargetCollection"></span>
          <select id="kn-target"></select>
        </label>
        <label class="field">
          <span class="field__label" data-i18n="knDocTitle"></span>
          <input id="kn-title" type="text" maxlength="160">
        </label>
        <label class="field">
          <span class="field__label" data-i18n="knDocText"></span>
          <textarea id="kn-text" rows="4"></textarea>
        </label>
        <div class="btn-row">
          <button class="btn btn--mini" data-ppx-click="PPX.knowledgeImportText()" data-i18n="knImportText"></button>
          <button class="btn btn--tiny" data-ppx-click="PPX.knowledgePick()" data-i18n="knImportFile"></button>
          <input type="file" id="kn-file" data-ppx-style="display:none" data-ppx-change="PPX.knowledgeFile(this)">
        </div>
        <label class="field">
          <span class="field__label" data-i18n="knFolderPath"></span>
          <input id="kn-folder" type="text" dir="ltr" spellcheck="false" maxlength="1024" placeholder="…/notes">
        </label>
        <div class="btn-row">
          <button class="btn btn--tiny" data-ppx-click="PPX.knowledgeFolder()" data-i18n="knImportFolder"></button>
        </div>
        <p class="field__note" data-i18n="knDocHint"></p>
      </div>
      <div class="stack">
        <label class="field">
          <span class="field__label" data-i18n="knQuery"></span>
          <input id="kn-query" type="text" maxlength="200">
        </label>
        <div class="btn-row">
          <button class="btn btn--primary" data-ppx-click="PPX.knowledgeSearch()" data-i18n="knSearch"></button>
        </div>
        <div id="kn-hits"></div>
        <hr class="hair">
        <div class="btn-row">
          <button class="btn btn--bad" data-ppx-click="PPX.knowledgeEraseAll()" data-i18n="knEraseAll"></button>
        </div>
        <p class="field__note" data-i18n="knEraseNote"></p>
      </div>
    </div>
    <hr class="hair">
    <span class="field__label" data-i18n="knDocs"></span>
    <div id="kn-docs"></div>
  </section>

  <section class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head"><h3 data-i18n="mtTitle"></h3><span class="tag" id="mt-badge">—</span></div>
    <p class="panel__sub" data-i18n="mtDesc"></p>
    <div class="grid grid--stats" id="mt-stats"></div>
    <p class="field__note" id="mt-warning" hidden></p>
    <div class="btn-row">
      <button class="btn btn--ghost" id="mt-refresh" data-ppx-click="PPX.metricsStatus(true)" data-i18n="mtRefresh"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.metricsCopy()" data-i18n="mtCopy"></button>
      <button class="btn btn--tiny" id="mt-reset" data-ppx-click="PPX.metricsReset()" data-i18n="mtReset"></button>
    </div>
    <p class="field__note" data-i18n="mtResetNote"></p>
    <hr class="hair">
    <span class="field__label" data-i18n="mtSamplesTitle"></span>
    <div class="list" id="mt-samples"></div>
  </section>

  <div class="grid grid--split" data-ppx-style="margin-top:12px">
    <div class="stack">
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="meshTitle"></h3><span class="tag" id="mesh-tag">—</span></div>
        <div id="mesh"></div>
      </section>
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="arkTitle"></h3><span class="tag" id="ark-tag">—</span></div>
        <div id="ark"></div>
      </section>
    </div>
    <div class="stack">
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="sentinelTitle"></h3><span class="tag" id="sentinel-tag">—</span></div>
        <div id="sentinel"></div>
      </section>
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="drillTitle"></h3></div>
        <div id="drill"></div>
      </section>
    </div>
  </div>

  <div class="savebar">
    <div class="savebar__state">
      <span class="savebar__text" id="save-text" data-i18n="saved"></span>
      <span class="savebar__rev mono" id="save-rev"></span>
    </div>
    <button class="btn" data-ppx-click="PPX.revert()" data-i18n="revert"></button>
    <button class="btn btn--primary" id="btn-save" data-ppx-click="PPX.save()" data-i18n="save"></button>
  </div>
</section>

<section class="step" id="step-4" hidden>
  <div class="panel">
    <div class="panel__head">
      <h2 data-i18n="s4Title"></h2>
      <span class="tag" id="pv-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="s4Desc"></p>
    <div class="grid grid--stats" id="pv-stats"></div>
    <hr class="hair">
    <p class="field__note" data-i18n="pvGuarantee"></p>
  </div>

  <div class="grid grid--split" data-ppx-style="margin-top:12px">
    <div class="stack">
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="pvAccessTitle"></h3>
          <span class="tag" id="pv-auth-tag">—</span>
        </div>
        <div id="pv-access"></div>
        <hr class="hair">
        <div class="btn-row">
          <button class="btn btn--mini" id="pv-ask" data-ppx-click="PPX.pvAuthorize()">—</button>
          <button class="btn btn--mini" id="pv-check" data-ppx-click="PPX.pvCheck()" data-i18n="pvCheck"></button>
        </div>
        <div class="engine__meta" id="pv-check-out"></div>
        <p class="field__note" data-i18n="pvAuthNote"></p>
        <hr class="hair">
        <span class="field__label" data-i18n="pvDirsTitle"></span>
        <div id="pv-dirs"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" id="pv-adddir" data-ppx-click="PPX.pvAddDir()" data-i18n="pvDirAdd"></button>
        </div>
        <p class="field__note" data-i18n="pvDirHint"></p>
        <hr class="hair">
        <span class="field__label" data-i18n="pvDirsKnown"></span>
        <div class="list" id="pv-dirs-known"></div>
        <p class="field__note" data-i18n="pvDirsKnownNote"></p>
      </section>
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="pvRulesTitle"></h3></div>
        <div id="pv-rules"></div>
      </section>
    </div>

    <div class="stack">
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="pvPropTitle"></h3>
          <span class="tag" id="pv-prop-tag">0</span>
        </div>
        <div class="pv" id="pv-proposals"></div>
      </section>
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="pvBookTitle"></h3>
          <span class="tag" id="pv-book-tag">0</span>
        </div>
        <div class="pv" id="pv-bookings"></div>
      </section>
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="pvAuditTitle"></h3>
          <button class="btn btn--tiny" data-ppx-click="PPX.pvAuditCopy()" data-i18n="pvAuditCopy"></button>
        </div>
        <div class="pv-log" id="pv-audit"></div>
      </section>
    </div>
  </div>

  <div class="savebar">
    <div class="savebar__state">
      <span class="savebar__text" id="pv-save-text" data-i18n="saved"></span>
      <span class="savebar__rev mono" id="pv-save-rev"></span>
    </div>
    <button class="btn" data-ppx-click="PPX.revert()" data-i18n="revert"></button>
    <button class="btn btn--primary" id="pv-save" data-ppx-click="PPX.save()" data-i18n="save"></button>
  </div>
</section>

<section class="step" id="step-5" hidden>
  <div class="panel">
    <div class="panel__head">
      <h2 data-i18n="s5Title"></h2>
      <span class="tag" id="hv-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="s5Desc"></p>
    <div class="grid grid--stats" id="hv-stats"></div>
    <hr class="hair">
    <p class="field__note" data-i18n="hvGuarantee"></p>
  </div>

  <div class="grid grid--split" data-ppx-style="margin-top:12px">
    <div class="stack">
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="hvDiscTitle"></h3>
          <span class="tag" id="hv-disc-tag">—</span>
        </div>
        <div class="pv" id="hv-caps"><div class="empty" data-i18n="hvDiscIdle"></div></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" id="hv-scan" data-ppx-click="PPX.hvScan()" data-i18n="hvScan"></button>
        </div>
        <p class="field__note" id="hv-bound"></p>
      </section>
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="hvPropTitle"></h3>
          <span class="tag" id="hv-prop-tag">0</span>
        </div>
        <div class="pv" id="hv-proposals"></div>
      </section>
    </div>

    <div class="stack">
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="hvSwitchTitle"></h3></div>
        <div id="hv-switches"></div>
        <p class="field__note" data-i18n="hvSwitchNote"></p>
        <hr class="hair">
        <div class="fields" id="hv-fields"></div>
        <hr class="hair">
        <span class="field__label" data-i18n="hvEntitiesTitle"></span>
        <div id="hv-entities"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" id="hv-addentity" data-ppx-click="PPX.hvAddEntity()" data-i18n="hvEntityAdd"></button>
        </div>
        <p class="field__note" data-i18n="hvEntityNote"></p>
        <hr class="hair">
        <span class="field__label" data-i18n="hvTargetsTitle"></span>
        <div id="hv-targets"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--tiny" id="hv-addtarget" data-ppx-click="PPX.hvAddTarget()" data-i18n="hvTargetAdd"></button>
        </div>
        <p class="field__note" data-i18n="hvTargetNote"></p>
      </section>
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="hvStatusTitle"></h3></div>
        <div class="list" id="hv-status"><div class="empty" data-i18n="hvStatusIdle"></div></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--tiny" data-ppx-click="PPX.hvStatus()" data-i18n="hvRefresh"></button>
        </div>
        <p class="field__note" data-i18n="hvGateNote"></p>
      </section>
    </div>
  </div>

  <div class="grid grid--split" data-ppx-style="margin-top:12px">
    <div class="stack">
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="upTitle"></h3>
          <span class="tag" id="up-badge">—</span>
        </div>
        <p class="panel__sub" data-i18n="upDesc"></p>
        <div class="grid grid--stats" id="up-stats"></div>
        <div class="pv" id="up-pending"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" id="up-check" data-ppx-click="PPX.upCheck()" data-i18n="upCheck"></button>
        </div>
        <p class="field__note" id="up-bound"></p>
      </section>
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="suTitle"></h3>
          <span class="tag" id="su-badge">—</span>
        </div>
        <p class="panel__sub" data-i18n="suDesc"></p>
        <div class="grid grid--stats" id="su-stats"></div>
        <div class="pv" id="su-status"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" id="su-check" data-ppx-click="PPX.suCheck()" data-i18n="suCheck"></button>
          <button class="btn btn--mini btn--ok" id="su-force" data-ppx-click="PPX.suForce()" data-i18n="suForce" disabled></button>
        </div>
        <div class="btn-row" data-ppx-style="margin-top:6px" id="su-policy">
          <button class="btn btn--tiny" id="su-policy-manual" data-ppx-click="PPX.suPolicy('manual')" data-i18n="suPolicyManual"></button>
          <button class="btn btn--tiny" id="su-policy-security_only" data-ppx-click="PPX.suPolicy('security_only')" data-i18n="suPolicySecurity"></button>
          <button class="btn btn--tiny" id="su-policy-auto" data-ppx-click="PPX.suPolicy('auto')" data-i18n="suPolicyAuto"></button>
        </div>
        <p class="field__note" data-i18n="suPolicyNote"></p>
        <div class="list" id="su-audit"><div class="empty" data-i18n="suAuditIdle"></div></div>
        <p class="field__note" data-i18n="suBoundary"></p>
      </section>
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="dcFeedTitle"></h3>
          <span class="tag" id="dc-feed-tag">0</span>
        </div>
        <div class="grid grid--stats" id="dc-stats"></div>
        <div class="list" id="dc-list"><div class="empty" data-i18n="dcEmpty"></div></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" id="dc-refresh" data-ppx-click="PPX.dcRefresh()" data-i18n="dcRefresh"></button>
        </div>
        <p class="field__note" data-i18n="dcRefreshNote"></p>
      </section>
    </div>

    <div class="stack">
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="upConfigTitle"></h3></div>
        <div id="up-switch"></div>
        <p class="field__note" data-i18n="upSwitchNote"></p>
        <hr class="hair">
        <div class="fields" id="up-fields"></div>
        <p class="field__note" data-i18n="upGateNote"></p>
      </section>
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="dcConfigTitle"></h3>
          <span class="tag" id="dc-badge">—</span>
        </div>
        <div id="dc-switch"></div>
        <p class="field__note" data-i18n="dcSwitchNote"></p>
        <hr class="hair">
        <div class="fields" id="dc-fields"></div>
        <hr class="hair">
        <span class="field__label" data-i18n="dcFoldersTitle"></span>
        <div id="dc-folders"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--tiny" id="dc-folder-add" data-ppx-click="PPX.dcAddFolder()" data-i18n="dcFolderAdd"></button>
        </div>
        <p class="field__note" data-i18n="dcFolderNote"></p>
        <hr class="hair">
        <span class="field__label" data-i18n="dcFeedsTitle"></span>
        <div id="dc-feeds"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--tiny" id="dc-feed-add" data-ppx-click="PPX.dcAddFeed()" data-i18n="dcFeedAdd"></button>
        </div>
        <p class="field__note" data-i18n="dcFeedNote"></p>
        <hr class="hair">
        <span class="field__label" data-i18n="dcMcpTitle"></span>
        <div id="dc-mcp"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--tiny" id="dc-mcp-add" data-ppx-click="PPX.dcAddMcp()" data-i18n="dcMcpAdd"></button>
        </div>
        <p class="field__note" data-i18n="dcMcpNote"></p>
      </section>
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="dcSourcesTitle"></h3>
          <span class="tag" id="dc-src-tag">0</span>
        </div>
        <div class="list" id="dc-sources"><div class="empty" data-i18n="dcSourcesIdle"></div></div>
        <p class="field__note" data-i18n="dcSourcesNote"></p>
      </section>
    </div>
  </div>

  <div class="grid grid--split" data-ppx-style="margin-top:12px">
    <div class="stack">
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="geTitle"></h3>
          <span class="tag" id="ge-badge">—</span>
        </div>
        <p class="panel__sub" data-i18n="geDesc"></p>
        <div class="grid grid--stats" id="ge-stats"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" id="ge-start" data-ppx-click="PPX.geStart()" data-i18n="geStart"></button>
          <button class="btn btn--mini" id="ge-stop" data-ppx-click="PPX.geStop()" data-i18n="geStop"></button>
          <button class="btn btn--mini" id="ge-health" data-ppx-click="PPX.geHealth()" data-i18n="geHealth"></button>
        </div>
        <div class="pv" id="ge-state"></div>
        <p class="field__note" id="ge-bound"></p>
        <p class="field__note" id="ge-policy"></p>
        <p class="field__note" id="ge-licence"></p>
      </section>
      <section class="panel">
        <div class="panel__head">
          <h3 data-i18n="geMcpTitle"></h3>
          <span class="tag" id="ge-mcp-tag">—</span>
        </div>
        <div class="list" id="ge-tools"><div class="empty" data-i18n="geToolsIdle"></div></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--tiny" data-ppx-click="PPX.geControl('register')" data-i18n="geMcpRegister"></button>
          <button class="btn btn--tiny" data-ppx-click="PPX.geControl('syncTools')" data-i18n="geMcpSync"></button>
          <button class="btn btn--tiny" data-ppx-click="PPX.geControl('unregister')" data-i18n="geMcpUnregister"></button>
        </div>
        <p class="field__note" id="ge-mcp-note"></p>
      </section>
    </div>

    <div class="stack">
      <section class="panel">
        <div class="panel__head"><h3 data-i18n="geConfigTitle"></h3></div>
        <div id="ge-switch"></div>
        <p class="field__note" data-i18n="geSwitchNote"></p>
        <hr class="hair">
        <div class="fields" id="ge-fields"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--tiny" data-ppx-click="PPX.geControl('verify')" data-i18n="geVerify"></button>
          <button class="btn btn--tiny" data-ppx-click="PPX.geControl('install')" data-i18n="geInstall"></button>
        </div>
        <p class="field__note" data-i18n="geInstallNote"></p>
        <hr class="hair">
        <span class="field__label" data-i18n="geCredTitle"></span>
        <div class="list" id="ge-creds"></div>
        <p class="field__note" data-i18n="geCredNote"></p>
      </section>
    </div>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="asTitle"></h3>
      <span class="tag" id="as-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="asDesc"></p>
    <div class="grid grid--stats" id="as-stats"></div>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="asInklingTitle"></h3>
      <span class="tag" id="as-inkling-state">—</span>
    </div>
    <p class="panel__sub" data-i18n="asInklingDesc"></p>
    <div class="list" id="as-inkling"></div>
    <div class="list" id="as-inkling-switches" data-ppx-style="margin-top:8px"></div>
    <p class="field__note" id="as-inkling-detail"></p>
    <p class="field__note mono" id="as-inkling-pull"></p>
    <div class="btn-row" data-ppx-style="margin-top:8px">
      <button class="btn btn--tiny" data-ppx-click="PPX.asRun('inklingProbe')" data-i18n="asInklingProbe"></button>
    </div>
    <p class="field__note" data-i18n="asInklingNote"></p>
    <div class="grid grid--split" data-ppx-style="margin-top:12px">
      <div class="stack">
        <span class="field__label" data-i18n="asSwitchesTitle"></span>
        <div id="as-switches"></div>
        <p class="field__note" data-i18n="asSwitchNote"></p>
        <hr class="hair">
        <div class="fields" id="as-fields"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" data-ppx-click="PPX.asRun('briefingNow')" data-i18n="asBriefingNow"></button>
          <button class="btn btn--mini" data-ppx-click="PPX.asRun('patrolNow')" data-i18n="asPatrolNow"></button>
          <button class="btn btn--mini" data-ppx-click="PPX.asRun('refreshMail')" data-i18n="asMailNow"></button>
        </div>
        <p class="field__note" id="as-last-report"></p>
        <hr class="hair">
        <span class="field__label" data-i18n="asRepairsTitle"></span>
        <div id="as-repairs"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--tiny" id="as-addrepair" data-ppx-click="PPX.asAddRepair()" data-i18n="asRepairAdd"></button>
        </div>
        <p class="field__note" data-i18n="asRepairsNote"></p>
      </div>
      <div class="stack">
        <span class="field__label" data-i18n="asConnectorsTitle"></span>
        <div class="list" id="as-connectors"></div>
        <p class="field__note" data-i18n="asConnectorsNote"></p>
        <hr class="hair">
        <span class="field__label" data-i18n="asMailCredsTitle"></span>
        <div id="as-creds"></div>
        <p class="field__note" data-i18n="asCredNote"></p>
      </div>
    </div>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="asPendingTitle"></h3>
      <span class="tag" id="as-pending-tag">0</span>
    </div>
    <div class="pv" id="as-pending"></div>
    <div class="btn-row" data-ppx-style="margin-top:8px">
      <button class="btn btn--tiny" data-ppx-click="PPX.asRun('cancelPending')" data-i18n="asCancelAll"></button>
    </div>
    <p class="field__note" data-i18n="asPendingNote"></p>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="asAuditTitle"></h3>
      <span class="tag" id="as-audit-tag">0</span>
    </div>
    <div class="list" id="as-audit"></div>
    <p class="field__note" id="as-boundary"></p>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="cmpTitle"></h3>
      <span class="tag" id="cmp-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="cmpDesc"></p>
    <div class="grid grid--stats" id="cmp-stats"></div>
    <p class="field__note" id="cmp-boundary"></p>
    <p class="field__note" data-i18n="cmpLangNote"></p>
    <div class="btn-row" data-ppx-style="margin-top:8px">
      <button class="btn btn--mini" id="cmp-probe-btn" data-ppx-click="PPX.cmpControl('probe')" data-i18n="cmpProbe"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.cmpControl('status')" data-i18n="cmpRefresh"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.cmpControl('purge')" data-i18n="cmpPurge"></button>
    </div>
    <p class="field__note mono" id="cmp-probe"></p>
    <p class="field__note" data-i18n="cmpProbeNote"></p>
    <hr class="hair">
    <div class="grid grid--split">
      <div class="stack">
        <span class="field__label" data-i18n="cmpPolicyTitle"></span>
        <div id="cmp-switch"></div>
        <div class="fields" id="cmp-fields"></div>
        <p class="field__note" data-i18n="cmpPolicyNote"></p>
      </div>
      <div class="stack">
        <span class="field__label" data-i18n="cmpWorkersTitle"></span>
        <div class="list" id="cmp-workers"></div>
        <p class="field__note" data-i18n="cmpWorkersNote"></p>
      </div>
    </div>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="cmpJobsTitle"></h3>
      <span class="tag" id="cmp-jobs-tag">0</span>
    </div>
    <div class="list" id="cmp-jobs"><div class="empty" data-i18n="cmpJobsIdle"></div></div>
    <p class="field__note" data-i18n="cmpJobsNote"></p>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="cmpErasureTitle"></h3>
      <span class="tag" id="cmp-erasure-tag">0</span>
    </div>
    <div class="list" id="cmp-erasures"></div>
    <p class="field__note" data-i18n="cmpErasureNote"></p>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="alTitle"></h3>
      <span class="tag" id="al-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="alDesc"></p>
    <div class="grid grid--stats" id="al-stats"></div>
    <p class="field__note" id="al-boundary"></p>
    <div class="grid grid--split">
      <div class="stack">
        <span class="field__label" data-i18n="alIssueTitle"></span>
        <div class="fields">
          <label class="field">
            <span class="field__label" data-i18n="alLabelField"></span>
            <input id="al-label" type="text" dir="ltr" spellcheck="false" maxlength="60" placeholder="OpenClaw">
          </label>
          <label class="field">
            <span class="field__label" data-i18n="alTTLField"></span>
            <select id="al-ttl">
              <option value="3600" data-i18n="alTTL1h"></option>
              <option value="86400" data-i18n="alTTL24h"></option>
            </select>
          </label>
        </div>
        <span class="field__label" data-i18n="alEnginesField"></span>
        <div id="al-engines"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" data-ppx-click="PPX.alIssue()" data-i18n="alIssue"></button>
          <button class="btn btn--tiny" data-ppx-click="PPX.alControl('revokeAll')" data-i18n="alRevokeAll"></button>
        </div>
        <p class="field__note" data-i18n="alIssueNote"></p>
        <div class="pv" id="al-token"></div>
      </div>
      <div class="stack">
        <div class="panel__head">
          <span class="field__label" data-i18n="alListTitle"></span>
          <span class="tag" id="al-list-tag">0</span>
        </div>
        <div class="list" id="al-list"><div class="empty" data-i18n="alEmpty"></div></div>
        <p class="field__note" data-i18n="alListNote"></p>
      </div>
    </div>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="wsTitle"></h3>
      <span class="tag tag--off" id="ws-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="wsDesc"></p>
    <div class="grid grid--stats" id="ws-stats"></div>
    <div class="btn-row" data-ppx-style="margin-top:8px">
      <button class="btn btn--tiny" data-ppx-click="PPX.wsRefresh(true)" data-i18n="wsRefresh"></button>
    </div>
    <p class="field__note" data-i18n="wsIdentityNote"></p>
    <div class="fields">
      <label class="field">
        <span class="field__label" data-i18n="wsExecAgentField"></span>
        <input id="ws-exec-agent" type="text" dir="ltr" spellcheck="false" maxlength="80" placeholder="agent.openclaw">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="wsFingerprintField"></span>
        <input id="ws-exec-fingerprint" type="text" dir="ltr" spellcheck="false" maxlength="128" placeholder="mac-mini-device-fp">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="wsLeaseTokenField"></span>
        <input id="ws-exec-lease" type="password" dir="ltr" spellcheck="false" maxlength="128" placeholder="ppxlease-…">
      </label>
    </div>
    <hr class="hair">
    <div class="grid grid--split">
      <div class="stack">
        <span class="field__label" data-i18n="wsAgentTitle"></span>
        <div class="fields">
          <label class="field">
            <span class="field__label" data-i18n="wsAgentIdField"></span>
            <input id="ws-register-id" type="text" dir="ltr" spellcheck="false" maxlength="80" placeholder="agent.openclaw">
          </label>
          <label class="field">
            <span class="field__label" data-i18n="wsAgentNameField"></span>
            <input id="ws-register-name" type="text" dir="ltr" spellcheck="false" maxlength="80" placeholder="OpenClaw">
          </label>
        </div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" data-ppx-click="PPX.wsRegister()" data-i18n="wsRegister"></button>
        </div>
        <p class="field__note" data-i18n="wsRegisterNote"></p>
        <div class="panel__head">
          <span class="field__label" data-i18n="wsAgentsTitle"></span>
          <span class="tag" id="ws-agents-tag">0</span>
        </div>
        <div class="list" id="ws-agents"><div class="empty" data-i18n="wsAgentsEmpty"></div></div>
      </div>
      <div class="stack">
        <div class="panel__head">
          <span class="field__label" data-i18n="wsApprovalsTitle"></span>
          <span class="tag" id="ws-approvals-tag">0</span>
        </div>
        <div class="list" id="ws-approvals"><div class="empty" data-i18n="wsApprovalsEmpty"></div></div>
        <p class="field__note" data-i18n="wsApprovalsNote"></p>
      </div>
    </div>
    <hr class="hair">
    <div class="grid grid--split">
      <div class="stack">
        <span class="field__label" data-i18n="wsGrantIssueTitle"></span>
        <div class="fields">
          <label class="field">
            <span class="field__label" data-i18n="wsGrantAgentField"></span>
            <input id="ws-grant-agent" type="text" dir="ltr" spellcheck="false" maxlength="80" placeholder="agent.openclaw">
          </label>
          <label class="field">
            <span class="field__label" data-i18n="wsGrantFingerprintField"></span>
            <input id="ws-grant-fingerprint" type="text" dir="ltr" spellcheck="false" maxlength="128" placeholder="mac-mini-device-fp">
          </label>
          <label class="field">
            <span class="field__label" data-i18n="wsGrantLeaseField"></span>
            <input id="ws-grant-lease" type="text" dir="ltr" spellcheck="false" maxlength="80" placeholder="lease-id">
          </label>
          <label class="field">
            <span class="field__label" data-i18n="wsGrantRunsField"></span>
            <input id="ws-grant-runs" type="number" dir="ltr" min="1" max="100000" value="60">
          </label>
        </div>
        <span class="field__label" data-i18n="wsEnginesField"></span>
        <div id="ws-grant-engines"></div>
        <span class="field__label" data-i18n="wsToolsField"></span>
        <div id="ws-grant-tools"></div>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" data-ppx-click="PPX.wsIssueGrant()" data-i18n="wsGrantIssue"></button>
        </div>
        <p class="field__note" data-i18n="wsGrantNote"></p>
      </div>
      <div class="stack">
        <div class="panel__head">
          <span class="field__label" data-i18n="wsGrantsTitle"></span>
          <span class="tag" id="ws-grants-tag">0</span>
        </div>
        <div class="list" id="ws-grants"><div class="empty" data-i18n="wsGrantsEmpty"></div></div>
        <p class="field__note" data-i18n="wsGrantsNote"></p>
      </div>
    </div>
    <hr class="hair">
    <div class="panel__head">
      <span class="field__label" data-i18n="wsTasksTitle"></span>
      <span class="tag" id="ws-tasks-tag">0</span>
    </div>
    <div class="list" id="ws-tasks"><div class="empty" data-i18n="wsTasksEmpty"></div></div>
    <p class="field__note" data-i18n="wsTasksNote"></p>
    <hr class="hair">
    <div class="panel__head">
      <span class="field__label" data-i18n="wsTemplatesTitle"></span>
      <span class="tag" id="ws-templates-tag">0</span>
    </div>
    <div class="list" id="ws-templates"><div class="empty" data-i18n="wsTemplatesEmpty"></div></div>
    <p class="field__note" data-i18n="wsTemplatesNote"></p>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="hbTitle"></h3>
      <span class="tag" id="hb-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="hbDesc"></p>
    <div class="grid grid--stats" id="hb-stats"></div>
    <p class="field__note" id="hb-boundary"></p>
    <div class="btn-row" data-ppx-style="margin-top:8px">
      <button class="btn btn--mini" data-ppx-click="PPX.hbRun(false)" data-i18n="hbSelfcheck"></button>
      <button class="btn btn--mini" data-ppx-click="PPX.hbRun(true)" data-i18n="hbBenchmark"></button>
    </div>
    <p class="field__note" id="hb-status"></p>
    <div class="list" id="hb-models"><div class="empty" data-i18n="hbNoReport"></div></div>
    <p class="field__note" id="hb-suggestion"></p>
    <span class="field__label" data-i18n="hbMarkdownTitle"></span>
    <textarea id="hb-markdown" dir="ltr" spellcheck="false" rows="10" readonly></textarea>
    <p class="field__note" data-i18n="hbExportNote"></p>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="gvTitle"></h3>
      <span class="tag" id="gv-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="gvDesc"></p>
    <div class="grid grid--split">
      <div class="stack">
        <span class="field__label" data-i18n="gvDevicesTitle"></span>
        <div class="list" id="gv-devices"></div>
        <p class="field__note" data-i18n="gvRegistryNote"></p>
      </div>
      <div class="stack">
        <span class="field__label" data-i18n="gvPendingTitle"></span>
        <span class="tag" id="gv-pending-tag">0</span>
        <div id="gv-pending"></div>
        <p class="field__note" data-i18n="gvSummaryNote"></p>
      </div>
    </div>
    <hr class="hair">
    <span class="field__label" data-i18n="gvPolicyTitle"></span>
    <div class="grid grid--split">
      <div class="stack">
        <span class="field__label" data-i18n="gvFileTitle"></span>
        <textarea id="gv-file" dir="ltr" spellcheck="false" rows="4"></textarea>
        <p class="field__note" data-i18n="gvRowsHint"></p>
      </div>
      <div class="stack">
        <span class="field__label" data-i18n="gvCommandTitle"></span>
        <textarea id="gv-command" dir="ltr" spellcheck="false" rows="4"></textarea>
        <p class="field__note" data-i18n="gvRowsHint"></p>
      </div>
      <div class="stack">
        <span class="field__label" data-i18n="gvNetworkTitle"></span>
        <textarea id="gv-network" dir="ltr" spellcheck="false" rows="4"></textarea>
        <p class="field__note" data-i18n="gvRowsHint"></p>
      </div>
    </div>
    <div class="btn-row" data-ppx-style="margin-top:8px">
      <button class="btn btn--mini" data-ppx-click="PPX.gvSavePolicy()" data-i18n="gvSave"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.gvRefresh()" data-i18n="cmpRefresh"></button>
    </div>
    <p class="field__note" data-i18n="gvPolicyNote"></p>
    <p class="field__note mono" id="gv-boundary"></p>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="dlTitle"></h3>
      <span class="tag" id="dl-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="dlDesc"></p>
    <div class="grid grid--stats" id="dl-stats"></div>
    <p class="field__note mono" id="dl-state"></p>
    <p class="field__note mono" id="dl-install"></p>
    <hr class="hair">
    <div class="grid grid--split">
      <div class="stack">
        <span class="field__label" data-i18n="dlPolicyTitle"></span>
        <div id="dl-switch"></div>
        <div id="dl-approval"></div>
        <div class="fields" id="dl-fields"></div>
        <p class="field__note" data-i18n="dlSwitchNote"></p>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" data-ppx-click="PPX.dlDetect()" data-i18n="dlDetect"></button>
          <button class="btn btn--tiny" data-ppx-click="PPX.dlControl('status')" data-i18n="cmpRefresh"></button>
        </div>
      </div>
      <div class="stack">
        <span class="field__label" data-i18n="dlToolsTitle"></span>
        <div class="list" id="dl-tools"></div>
        <p class="field__note" data-i18n="dlTierNote"></p>
      </div>
    </div>
    <hr class="hair">
    <p class="field__note" id="dl-boundary"></p>
    <p class="field__note" id="dl-pii"></p>
    <p class="field__note" id="dl-approval-policy"></p>
    <p class="field__note" data-i18n="dlLangNote"></p>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="cvTitle"></h3>
      <span class="tag" id="cv-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="cvDesc"></p>
    <div class="grid grid--stats" id="cv-stats"></div>
    <p class="field__note mono" id="cv-state"></p>
    <p class="field__note mono" id="cv-install"></p>
    <hr class="hair">
    <div class="grid grid--split">
      <div class="stack">
        <span class="field__label" data-i18n="cvPolicyTitle"></span>
        <div id="cv-switch"></div>
        <div id="cv-approval"></div>
        <div class="fields" id="cv-fields"></div>
        <p class="field__note" data-i18n="cvSwitchNote"></p>
        <div class="btn-row" data-ppx-style="margin-top:8px">
          <button class="btn btn--mini" data-ppx-click="PPX.cvDetect()" data-i18n="cvDetect"></button>
          <button class="btn btn--mini" data-ppx-click="PPX.cvSave()" data-i18n="cvSave"></button>
          <button class="btn btn--tiny" data-ppx-click="PPX.cvControl('status')" data-i18n="cmpRefresh"></button>
          <button class="btn btn--tiny" data-ppx-click="PPX.cvRevokeAll()" data-i18n="cvRevokeAll"></button>
        </div>
      </div>
      <div class="stack">
        <span class="field__label" data-i18n="cvToolsTitle"></span>
        <div class="list" id="cv-tools"></div>
        <p class="field__note" data-i18n="cvTierNote"></p>
      </div>
    </div>
    <hr class="hair">
    <p class="field__note" id="cv-boundary"></p>
    <p class="field__note" id="cv-bio"></p>
    <p class="field__note" id="cv-approval-policy"></p>
    <p class="field__note" data-i18n="cvLangNote"></p>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="imTitle"></h3>
      <span class="tag" id="im-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="imDesc"></p>
    <div class="grid grid--stats" id="im-stats"></div>
    <p class="field__note mono" id="im-state"></p>
    <hr class="hair">
    <div class="stack" id="im-rows"></div>
    <p class="field__note" data-i18n="imSwitchNote"></p>
    <div class="btn-row" data-ppx-style="margin-top:8px">
      <button class="btn btn--tiny" data-ppx-click="PPX.imRefresh()" data-i18n="imRefresh"></button>
    </div>
    <hr class="hair">
    <p class="field__note" id="im-boundary"></p>
    <p class="field__note" id="im-approval-policy"></p>
    <p class="field__note" data-i18n="imLangNote"></p>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="opTitle"></h3>
      <span class="tag" id="op-doctor-tag">—</span>
    </div>
    <p class="panel__sub" data-i18n="opDesc"></p>
    <div class="btn-row">
      <button class="btn btn--tiny" data-ppx-click="PPX.opDoctor()" data-i18n="opDoctorRun"></button>
    </div>
    <div class="list" id="op-doctor"></div>
    <p class="field__note" id="op-doctor-detail"></p>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="opHistoryTitle"></h3>
      <span class="tag" id="op-rag-tag">—</span>
    </div>
    <div class="list" id="op-rag"></div>
    <div class="fields">
      <label class="field">
        <span class="field__label" data-i18n="opHistoryAsk"></span>
        <input id="op-history-query" type="text" spellcheck="false" autocomplete="off">
      </label>
    </div>
    <div class="btn-row">
      <button class="btn btn--tiny" data-ppx-click="PPX.opHistory()" data-i18n="opHistoryRun"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.opIndex()" data-i18n="opHistoryIndex"></button>
    </div>
    <div class="list" id="op-history"></div>
    <p class="field__note" data-i18n="opHistoryNote"></p>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="opVoiceTitle"></h3>
      <span class="tag" id="op-voice-tag">—</span>
    </div>
    <div class="list" id="op-voice"></div>
    <p class="field__note" data-i18n="opVoiceNote"></p>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="opWatchTitle"></h3>
      <span class="tag" id="op-watch-tag">—</span>
    </div>
    <div id="op-watch-switch"></div>
    <div class="btn-row">
      <button class="btn btn--tiny" data-ppx-click="PPX.opWatch('check')" data-i18n="opWatchCheck"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.opWatch('status')" data-i18n="opWatchRefresh"></button>
    </div>
    <div class="list" id="op-watch"></div>
    <p class="field__note" id="op-watch-detail"></p>
    <p class="field__note" data-i18n="opWatchNote"></p>
  </div>

  <div class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="rtTitle"></h3>
      <span class="tag" id="rt-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="rtDesc"></p>
    <div class="grid grid--stats" id="rt-stats"></div>
    <p class="field__note" data-i18n="rtApprovalHelp"></p>
    <p class="field__note" id="rt-warning" hidden></p>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="rtTasksTitle"></h3>
      <span class="tag" id="rt-active-count">—</span>
    </div>
    <p class="field__note" data-i18n="rtStateHelp"></p>
    <div class="list" id="rt-tasks"></div>
    <p class="field__note" data-i18n="rtPhaseHelp"></p>
    <div class="btn-row">
      <button class="btn btn--tiny" data-ppx-click="PPX.rtRefresh()" data-i18n="rtRefresh"></button>
    </div>
    <hr class="hair">
    <div class="panel__head">
      <h3 data-i18n="rtRecentTitle"></h3>
      <span class="tag" id="rt-recent-count">—</span>
    </div>
    <div class="list" id="rt-recent"></div>
    <p class="field__note" data-i18n="rtNote"></p>
  </div>

  <section class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="ntTitle"></h3>
      <span class="tag" id="nt-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="ntDesc"></p>
    <div class="btn-row">
      <button class="btn btn--ghost" id="nt-refresh" data-ppx-click="PPX.notificationsList(true)" data-i18n="ntRefresh"></button>
      <button class="btn btn--tiny" id="nt-test" data-ppx-click="PPX.notificationsTest()" data-i18n="ntTest"></button>
      <button class="btn btn--tiny" id="nt-clear" data-ppx-click="PPX.notificationsClear()" data-i18n="ntClear"></button>
    </div>
    <p class="field__note" id="nt-warning" hidden></p>
    <div id="nt-switch"></div>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="ntRetention"></span>
        <input id="nt-days" type="number" min="1" max="30" step="1" dir="ltr" value="7">
      </label>
      <button class="btn btn--tiny" data-ppx-click="PPX.notificationsRetention()" data-i18n="ntApply"></button>
    </div>
    <hr class="hair">
    <span class="field__label" data-i18n="ntMuteTitle"></span>
    <div id="nt-categories"></div>
    <hr class="hair">
    <span class="field__label" data-i18n="ntRecordsTitle"></span>
    <div id="nt-records"></div>
  </section>

  <section class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="bkTitle"></h3>
      <span class="tag" id="bk-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="bkDesc"></p>
    <div class="btn-row">
      <button class="btn btn--mini" id="bk-export" data-ppx-click="PPX.exportConfig()" data-i18n="bkExport"></button>
      <button class="btn btn--mini" id="bk-import" data-ppx-click="PPX.importConfig()" data-i18n="bkImport"></button>
      <input type="file" id="bk-file" accept="application/json,.json" data-ppx-style="display:none" data-ppx-change="PPX.pickConfig(this)">
    </div>
    <p class="field__note" id="bk-note" hidden></p>
    <p class="field__note" data-i18n="bkGateNote"></p>
    <hr class="hair">
    <span class="field__label" data-i18n="bkSnapshotsTitle"></span>
    <div class="btn-row">
      <button class="btn btn--mini" id="bk-create" data-ppx-click="PPX.backupCreate()" data-i18n="bkCreate"></button>
      <button class="btn btn--ghost" id="bk-refresh" data-ppx-click="PPX.backupList(true)" data-i18n="bkSnapRefresh"></button>
    </div>
    <p class="field__note" id="bk-snap-warning" hidden></p>
    <div id="bk-snapshots"></div>
    <p class="field__note" data-i18n="bkExcludedNote"></p>
  </section>

  <section class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="chTitle"></h3>
      <span class="tag" id="ch-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="chDesc"></p>
    <div class="grid grid--stats" id="ch-stats"></div>
    <p class="field__note" id="ch-warning" hidden></p>
    <p class="field__note" data-i18n="chPrivacyNote"></p>
    <div class="btn-row">
      <button class="btn btn--ghost" id="ch-refresh" data-ppx-click="PPX.channelsList(true)" data-i18n="chRefresh"></button>
    </div>
    <hr class="hair">
    <span class="field__label" data-i18n="chCreateTitle"></span>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chIdLabel"></span>
        <input id="ch-id" type="text" dir="ltr" spellcheck="false" maxlength="40" placeholder="my-channel">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chNameLabel"></span>
        <input id="ch-name" type="text" maxlength="120">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chAccessLabel"></span>
        <select id="ch-access">
          <option value="free" data-i18n="chAccessFree"></option>
          <option value="members" data-i18n="chAccessMembers"></option>
        </select>
      </label>
    </div>
    <label class="field">
      <span class="field__label" data-i18n="chDescLabel"></span>
      <input id="ch-desc" type="text" maxlength="600">
    </label>
    <div class="btn-row">
      <button class="btn btn--mini" id="ch-create" data-ppx-click="PPX.channelCreate()" data-i18n="chCreate"></button>
    </div>
    <div id="ch-channels"></div>
    <hr class="hair">
    <span class="field__label" data-i18n="chPublishTitle"></span>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chChannelLabel"></span>
        <input id="ch-pub-channel" type="text" dir="ltr" spellcheck="false">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chInboxLabel"></span>
        <input id="ch-pub-name" type="text" dir="ltr" spellcheck="false" placeholder="clip.mp4">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chVideoTitleLabel"></span>
        <input id="ch-pub-title" type="text" maxlength="120">
      </label>
    </div>
    <div class="btn-row">
      <button class="btn btn--mini" id="ch-publish" data-ppx-click="PPX.channelPublish()" data-i18n="chPublish"></button>
      <button class="btn btn--ghost" id="ch-inbox" data-ppx-click="PPX.channelPublishInbox()" data-i18n="chPublishInbox"></button>
    </div>
    <p class="field__note" data-i18n="chPublishHelp"></p>
    <div id="ch-videos"></div>
    <hr class="hair">
    <span class="field__label" data-i18n="chIngestTitle"></span>
    <p class="field__note" data-i18n="chIngestHelp"></p>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chChannelLabel"></span>
        <input id="ch-ingest-channel" type="text" dir="ltr" spellcheck="false">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chVideoTitleLabel"></span>
        <input id="ch-ingest-title" type="text" maxlength="120">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chIngestCoverLabel"></span>
        <input id="ch-ingest-cover" type="number" min="0" step="0.1" dir="ltr" placeholder="0">
      </label>
    </div>
    <input type="file" id="ch-ingest-file" accept=".mp4,.mov,.m4v,.mkv,.webm,.avi,video/*" data-ppx-style="display:none" data-ppx-change="PPX.channelIngestFile(this)">
    <div class="btn-row">
      <button class="btn btn--mini" id="ch-ingest-pick" data-ppx-click="PPX.channelIngestPick()" data-i18n="chIngestPick"></button>
    </div>
    <div id="ch-ingest-drop" data-ppx-style="border:1px dashed var(--hair-strong);border-radius:10px;padding:12px;text-align:center;margin-top:8px"><span class="field__note" data-i18n="chIngestDrop"></span></div>
    <p class="field__note" id="ch-ingest-note" hidden></p>
    <hr class="hair">
    <span class="field__label" data-i18n="chWatchTitle"></span>
    <p class="field__note" data-i18n="chWatchHelp"></p>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chChannelLabel"></span>
        <input id="ch-watch-channel" type="text" dir="ltr" spellcheck="false">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chWatchPathLabel"></span>
        <input id="ch-watch-path" type="text" dir="ltr" spellcheck="false" placeholder="/Volumes/External/clips">
      </label>
    </div>
    <div class="btn-row">
      <button class="btn btn--mini" data-ppx-click="PPX.channelWatchSet()" data-i18n="chWatchSet"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelWatchScan()" data-i18n="chWatchScan"></button>
      <button class="btn btn--ghost" data-ppx-click="PPX.channelWatchClear()" data-i18n="chWatchClear"></button>
    </div>
    <hr class="hair">
    <span class="field__label" data-i18n="chSubsTitle"></span>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chSubscriberKeyLabel"></span>
        <input id="ch-sub-key" type="text" dir="ltr" spellcheck="false">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chChannelLabel"></span>
        <input id="ch-sub-channel" type="text" dir="ltr" spellcheck="false">
      </label>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelApproveByKey()" data-i18n="chApprove"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelRevokeByKey()" data-i18n="chRevoke"></button>
    </div>
    <div id="ch-subscribers"></div>
    <hr class="hair">
    <span class="field__label" data-i18n="chReceiptTitle"></span>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chChannelLabel"></span>
        <input id="ch-rc-channel" type="text" dir="ltr" spellcheck="false">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chSubscriberKeyLabel"></span>
        <input id="ch-rc-subscriber" type="text" dir="ltr" spellcheck="false">
      </label>
    </div>
    <label class="field">
      <span class="field__label" data-i18n="chReceiptLabel"></span>
      <input id="ch-rc-token" type="text" dir="ltr" spellcheck="false" placeholder="popopx://btcpay?kind=receipt&amp;v=2&amp;…">
    </label>
    <div class="btn-row">
      <button class="btn btn--mini" id="ch-redeem" data-ppx-click="PPX.channelReceipt()" data-i18n="chRedeem"></button>
    </div>
    <p class="field__note" id="ch-rc-note" hidden></p>
    <p class="field__note" data-i18n="chSatsNote"></p>
    <div id="ch-earnings"></div>
    <hr class="hair">
    <span class="field__label" data-i18n="chTasksTitle"></span>
    <p class="field__note" data-i18n="chTasksHelp"></p>
    <div id="ch-tasks"></div>
    <hr class="hair">
    <span class="field__label" data-i18n="chMirrorsTitle"></span>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chMirrorNodeLabel"></span>
        <input id="ch-mirror-node" type="text" maxlength="80">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chMirrorKeyLabel"></span>
        <input id="ch-mirror-key" type="text" dir="ltr" spellcheck="false">
      </label>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelTrustMirror()" data-i18n="chTrustMirror"></button>
    </div>
    <div id="ch-mirrors"></div>
    <hr class="hair">
    <span class="field__label" data-i18n="chDirectTitle"></span>
    <p class="field__note" data-i18n="chDirectHelp"></p>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chChannelLabel"></span>
        <input id="ch-direct-channel" type="text" dir="ltr" spellcheck="false">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chDirectLabel"></span>
        <select id="ch-direct-enabled">
          <option value="off" data-i18n="chDirectOff"></option>
          <option value="on" data-i18n="chDirectOn"></option>
        </select>
      </label>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelDirectSave()" data-i18n="chDirectSave"></button>
    </div>
    <hr class="hair">
    <span class="field__label" data-i18n="chPayTitle"></span>
    <p class="panel__sub" data-i18n="chPayDesc"></p>
    <p class="field__note" data-i18n="chPayPrivacy"></p>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chChannelLabel"></span>
        <input id="ch-payout-channel" type="text" dir="ltr" spellcheck="false">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chPayoutKindLabel"></span>
        <select id="ch-payout-kind">
          <option value="bitcoin" data-i18n="chPayoutBitcoin"></option>
          <option value="lightning_address" data-i18n="chPayoutLightning"></option>
          <option value="lnurl" data-i18n="chPayoutLnurl"></option>
        </select>
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chPayoutAddressLabel"></span>
        <input id="ch-payout-address" type="text" dir="ltr" spellcheck="false" placeholder="bc1…">
      </label>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelPayout()" data-i18n="chPayoutSave"></button>
    </div>
    <p class="field__note" id="ch-payout-note" hidden></p>
    <hr class="hair">
    <span class="field__label" data-i18n="chPayBindTitle"></span>
    <p class="field__note" data-i18n="chPayBindHelp"></p>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chChannelLabel"></span>
        <input id="ch-pay-channel" type="text" dir="ltr" spellcheck="false">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chPayWalletLabel"></span>
        <input id="ch-pay-wallet" type="text" dir="ltr" spellcheck="false" placeholder="zpub…">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chPayServerLabel"></span>
        <input id="ch-pay-server" type="text" dir="ltr" spellcheck="false" placeholder="https://bpay.popopx.im">
      </label>
    </div>
    <div class="btn-row">
      <button class="btn btn--mini" id="ch-pay-bind" data-ppx-click="PPX.channelPayBind()" data-i18n="chPayBind"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelPayReplace()" data-i18n="chPayReplace"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelPayUnbind()" data-i18n="chPayUnbind"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelPayPreview()" data-i18n="chPayPreview"></button>
      <button class="btn btn--ghost" data-ppx-click="PPX.channelPayInvoices()" data-i18n="chPaySync"></button>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelPayTest()" data-i18n="chPayTest"></button>
    </div>
    <p class="field__note" id="ch-pay-note" hidden></p>
    <div id="ch-pay-addresses"></div>
    <div id="ch-pay-invoice-qr"></div>
    <div id="ch-pay-invoices"></div>
    <hr class="hair">
    <span class="field__label" data-i18n="chComputeTitle"></span>
    <div class="field-row">
      <label class="field">
        <span class="field__label" data-i18n="chChannelLabel"></span>
        <input id="ch-compute-channel" type="text" dir="ltr" spellcheck="false">
      </label>
      <label class="field">
        <span class="field__label" data-i18n="chComputeLabel"></span>
        <select id="ch-compute">
          <option value="on" data-i18n="chComputeOn"></option>
          <option value="off" data-i18n="chComputeOff"></option>
        </select>
      </label>
      <button class="btn btn--tiny" data-ppx-click="PPX.channelCompute()" data-i18n="chComputeSave"></button>
    </div>
    <p class="field__note" data-i18n="chComputeHelp"></p>
  </section>

  <section class="panel" data-ppx-style="margin-top:12px">
    <div class="panel__head">
      <h3 data-i18n="tipTitle"></h3>
      <span class="tag" id="tip-badge">—</span>
    </div>
    <p class="panel__sub" data-i18n="tipDesc"></p>
    <p class="field__note" data-i18n="tipPrivacyNote"></p>
    <p class="field__note" id="tip-warning" hidden></p>

    <hr class="hair">
    <span class="field__label" data-i18n="tipStep1Title"></span>
    <p class="field__note" data-i18n="tipStep1Help"></p>
    <div class="btn-row">
      <button class="btn btn--primary btn--hero" id="tip-quick-start" data-ppx-click="PPX.tipQuickStart()" data-i18n="tipQuickStart"></button>
    </div>
    <div id="tip-progress" hidden>
      <div class="pullbar"><i id="tip-progress-bar"></i></div>
      <div id="tip-stages"></div>
    </div>
    <div id="tip-admin-box" hidden>
      <span class="field__label" data-i18n="tipAdminPromptTitle"></span>
      <p class="field__note" data-i18n="tipAdminPrompt"></p>
      <p class="field__note" data-i18n="tipAdminWaiting"></p>
    </div>

    <hr class="hair">
    <span class="field__label" data-i18n="tipStep2Title"></span>
    <p class="field__note" data-i18n="tipStep2Help"></p>
    <p class="field__note" id="tip-locked-note" data-i18n="tipStep2Locked"></p>
    <div id="tip-wallet-step" hidden>
      <p class="field__note" data-i18n="tipStep2Available"></p>
      <span class="field__label" data-i18n="tipCoinsLabel"></span>
      <div id="tip-coins"></div>
      <div id="tip-wallets"></div>
      <p class="field__note" data-i18n="tipAutoCollectNote"></p>
      <div class="btn-row">
        <button class="btn btn--primary btn--hero" id="tip-save-wallets" data-ppx-click="PPX.tipSaveWallets()" data-i18n="tipSaveAndStart"></button>
      </div>
      <p class="field__note" id="tip-wallet-note" hidden></p>
      <details id="tip-advanced">
        <summary data-i18n="tipAdvanced"></summary>
        <p class="field__note" data-i18n="tipDefaultLimitNote"></p>
        <span class="field__label" data-i18n="tipLimitLabel"></span>
        <div id="tip-limits"></div>
        <span class="field__label" data-i18n="tipAdvancedService"></span>
        <div class="btn-row">
          <button class="btn btn--tiny" id="tip-pause" data-ppx-click="PPX.tipLifecycle('stop')" data-i18n="tipPause"></button>
          <button class="btn btn--tiny" id="tip-resume" data-ppx-click="PPX.tipLifecycle('start')" data-i18n="tipResume"></button>
          <button class="btn btn--tiny" id="tip-restart" data-ppx-click="PPX.tipLifecycle('restart')" data-i18n="tipRestart"></button>
          <button class="btn btn--mini" id="tip-self-check" data-ppx-click="PPX.tipSelfCheck()" data-i18n="tipSelfCheck"></button>
          <button class="btn btn--ghost" data-ppx-click="PPX.tippingRefresh(true)" data-i18n="tipRefresh"></button>
        </div>
        <div id="tip-checks"></div>
      </details>
    </div>

    <hr class="hair">
    <span class="field__label" data-i18n="tipDashboardTitle"></span>
    <div class="grid grid--stats" id="tip-stats"></div>

    <hr class="hair">
    <span class="field__label" data-i18n="tipRecentTitle"></span>
    <div class="btn-row">
      <button class="btn btn--tiny" id="tip-collect" data-ppx-click="PPX.tipCollect()" data-i18n="tipCollect"></button>
      <button class="btn btn--tiny" id="tip-poll" data-ppx-click="PPX.tipPoll()" data-i18n="tipPoll"></button>
    </div>
    <p class="field__note" id="tip-collect-note" hidden></p>
    <div id="tip-recent"></div>
  </section>

  <div class="savebar">
    <div class="savebar__state">
      <span class="savebar__text" id="hv-save-text" data-i18n="saved"></span>
      <span class="savebar__rev mono" id="hv-save-rev"></span>
    </div>
    <button class="btn" data-ppx-click="PPX.revert()" data-i18n="revert"></button>
    <button class="btn btn--primary" id="hv-save" data-ppx-click="PPX.save()" data-i18n="save"></button>
  </div>
</section>
</main>

<div class="drawer" id="drawer">
  <button class="drawer__head" data-ppx-click="PPX.devToggle()">
    <h3 data-i18n="devTitle"></h3>
    <span class="mute" data-i18n="devHint"></span>
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9 5l7 7-7 7"/></svg>
  </button>
  <div class="drawer__body" id="dev-body" hidden>
    <div class="stack">
      <span class="field__label" data-i18n="pairDiagTitle"></span>
      <div class="stack" id="pair-diag"></div>
      <p class="field__note" data-i18n="pairDiagNote"></p>
    </div>
    <div class="stack">
      <div class="btn-row">
        <button class="btn btn--mini" data-ppx-click="PPX.fetchRaw()" data-i18n="rawFetch"></button>
        <button class="btn btn--mini" data-ppx-click="PPX.rawCopy()" data-i18n="rawCopy"></button>
      </div>
      <pre class="raw" id="raw">—</pre>
    </div>
    <div class="stack">
      <label class="field__label" for="cmd" data-i18n="cmdLabel"></label>
      <textarea id="cmd" spellcheck="false"></textarea>
      <p class="field__note" data-i18n="cmdHint"></p>
      <div class="btn-row">
        <button class="btn" data-ppx-click="PPX.cmdSend()" data-i18n="cmdSend"></button>
        <button class="btn btn--ghost" data-ppx-click="PPX.cmdClear()" data-i18n="cmdClear"></button>
      </div>
      <pre class="raw" id="cmdout">—</pre>
    </div>
  </div>
</div>

<div class="brandnote">
  <p class="brandnote__head">
    <span class="brandnote__pos" data-i18n="brandPosition"></span>
    <span class="brandnote__slogan" data-i18n="brandSlogan"></span>
  </p>
  <p class="brandnote__mission" data-i18n="brandMission"></p>
  <p class="brandnote__role" data-i18n="brandRole"></p>
</div>

<footer class="app__foot">
  <span class="mono" id="foot-ref"></span>
  <span class="mono" id="foot-uptime"></span>
  <span data-i18n="loopbackNote"></span>
</footer>

</div>
<div id="toasts" role="status" aria-live="polite"></div>

<script nonce="__PPX_NONCE__">
"use strict";
/* =====================================================================
   POPOPX Mac Node console — vanilla ES2020, no dependencies.

   Security rules that are enforced throughout this script:
   * Every value that comes from the node (snapshot fields, SSE frames,
     subprocess log lines, paths, device labels) is rendered with
     textContent or createElement. innerHTML is used exactly once, on a
     hard-coded, non-constant SVG path table. There is no string template
     that interpolates remote data into markup anywhere in this file.
   * All network calls go through api()/apiText() and throw APIError on
     non-2xx. Authentication is the HttpOnly session cookie minted from a
     one-time exchange code; an X-PPX-Token header is only attached when the
     page was opened with an explicit tokenised URL.
   ===================================================================== */

var TOKEN = (function () {
  var m = new URLSearchParams(window.location.search).get("t");
  if (!m) { return ""; }
  /* A pasted tokenised URL is the only way a token reaches this variable. Once
     read, strip it from the address bar so it cannot land in history or a
     copied URL; every request below falls back to the HttpOnly session cookie. */
  try { history.replaceState(null, "", window.location.pathname); } catch (ignored) { }
  return String(m);
})();

/* The session's synchronizer token, injected by the listener when it serves
   this document. A cookie-authenticated POST/PUT/PATCH must echo it in the
   X-PPX-CSRF header; the static document keeps the empty literal. */
var CSRF = /*PPX_CSRF*/"";

var ROUTE = {
  snapshot: "/api/snapshot",
  events: "/api/events",
  installStart: "/api/install/start",
  installCancel: "/api/install/cancel",
  pairingRotate: "/api/pairing/rotate",
  pairingQR: "/api/pairing/qr.png",
  pairingRevoke: "/api/pairing/revoke",
  // One click, one fresh offer plus its SVG: a second/third phone pairs while
  // devices are already bound, and the page paints without a second request.
  pairingGenerate: "/api/pairing/generate",
  configExport: "/api/config/export",
  configImport: "/api/config/import",
  settings: "/api/settings",
  engineToggle: "/api/engine/toggle",
  engineInvoke: "/api/engine/invoke",
  command: "/api/command",
  health: "/api/health",
  privacyAuthorize: "/api/privacy/authorize",
  privacyDecision: "/api/privacy/decision",
  // Console-only, like the two above it: writing a Keychain item is the setup act that
  // precedes an authorization, so no tool path and no phone command may reach it.
  hubCredential: "/api/hub/credential",
  // The console self-check calls the same tool route an assistant calls, so a green
  // line on the panel is evidence about the entry point, not about a special path.
  toolAvailability: "/v1/tools/calendar/availability",
  // Discovery: the card reads the cached snapshot with a GET, and only the button waits.
  discoveryCapabilities: "/v1/discovery/capabilities",
  discoveryScan: "/v1/discovery/scan",
  // The three bridge readouts, called through the same `/v1/tools/` surface a paired phone
  // uses. A panel that had its own status endpoint would be a second answer to
  // 「is this bridge up」, and the two would disagree about the switch.
  toolMCPStatus: "/v1/tools/mcp/status",
  toolHomeStatus: "/v1/tools/home/status",
  toolCalDavStatus: "/v1/tools/caldav/status",
  // Signed updates and Discover are console-only actions: the check fetches a
  // signed manifest, and the decision mints its receipt inside the node from
  // this call, so neither a tool path nor a phone command can reach them.
  updateCheck: "/api/update/check",
  updateDecision: "/api/update/decision",
  // The Sparkle card: a cached status read plus the three owner verbs. The
  // policy write persists to settings.json; force overrides a drain deferral.
  sparkleStatus: "/api/update/sparkle/status",
  sparkleCheck: "/api/update/sparkle/check",
  sparklePolicy: "/api/update/sparkle/policy",
  sparkleForce: "/api/update/sparkle/force",
  // The first-run card and its QR: cached reads, shared with the native window.
  onboardingStatus: "/api/onboarding/status",
  onboardingQR: "/api/onboarding/qr.png",
  discoverRefresh: "/api/discover/refresh",
  // The local globe's two console-only paths: one control verb per click, and the
  // one-way credential save whose reply is a Keychain reference, never the value.
  godsEyeControl: "/api/godseye/control",
  godsEyeCredential: "/api/godseye/credential",
  // The private assistant's three console-only paths: one control verb per click,
  // an approval whose receipt is minted inside the node, and the one-way mail
  // credential save whose reply is a Keychain reference rather than the value.
  assistantControl: "/api/assistant/control",
  assistantDecision: "/api/assistant/decision",
  assistantMailCredential: "/api/assistant/mail/credential",
  // The doctor, recall and watchdog are console-only too: the doctor reads
  // credential-backed seams, recall reads the sealed index, and the watchdog
  // switch writes a LaunchAgent.
  assistantDoctor: "/api/assistant/doctor",
  assistantHistory: "/api/assistant/history",
  watchdogControl: "/api/watchdog/control",
  // The model card's one console-only path: pull / cancel / status against the
  // loopback Ollama daemon, and the zero-model switch that persists to settings.
  modelControl: "/api/model/control",
  // The compute card's one console-only path. The policy verbs persist to
  // settings; terminate / probe / purge never do, and every job verb runs on
  // the same manager the phone's `compute` namespace reaches.
  computeControl: "/api/compute/control",
  // The optional Delistd connector's one console-only path: detect / enable /
  // disable / status. Outbound erasure calls never come through here — they are
  // proposals on the privacy ledger and run only after a phone approval.
  delistdControl: "/api/delistd/control",
  // The optional Frigate / cctvQL vision connector's one console-only path:
  // status / detect / configure / enable / disable / revoke_cameras. Captures
  // and PTZ never come through here — they are proposals on the privacy ledger.
  cctvqlControl: "/api/cctvql/control",
  // The optional Telegram / WhatsApp / WeCom bridges' one console-only path:
  // status / credential / configure / test / enable / disable / revoke. Sending
  // never comes through here — every outbound body is a phone approval card.
  externalIMControl: "/api/im/control",
  // The governance card's two console-only paths: per-capability permissions and
  // one-shot approval clicks, plus the three resource allowlists. Approval
  // receipts are minted inside the node from the click, never served to the page.
  deviceRegistryControl: "/api/devices/control",
  resourcePolicyControl: "/api/policy/control",
  // The Agent lease card's one console-only path: issue / revoke / revokeAll.
  // The plaintext token exists only in the issue answer; the ledger keeps hashes.
  agentLeaseControl: "/api/agent/lease",
  // P4-01 agent workspace: the registry, grants, task center and template
  // catalog, plus the P2 pipeline entry and approval inbox everything runs
  // through. The page never mints an approval receipt; it only names a request.
  agentRegistry: "/api/agent/registry",
  agentGrant: "/api/agent/grant",
  agentTasks: "/api/agent/tasks",
  agentTemplates: "/api/agent/templates",
  agentInvoke: "/api/agent/invoke",
  agentApproval: "/api/agent/approval",
  workflowControl: "/api/workflow/control",
  // P4-04: the local knowledge base. Both routes are POST-only; upload names
  // its target in the query and carries the raw file bytes as the body.
  knowledgeControl: "/api/knowledge/control",
  knowledgeUpload: "/api/knowledge/upload",
  // P4-07: the local notification inbox. Delivery state (including a denied
  // macOS permission) is part of every answer, so the page shows why no
  // banner appeared instead of claiming one did.
  notificationsControl: "/api/notifications/control",
  // P4-08: snapshots over the ledger/config files, and the one-click create.
  // Restore and erase need an explicit confirm in the request.
  backupControl: "/api/backup/control",
  backupCreate: "/api/backup/create",
  // P4-09: the node's own counters and gauge samples, plus the plain-text
  // rendering assembled on the node.
  metricsControl: "/api/metrics/control",
  // P4-03: the engines card's read-only history of direct calls.
  engineHistory: "/api/engine/history",
  // The hardware card's one console-only path: the loopback self-check and the
  // on-device benchmark whose report is stamped measured_on_device.
  hardwareBenchControl: "/api/hardware/bench",
  // The unified execution runtime's own surface: one read plus the console's
  // cancel path. Solo planning stays on the phone side; this page watches.
  runtimeStatus: "/api/runtime/status",
  runtimeCancel: "/api/runtime/cancel",
  // POPOPX Channels: the owner read model plus the media surface. Media GETs
  // carry the subscriber token as `st` and Range as a header; playlists stay
  // public like the frame contract. Control, receipts and proofs are POSTs.
  channels: "/api/channels",
  channelControl: "/api/channels/control",
  channelFeed: "/api/channels/feed",
  channelLink: "/api/channels/link.png",
  channelManifest: "/api/channels/manifest",
  channelSegment: "/api/channels/segment",
  channelCover: "/api/channels/cover",
  channelReceipt: "/api/channels/receipt",
  channelProof: "/api/channels/proof",
  channelBTCPay: "/api/channels/btcpay",
  tippingSnapshot: "/api/tipping",
  tippingControl: "/api/tipping/control"
};

var LEVEL_GLYPH = { debug: "·", info: "›", notice: "•", success: "✓", warning: "!", error: "✕" };
/* Short weekday glyphs are the same characters in both Chinese scripts, so the
   Traditional catalog of this one table is the Simplified table. */
var CJK_WEEKDAYS = ["日", "一", "二", "三", "四", "五", "六"];
var WEEKDAYS = {
  zh: CJK_WEEKDAYS,
  zhHant: CJK_WEEKDAYS,
  en: ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"],
  ptBR: ["Dom", "Seg", "Ter", "Qua", "Qui", "Sex", "Sáb"],
  ko: ["일", "월", "화", "수", "목", "금", "토"],
  ar: ["الأحد", "الاثنين", "الثلاثاء", "الأربعاء", "الخميس", "الجمعة", "السبت"]
};
var WEEKDAY_ORDER = [1, 2, 3, 4, 5, 6, 0];
var LOG_LIMIT = 900;
/* The two ceilings the hub panel enforces while typing. They are the node's numbers, and
   `HubBridgeTests` pins each one against `HubConfig` — the server truncates silently through
   `normalised`, so an untested copy here would be a page that lets an owner add rows the
   node then drops without saying so. */
var HV_ENTITY_LIMIT = 64;
var HV_TARGET_LIMIT = 8;

/* ---------------------------------------------------------------- i18n */
var I18N = {
  brandSub: { zh: "本地算力与物理执行中枢 · 仅回环可达", en: "Local compute and physical execution hub · loopback only" },
  /* The four brand layers of the platform, in the order the brand book reads:
     claim, slogan, positioning, mission. They are one wording across the menu
     bar, this page and both READMEs, and `MacNodeContractTests` compares the
     three surfaces so a rename cannot land in one of them. */
  brandClaim: { zh: "Connect Everything. 连接一切，让智能自由协作。", en: "Connect Everything." },
  brandSlogan: { zh: "自由连接 · 私密沟通 · 智能协作", en: "Connect Freely · Communicate Privately · Collaborate Intelligently" },
  brandPosition: { zh: "隐私优先的智能连接平台", en: "Privacy-First Intelligent Connection Platform" },
  brandRole: { zh: "POPOPX 隐私优先智能连接平台的本机边缘算力与隐私执行节点", en: "The on-device edge compute and privacy execution node of POPOPX, the Privacy-First Intelligent Connection Platform" },
  brandMission: { zh: "POPOPX 不只是提供连接工具，而是建立一个让人、AI、Agent、设备和服务能够安全连接、自由协作的开放生态。", en: "POPOPX does not merely provide connection tools — it builds an open ecosystem where people, AI, agents, devices, and services connect securely and collaborate freely." },
  loadingShort: { zh: "载入中", en: "Loading" },
  connecting: { zh: "连接中", en: "Connecting" },
  live: { zh: "已连接", en: "Connected" },
  retryState: { zh: "重连中", en: "Reconnecting" },
  offline: { zh: "已离线", en: "Offline" },
  offlineBanner: { zh: "控制台与节点的实时通道已中断，页面显示的是最后一次成功读取的数据。", en: "The live channel to the node dropped. This page shows the last snapshot that was read successfully." },
  secAlert: { zh: "安全审计日志写入失败", en: "Security audit log is failing" },
  secAlertHint: { zh: "控制台安全审计写入失败，请检查磁盘与权限（logs/console-security.jsonl）", en: "console security audit writes failed — check disk and permissions (logs/console-security.jsonl)" },
  retry: { zh: "立即重连", en: "Reconnect now" },
  /* The picker writes one node-wide setting, so these strings talk about both
     halves: what the page paints and what the node stores. */
  langGroup: { zh: "控制台语言", en: "Console language" },
  langFallback: { zh: "该语言尚未校对，页面暂以英文显示（简报与脚本仍按该语言生成）", en: "No proof-read catalog yet, so the page stays in English (briefings and scripts still use the chosen language)" },
  langSaveHint: { zh: "页面已切换；节点里的语言会在你点“保存”后更新", en: "The page switched; the node keeps its own language until you press Save" },
  langSaveFailed: { zh: "写入语言设置失败，已回到节点当前语言", en: "Could not store the language setting; back to the language the node uses" },
  railAria: { zh: "设置步骤", en: "Setup steps" },
  s1: { zh: "硬件与引擎部署", en: "Hardware & deploy" },
  s2: { zh: "iPhone 扫码配对", en: "iPhone pairing" },
  s3: { zh: "业务开关与物理权限", en: "Engines & physical authority" },
  s1Title: { zh: "第 1 步 · 硬件扫描与环境一键安装", en: "Step 1 · Hardware scan and one-click install" },
  s1Desc: { zh: "读取 Apple Silicon 画像，按统一内存档位推荐模型栈，并可一键把本地 AI 引擎装到这台 Mac。", en: "Reads the Apple Silicon profile, picks the model stack from unified memory, and installs the local AI engines on this Mac." },
  s2Title: { zh: "第 2 步 · iOS 扫码配对绑定", en: "Step 2 · Pair the iPhone" },
  s3Title: { zh: "第 3 步 · 10 大业务开关与物理权限", en: "Step 3 · Ten engines and physical authority" },
  s3Desc: { zh: "开关、空闲算力、物理哨兵与时光方舟的写入面板；所有改动都要显式保存到 config/settings.json。", en: "Switches, idle compute sharing, the physical sentinel and the chrono ark. Every change is written to config/settings.json explicitly." },
  loading: { zh: "等待节点快照…", en: "Waiting for the first snapshot…" },
  loadFailed: { zh: "无法读取节点状态", en: "Could not read node state" },
  reloadRetry: { zh: "重试", en: "Retry" },
  noData: { zh: "暂无数据", en: "No data yet" },
  chip: { zh: "芯片", en: "Chip" },
  cores: { zh: "CPU 核心", en: "CPU cores" },
  coresNote: { zh: "性能核 P · 能效核 E", en: "performance P · efficiency E" },
  mem: { zh: "统一内存", en: "Unified memory" },
  memNote: { zh: "Apple Silicon 共享池", en: "Shared Apple Silicon pool" },
  freeDisk: { zh: "可用 SSD", en: "Free SSD" },
  freeDiskNote: { zh: "总容量", en: "of total" },
  tier: { zh: "算力档位", en: "Compute tier" },
  loadTitle: { zh: "实时负载", en: "Live load" },
  loadNote: { zh: "采样于", en: "sampled" },
  memUsed: { zh: "已用内存", en: "Memory in use" },
  pressure: { zh: "内存压力", en: "Memory pressure" },
  processes: { zh: "活动进程", en: "Processes" },
  cpu: { zh: "CPU 负载", en: "CPU load" },
  nominal: { zh: "正常", en: "Nominal" },
  warning: { zh: "警告", en: "Warning" },
  critical: { zh: "危险", en: "Critical" },
  memTitle: { zh: "统一内存仪表盘", en: "Unified memory gauge" },
  usedOf: { zh: "已用", en: "used of" },
  toolchainTitle: { zh: "工具链探针", en: "Toolchain probes" },
  toolchainEmpty: { zh: "节点还没有回报任何工具链探测结果。", en: "The node has not reported any toolchain probe yet." },
  present: { zh: "已安装", en: "present" },
  missing: { zh: "缺失", en: "missing" },
  stepsTitle: { zh: "部署清单", en: "Provisioning checklist" },
  stepsEmpty: { zh: "尚无部署任务，点击左侧“一键自动部署”即可开始。", en: "No deploy run yet. Press one-click deploy to start." },
  logTitle: { zh: "实时安装日志", en: "Live install log" },
  levelFilter: { zh: "日志级别过滤", en: "Log level filter" },
  filterAll: { zh: "全部级别", en: "All levels" },
  filterInfo: { zh: "info 以上", en: "info and up" },
  filterNotice: { zh: "notice 以上", en: "notice and up" },
  filterWarning: { zh: "warning 以上", en: "warning and up" },
  filterError: { zh: "仅 error", en: "error only" },
  copyLog: { zh: "复制日志", en: "Copy log" },
  clearLog: { zh: "清屏", en: "Clear" },
  logCleared: { zh: "已清空显示（节点侧日志仍保留）", en: "View cleared (node-side log kept)" },
  logLines: { zh: "行日志", en: "log lines" },
  logLocked: { zh: "已暂停自动滚动", en: "Autoscroll paused" },
  logUnlock: { zh: "恢复自动滚动", en: "Resume autoscroll" },
  logEmpty: { zh: "日志窗口为空。安装开始时这里会实时滚动。", en: "The log window is empty. It starts streaming as soon as a deploy runs." },
  logCopied: { zh: "日志已复制", en: "Log copied" },
  deploy: { zh: "一键自动部署本地 AI 引擎", en: "One-click deploy local AI engines" },
  cancelInstall: { zh: "取消部署", en: "Cancel deploy" },
  idleHint: { zh: "会依次探测 brew / ffmpeg / uv / Ollama，按内存档位拉取适配权重，并初始化 LTX-2.5 工作区。", en: "Probes brew / ffmpeg / uv / Ollama, pulls the weights that fit the memory tier and prepares the LTX-2.5 workspace." },
  installing: { zh: "部署进行中", en: "Deploy running" },
  phaseIdle: { zh: "待部署", en: "Idle" },
  phaseDetecting: { zh: "探测环境", en: "Detecting" },
  phaseProvisioning: { zh: "安装依赖", en: "Provisioning" },
  phasePullingLLM: { zh: "拉取语言模型", en: "Pulling LLM" },
  phasePreparingWorkspace: { zh: "初始化工作区", en: "Preparing workspace" },
  phaseDownloadingWeights: { zh: "下载视频权重", en: "Downloading weights" },
  phaseVerifying: { zh: "校验", en: "Verifying" },
  phaseReady: { zh: "引擎就绪", en: "Engines ready" },
  phaseFailed: { zh: "部署失败", en: "Deploy failed" },
  phaseCancelled: { zh: "已取消", en: "Cancelled" },
  deployStarted: { zh: "已提交部署请求", en: "Deploy requested" },
  deployFailed: { zh: "无法启动部署", en: "Could not start the deploy" },
  deployCancel: { zh: "已请求取消", en: "Cancellation requested" },
  deployCancelFailed: { zh: "取消失败", en: "Cancellation failed" },
  deployIdle: { zh: "部署未在运行", en: "The deploy is not running" },
  bkTitle: { zh: "配置备份与诊断", en: "Configuration backup & diagnostics" },
  bkDesc: { zh: "导出当前配置（不含任何密钥），或用之前导出的文件恢复。", en: "Export the current configuration (no secrets included), or restore from a file you exported earlier." },
  bkExport: { zh: "导出配置", en: "Export configuration" },
  bkImport: { zh: "从文件恢复", en: "Restore from file" },
  bkExported: { zh: "配置已导出", en: "Configuration exported" },
  bkExportFailed: { zh: "导出失败", en: "Export failed" },
  bkImported: { zh: "配置已恢复", en: "Configuration restored" },
  bkImportRefused: { zh: "配置被拒绝，未导入", en: "Configuration refused; nothing imported" },
  bkImportFailed: { zh: "恢复失败", en: "Restore failed" },
  bkKeptSecrets: { zh: "保留本机密钥项", en: "Local secrets kept" },
  bkWarnings: { zh: "导入警告", en: "Import warnings" },
  bkTooLarge: { zh: "文件超过 8 MiB 上限，未上传", en: "File exceeds the 8 MiB cap; nothing uploaded" },
  bkReadFailed: { zh: "无法读取所选文件", en: "Could not read the selected file" },
  bkGateNote: { zh: "导入只会写入白名单字段：密钥与长期令牌绝不随文件而来，也无法被文件覆盖。", en: "Import writes whitelisted fields only: secrets and long-lived tokens never travel in the file and cannot be overwritten by one." },
  bkSnapshotsTitle: { zh: "本机快照（账本与配置）", en: "On-disk snapshots (ledgers & config)" },
  bkCreate: { zh: "立即创建快照", en: "Create snapshot now" },
  bkSnapRefresh: { zh: "刷新快照", en: "Refresh snapshots" },
  bkVerify: { zh: "校验", en: "Verify" },
  bkConfirmVerify: { zh: "再次点击执行校验", en: "Click again to verify" },
  bkRestore: { zh: "恢复", en: "Restore" },
  bkConfirmRestore: { zh: "确认覆盖恢复", en: "Confirm restore (overwrites)" },
  bkErase: { zh: "删除", en: "Erase" },
  bkConfirmErase: { zh: "确认删除快照", en: "Confirm erase" },
  bkRestart: { zh: "恢复将在节点重启后生效", en: "The restore takes effect after the node restarts" },
  bkEmpty: { zh: "还没有快照", en: "No snapshots yet" },
  bkSnapshotCreated: { zh: "快照已创建", en: "Snapshot created" },
  bkVerified: { zh: "校验通过", en: "Verification passed" },
  bkRestored: { zh: "已恢复", en: "Restored" },
  bkErased: { zh: "快照已删除", en: "Snapshot erased" },
  bkError: { zh: "备份操作失败", en: "The backup action failed" },
  bkColName: { zh: "快照", en: "Snapshot" },
  bkColItems: { zh: "项目", en: "Items" },
  bkColBytes: { zh: "大小", en: "Size" },
  bkColCreated: { zh: "创建于", en: "Created" },
  bkColActions: { zh: "操作", en: "Actions" },
  bkExcludedNote: { zh: "快照不含配对私钥、设备撤销名单、控制台令牌、助手数据库、引擎文件与 Mesh 密钥；恢复永远无法撤销一台设备的撤销。", en: "Snapshots exclude pairing keys, the device revocation list, the console token, the assistant database, engine files and mesh keys; a restore can never undo a revocation." },
  chTitle: { zh: "去中心化私域视频频道", en: "Decentralised private video channels" },
  chDesc: { zh: "本机转码切片、逐段 SHA-256、创作者 Ed25519 清单签名与订阅者专属内容密钥；视频文件与密钥只留在本机。", en: "Local transcode and segmentation, per-segment SHA-256, creator-signed Ed25519 manifests and per-subscriber content keys; video files and keys stay on this Mac." },
  chPrivacyNote: { zh: "频道私钥与内容密钥只在保险库；清单、回执与链接都要先验签才收下；节点永远不托管资金。", en: "Channel keys and content keys live only in the vault; manifests, receipts and links are verified before they are stored; the node never custodies funds." },
  chRefresh: { zh: "刷新频道", en: "Refresh channels" },
  chCreateTitle: { zh: "新建频道", en: "Create a channel" },
  chIdLabel: { zh: "频道 ID（3–40 位小写）", en: "Channel id (3–40 lowercase)" },
  chNameLabel: { zh: "频道名称", en: "Channel name" },
  chAccessLabel: { zh: "默认访问", en: "Default access" },
  chAccessFree: { zh: "公开", en: "Free" },
  chAccessMembers: { zh: "会员", en: "Members" },
  chDescLabel: { zh: "简介", en: "Description" },
  chCreate: { zh: "创建频道", en: "Create channel" },
  chPublishTitle: { zh: "从收件箱发布", en: "Publish from the inbox" },
  chChannelLabel: { zh: "频道", en: "Channel" },
  chInboxLabel: { zh: "收件箱文件名", en: "Inbox file name" },
  chVideoTitleLabel: { zh: "视频标题", en: "Video title" },
  chPublish: { zh: "发布该文件", en: "Publish file" },
  chPublishInbox: { zh: "发布整个收件箱", en: "Publish whole inbox" },
  chPublishHelp: { zh: "文件须放进该频道的收件箱目录；转码、切片、加密与签名全部在本机完成后才会归档。", en: "The file must sit in that channel's inbox; transcode, segmentation, encryption and signing all finish locally before it is archived." },
  chSubsTitle: { zh: "订阅者", en: "Subscribers" },
  chSubscriberKeyLabel: { zh: "订阅者 Ed25519 公钥", en: "Subscriber Ed25519 public key" },
  chApprove: { zh: "批准", en: "Approve" },
  chRevoke: { zh: "撤销", en: "Revoke" },
  chReceiptTitle: { zh: "兑换 BTCPay v2 回执", en: "Redeem a BTCPay v2 receipt" },
  chReceiptLabel: { zh: "回执 token 或 JSON", en: "Receipt token or JSON" },
  chRedeem: { zh: "兑换 token", en: "Redeem token" },
  chSatsNote: { zh: "记账行的 sats 恒为 0：款项在 BTCPay 直接结算，本机只记录签名回执与到期时间。", en: "Earnings rows keep sats at 0: money settles in BTCPay directly; this node records the signed receipt and its term only." },
  chTasksTitle: { zh: "算力打赏任务", en: "Compute tasks" },
  chTasksHelp: { zh: "领取者把输出的 SHA-256 连同工作方签名提交到 /api/channels/proof；验证通过后写入徽章或会员天数。", en: "Claimants submit their output SHA-256 with a worker signature to /api/channels/proof; badges or reward days are recorded after verification." },
  chMirrorsTitle: { zh: "镜像集群", en: "Mirror swarm" },
  chMirrorNodeLabel: { zh: "镜像名称", en: "Mirror name" },
  chMirrorKeyLabel: { zh: "镜像 Ed25519 公钥", en: "Mirror Ed25519 public key" },
  chTrustMirror: { zh: "信任镜像", en: "Trust mirror" },
  chStatChannels: { zh: "频道", en: "Channels" },
  chStatVideos: { zh: "视频", en: "Videos" },
  chStatSubscribers: { zh: "订阅者", en: "Subscribers" },
  chStatBytes: { zh: "密文体积", en: "Ciphertext size" },
  chStatOpenTasks: { zh: "开放任务", en: "Open tasks" },
  chStatTips: { zh: "打赏", en: "Tips" },
  chUnavailable: { zh: "本节点未装配频道服务", en: "The channel service is not assembled on this node" },
  chError: { zh: "频道请求失败", en: "The channel request failed" },
  chEmpty: { zh: "还没有频道", en: "No channels yet" },
  chNoVideos: { zh: "还没有视频", en: "No videos yet" },
  chNoSubs: { zh: "还没有订阅者", en: "No subscribers yet" },
  chNoEarnings: { zh: "还没有回执记账", en: "No receipt rows yet" },
  chNoTasks: { zh: "还没有算力任务", en: "No compute tasks yet" },
  chNoMirrors: { zh: "还没有受信镜像", en: "No trusted mirrors yet" },
  chCreated: { zh: "频道已创建", en: "Channel created" },
  chLinkMinted: { zh: "订阅链接已生成（7 天有效）", en: "Subscription link minted (valid for 7 days)" },
  chLinkCopy: { zh: "复制链接", en: "Copy link" },
  chQR: { zh: "二维码", en: "QR code" },
  chQRFailed: { zh: "二维码不可用", en: "The QR is not available" },
  chPublished: { zh: "已发布", en: "Published" },
  chPublishFailed: { zh: "发布失败", en: "The publish failed" },
  chSubActed: { zh: "订阅者状态已更新", en: "Subscriber updated" },
  chSubActFailed: { zh: "订阅者操作失败", en: "The subscriber action failed" },
  chRedeemed: { zh: "回执已兑换", en: "Receipt redeemed" },
  chReceiptFailed: { zh: "回执被拒绝", en: "The receipt was refused" },
  chMemberUntil: { zh: "会员至", en: "Member until" },
  chKind: { zh: "类型", en: "Kind" },
  chEnvelopes: { zh: "密钥信封", en: "Key envelopes" },
  chMirrorTrusted: { zh: "已信任镜像", en: "Mirror trusted" },
  chLinkTitle: { zh: "订阅链接与二维码", en: "Subscription link & QR" },
  chPayTitle: { zh: "收款设置", en: "Payout settings" },
  chPayDesc: { zh: "三种零服务器收款：个人直连地址、公共非托管 BTCPay（只读钱包）与算力打赏；节点只记账与签发密钥，永远不托管资金。", en: "Three zero-server payout modes: a direct self-custody address, a public non-custodial BTCPay store with a watch-only wallet, and compute tipping; the node only keeps books and issues keys — it never custodies funds." },
  chPayPrivacy: { zh: "私钥与助记词会被直接拒绝；BTCPay API 密钥只写入 macOS Keychain（以引用名记账），绝不出现在磁盘、日志或错误消息里。", en: "Private keys and mnemonics are refused outright; the BTCPay API key goes only to the macOS Keychain (the ledger keeps a reference name), never to disk, logs or error messages." },
  chPayoutKindLabel: { zh: "直连类型", en: "Address kind" },
  chPayoutBitcoin: { zh: "Bitcoin 地址", en: "Bitcoin address" },
  chPayoutLightning: { zh: "Lightning 地址", en: "Lightning address" },
  chPayoutLnurl: { zh: "LNURL", en: "LNURL" },
  chPayoutAddressLabel: { zh: "收款地址", en: "Payout address" },
  chPayoutSave: { zh: "保存直连收款", en: "Save direct payout" },
  chPayoutSaved: { zh: "直连收款已签名写入清单", en: "Direct payout signed into every future manifest" },
  chPayoutFailed: { zh: "直连收款被拒绝", en: "The direct payout was refused" },
  chPayBindTitle: { zh: "我的 BTCPay Store 与只读钱包", en: "My BTCPay store & watch-only wallet" },
  chPayBindHelp: { zh: "一键在 bpay.popopx.im 开通隔离 Store（服务器留空即用它）；只接受 zpub/xpub 等只读扩展公钥，xprv/zprv 等私钥形状一律拒绝。", en: "One click opens an isolated store on bpay.popopx.im (leave the server blank to use it); only watch-only zpub/xpub keys pass — xprv/zprv and other private shapes are refused." },
  chPayWalletLabel: { zh: "只读钱包 zpub/xpub", en: "Watch-only zpub/xpub" },
  chPayServerLabel: { zh: "服务器（留空 = bpay.popopx.im）", en: "Server (blank = bpay.popopx.im)" },
  chPayBind: { zh: "一键开通并绑定", en: "Open & bind" },
  chPayReplace: { zh: "更换钱包", en: "Replace wallet" },
  chPayUnbind: { zh: "解绑", en: "Unbind" },
  chPayPreview: { zh: "预览 3 个地址", en: "Preview 3 addresses" },
  chPaySync: { zh: "同步发票流水", en: "Sync invoices" },
  chPayTest: { zh: "测试发票", en: "Test invoice" },
  chPayBound: { zh: "已绑定隔离的 BTCPay Store", en: "Isolated BTCPay store bound" },
  chPayBoundTag: { zh: "已绑定", en: "Bound" },
  chPayKeychain: { zh: "API 密钥在 Keychain", en: "API key in Keychain" },
  chPayMemoryOnly: { zh: "仅内存（随本次运行结束）", en: "Memory only (leaves with this run)" },
  chPayNeverSynced: { zh: "尚未同步", en: "Never synced" },
  chPayNoBinding: { zh: "还没有 BTCPay 绑定", en: "No BTCPay binding yet" },
  chPayChannelNeeded: { zh: "先填写频道", en: "Fill in the channel first" },
  chPayWalletNeeded: { zh: "先填写 zpub/xpub", en: "Fill in the watch-only zpub/xpub first" },
  chPayFailed: { zh: "BTCPay 请求失败", en: "The BTCPay request failed" },
  chPayArmConfirm: { zh: "再次点击确认", en: "Click again to confirm" },
  chPaySyncing: { zh: "同步中…", en: "Syncing…" },
  chPaySynced: { zh: "发票已同步", en: "Invoices synced" },
  chPayUnlocked: { zh: "自动解锁", en: "auto-unlocked" },
  chPayProcessed: { zh: "已核销", en: "Fulfilled" },
  chPayTestCreated: { zh: "测试发票已创建", en: "Test invoice created" },
  chPayUnbound: { zh: "已解绑", en: "Binding removed" },
  chPayWalletReplaced: { zh: "钱包已更换", en: "Wallet replaced" },
  chComputeTitle: { zh: "算力打赏开关", en: "Compute tipping" },
  chComputeLabel: { zh: "开关", en: "Switch" },
  chComputeOn: { zh: "开启", en: "On" },
  chComputeOff: { zh: "关闭", en: "Off" },
  chComputeSave: { zh: "保存开关", en: "Save switch" },
  chComputeSaved: { zh: "算力打赏已更新", en: "Compute tipping updated" },
  chComputeHelp: { zh: "开启后订阅者可用转发、转码、字幕等算力劳动换取观看时长；工作票据按 popopx.tips.compute.v1 验签后才写入徽章或会员天数。", en: "When on, subscribers trade relay, transcode or subtitle work for viewing time; work tickets are recorded as badges or reward days only after popopx.tips.compute.v1 verification." },
  tipTitle: { zh: "打赏收款", en: "Tip payments" },
  tipDesc: { zh: "开启后，访客可以直接向您打赏；款项会自动转入您设置的收款钱包，无需任何额外设置。", en: "When turned on, visitors can tip you directly; funds go automatically to the receiving wallet you set up, with no extra setup." },
  tipPrivacyNote: { zh: "收款记录与设置仅保存在本机安全位置，界面不会完整显示您的钱包地址或隐私。", en: "Payment records and settings stay in a secure place on this Mac; the screen never shows your full wallet address or private details." },
  tipStep1Title: { zh: "第 1 步 · 一键开启收款", en: "Step 1 · Turn on payments" },
  tipStep1Help: { zh: "点击下方按钮，系统会自动准备好安全收款环境，全程无需手动配置。", en: "Click the button below and the system prepares a secure payment environment for you automatically, with no manual setup." },
  tipQuickStart: { zh: "一键开启打赏收款", en: "Turn on tip payments" },
  tipStagePreparing: { zh: "正在准备安全收款环境…", en: "Preparing a secure payment environment…" },
  tipStageActivating: { zh: "正在激活收款通道…", en: "Activating your payment channel…" },
  tipStageReady: { zh: "已就绪", en: "Ready" },
  tipStageFailed: { zh: "暂时未能开启，请重试", en: "Could not turn on. Please try again" },
  tipAdminPromptTitle: { zh: "需要您的确认", en: "One quick confirmation" },
  tipAdminPrompt: { zh: "请在系统弹窗中输入您的 Mac 开机密码，以完成安全收款环境授权", en: "Please enter your Mac login password in the system dialog to authorize the secure payment environment" },
  tipAdminWaiting: { zh: "系统会自动继续，无需其他操作。", en: "The system will continue automatically — nothing else to do." },
  tipReadyTitle: { zh: "已开启收款", en: "Payments are on" },
  tipReadyHelp: { zh: "收款环境已就绪。接下来设置您的收款钱包即可开始收款。", en: "Your payment environment is ready. Next, set up your receiving wallet to start accepting tips." },
  tipStep2Title: { zh: "第 2 步 · 设置我的收款钱包", en: "Step 2 · Set up my receiving wallet" },
  tipStep2Help: { zh: "勾选您要收款的币种，填写自己的钱包地址，然后点击保存。", en: "Choose the coins you want to accept, enter your wallet address, then save." },
  tipStep2Locked: { zh: "请先完成第 1 步开启收款。", en: "Complete step 1 first to turn on payments." },
  tipStep2Available: { zh: "设置好钱包后，打赏会自动转入您的钱包。", en: "Once your wallet is set up, tips go to your wallet automatically." },
  tipCoinsLabel: { zh: "接收币种", en: "Accepted coins" },
  tipAddrPlaceholder: { zh: "填写您的收款钱包地址", en: "Enter your wallet address" },
  tipAutoCollectNote: { zh: "自动转入本人钱包已默认开启，打赏到账后会自动转入您的钱包。", en: "Auto-transfer to your own wallet is on by default, so received tips go to your wallet automatically." },
  tipSaveAndStart: { zh: "保存并开始收款", en: "Save and start accepting tips" },
  tipDefaultLimitNote: { zh: "以下是自动转入的默认金额，通常无需修改。", en: "These are the default amounts for auto-transfer; you usually do not need to change them." },
  tipAdvanced: { zh: "高级设置", en: "Advanced settings" },
  tipLimitLabel: { zh: "自动转入金额", en: "Auto-transfer amount" },
  tipLimitPlaceholder: { zh: "自动转入金额", en: "Auto-transfer amount" },
  tipAdvancedService: { zh: "收款服务管理", en: "Payment service controls" },
  tipPause: { zh: "暂停收款", en: "Pause payments" },
  tipResume: { zh: "恢复收款", en: "Resume payments" },
  tipRestart: { zh: "重新开启", en: "Restart payments" },
  tipSelfCheck: { zh: "检查收款状态", en: "Check payment status" },
  tipRefresh: { zh: "刷新", en: "Refresh" },
  tipDashboardTitle: { zh: "我的收款看板", en: "My payments dashboard" },
  tipStatStatus: { zh: "收款状态", en: "Payment status" },
  tipStatPaid: { zh: "累计收款笔数", en: "Completed payments" },
  tipStatVolume: { zh: "累计收款金额", en: "Total received" },
  tipStatPendingNote: { zh: "待到账 / 部分到账", en: "Awaiting / partial" },
  tipStatDeliveredNote: { zh: "已发送回执", en: "Receipts sent" },
  tipRunning: { zh: "收款中", en: "Accepting tips" },
  tipStopped: { zh: "已暂停", en: "Paused" },
  tipUninitialized: { zh: "未开启", en: "Not enabled" },
  tipUnavailableShort: { zh: "暂不可用", en: "Unavailable" },
  tipUnavailable: { zh: "打赏收款服务尚未准备好，请稍后重试。", en: "Tip payments are not ready yet. Please try again shortly." },
  tipConfigured: { zh: "已设置", en: "Set up" },
  tipNotConfigured: { zh: "待设置", en: "Not set up" },
  tipRecentTitle: { zh: "最近收款记录", en: "Recent payments" },
  tipCollect: { zh: "立即提现到我的钱包", en: "Withdraw to my wallet now" },
  tipPoll: { zh: "同步最新到账", en: "Sync latest payments" },
  tipColTime: { zh: "时间", en: "Time" },
  tipColCoin: { zh: "币种", en: "Coin" },
  tipColAmount: { zh: "金额", en: "Amount" },
  tipColStatus: { zh: "收款状态", en: "Payment status" },
  tipColDelivery: { zh: "回执状态", en: "Receipt status" },
  tipRecentEmpty: { zh: "还没有收款记录。", en: "No payments yet." },
  tipOrderUnpaid: { zh: "待支付", en: "Awaiting payment" },
  tipOrderPartial: { zh: "部分到账", en: "Partially received" },
  tipOrderPaid: { zh: "已到账", en: "Received" },
  tipOrderExpired: { zh: "已过期", en: "Expired" },
  tipDeliveryNone: { zh: "无需发送", en: "Not needed" },
  tipDeliveryPending: { zh: "准备发送", en: "Preparing" },
  tipDeliveryDelivered: { zh: "已发送", en: "Sent" },
  tipDeliveryFailed: { zh: "发送失败", en: "Not sent" },
  tipCollectRowOk: { zh: "提现已受理", en: "Withdrawal submitted" },
  tipCollectRowFailed: { zh: "暂时无法提现", en: "Withdrawal unavailable" },
  tipCollectDone: { zh: "提现申请已提交", en: "Withdrawal requested" },
  tipCollectPartial: { zh: "部分币种的提现暂时未能完成，请稍后重试。", en: "Some withdrawals could not be completed. Please try again shortly." },
  tipPollDone: { zh: "已同步最新到账", en: "Latest payments synced" },
  tipCheckDone: { zh: "收款状态已检查", en: "Payment status checked" },
  tipSaveStartDone: { zh: "已保存，开始收款", en: "Saved. You can now accept tips" },
  tipCoinsRequired: { zh: "请至少勾选一个币种。", en: "Select at least one coin." },
  tipAddressRequired: { zh: "请填写收款钱包地址。", en: "Enter your wallet address." },
  tipWalletInvalid: { zh: "钱包地址格式不正确，请检查后重试。", en: "That wallet address is not valid. Please check and try again." },
  tipLimitInvalid: { zh: "自动转入金额设置不正确，请检查后重试。", en: "That auto-transfer amount is not valid. Please check and try again." },
  tipError: { zh: "操作未完成", en: "Something went wrong" },
  tipErrorNetwork: { zh: "网络正在恢复，系统将自动重试", en: "The network is recovering and will retry automatically" },
  tipErrorInput: { zh: "请检查填写的内容后重试", en: "Please check the details and try again" },
  tipErrorUnexpected: { zh: "操作暂时未能完成，请稍后重试", en: "This could not be completed right now. Please try again shortly." },
  tipSetupFailed: { zh: "安全收款环境暂时未能就绪，请稍后重试", en: "The secure payment environment is not ready yet. Please try again shortly." },
  tipLifecycleDone: { zh: "收款状态已更新", en: "Payment status updated" },
  tipReadinessReady: { zh: "收款通道已就绪", en: "Payment channel ready" },
  tipReadinessSyncing: { zh: "正在接通收款通道", en: "Connecting payment channel" },
  tipReadinessOffline: { zh: "收款通道暂时不可用", en: "Payment channel unavailable" },
  tipChecksEmpty: { zh: "还没有可检查的收款币种。", en: "No payment coins to check yet." },
  tipCheckedAt: { zh: "最近检查", en: "Last checked" },
  chChannelNeeded: { zh: "先填写频道", en: "Fill in the channel first" },
  chIngestTitle: { zh: "外部视频导入", en: "External video import" },
  chIngestHelp: { zh: "支持 .mp4/.mov/.m4v/.mkv/.webm/.avi：标准容器且为 H.264/HEVC + AAC 时秒级无损重封装；其他编码自动走 VideoToolbox 硬件转码、移动端黄金编码与 Ed25519 签名。", en: "Supports .mp4/.mov/.m4v/.mkv/.webm/.avi: standard containers with H.264/HEVC + AAC remux losslessly in seconds; other codecs go through VideoToolbox hardware transcode, the mobile golden encode and Ed25519 signing." },
  chIngestPick: { zh: "选择视频文件", en: "Choose video file" },
  chIngestDrop: { zh: "或将视频拖放到此处（点选文件或拖拽均可）", en: "Or drop a video here (pick or drag and drop)" },
  chIngestCoverLabel: { zh: "封面取帧秒数（留空自动）", en: "Cover frame second (blank = auto)" },
  chIngestUnsupported: { zh: "仅支持 mp4、mov、m4v、mkv、webm、avi 视频文件", en: "Only mp4, mov, m4v, mkv, webm and avi video files are supported" },
  chIngestUploading: { zh: "上传中", en: "Uploading" },
  chIngestUploaded: { zh: "导入并发布完成", en: "Imported and published" },
  chIngestFailed: { zh: "外部视频导入失败", en: "The external video import failed" },
  chWatchTitle: { zh: "外部视频监听目录（零拷贝）", en: "Watched video folder (zero-copy)" },
  chWatchHelp: { zh: "填写本机目录路径并授权安全书签；目录内新增视频被就地识别、Ed25519 签名并加入频道列表，不复制到系统盘。每 15 秒自动扫描一次。", en: "Enter a local directory path to grant a security-scoped bookmark; new videos are identified in place, signed with Ed25519 and added to the channel without copying to the system disk. Scanned every 15 seconds." },
  chWatchPathLabel: { zh: "监听目录路径", en: "Watched folder path" },
  chWatchSet: { zh: "绑定监听目录", en: "Link watched folder" },
  chWatchScan: { zh: "立即扫描", en: "Scan now" },
  chWatchClear: { zh: "解除监听", en: "Unlink watched folder" },
  chWatchLinked: { zh: "监听目录已绑定", en: "Watched folder linked" },
  chWatchScanned: { zh: "监听目录已扫描", en: "Watched folder scanned" },
  chWatchCleared: { zh: "监听目录已解除", en: "Watched folder unlinked" },
  chWatchNeedPath: { zh: "先填写本机目录绝对路径", en: "Fill in an absolute local folder path first" },
  chWatchBadge: { zh: "监听中", en: "Watched" },
  chDirectTitle: { zh: "P2P 直连与中继掩蔽", en: "P2P direct connect & relay masking" },
  chDirectHelp: { zh: "默认中继优先：跨公网只经 POPOPX 加密中继盲转密文，不向公共 DHT 或未认证节点暴露真实公网 IP；同 Wi-Fi 局域网 Cabin 可近场直连。仅在明确开启「允许公网直连加速」后才接受公网直连镜像。", en: "Relay-first by default: cross-network assist forwards ciphertext only through the POPOPX encrypted relay and never exposes real public IPs to public DHT or unauthenticated nodes; same-Wi-Fi LAN Cabin works near-field. Public direct mirrors are accepted only after enabling Allow public direct acceleration." },
  chDirectLabel: { zh: "允许公网直连加速", en: "Allow public direct acceleration" },
  chDirectOn: { zh: "开启", en: "On" },
  chDirectOff: { zh: "关闭", en: "Off" },
  chDirectSave: { zh: "保存直连开关", en: "Save direct switch" },
  chDirectSaved: { zh: "直连策略已更新", en: "Direct-connect policy updated" },
  chDirectStateDefault: { zh: "中继优先（已掩蔽公网 IP）", en: "Relay-first (public IPs masked)" },
  chDirectStateOn: { zh: "允许公网直连加速", en: "Public direct acceleration allowed" },
  mtTitle: { zh: "运行指标（只读计数）", en: "Runtime metrics (read-only counters)" },
  mtDesc: { zh: "任务、工作流与引擎回执的真实累计计数，加上每 60 秒一条的审批与调度队列采样；数字只存在本机。", en: "Real cumulative counts from tasks, workflows and engine receipts, plus one approval and queue-depth sample every 60 seconds; the numbers stay on this Mac." },
  mtRefresh: { zh: "刷新指标", en: "Refresh metrics" },
  mtCopy: { zh: "复制指标文本", en: "Copy report" },
  mtReset: { zh: "重置计数", en: "Reset counters" },
  mtResetArmed: { zh: "再次点击确认清零（不可撤销）", en: "Click again to zero the counters (cannot be undone)" },
  mtResetDone: { zh: "计数已清零", en: "Counters zeroed" },
  mtResetNote: { zh: "重置会把全部计数与采样清零并写回磁盘，不可撤销。", en: "Reset zeroes every counter and sample on disk; it cannot be undone." },
  mtReadOnly: { zh: "指标账本为只读：重置会被拒绝", en: "The metrics ledger is read-only; reset will be refused" },
  mtError: { zh: "指标请求失败", en: "The metrics request failed" },
  mtSamplesTitle: { zh: "采样（审批 / 调度队列）", en: "Samples (approvals / scheduler queue)" },
  mtEmptySamples: { zh: "尚无采样；工作流轮询每 60 秒写入一条", en: "No samples yet; the workflow ticker writes one every 60 seconds" },
  mtTaskTotal: { zh: "创建任务", en: "Tasks created" },
  mtTaskFailed: { zh: "失败任务", en: "Tasks failed" },
  mtTaskCancelled: { zh: "取消任务", en: "Tasks cancelled" },
  mtWorkflows: { zh: "工作流执行", en: "Workflow runs" },
  mtEngines: { zh: "引擎调用", en: "Engine invocations" },
  mtApproval: { zh: "待审批", en: "Awaiting approval" },
  mtQueue: { zh: "调度队列", en: "Scheduler queue" },
  ntTitle: { zh: "本地通知", en: "Local notifications" },
  ntDesc: { zh: "控制台事件按级别进入本机收件箱，并尝试发出一条 macOS 通知；记录只含类别、级别与消息，不含事件负载。权限被拒会显示为一条状态，而不是假装已送达。", en: "Console events enter the local inbox by level and one macOS notification is attempted; records carry only the category, level and message — never the event payload. A denied permission is shown as a state instead of pretending a banner appeared." },
  ntRefresh: { zh: "刷新通知", en: "Refresh inbox" },
  ntTest: { zh: "发送测试通知", en: "Send test notification" },
  ntTestSent: { zh: "测试通知已记录", en: "Test notification recorded" },
  ntClear: { zh: "清空收件箱", en: "Clear inbox" },
  ntClearArmed: { zh: "再次点击确认清空收件箱", en: "Click again to clear the inbox" },
  ntCleared: { zh: "收件箱已清空", en: "Inbox cleared" },
  ntEnabled: { zh: "本地通知总开关", en: "Local notifications master switch" },
  ntEnabledSaved: { zh: "通知开关已保存", en: "Notification switch saved" },
  ntRetention: { zh: "保留天数（1–30）", en: "Retention days (1–30)" },
  ntApply: { zh: "应用", en: "Apply" },
  ntRetentionRange: { zh: "保留天数需在 1–30 之间", en: "Retention must be between 1 and 30 days" },
  ntRetentionSaved: { zh: "保留期已应用", en: "Retention applied" },
  ntMuteTitle: { zh: "按类别静音（关闭开关即静音）", en: "Mute by category (switch off = muted)" },
  ntMutedNow: { zh: "已静音该类别", en: "Category muted" },
  ntUnmutedNow: { zh: "已恢复该类别", en: "Category unmuted" },
  ntRecordsTitle: { zh: "收件箱", en: "Inbox" },
  ntEmpty: { zh: "收件箱为空", en: "The inbox is empty" },
  ntColTime: { zh: "时间", en: "Time" },
  ntColCategory: { zh: "类别", en: "Category" },
  ntColLevel: { zh: "级别", en: "Level" },
  ntColMessage: { zh: "消息", en: "Message" },
  ntColDelivery: { zh: "投递", en: "Delivery" },
  ntDelivered: { zh: "已投递", en: "Delivered" },
  ntMuted: { zh: "已静音（仅入账）", en: "Muted (recorded only)" },
  ntPermissionDenied: { zh: "权限被拒", en: "Permission denied" },
  ntUnavailable: { zh: "未投递：无系统投递器", en: "Not delivered: no OS deliverer" },
  ntFailed: { zh: "投递失败", en: "Delivery failed" },
  ntReadOnly: { zh: "通知账本为只读：改动会被拒绝", en: "The notification ledger is read-only; changes will be refused" },
  ntError: { zh: "通知请求失败", en: "The notification request failed" },
  ntDelivery: { zh: "投递状态", en: "Delivery state" },
  knTitle: { zh: "知识库", en: "Knowledge base" },
  knDesc: { zh: "全部内容只保存在本机：无嵌入服务、无网络调用、无模型；检索为关键词匹配（中文按单字与双字切分），命中一律标记为不可信数据。", en: "Everything stays on this Mac: no embedding service, no network call, no model. Search is keyword matching (CJK split into unigrams and bigrams) and every hit is marked as untrusted data." },
  knRefresh: { zh: "刷新知识库", en: "Refresh knowledge" },
  knCollections: { zh: "集合", en: "Collections" },
  knNewCollection: { zh: "新建集合", en: "New collection" },
  knCollectionID: { zh: "集合 ID（小写字母、数字、点、横线、下划线）", en: "Collection ID (lowercase letters, digits, dot, dash, underscore)" },
  knCollectionName: { zh: "集合名称", en: "Collection name" },
  knCollectionSummary: { zh: "集合说明（可选）", en: "Collection summary (optional)" },
  knCreate: { zh: "保存集合", en: "Save collection" },
  knImport: { zh: "导入", en: "Import" },
  knTargetCollection: { zh: "目标集合", en: "Target collection" },
  knDocTitle: { zh: "文档标题（可选，默认用文件名或来源标签）", en: "Document title (optional; defaults to the file name or origin label)" },
  knDocText: { zh: "文档文本", en: "Document text" },
  knImportText: { zh: "导入文本", en: "Import text" },
  knImportFile: { zh: "导入文件", en: "Import file" },
  knFolderPath: { zh: "本机目录（只导入该层文件，不跟随符号链接）", en: "Local folder (top-level files only; symlinks are not followed)" },
  knImportFolder: { zh: "导入目录", en: "Import folder" },
  knDocHint: { zh: "文件类型：txt、md、markdown、json、csv、log、pdf；单文件 ≤ 8 MiB。", en: "File types: txt, md, markdown, json, csv, log, pdf; one file ≤ 8 MiB." },
  knQuery: { zh: "检索词", en: "Query" },
  knSearch: { zh: "检索", en: "Search" },
  knEraseAll: { zh: "清空知识库", en: "Erase everything" },
  knEraseNote: { zh: "擦除不可撤销；删除集合会连同其文档一起移除。", en: "Erasure cannot be undone; deleting a collection removes its documents with it." },
  knDocs: { zh: "文档", en: "Documents" },
  knError: { zh: "知识库请求失败", en: "The knowledge request failed" },
  knUnavailable: { zh: "知识库不可用", en: "The knowledge base is not available" },
  knReadOnly: { zh: "知识库账本为只读：写入会被拒绝", en: "The knowledge ledger is read-only; writes will be refused" },
  knEmptyCollections: { zh: "还没有集合", en: "No collections yet" },
  knEmptyDocs: { zh: "还没有文档", en: "No documents yet" },
  knEmptyHits: { zh: "没有命中", en: "No matches" },
  knColHit: { zh: "命中片段", en: "Match" },
  knColScore: { zh: "得分", en: "Score" },
  knColTrust: { zh: "可信度", en: "Trust" },
  knTrust: { zh: "不可信内容", en: "Untrusted content" },
  knColCollection: { zh: "集合", en: "Collection" },
  knColDocs: { zh: "文档数", en: "Documents" },
  knColActions: { zh: "操作", en: "Actions" },
  knConfirm: { zh: "再次点击确认", en: "Click again to confirm" },
  knEraseCollection: { zh: "删除集合", en: "Delete collection" },
  knColDoc: { zh: "文档", en: "Document" },
  knColSource: { zh: "来源", en: "Source" },
  knColChars: { zh: "字符数", en: "Characters" },
  knColChunks: { zh: "分块数", en: "Chunks" },
  knColImported: { zh: "导入时间", en: "Imported" },
  knRemove: { zh: "删除", en: "Remove" },
  knNeedID: { zh: "先填写集合 ID", en: "Enter a collection ID first" },
  knNeedCollection: { zh: "先选择集合", en: "Select a collection first" },
  knNeedText: { zh: "先填写文档文本", en: "Enter the document text first" },
  knNeedFolder: { zh: "先填写目录路径", en: "Enter the folder path first" },
  knNeedQuery: { zh: "先填写检索词", en: "Enter a query first" },
  knFileTooLarge: { zh: "文件超过 8 MiB 上限，未上传", en: "File exceeds the 8 MiB cap; nothing uploaded" },
  knFileRead: { zh: "无法读取所选文件", en: "Could not read the selected file" },
  knSaved: { zh: "集合已保存", en: "Collection saved" },
  knImported: { zh: "导入完成", en: "Import finished" },
  knUploaded: { zh: "文件已导入", en: "File imported" },
  knSearchDone: { zh: "检索完成", en: "Search finished" },
  knRemoved: { zh: "文档已删除", en: "Document removed" },
  knErased: { zh: "已删除", en: "Erased" },
  knConfirmEraseAll: { zh: "再次点击将清空整个知识库", en: "Click again to erase the whole knowledge base" },
  installDone: { zh: "本地引擎已就绪", en: "Local engines are ready" },
  installFailedWhy: { zh: "上次部署失败", en: "Last deploy failed" },
  planTitle: { zh: "引擎模型准入阶梯（逐任务）", en: "Engine model admission ladder (per task)" },
  planNote: { zh: "方案依据", en: "Plan rationale" },
  planScopeNote: { zh: "此表是引擎的逐任务准入带，不是机器的内存档；机器的三档建议（≤16 / 17–31 / ≥32 GB）见首次引导。", en: "This table is the engine's per-task admission band, not the machine's memory tier; the three machine bands (≤16 / 17–31 / ≥32 GB) live in the first-run guidance." },
  thBand: { zh: "引擎准入带", en: "Engine admission band" },
  thLLM: { zh: "语言模型", en: "Language model" },
  thVideo: { zh: "视频精度", en: "Video precision" },
  thResident: { zh: "常驻内存", en: "Resident" },
  thNote: { zh: "策略", en: "Policy" },
  tierCap: { zh: "本机满血", en: "Full-precision local" },
  tierQuant: { zh: "本机量化", en: "Quantised local" },
  tierLight: { zh: "轻量本机", en: "Light local" },
  heavyLocal: { zh: "重型视频本机渲染", en: "Heavy video renders locally" },
  heavyMesh: { zh: "重型视频转边缘算力", en: "Heavy video routed to mesh" },
  noPlan: { zh: "节点尚未给出模型方案。", en: "The node has not produced a model plan yet." },
  modelTitle: { zh: "模型管理", en: "Model management" },
  modelDefault: { zh: "默认 · 按内存档位", en: "Default · by memory tier" },
  modelResident: { zh: "常驻估算", en: "Estimated resident" },
  modelAdmission: { zh: "内存准入", en: "Memory admission" },
  modelGguf: { zh: "自定义 GGUF", en: "Custom GGUF" },
  modelCopyPull: { zh: "复制拉取命令", en: "Copy pull command" },
  modelSwapWarn: { zh: "本机内存低于阈值，预计触发内存交换；节点已拒绝本机重载任务，避免 OOM 卡死。", en: "This Mac is at or under the swap line: heavy local jobs are refused rather than risk an OOM hang." },
  modelSwitched: { zh: "本地模型已切换", en: "Local model switched" },
  modelSwitchFailed: { zh: "模型切换失败", en: "Could not switch the local model" },
  modelUnpinned: { zh: "已回到内存档位默认", en: "Back to the hardware tier" },
  modelPinnedNote: { zh: "已固定，不再随内存档位变化", en: "Pinned — it no longer follows the memory tier" },
  modelUnknown: { zh: "该模型不在目录内，内存数字仍是本档位的估算值。", en: "This model is not in the catalog, so the memory figures are still the tier's own estimate." },
  modelCardTitle: { zh: "本机模型与纯轻量模式", en: "Local model & lightweight mode" },
  modelMode: { zh: "模式", en: "Mode" },
  modelModeLite: { zh: "纯轻量 · 零模型", en: "Lightweight · zero models" },
  modelModeEnhanced: { zh: "AI 增强 · 已就绪", en: "AI-enhanced · ready" },
  modelModeNoModel: { zh: "AI 增强 · 待拉取", en: "AI-enhanced · pending pull" },
  modelPullBtn: { zh: "一键拉取", en: "Pull now" },
  modelPulling: { zh: "拉取中…", en: "Pulling…" },
  modelCancelBtn: { zh: "取消拉取", en: "Cancel pull" },
  modelLiteOn: { zh: "开启纯轻量模式", en: "Switch to lightweight" },
  modelLiteOff: { zh: "关闭纯轻量模式", en: "Leave lightweight" },
  modelProgress: { zh: "拉取进度", en: "Pull progress" },
  modelReadyLabel: { zh: "本机模型已就绪", en: "Local model ready" },
  modelFailed: { zh: "拉取未完成", en: "Pull did not finish" },
  modelNone: { zh: "没有可拉取的模型", en: "There is no model to pull" },
  modelPullStarted: { zh: "已开始拉取", en: "Pull started" },
  modelPullFailed: { zh: "拉取请求失败", en: "The pull request failed" },
  modelBoundary: { zh: "只经 127.0.0.1 上的本机 Ollama 拉取；权重不进安装包，也不离开本机。", en: "Pulls go only through the local Ollama on 127.0.0.1; no weight ever enters the installer or leaves this Mac." },
  modelFeatureOff: { zh: "纯轻量模式下关闭", en: "off in lightweight mode" },
  asMailPreset: { zh: "邮箱服务商预设", en: "Mail provider preset" },
  asMailPresetNone: { zh: "手动填写", en: "Enter manually" },
  asMailPresetHint: { zh: "选择服务商会自动填入 IMAPS/SMTPS 主机与端口；密码请用应用专用密码，并在右侧存入钥匙串。", en: "Picking a provider fills the IMAPS/SMTPS hosts and ports; use an app-specific password and store it in the Keychain on the right." },
  asMailPresetApplied: { zh: "已填入模板", en: "Template applied" },
  qrTitle: { zh: "配对二维码", en: "Pairing QR" },
  qrSub: { zh: "iOS 端「发现 → Mac Node 配对」扫一扫；同一网络内即可建立端到端加密隧道。", en: "Scan it from iOS · Discover → Mac Node pairing. The encrypted tunnel comes up on the same network." },
  qr: { zh: "二维码", en: "QR code" },
  qrRetry: { zh: "重新载入二维码", en: "Reload the QR" },
  qrLoading: { zh: "正在渲染二维码…", en: "Rendering the QR…" },
  qrLoadFailed: { zh: "二维码图片读取失败", en: "Could not load the QR image" },
  noQR: { zh: "节点暂时无法输出二维码图片；下方加密链接仍然有效，可在 iOS 端手动粘贴。", en: "The node cannot render the QR image right now; the encrypted link below is still valid and can be pasted manually in iOS." },
  code: { zh: "端到端加密配对码", en: "End-to-end encrypted pairing code" },
  copyCode: { zh: "复制配对码", en: "Copy code" },
  uri: { zh: "/*PPX_SCHEME*/ 邀请链接", en: "/*PPX_SCHEME*/ invitation URI" },
  copyURI: { zh: "复制邀请链接", en: "Copy URI" },
  pairLink: { zh: "加密配对链接", en: "Encrypted pairing link" },
  copyLink: { zh: "复制配对链接", en: "Copy link" },
  pairLinkNote: { zh: "链接按全生态统一的邀请封装加密，不含信令节点域名；扫码内容与复制内容完全一致。", en: "The link is sealed with the ecosystem invite format, so it names no signalling node; the QR holds the very same bytes." },
  pairDiagTitle: { zh: "原始配对凭据（仅本机可见）", en: "Raw pairing credentials (this Mac only)" },
  pairDiagNote: { zh: "以下配对码与邀请链接包含 SMP 队列地址，仅供排障；对外分享请使用上方加密链接。", en: "The code and invitation URI below carry the SMP queue address and are for troubleshooting; share the encrypted link above." },
  pairDiagEmpty: { zh: "当前没有配对凭据；重新生成后这里会显示原始值。", en: "No pairing credential yet; rotate an offer and the raw values appear here." },
  pubkey: { zh: "节点公钥", en: "Node public key" },
  expiry: { zh: "有效期至", en: "Valid for" },
  expired: { zh: "此配对码已过期", en: "This pairing code has expired" },
  used: { zh: "此配对码已被使用", en: "This pairing code has been used" },
  oneTime: { zh: "一次性", en: "single use" },
  rotate: { zh: "重新生成", en: "Regenerate" },
  rotateFailed: { zh: "无法重新生成配对码", en: "Could not rotate the pairing offer" },
  noPairing: { zh: "信令网关尚未签发配对码。安装完成或守护进程启动后会自动出现。", en: "The signalling gateway has not minted an offer yet. It appears once the daemon is up." },
  tunnel: { zh: "已成功与 iPhone 建立加密隧道", en: "Encrypted tunnel with the iPhone is up" },
  tunnelSub: { zh: "该设备的公钥已加入白名单，只有它能驱动这台 Mac 的 10 大业务。", en: "This device key is whitelisted; only it can drive the ten engines on this Mac." },
  devices: { zh: "已配对设备", en: "Paired devices" },
  devicesEmpty: { zh: "还没有设备完成扫码配对。", en: "No device has completed the QR handshake yet." },
  revoke: { zh: "撤销", en: "Revoke" },
  revokeDone: { zh: "设备已撤销", en: "Device revoked" },
  revokeMissing: { zh: "没有可撤销的设备，链上未变化", en: "No live device was revoked; nothing changed" },
  revokeFailed: { zh: "撤销失败", en: "Revoke failed" },
  revokedRow: { zh: "已撤销", en: "revoked" },
  deviceModel: { zh: "机型", en: "Model" },
  pairedAt: { zh: "配对时间", en: "Paired" },
  lastSeen: { zh: "最后在线", en: "Last seen" },
  neverSeen: { zh: "尚未通信", en: "never seen" },
  copyPubkey: { zh: "复制公钥", en: "Copy key" },
  generateQR: { zh: "生成 / 刷新配对二维码", en: "Generate / refresh QR" },
  copyPairLink: { zh: "复制一次性配对链接", en: "Copy pairing link" },
  generateFailed: { zh: "无法生成配对二维码", en: "Could not generate the pairing QR" },
  pairHint: { zh: "再次生成会作废旧码；把新二维码给第二台、第三台手机扫描即可，已配对设备不受影响。", en: "Generating again retires the old code; scan the new QR on a second or third phone — devices already paired are unaffected." },
  deviceFingerprint: { zh: "密钥指纹", en: "Key fingerprint" },
  statusCol: { zh: "状态", en: "Status" },
  devOnline: { zh: "在线", en: "online" },
  devOffline: { zh: "离线", en: "offline" },
  revokeConfirm: { zh: "再次点击确认撤销", en: "Click again to confirm" },
  bridgeTitle: { zh: "SMP 信令网关", en: "SMP signalling bridge" },
  daemonStopped: { zh: "守护进程已停止", en: "Daemon stopped" },
  daemonStarting: { zh: "守护进程启动中", en: "Daemon starting" },
  daemonRunning: { zh: "守护进程运行中", en: "Daemon running" },
  daemonDegraded: { zh: "守护进程降级", en: "Daemon degraded" },
  daemonMissing: { zh: "缺少 popopx-chat 可执行文件", en: "popopx-chat binary missing" },
  accepted: { zh: "已接受指令", en: "Accepted" },
  rejected: { zh: "已拒绝指令", en: "Rejected" },
  delivered: { zh: "已回传结果", en: "Delivered" },
  outbox: { zh: "出站队列深度", en: "Outbox depth" },
  uptime: { zh: "运行时长", en: "Uptime" },
  wsOn: { zh: "WebSocket 已连", en: "WebSocket up" },
  wsOff: { zh: "WebSocket 未连", en: "WebSocket down" },
  daemonPath: { zh: "守护进程路径", en: "Daemon path" },
  bridgeErr: { zh: "最近错误", en: "Last error" },
  daemonInstall: { zh: "未安装 popopx-chat —— 从固定发布标签 v1.2.0 下载、先校验再执行：curl -fLo popopx-install.sh https://raw.githubusercontent.com/popopx-chat/popopx-chat/v1.2.0/install.sh；echo '5a8d7c4572efed20fc545ea4ce256fd61cd5becee7cb82d0e86be9973d7d07f1  popopx-install.sh' > SHA256SUMS.txt；shasum -a 256 -c SHA256SUMS.txt（不符就不要运行）；bash popopx-install.sh v1.2.0。安装脚本不使用 sudo，可执行文件装进 ~/.local/bin/popopx-chat", en: "popopx-chat is not installed —— download it from the pinned release tag v1.2.0, check it, then run it: curl -fLo popopx-install.sh https://raw.githubusercontent.com/popopx-chat/popopx-chat/v1.2.0/install.sh; echo '5a8d7c4572efed20fc545ea4ce256fd61cd5becee7cb82d0e86be9973d7d07f1  popopx-install.sh' > SHA256SUMS.txt; shasum -a 256 -c SHA256SUMS.txt (if it does not match, do not run the script); bash popopx-install.sh v1.2.0. The installer needs no sudo and places the executable at ~/.local/bin/popopx-chat" },
  enginesTitle: { zh: "10 大业务引擎", en: "Ten business engines" },
  enginesBadge: { zh: "已启用", en: "enabled" },
  enginesLoading: { zh: "等待引擎描述符…", en: "Waiting for engine descriptors…" },
  runs: { zh: "执行", en: "runs" },
  failures: { zh: "失败", en: "failures" },
  artifacts: { zh: "产物", en: "artifacts" },
  lastRun: { zh: "上次", en: "last" },
  busyNow: { zh: "执行中", en: "busy" },
  idleNow: { zh: "空闲", en: "idle" },
  requires: { zh: "依赖", en: "needs" },
  needsModels: { zh: "需要本地模型", en: "needs local models" },
  deterministicFlag: { zh: "确定性 · 不经模型", en: "deterministic · no model" },
  ehTitle: { zh: "执行回执", en: "Execution receipts" },
  ehDesc: { zh: "每条直达引擎调用（控制台、配对手机、Agent、调度器）都会落一条不含内容的回执，并持久化在节点账本中。", en: "Every direct engine call (console, paired phone, agent, scheduler) leaves a content-free receipt persisted in the node ledger." },
  ehRefresh: { zh: "刷新回执", en: "Refresh receipts" },
  ehEmpty: { zh: "还没有执行回执。", en: "No execution receipts yet." },
  ehUnavailable: { zh: "本节点未装配引擎执行历史。", en: "Engine execution history is not wired on this node." },
  ehError: { zh: "读取执行回执失败", en: "Could not load execution receipts" },
  ehReadOnly: { zh: "历史账本为只读（更新的 schema），只显示内存中的回执。", en: "The history ledger is read-only (newer schema); only in-memory receipts are shown." },
  ehTime: { zh: "时间", en: "Time" },
  ehEngine: { zh: "引擎", en: "Engine" },
  ehAction: { zh: "动作", en: "Action" },
  ehSource: { zh: "来源", en: "Source" },
  ehCaller: { zh: "调用方", en: "Caller" },
  ehResult: { zh: "结果", en: "Result" },
  ehDuration: { zh: "耗时", en: "Duration" },
  ehOk: { zh: "成功", en: "Succeeded" },
  ehFailed: { zh: "失败", en: "Failed" },
  ehSrcConsole: { zh: "控制台", en: "Console" },
  ehSrcPhone: { zh: "配对手机", en: "Paired phone" },
  ehSrcAgent: { zh: "Agent", en: "Agent" },
  ehSrcScheduler: { zh: "调度器", en: "Scheduler" },
  wfTitle: { zh: "工作流", en: "Workflows" },
  wfDesc: { zh: "定义由 Agent 或 API 维护；本面板列出定义与最近运行。手动运行会停在等待执行身份，直到持有租约的执行者接手 —— 本页从不携带租约。", en: "Definitions are maintained by agents or the API; this panel lists definitions and recent runs. A manual run parks at awaiting identity until a lease-holding executor picks it up — this page never carries a lease." },
  wfRefresh: { zh: "刷新工作流", en: "Refresh workflows" },
  wfDefsEmpty: { zh: "还没有工作流定义。", en: "No workflow definitions yet." },
  wfRunsTitle: { zh: "最近运行", en: "Recent runs" },
  wfRunsEmpty: { zh: "还没有运行记录。", en: "No runs yet." },
  wfError: { zh: "读取工作流失败", en: "Could not load workflows" },
  wfUnavailable: { zh: "本节点未装配工作流引擎。", en: "The workflow engine is not wired on this node." },
  wfRun: { zh: "运行", en: "Run" },
  wfCancel: { zh: "取消", en: "Cancel" },
  wfResume: { zh: "恢复", en: "Resume" },
  wfGoApprove: { zh: "去审批", en: "Go approve" },
  wfApprovalGone: { zh: "该审批已不在待审批列表中", en: "That approval is no longer pending" },
  wfFailure: { zh: "失败原因", en: "Failure" },
  wfSteps: { zh: "步", en: "steps" },
  wfManual: { zh: "手动", en: "Manual" },
  wfSchedule: { zh: "计划", en: "Schedule" },
  wfColWorkflow: { zh: "工作流", en: "Workflow" },
  wfColTrigger: { zh: "触发", en: "Trigger" },
  wfColState: { zh: "状态", en: "State" },
  wfColProgress: { zh: "进度", en: "Progress" },
  wfColUpdated: { zh: "更新", en: "Updated" },
  wfStateAwaitingIdentity: { zh: "等待执行身份", en: "Awaiting identity" },
  wfStateRunning: { zh: "运行中", en: "Running" },
  wfStateWaitingApproval: { zh: "等待审批", en: "Waiting approval" },
  wfStateInterrupted: { zh: "已中断", en: "Interrupted" },
  wfStateSucceeded: { zh: "成功", en: "Succeeded" },
  wfStateFailed: { zh: "失败", en: "Failed" },
  wfStateCancelled: { zh: "已取消", en: "Cancelled" },
  wfTriggerSchedule: { zh: "计划触发", en: "Scheduled" },
  wfTriggerMissed: { zh: "补跑", en: "Missed run" },
  toggleOn: { zh: "已开启", en: "Switched on" },
  toggleOff: { zh: "已关闭", en: "Switched off" },
  toggleFailed: { zh: "开关请求失败", en: "Switch request failed" },
  save: { zh: "保存配置", en: "Save settings" },
  saving: { zh: "保存中…", en: "Saving…" },
  saved: { zh: "配置与节点一致", en: "Settings match the node" },
  dirty: { zh: "有未保存的本地修改", en: "Local edits not saved" },
  saveDone: { zh: "配置已写入", en: "Settings written" },
  saveFailed: { zh: "保存失败", en: "Save failed" },
  conflict: { zh: "节点已有更新的配置版本，已用节点数据重置表单", en: "The node holds a newer revision; the form was reloaded from it" },
  revision: { zh: "配置版本", en: "revision" },
  revert: { zh: "放弃修改", en: "Discard" },
  reverted: { zh: "已恢复到节点配置", en: "Reverted to the node document" },
  meshTitle: { zh: "空闲算力共享", en: "Idle compute sharing" },
  meshOn: { zh: "共享开启", en: "sharing on" },
  meshOff: { zh: "共享关闭", en: "sharing off" },
  shareEnable: { zh: "允许出借空闲算力", en: "Lend idle cycles" },
  maxMem: { zh: "最大内存", en: "Max memory" },
  maxMemHint: { zh: "本机安全上限", en: "safe ceiling on this machine" },
  maxJobs: { zh: "并发任务", en: "Concurrent jobs" },
  minFree: { zh: "最低剩余磁盘 GB", en: "Min free disk GB" },
  ownerPresent: { zh: "仅机主在场时接单", en: "Only while the owner is present" },
  windows: { zh: "闲置接单时段", en: "Idle windows" },
  windowAdd: { zh: "新增时段", en: "Add window" },
  windowRemove: { zh: "删除", en: "Remove" },
  windowEmpty: { zh: "没有时段将永不接单；至少保留一个。", en: "With no window the node never accepts work." },
  from: { zh: "开始", en: "From" },
  to: { zh: "结束", en: "To" },
  weekdayShort: { zh: "星期", en: "Days" },
  acceptingNow: { zh: "当前正在接单", en: "Accepting now" },
  notAcceptingNow: { zh: "当前不接单", en: "Not accepting now" },
  accrued: { zh: "累计算力点", en: "Accrued points" },
  settled: { zh: "已结算任务", en: "Settled jobs" },
  activeJobs: { zh: "进行中任务", en: "Active jobs" },
  nextWindow: { zh: "下一个时段", en: "Next window" },
  meshSandbox: { zh: "沙箱占用", en: "Sandbox bytes" },
  sentinelTitle: { zh: "物理空间哨兵", en: "Physical-space sentinel" },
  sentinelSub: { zh: "确定性闭锁：不经大模型；任何动作先过引擎开关、配对白名单与冷却防抖；清剪贴板/卸载卷属不可逆动作，默认需主人手机一次性审批。", en: "Deterministic lockdown with no model in the loop. Every action first passes the engine switch, the paired-device whitelist and the cooldown debounce; clearing the clipboard or unmounting a volume is irreversible and needs a one-shot approval from the owner's phone." },
  sentinelOn: { zh: "哨兵已启用", en: "Sentinel armed" },
  sentinelOff: { zh: "哨兵已停用", en: "Sentinel off" },
  mounts: { zh: "需卸载的挂载卷 / NAS 路径", en: "Volumes to unmount" },
  mountAdd: { zh: "新增挂载路径", en: "Add path" },
  mountEmpty: { zh: "没有配置挂载路径。闭锁仍会锁屏、熄屏与通知 Webhook；清剪贴板与卸载卷默认需手机端一次性审批（除非在 settings.json 显式启用本机紧急快捷）。", en: "No mount paths configured. Lockdown still locks the screen, sleeps the displays and fires the webhook; clearing the clipboard and unmounting volumes need a one-shot phone approval unless the local emergency shortcut is explicitly enabled in settings.json." },
  mountHint: { zh: "例如 /Volumes/ENCRYPTED 或 smb://… （闭锁时执行 diskutil unmount）", en: "e.g. /Volumes/ENCRYPTED or smb://… (unmounted via diskutil at lock time)" },
  clipboard: { zh: "闭锁时清空剪贴板", en: "Clear clipboard on lock" },
  lockScreen: { zh: "锁定屏幕", en: "Lock the screen" },
  sleepDisplays: { zh: "关闭显示器", en: "Sleep displays" },
  phrases: { zh: "触发词（逗号分隔）", en: "Trigger phrases (comma separated)" },
  hookUrl: { zh: "Home Assistant / Webhook URL", en: "Home Assistant / webhook URL" },
  hookSecret: { zh: "Webhook 签名密钥", en: "Webhook signing secret" },
  secretShow: { zh: "显示", en: "Show" },
  secretHide: { zh: "隐藏", en: "Hide" },
  drill: { zh: "立即演练", en: "Run drill now" },
  drillDone: { zh: "演练回执已返回", en: "Drill receipt returned" },
  drillFailed: { zh: "演练失败", en: "Drill failed" },
  drillPending: { zh: "演练执行中…", en: "Drill running…" },
  drillTitle: { zh: "确定性闭锁回执", en: "Deterministic lockdown receipts" },
  receiptEmpty: { zh: "尚无闭锁记录。点“立即演练”会产生一条真实回执。", en: "No lockdown on record yet. Press run-drill-now to produce one." },
  modelFree: { zh: "零模型参与", en: "zero-model" },
  modelUsed: { zh: "有模型参与（异常）", en: "model involved (unexpected)" },
  receiptTrigger: { zh: "触发词", en: "Trigger" },
  receiptClip: { zh: "剪贴板", en: "Clipboard" },
  receiptUnmount: { zh: "已卸载", en: "Unmounted" },
  receiptMountFail: { zh: "卸载失败", en: "Mount failures" },
  receiptScreen: { zh: "锁屏", en: "Screen" },
  receiptWebhook: { zh: "Webhook", en: "Webhook" },
  receiptElapsed: { zh: "耗时", en: "Elapsed" },
  arkTitle: { zh: "时光数字方舟", en: "Chrono Ark" },
  arkSub: { zh: "密码学时间锁 + 心跳失联守护，到期或失联后按托付解封。", en: "Cryptographic time lock plus missed-beat guardianship; opens on schedule or after silence." },
  arkOk: { zh: "守护正常", en: "Guardian healthy" },
  arkAlert: { zh: "心跳已逾期", en: "Heartbeat overdue" },
  beat: { zh: "心跳周期（小时）", en: "Heartbeat interval (hours)" },
  missed: { zh: "容忍失联次数", en: "Missed beats tolerated" },
  graceDue: { zh: "失联判定时刻", en: "Release deadline" },
  lockDur: { zh: "时间锁时长（秒）", en: "Time-lock (seconds)" },
  lockDays: { zh: "约合", en: "about" },
  daysUnit: { zh: "天", en: "days" },
  unlocks: { zh: "最早可解封", en: "earliest unlock" },
  directory: { zh: "加密档案目录", en: "Encrypted archive directory" },
  dirHint: { zh: "由节点固定在 vault/sealed/，正是 chrono_ark 写入胶囊的位置", en: "Fixed by the node at vault/sealed/, which is exactly where chrono_ark writes capsules" },
  dirReveal: { zh: "在访达中打开", en: "Reveal in Finder" },
  dirUnsupported: { zh: "网页不能列出本机目录，也不能改这个路径；“在访达中打开”由本机节点执行。", en: "A page cannot list local directories or change this path; “Reveal in Finder” is executed by the node on this machine." },
  revealFailed: { zh: "无法让节点打开档案目录", en: "The node could not open the archive folder" },
  archives: { zh: "已封存档案", en: "Sealed archives" },
  archivesEmpty: { zh: "还没有封存任何档案。", en: "Nothing has been sealed yet." },
  archiveSealedAt: { zh: "封存于", en: "sealed" },
  archiveOpens: { zh: "可解封于", en: "opens" },
  archiveRounds: { zh: "派生轮次", en: "rounds" },
  archiveFingerprint: { zh: "密钥指纹", en: "key fingerprint" },
  archiveOpen: { zh: "已到期待投递", en: "past lock" },
  archiveSealed: { zh: "仍在锁定", en: "still sealed" },
  beneficiary: { zh: "继承人称呼", en: "Beneficiary name" },
  beneficiaryQueue: { zh: "继承人队列地址", en: "Beneficiary queue" },
  devTitle: { zh: "开发者抽屉", en: "Developer drawer" },
  devHint: { zh: "原始快照 JSON 与信令指令注入", en: "Raw snapshot JSON and wire command injection" },
  devOpen: { zh: "展开", en: "Expand" },
  devClose: { zh: "收起", en: "Collapse" },
  rawFetch: { zh: "抓取原始快照", en: "Fetch raw snapshot" },
  rawCopy: { zh: "复制 JSON", en: "Copy JSON" },
  rawEmpty: { zh: "尚未抓取。", en: "Not fetched yet." },
  rawFailed: { zh: "抓取失败", en: "Fetch failed" },
  rawTruncated: { zh: "内容过长，已截断显示", en: "Truncated for display" },
  cmdLabel: { zh: "注入 ::popopx_sys::NODE_CMD 指令", en: "Inject a ::popopx_sys::NODE_CMD command" },
  cmdHint: { zh: "格式 ::popopx_sys::NODE_CMD::{serviceId}::{action}::{payload}，走与 iOS 完全相同的执行路径。", en: "Format ::popopx_sys::NODE_CMD::{serviceId}::{action}::{payload}; it takes the exact path an iOS command takes." },
  cmdSend: { zh: "执行", en: "Execute" },
  cmdClear: { zh: "清空输出", en: "Clear output" },
  cmdEmpty: { zh: "请输入指令文本", en: "Type a command first" },
  cmdDone: { zh: "指令已执行", en: "Command executed" },
  cmdFailed: { zh: "指令执行失败", en: "Command failed" },
  copyDone: { zh: "已复制到剪贴板", en: "Copied to the clipboard" },
  copyFailed: { zh: "复制失败", en: "Copy failed" },
  loopbackNote: { zh: "页面与 API 全部来自本机 127.0.0.1；无外部脚本、无字体、无追踪。", en: "Page and API come from 127.0.0.1 only; no external scripts, fonts or trackers." },
  unknown: { zh: "未知", en: "unknown" },
  yes: { zh: "是", en: "yes" },
  no: { zh: "否", en: "no" },
  never: { zh: "从未", en: "never" },
  secondsUnit: { zh: "秒", en: "s" },
  ago: { zh: "前", en: "ago" },
  paired: { zh: "已配对", en: "Paired" },
  released: { zh: "已开启", en: "Released" },
  now: { zh: "现在", en: "now" },
  /* Step four — the privacy bridges. The copy states what the node actually does,
     not what a bridge could promise: a switch here authorizes a local read, and a
     write still needs the second click below. */
  s4: { zh: "隐私桥接", en: "Privacy bridges" },
  s4Title: { zh: "隐私桥接与人工确认", en: "Privacy bridges and manual confirmation" },
  s4Desc: { zh: "日历与工作区的原始数据只在本机读取；这里列出的是节点生成的摘要与待确认动作。", en: "Raw calendar and workspace data is read on this Mac only; what is listed here is the node's own digest and the actions awaiting you." },
  pvGuarantee: { zh: "本页全部来自 127.0.0.1 的快照：日程标题、地点、参会人与文件正文在进入快照前已被丢弃；任何写入都要在这里或配对手机上再确认一次。", en: "Everything on this page comes from the loopback snapshot: event titles, locations, attendees and file bodies are discarded before it is encoded, and every write takes a second confirmation here or on a paired phone." },
  pvAccessTitle: { zh: "授权开关", en: "Authorization switches" },
  pvAuthNote: { zh: "开关是节点这一侧的授权；macOS 仍可能单独拒绝日历访问，下面显示系统的实际状态。", en: "A switch is the node's own grant; macOS can still refuse calendar access separately, so the system state is shown below." },
  pvCalSwitch: { zh: "读取日历空闲时段（不读取日程内容）", en: "Read calendar free/busy slots (not event content)" },
  pvReadSwitch: { zh: "读取已授权目录的文件摘要", en: "Summarize files inside authorized directories" },
  pvWriteSwitch: { zh: "在已授权目录内写入（每次需确认）", en: "Write inside authorized directories (each one confirmed)" },
  pvNotifySwitch: { zh: "有新提案时发送系统通知", en: "Notify me in Notification Center when a proposal arrives" },
  pvAskAccess: { zh: "请求日历权限", en: "Ask macOS for calendar access" },
  pvAuthAgain: { zh: "再次请求日历权限", en: "Ask macOS again" },
  pvAuthAsked: { zh: "已按系统答复更新授权状态", en: "Authorization state updated from macOS" },
  pvAuthAskFailed: { zh: "请求授权失败", en: "The access request failed" },
  pvCheck: { zh: "自检未来 7 天", en: "Self-check the next 7 days" },
  pvCheckOff: { zh: "日历桥接未开启，自检不会发起查询", en: "The calendar bridge is off, so no query is sent" },
  pvCheckFree: { zh: "找到空闲时段", en: "Free slots found" },
  pvCheckNone: { zh: "这 7 天没有可用空闲时段", en: "No free slot inside this window" },
  pvCheckFailed: { zh: "自检被拒", en: "Self-check refused" },
  pvDirsTitle: { zh: "已授权目录", en: "Authorized directories" },
  pvDirAdd: { zh: "新增目录", en: "Add directory" },
  pvDirRemove: { zh: "移除", en: "Remove" },
  pvDirHint: { zh: "用 ~ 开头的写法即可，例如 ~/Documents/项目。节点只接受前三个，且只会读取目录内的文件。", en: "Write them user-style, for example ~/Documents/Projects. The node keeps the first three and only reads inside them." },
  pvDirEmpty: { zh: "还没有目录；摘要与写入都会被拒绝。", en: "No directory yet; summarization and writes are both refused." },
  pvDirMax: { zh: "已达到目录上限，先移除一个", en: "Directory ceiling reached, remove one first" },
  pvDirOpen: { zh: "存在且可读", en: "Present and reachable" },
  pvDirClosed: { zh: "不存在或不可达", en: "Missing or unreachable" },
  pvDirsKnown: { zh: "节点实际接受并解析的目录", en: "Directories the node actually accepts and resolves" },
  pvDirsKnownNote: { zh: "这一列来自节点，不是输入框：保存后才会一致，被裁掉的条目说明超过了上限。", en: "This column is the node's answer, not the input boxes: it only matches after a save, and a dropped entry means the ceiling was passed." },
  pvDirNoneSaved: { zh: "节点没有接受任何目录", en: "The node has accepted no directory" },
  pvRulesTitle: { zh: "空闲判定与提案默认值", en: "Free-slot rules and proposal defaults" },
  pvWorkStart: { zh: "工作开始", en: "Working start" },
  pvWorkEnd: { zh: "工作结束", en: "Working end" },
  pvDuration: { zh: "默认时长（分钟）", en: "Default length (min)" },
  pvBuffer: { zh: "前后缓冲（分钟）", en: "Buffer around (min)" },
  pvLunchStart: { zh: "午休开始", en: "Lunch start" },
  pvLunchEnd: { zh: "午休结束", en: "Lunch end" },
  pvBlockLunch: { zh: "把午休视为占用", en: "Treat lunch as busy" },
  pvWorkdays: { zh: "工作日", en: "Workdays" },
  pvZone: { zh: "时区", en: "Time zone" },
  pvZoneNote: { zh: "留空表示跟随这台 Mac 的当前时区。", en: "Empty means the Mac's current zone." },
  pvCallTemplate: { zh: "通话链接模板", en: "Call link template" },
  pvCallNote: { zh: "可放 {ref} 与 {node}；留空则提案不带链接。", en: "{ref} and {node} are substituted; empty means proposals carry no link." },
  pvPropTitle: { zh: "等你确认的提案", en: "Proposals awaiting you" },
  pvBookTitle: { zh: "本节点登记的预约", en: "Bookings this node minted" },
  pvAuditTitle: { zh: "本机审计记录", en: "Local audit trail" },
  pvAuditCopy: { zh: "复制记录", en: "Copy trail" },
  pvNone: { zh: "没有待确认的提案", en: "Nothing awaiting a decision" },
  pvNoBookings: { zh: "本节点还没有写入过日历", en: "This node has not written a calendar event yet" },
  pvNoAudit: { zh: "还没有记录", en: "No entries yet" },
  pvStatPending: { zh: "待确认", en: "Awaiting" },
  pvStatBookings: { zh: "已登记预约", en: "Bookings" },
  pvStatDirs: { zh: "可达目录", en: "Reachable dirs" },
  pvStatDirsNote: { zh: "可达数 / 上限", en: "reachable / ceiling" },
  pvBadgePending: { zh: "等你确认", en: "Awaiting you" },
  pvBadgeQuiet: { zh: "无需你处理", en: "Nothing for you" },
  pvActCreate: { zh: "新建日程", en: "create event" },
  pvActReschedule: { zh: "改期", en: "reschedule" },
  pvActCancel: { zh: "取消日程", en: "cancel event" },
  pvActWrite: { zh: "写入文件", en: "write file" },
  pvActOrganize: { zh: "整理文件", en: "organize files" },
  pvActInvoke: { zh: "调用工具", en: "call tool" },
  pvStatePending: { zh: "等你确认", en: "awaiting you" },
  pvStateApproved: { zh: "已批准", en: "approved" },
  pvStateExecuted: { zh: "已执行", en: "executed" },
  pvStateRejected: { zh: "已驳回", en: "rejected" },
  pvStateExpired: { zh: "已过期", en: "expired" },
  pvStateFailed: { zh: "执行失败", en: "execution failed" },
  pvStateCancelled: { zh: "已作废", en: "voided" },
  pvDomainCal: { zh: "日历", en: "calendar" },
  pvDomainWs: { zh: "工作区", en: "workspace" },
  pvDomainMCP: { zh: "MCP", en: "MCP" },
  pvDomainHome: { zh: "家居", en: "home" },
  pvApprove: { zh: "批准并执行", en: "Approve and run" },
  pvReject: { zh: "驳回", en: "Reject" },
  pvConfirmAgain: { zh: "再点一次以确认", en: "Click again to confirm" },
  pvCannotApprove: { zh: "该提案现在无法执行：所需开关或目录已关闭", en: "This one cannot run: the switch or directory it needs is off" },
  pvTtlOver: { zh: "已超时", en: "timed out" },
  decisionDone: { zh: "已按你的决定执行", en: "Your decision was applied" },
  decisionFailed: { zh: "决定未能执行", en: "The decision could not be applied" },
  /* ---- step five: local capability discovery and protocol bridges ---- */
  s5: { zh: "本地中枢桥接", en: "Edge hub bridges" },
  s5Title: { zh: "本地能力发现与协议桥接", en: "Local discovery and protocol bridges" },
  s5Desc: { zh: "只探测这台 Mac 与机主列出的内网地址；每一项能力都默认关闭，启用后仍受同一条二次确认门禁约束。", en: "Only this Mac and the private addresses you list are probed. Every capability starts switched off, and an enabled one still runs through the same second-confirmation gate." },
  hvGuarantee: { zh: "本页全部来自 127.0.0.1：探测不出网、不扫端口、不猜主机；公网地址在建立连接前就被拒绝，计数与原因一并列出。", en: "Everything here is served from the loopback address: no egress, no port sweep, no guessed host. A public target is refused before a socket exists, and the count and reason are listed." },
  hvDiscTitle: { zh: "本地能力发现", en: "Local capability discovery" },
  hvDiscIdle: { zh: "还没有探测结果", en: "Nothing measured yet" },
  hvScan: { zh: "立即探测", en: "Probe now" },
  hvScanning: { zh: "探测中", en: "measuring" },
  hvScanFailed: { zh: "探测失败", en: "The probe failed" },
  hvBoundary: { zh: "仅回环与机主列出的局域网地址", en: "Loopback plus the LAN targets this owner listed" },
  hvKindEngine: { zh: "推理服务", en: "engine" },
  hvKindModel: { zh: "模型", en: "model" },
  hvKindWorkspace: { zh: "工作区", en: "workspace" },
  hvKindCalendar: { zh: "日历", en: "calendar" },
  hvKindLan: { zh: "内网服务", en: "lan" },
  hvKindRefused: { zh: "已拒绝", en: "refused" },
  hvStatePresent: { zh: "在线", en: "present" },
  hvStateAbsent: { zh: "未发现", en: "absent" },
  hvStateInstalled: { zh: "已安装", en: "installed" },
  hvStateAuthorized: { zh: "已授权", en: "authorized" },
  hvStateDenied: { zh: "系统已拒绝", en: "denied by macOS" },
  hvStateOff: { zh: "未开启", en: "off" },
  hvStateReachable: { zh: "端口有响应", en: "reachable" },
  hvStateSilent: { zh: "无响应", en: "silent" },
  hvStateRefused: { zh: "被拒绝", en: "refused" },
  hvStateFull: { zh: "已授权", en: "authorized" },
  hvStateWrite: { zh: "仅写入", en: "write only" },
  hvStateRestricted: { zh: "受限", en: "restricted" },
  hvStateNotAsked: { zh: "尚未询问", en: "not asked yet" },
  hvStateNoBridge: { zh: "未装配", en: "not attached" },
  hvStatCaps: { zh: "能力项", en: "Capabilities" },
  hvStatRefused: { zh: "被拒绝的目标", en: "Refused targets" },
  hvStatRefusedNote: { zh: "未发起任何连接", en: "no connection attempted" },
  hvStatServers: { zh: "MCP 服务器", en: "MCP servers" },
  hvStatServersNote: { zh: "已登记 / 已连接", en: "registered / connected" },
  hvStatEntities: { zh: "可见实体", en: "Visible entities" },
  hvStatEntitiesNote: { zh: "来自白名单", en: "from the allow-list" },
  hvBadgePending: { zh: "等你确认", en: "Awaiting you" },
  hvBadgeOn: { zh: "已启用", en: "Bridges on" },
  hvBadgeOff: { zh: "全部关闭", en: "All off" },
  hvPropTitle: { zh: "待确认的桥接动作", en: "Bridge actions awaiting you" },
  hvPropNone: { zh: "没有等待确认的桥接动作", en: "No bridge action awaits a decision" },
  hvSwitchTitle: { zh: "桥接开关（默认全部关闭）", en: "Bridge switches (all off by default)" },
  hvSwitchNote: { zh: "开关需要背后有可用目标才会真正生效：没有已登记的 MCP 服务器、没有 Home Assistant 或 Broker 地址、没有 CalDAV 服务器时，节点会把它读作关闭。", en: "A switch only takes effect once it has something behind it: with no registered MCP server, no Home Assistant or broker address, and no CalDAV server, the node reads it as off." },
  hvMcpSwitch: { zh: "启用本机 MCP 客户端（stdio 或回环 HTTP）", en: "Enable the local MCP client (stdio or loopback HTTP)" },
  hvHomeSwitch: { zh: "启用 Home Assistant 与 MQTT（仅内网）", en: "Enable Home Assistant and MQTT (private network only)" },
  hvCalDavSwitch: { zh: "启用 CalDAV 空闲时段（仅时段，不读事件内容）", en: "Enable CalDAV free/busy (windows only, never event content)" },
  hvAutoScan: { zh: "打开控制台时自动探测本机能力", en: "Probe local capabilities when the console opens" },
  hvReadonly: { zh: "家居只读：仅镜像状态，不控制设备", en: "Smart home read-only: mirror state, never actuate" },
  hvTelemetry: { zh: "接收 MQTT 状态推送（需填写订阅主题）", en: "Accept MQTT telemetry (needs topic filters)" },
  hvStatusTitle: { zh: "桥接状态", en: "Bridge status" },
  hvStatusIdle: { zh: "尚未查询", en: "not asked yet" },
  hvChecking: { zh: "查询中", en: "asking" },
  hvRefresh: { zh: "重新查询", en: "Ask again" },
  hvGateNote: { zh: "三条状态来自与手机相同的工具入口；只读动作直接执行，变更类动作一律进入待确认提案队列并写入本地审计日志。", en: "All three lines come from the same tool entry points a paired phone uses: read-only calls run, anything mutating becomes a proposal and is written to the local audit log." },
  hvBridgeMCP: { zh: "MCP 客户端", en: "MCP client" },
  hvBridgeHome: { zh: "Home Assistant · MQTT", en: "Home Assistant · MQTT" },
  hvBridgeCalDav: { zh: "CalDAV 空闲时段", en: "CalDAV free/busy" },
  hvHaOk: { zh: "Home Assistant 已配置", en: "Home Assistant configured" },
  hvHaAbsent: { zh: "Home Assistant 未配置", en: "Home Assistant absent" },
  hvMqttOk: { zh: "Broker 已连接", en: "broker connected" },
  hvMqttAbsent: { zh: "Broker 未连接", en: "broker not connected" },
  hvRejectedEntries: { zh: "被拒绝的登记表条目", en: "refused registry entries" },
  hvHaUrl: { zh: "Home Assistant 地址", en: "Home Assistant URL" },
  hvHaNote: { zh: "仅接受回环、10/8、172.16/12、192.168/16 或 .local；公网地址与外部域名在连接前被拒绝。", en: "Loopback, 10/8, 172.16/12, 192.168/16 and .local only; a public address or external domain is refused before a socket exists." },
  hvHaToken: { zh: "长期访问令牌（存入钥匙串）", en: "Long-lived access token (Keychain)" },
  hvMqttHost: { zh: "MQTT 主机", en: "MQTT host" },
  hvMqttHostPlaceholder: { zh: "例如 192.168.1.20", en: "for example 192.168.1.20" },
  hvMqttNote: { zh: "同样是内网边界；MQTT v3.1.1 由本节点直接连接，不经过任何第三方。", en: "The same private-network boundary; the node speaks MQTT v3.1.1 itself, with no third party in between." },
  hvMqttPassword: { zh: "MQTT 口令（存入钥匙串）", en: "MQTT password (Keychain)" },
  hvSecretSave: { zh: "存入钥匙串", en: "Store in Keychain" },
  hvSecretStored: { zh: "凭据已加密存入钥匙串", en: "The credential is stored encrypted" },
  hvMqttPort: { zh: "MQTT 端口", en: "MQTT port" },
  hvSecretFailed: { zh: "凭据未能存入", en: "The credential was not stored" },
  hvSecretEmpty: { zh: "请先填写凭据", en: "Write the credential first" },
  hvServerRequired: { zh: "请先填写 CalDAV 服务器标识", en: "Name the CalDAV server first" },
  hvCalDavId: { zh: "CalDAV 服务器标识", en: "CalDAV server id" },
  hvCalDavIdNote: { zh: "必须与设置文档中已登记的标识一致。", en: "Must match a server already listed in the settings document." },
  hvCalDavPassword: { zh: "CalDAV 口令或应用专用密码", en: "CalDAV password or app token" },
  hvCalDavPasswordNote: { zh: "同样是只存引用；节点不会把口令写入设置、日志或本页任何回包。", en: "Reference only, again: the node never puts the value in the settings file, a log line, or any reply this page reads." },
  hvEntitiesTitle: { zh: "设备实体白名单", en: "Entity allow-list" },
  hvEntityAdd: { zh: "添加实体", en: "Add entity" },
  hvEntityNote: { zh: "不在此列表中的实体对本节点不存在。门锁、撤防、警号、摄像机与扫地机即使已列入，也必须经过二次确认才能控制。", en: "An entity that is not listed here does not exist for this node. Locks, alarms, sirens, cameras and vacuums need the second confirmation even when they are listed." },
  hvEntityEmpty: { zh: "白名单为空：桥接将读作关闭", en: "The allow-list is empty, so the bridge reads as off" },
  hvEntityLimit: { zh: "白名单已达上限", en: "The allow-list is at its ceiling" },
  hvTargetsTitle: { zh: "局域网探测目标（可选）", en: "LAN probe targets (optional)" },
  hvTargetAdd: { zh: "添加目标", en: "Add target" },
  hvTargetNote: { zh: "格式为 主机:端口。仅一次 TCP 连接尝试，350 毫秒超时；公网地址会被拒绝并计入上面的「被拒绝的目标」。", en: "Host and port. One TCP attempt with a 350 ms timeout; a public address is refused and counted under refused targets above." },
  hvTargetEmpty: { zh: "未列出目标：仅探测本机", en: "No target listed, so only this Mac is probed" },
  hvTargetLimit: { zh: "探测目标已达上限", en: "The probe list is at its ceiling" },
  upTitle: { zh: "签名更新", en: "Signed updates" },
  upDesc: { zh: "只向机主固定的一项官方清单发起 HTTPS 请求；验签失败或版本不高于当前版本时静默忽略。", en: "One owner-pinned HTTPS manifest is the only fetch; a bad signature or a version that is not newer is ignored without a card." },
  upCheck: { zh: "检查更新", en: "Check for updates" },
  upChecking: { zh: "检查中", en: "checking" },
  upCheckFailed: { zh: "检查失败", en: "The check failed" },
  upFound: { zh: "发现新版本", en: "A new version is available" },
  upUpToDate: { zh: "已是最新版本", en: "Already current" },
  upIgnored: { zh: "已静默忽略", en: "ignored quietly" },
  upFailed: { zh: "更新操作失败", en: "The update action failed" },
  upDone: { zh: "已完成", en: "done" },
  upBadgeReady: { zh: "等你确认", en: "Awaiting you" },
  upBadgeOn: { zh: "已启用", en: "Updates on" },
  upBadgeIncomplete: { zh: "配置不完整", en: "Incomplete" },
  upBadgeOff: { zh: "未启用", en: "Updates off" },
  upCurrent: { zh: "当前版本", en: "Current version" },
  upKey: { zh: "清单公钥指纹", en: "Manifest key" },
  upLastCheck: { zh: "上次检查", en: "Last check" },
  upInstalled: { zh: "已安装", en: "installed" },
  upPendingTitle: { zh: "新版本可安装", en: "ready to install" },
  upNoPending: { zh: "没有待处理的版本", en: "No release awaits a decision" },
  upBuild: { zh: "构建", en: "build" },
  upReleased: { zh: "发布日期", en: "released" },
  upPackage: { zh: "安装包", en: "package" },
  upSummary: { zh: "更新说明", en: "What is new" },
  upApprove: { zh: "立即更新", en: "Update now" },
  upSnooze: { zh: "稍后提醒", en: "Remind me later" },
  upConfirmAgain: { zh: "再点一次确认", en: "Click again to confirm" },
  upRefused: { zh: "已拒绝", en: "refused" },
  upConfigTitle: { zh: "更新来源（仅机主配置）", en: "Update feed (owner configured)" },
  upSwitchNote: { zh: "清单位置与公钥都由你填写；节点不会从清单自身的主机获取公钥，也不会跟随重定向。", en: "You supply both the manifest and the key; the node never fetches a key from the manifest host and never follows a redirect." },
  upEnabled: { zh: "启用签名更新检查", en: "Enable signed update checks" },
  upManifestURL: { zh: "清单地址", en: "Manifest URL" },
  upManifestNote: { zh: "必须是 https、端口 443，且主机名与你填写的一致；重定向一律拒绝。", en: "Must be https on port 443 with exactly the host you typed; every redirect is refused." },
  upPublicKey: { zh: "Ed25519 公钥（base64url）", en: "Ed25519 public key (base64url)" },
  upKeyNote: { zh: "32 字节公钥；指纹显示在上面的统计里，验签只用这个值。", en: "A 32-byte key; its fingerprint appears in the stats above and verification uses only this value." },
  upPackageHosts: { zh: "允许的安装包主机（逗号分隔）", en: "Allowed package hosts (comma separated)" },
  upPackageNote: { zh: "清单主机始终被允许；这里只添加签名清单可能指向的额外主机，例如 CDN。", en: "The manifest host is always allowed; list only extra hosts a signed manifest may point at, such as a CDN." },
  upInterval: { zh: "检查间隔（分钟）", en: "Check interval (minutes)" },
  upSnoozeHours: { zh: "稍后提醒时长（小时）", en: "Snooze length (hours)" },
  upGateNote: { zh: "检测是自动的，安装不是：在你点击「立即更新」之前，节点不会下载任何安装包；下载后先核对字节数与 SHA-256，再交给 macOS 打开。", en: "Detection is automatic, installation is not: nothing is downloaded before you press Update now, and a downloaded package is checked for byte size and SHA-256 before macOS opens it." },
  dcFeedTitle: { zh: "最新发现", en: "Latest items" },
  dcEmpty: { zh: "还没有条目，点「立即刷新」", en: "No items yet; press refresh" },
  dcRefresh: { zh: "立即刷新", en: "Refresh now" },
  dcRefreshing: { zh: "刷新中", en: "refreshing" },
  dcRefreshFailed: { zh: "刷新失败", en: "The refresh failed" },
  dcRefreshNote: { zh: "卡片只带可读摘要；带签名的完整载荷是 feed.json，随同一条加密会话送达，并写入本地审计日志。", en: "The card carries a readable index; the signed payload is feed.json, delivered in the same encrypted session and written to the local audit log." },
  dcConfigTitle: { zh: "聚合配置", en: "Aggregator settings" },
  dcSwitchNote: { zh: "默认关闭；即使打开，没有本地文件夹、RSS/JSON 源或 MCP 源时仍读作关闭。", en: "Off by default; even switched on it reads as off until a folder, feed or MCP source exists." },
  dcEnabled: { zh: "启用发现聚合", en: "Enable the Discover aggregator" },
  dcBadgeOn: { zh: "已启用", en: "Aggregator on" },
  dcBadgeOff: { zh: "未启用", en: "Aggregator off" },
  dcInterval: { zh: "刷新间隔（分钟）", en: "Refresh interval (minutes)" },
  dcMaxItems: { zh: "每次最多条目", en: "Maximum items per run" },
  dcFoldersTitle: { zh: "本地文件夹（只读文本）", en: "Local folders (text only)" },
  dcFolderAdd: { zh: "添加文件夹", en: "Add folder" },
  dcFolderNote: { zh: "只读取你主目录内的纯文本类文件；符号链接、超限文件与层级过深的位置会被跳过。", en: "Only plain-text files under your home folder are read; symlinks, oversize files and folders nested too deep are skipped." },
  dcFolderEmpty: { zh: "未添加文件夹", en: "No folder added" },
  dcFolderLimit: { zh: "文件夹已达上限", en: "The folder list is at its ceiling" },
  dcFeedsTitle: { zh: "RSS / JSON 源（仅内网）", en: "RSS / JSON feeds (private network only)" },
  dcFeedAdd: { zh: "添加源", en: "Add feed" },
  dcFeedOn: { zh: "启用", en: "on" },
  dcFeedNote: { zh: "公网地址在发起连接前由 EdgeBoundary 拒绝；被拒绝的源会显示在下方状态里。", en: "A public address is refused by EdgeBoundary before a socket exists and appears in the source status below." },
  dcFeedEmpty: { zh: "未添加源", en: "No feed added" },
  dcFeedLimit: { zh: "源已达上限", en: "The feed list is at its ceiling" },
  dcMcpTitle: { zh: "MCP 只读源", en: "Read-only MCP sources" },
  dcMcpAdd: { zh: "添加 MCP 源", en: "Add MCP source" },
  dcMcpNote: { zh: "只允许只读工具；变更类工具永远不会因为聚合而被运行。", en: "Read-only tools only; a mutating tool is never run by the aggregator." },
  dcMcpEmpty: { zh: "未添加 MCP 源", en: "No MCP source added" },
  dcMcpLimit: { zh: "MCP 源已达上限", en: "The MCP list is at its ceiling" },
  dcSourcesTitle: { zh: "源状态", en: "Source status" },
  dcSourcesIdle: { zh: "尚未运行", en: "not run yet" },
  dcSourcesNote: { zh: "每次刷新都会写入本地审计日志；推送仍走已绑定的端到端会话。", en: "Every run is written to the local audit log; delivery still uses the bound end-to-end session." },
  dcStatItems: { zh: "条目", en: "Items" },
  dcStatSources: { zh: "源", en: "Sources" },
  dcStatLastRun: { zh: "上次运行", en: "Last run" },
  dcStatDelivered: { zh: "上次推送", en: "Last delivered" },
  dcKindFolder: { zh: "文件夹", en: "folder" },
  dcKindRSS: { zh: "RSS / Atom", en: "RSS / Atom" },
  dcKindJSON: { zh: "JSON 源", en: "JSON feed" },
  dcKindMCP: { zh: "MCP", en: "MCP" },
  dcStateOk: { zh: "正常", en: "ok" },
  dcStateRefused: { zh: "已拒绝", en: "refused" },
  geTitle: { zh: "全球情报地图（God's Eye View）", en: "Global intelligence map (God's Eye View)" },
  geDesc: { zh: "独立第三方程序，由你本机安装并运行；本节点只校验固定版本、以 127.0.0.1 启动它，并把已验证的 MCP 入口登记为只读优先的工具。", en: "A separate third-party program that you install and run on this Mac; this node only verifies a pinned version, launches it on 127.0.0.1, and registers the verified MCP entry as a read-first tool." },
  geStart: { zh: "启动", en: "Start" },
  geStop: { zh: "停止", en: "Stop" },
  geHealth: { zh: "检查", en: "Check" },
  geBadgeRunning: { zh: "运行中", en: "Running" },
  geBadgeOn: { zh: "已启用", en: "On" },
  geBadgeOff: { zh: "未启用", en: "Off" },
  geStatNode: { zh: "Node.js", en: "Node.js" },
  geStatInstall: { zh: "安装校验", en: "Install" },
  geStatPort: { zh: "回环端口", en: "Loopback port" },
  geStatHealth: { zh: "健康检查", en: "Health" },
  geRunning: { zh: "运行中", en: "running" },
  geStopped: { zh: "已停止", en: "stopped" },
  geAbsent: { zh: "未检测到", en: "absent" },
  geUnverified: { zh: "未校验", en: "unverified" },
  geNoPath: { zh: "未绑定", en: "unbound" },
  geStatePath: { zh: "安装目录", en: "Install directory" },
  geStateMode: { zh: "模式", en: "Mode" },
  geStateProcess: { zh: "本地进程", en: "Local process" },
  geStateVerified: { zh: "上次校验", en: "Last verified" },
  geStateError: { zh: "最近错误", en: "Last error" },
  geModeExisting: { zh: "仅绑定现有安装", en: "Bind an existing install" },
  geModePinned: { zh: "拉取固定版本", en: "Clone a pinned version" },
  geMode: { zh: "安装方式", en: "Install mode" },
  geModeNote: { zh: "固定版本模式在一次点击后克隆指定 commit，需要显式打开网络拉取。", en: "The pinned mode clones one commit after a click and requires the network pull switch." },
  geMcpTitle: { zh: "MCP 工具", en: "MCP tools" },
  geMcpRegister: { zh: "重新注册", en: "Re-register" },
  geMcpSync: { zh: "同步工具", en: "Sync tools" },
  geMcpUnregister: { zh: "移除注册", en: "Unregister" },
  geMcpRegistered: { zh: "已注册", en: "registered" },
  geMcpOff: { zh: "未注册", en: "not registered" },
  geToolsIdle: { zh: "启动并同步后，这里会列出已登记的工具", en: "Tools appear here after a start and a sync" },
  geToolRead: { zh: "只读", en: "read-only" },
  geToolWrite: { zh: "写操作 · 需批准", en: "write · approval" },
  geConfigTitle: { zh: "程序与端口（仅机主配置）", en: "Program and port (owner configured)" },
  geSwitch: { zh: "启用全球情报地图", en: "Enable God's Eye View" },
  geSwitchNote: { zh: "默认关闭。先保存开关与路径，再点「启动」；本节点不会在开机时自行运行它。", en: "Off by default. Save the switch and paths first, then press Start; this node never runs it at boot." },
  gePath: { zh: "安装目录", en: "Install directory" },
  gePathPlaceholder: { zh: "~/Tools/gods-eye-view", en: "~/Tools/gods-eye-view" },
  gePathNote: { zh: "绝对路径或以 ~ 开头；系统目录、钥匙串目录与本节点数据目录会被拒绝。", en: "An absolute or ~ path; system, Keychain and node-data directories are refused." },
  geVersion: { zh: "固定版本", en: "Pinned version" },
  geVersionNote: { zh: "package.json 必须报告这个版本，否则拒绝启动。", en: "package.json must report exactly this version or the start is refused." },
  gePort: { zh: "回环端口", en: "Loopback port" },
  gePortNote: { zh: "只绑定 127.0.0.1；端口已被占用时拒绝启动。", en: "Bound to 127.0.0.1 only; an occupied port is refused." },
  geNodePath: { zh: "Node.js 可执行文件", en: "Node.js executable" },
  geNodePlaceholder: { zh: "留空则自动检测", en: "empty means auto-detect" },
  geNodeNote: { zh: "需要 Node.js 20 或更新；留空时用 PATH 中的 node。", en: "Requires Node.js 20 or newer; empty uses node from PATH." },
  gePull: { zh: "允许一次性拉取固定 commit", en: "Allow a one-time pinned clone" },
  gePullNote: { zh: "默认关闭；只在你点击「安装」时联网，并用 40 位 commit 校验 HEAD。", en: "Off by default; only the Install click dials, and HEAD must equal the 40-hex commit." },
  geRepo: { zh: "源码仓库（https）", en: "Source repository (https)" },
  geRepoNote: { zh: "不允许凭据、查询参数或片段。", en: "No credentials, query or fragment." },
  geRef: { zh: "固定 tag 或分支", en: "Pinned tag or branch" },
  geRefNote: { zh: "与 commit 一起使用；标签移动不会改变实际运行的内容。", en: "Used with the commit; a moved tag cannot change what runs." },
  geCommit: { zh: "固定 commit（40 位）", en: "Pinned commit (40 hex)" },
  geCommitNote: { zh: "克隆后 HEAD 必须与之完全一致。", en: "The clone's HEAD must equal it exactly." },
  geVerify: { zh: "校验安装", en: "Verify install" },
  geInstall: { zh: "安装 / 校验", en: "Install / verify" },
  geInstallNote: { zh: "现有模式只校验不拉取；固定版本模式会先克隆到临时目录，校验通过后才替换目标。", en: "Existing mode only verifies; pinned mode clones into a staging directory and replaces the target only after it verifies." },
  geCredTitle: { zh: "可选数据源（macOS 钥匙串）", en: "Optional feeds (macOS Keychain)" },
  geCredNote: { zh: "值只写入钥匙串，设置文件只记引用；启动时作为环境变量交给本机程序，绝不出现在页面、审计或快照中。", en: "Values go only to the Keychain; settings hold references, which become launch-time environment variables and never appear in the page, the audit or a snapshot." },
  geCredStore: { zh: "存入钥匙串", en: "Store in Keychain" },
  geCredMissing: { zh: "未存入", en: "not stored" },
  geSourceOn: { zh: "启动时交给本机程序", en: "hand to the local program at launch" },
  geCredEmpty: { zh: "凭据为空", en: "The credential is empty" },
  geCredStored: { zh: "已存入钥匙串", en: "Stored in the Keychain" },
  geCredFailed: { zh: "凭据存入失败", en: "The credential was not stored" },
  geActionFailed: { zh: "操作失败", en: "The action failed" },
  geActionDone: { zh: "已受理", en: "Accepted" },
  geSaveFirst: { zh: "请先保存配置，再启动", en: "Save the settings before starting" },
  dcStateFailed: { zh: "失败", en: "failed" },
  dcStateOff: { zh: "已停用", en: "off" },
  dcLabel: { zh: "名称", en: "label" },
  dcUrl: { zh: "地址", en: "URL" },
  dcKindField: { zh: "类型", en: "kind" },
  dcServer: { zh: "服务器标识", en: "server id" },
  dcTool: { zh: "工具名", en: "tool" },
  dcArgs: { zh: "参数 JSON", en: "arguments JSON" },
  hvRemove: { zh: "移除", en: "remove" },
  /* ---- personal assistant ---- */
  asTitle: { zh: "私人助手", en: "Private assistant" },
  asDesc: { zh: "统一的连接器权限与本地定时任务；任何写操作都必须由机主在手机卡片或本地控制台批准，执行层校验签名回执。", en: "Unified connector permissions and local schedules. Every write needs the owner's approval on a phone card or in this console, and the executor verifies the signed receipt." },
  asBadgeOn: { zh: "已开启", en: "on" },
  asBadgeOff: { zh: "已关闭", en: "off" },
  asBadgePending: { zh: "待审批", en: "pending" },
  asStatPending: { zh: "待审批", en: "Pending" },
  asStatPendingNote: { zh: "批准前不会执行", en: "nothing runs before approval" },
  asStatDrafts: { zh: "邮件草稿", en: "Drafts" },
  asStatDraftsNote: { zh: "正文只留在本机", en: "the body stays on this Mac" },
  asStatConnectors: { zh: "已接入", en: "Connectors on" },
  asStatConnectorsNote: { zh: "默认只读或提案", en: "read or propose only" },
  asStatMail: { zh: "邮箱", en: "Mail" },
  asMailReady: { zh: "凭据齐备", en: "credentials stored" },
  asMailMissing: { zh: "凭据未齐", en: "credentials missing" },
  asSwitchesTitle: { zh: "定时任务", en: "Local schedules" },
  asSwitchNote: { zh: "默认关闭；保存后由机主开启，重启仍保留。", en: "Off by default; save, then enable. The choice survives a restart." },
  asMaster: { zh: "私人助手总开关", en: "Assistant master switch" },
  asBriefingSwitch: { zh: "每日私人简报", en: "Daily private briefing" },
  asBriefPreset: { zh: "快捷时段", en: "Preset time" },
  asPatrolSwitch: { zh: "家庭设备巡检", en: "Home device patrol" },
  asMailSwitch: { zh: "邮件只读整理", en: "Read-only mail triage" },
  asBriefHour: { zh: "简报小时", en: "Briefing hour" },
  asBriefHourNote: { zh: "本机时间 0–23", en: "local time, 0–23" },
  asBriefMinute: { zh: "简报分钟", en: "Briefing minute" },
  asBriefMinuteNote: { zh: "0–59", en: "0–59" },
  asPatrolInterval: { zh: "巡检间隔（分钟）", en: "Patrol interval (minutes)" },
  asPatrolIntervalNote: { zh: "5–1440 分钟", en: "5–1440 minutes" },
  asPatrolOffline: { zh: "离线阈值（分钟）", en: "Offline threshold (minutes)" },
  asPatrolOfflineNote: { zh: "超过该时长才生成提案", en: "a proposal is made only after this long" },
  asImapHost: { zh: "IMAP 主机", en: "IMAP host" },
  asImapHostNote: { zh: "仅隐式 TLS，端口 993；不做服务发现", en: "implicit TLS only, port 993; no discovery" },
  asImapPort: { zh: "IMAP 端口", en: "IMAP port" },
  asSmtpHost: { zh: "SMTP 主机", en: "SMTP host" },
  asSmtpHostNote: { zh: "仅隐式 TLS，端口 465；不自动探测", en: "implicit TLS only, port 465; no probing" },
  asSmtpPort: { zh: "SMTP 端口", en: "SMTP port" },
  asPortNote: { zh: "只有 993 与 465 可用", en: "only 993 and 465 are usable" },
  asMailUser: { zh: "邮箱账号", en: "Mail account" },
  asMailUserNote: { zh: "只用于登录，不写日志", en: "used to sign in only, never logged" },
  asMailFrom: { zh: "发件地址", en: "From address" },
  asMailFromNote: { zh: "回复草稿的 From", en: "the From of reply drafts" },
  asLookback: { zh: "回看天数", en: "Lookback days" },
  asLookbackNote: { zh: "1–14 天", en: "1–14 days" },
  asMaxMessages: { zh: "每次封数", en: "Messages per run" },
  asMaxMessagesNote: { zh: "1–30 封", en: "1–30 messages" },
  asBriefingNow: { zh: "立即生成简报", en: "Briefing now" },
  asPatrolNow: { zh: "立即巡检", en: "Patrol now" },
  asMailNow: { zh: "立即整理邮件", en: "Triage mail now" },
  asSaveFirst: { zh: "请先保存并开启私人助手", en: "Save and enable the assistant first" },
  asRunDone: { zh: "已完成", en: "Done" },
  asRunFailed: { zh: "执行失败", en: "The run failed" },
  asConnectorsTitle: { zh: "连接器权限", en: "Connector permissions" },
  asConnectorsIdle: { zh: "尚未装配", en: "Not assembled yet" },
  asConnectorsNote: { zh: "read 只读、propose 出草稿；write 必须先有签名回执。", en: "read collects, propose drafts; a write needs a signed receipt first." },
  asPermRead: { zh: "只读", en: "read" },
  asPermPropose: { zh: "提案", en: "propose" },
  asPermWrite: { zh: "写入", en: "write" },
  asPermAdmin: { zh: "管理", en: "admin" },
  asKindCalendar: { zh: "日历", en: "calendar" },
  asKindCalDav: { zh: "CalDAV 日程", en: "CalDAV" },
  asKindSmartHome: { zh: "智能家居", en: "smart home" },
  asKindMcp: { zh: "MCP 工具", en: "MCP" },
  asKindGodsEye: { zh: "全球情报地图", en: "God's Eye View" },
  asKindMail: { zh: "邮件", en: "mail" },
  asKindOther: { zh: "其他连接器", en: "other" },
  asMailCredsTitle: { zh: "邮箱凭据（钥匙串引用）", en: "Mail credentials (Keychain references)" },
  asCredImap: { zh: "IMAP 密码", en: "IMAP password" },
  asCredSmtp: { zh: "SMTP 密码", en: "SMTP password" },
  asCredPlaceholder: { zh: "应用专用密码", en: "app-specific password" },
  asCredStore: { zh: "存入钥匙串", en: "Store in Keychain" },
  asCredStored: { zh: "已存入", en: "stored" },
  asCredMissing: { zh: "未存入", en: "missing" },
  asCredEmpty: { zh: "请输入密码", en: "Enter the password" },
  asCredFailed: { zh: "凭据存入失败", en: "The credential was not stored" },
  asCredNote: { zh: "值只进 macOS 钥匙串，快照与审计只有引用；先保存并开启私人助手再存。", en: "The value goes only to the macOS Keychain; snapshots and the audit log carry the reference. Save and enable the assistant first." },
  asPendingTitle: { zh: "待审批提案", en: "Pending approvals" },
  asPendingIdle: { zh: "没有待审批的提案", en: "Nothing waiting" },
  asTtl: { zh: "剩余", en: "left" },
  asCancelAll: { zh: "撤销全部待审批", en: "Cancel all pending" },
  asPendingNote: { zh: "卡片只带目标与摘要，回执在手机卡片或控制台内生成。", en: "Cards carry the target and digest; the receipt is minted on the phone card or inside this node." },
  asAuditTitle: { zh: "本地审计（SQLite）", en: "Local audit (SQLite)" },
  asAuditIdle: { zh: "还没有记录", en: "No entries yet" },
  asDecisionDone: { zh: "已执行", en: "Applied" },
  asDecisionFailed: { zh: "未执行", en: "Not applied" },
  asRepairsTitle: { zh: "关键设备与修复动作", en: "Critical devices and repair actions" },
  asRepairOn: { zh: "启用", en: "on" },
  asRepairsEmpty: { zh: "尚未登记关键设备", en: "No critical device registered" },
  asRepairsFull: { zh: "已达上限", en: "The limit is reached" },
  asRepairAdd: { zh: "添加规则", en: "Add rule" },
  asRepairsNote: { zh: "巡检只读；修复动作仅在批准后执行一次。", en: "The patrol is read-only; a repair runs once, only after approval." },
  /* ---- Inkling 2 Mini (local multimodal) ---- */
  asInklingTitle: { zh: "Inkling 2 Mini 本地模型", en: "Inkling 2 Mini (local)" },
  asInklingDesc: { zh: "本机多模态与结构化 JSON 推理，只走 127.0.0.1；权重不随安装包分发，图片与票据不出本机。", en: "On-device multimodal and structured JSON inference over 127.0.0.1 only. Weights are never bundled with the installer, and images stay on this Mac." },
  asInklingOff: { zh: "已关闭", en: "off" },
  asInklingUnknown: { zh: "尚未探测", en: "not probed" },
  asInklingReady: { zh: "已就绪", en: "ready" },
  asInklingModelMissing: { zh: "未拉取模型", en: "model not pulled" },
  asInklingRuntimeMissing: { zh: "未检测到运行时", en: "no local runtime" },
  asInklingRefused: { zh: "端点被拒绝", en: "endpoint refused" },
  asInklingProbe: { zh: "重新探测本机运行时", en: "Probe local runtimes" },
  asInklingEnable: { zh: "启用本地 Inkling 2 Mini", en: "Enable local Inkling 2 Mini" },
  asInklingMultimodal: { zh: "多模态票据识别", en: "Multimodal ticket reading" },
  asInklingJSON: { zh: "结构化 JSON 推理", en: "Structured JSON inference" },
  asInklingOllama: { zh: "Ollama 地址", en: "Ollama endpoint" },
  asInklingMlx: { zh: "MLX 地址", en: "MLX endpoint" },
  asInklingEndpointNote: { zh: "只接受 127.0.0.1、localhost 或 [::1]；其他地址零请求拒绝", en: "127.0.0.1, localhost or [::1] only; anything else is refused with zero requests" },
  asInklingModel: { zh: "模型引用", en: "Model reference" },
  asInklingModelNote: { zh: "Ollama 里的模型名，如 inkling-2-mini", en: "the model name inside Ollama, e.g. inkling-2-mini" },
  asInklingTickets: { zh: "票据路径（逗号分隔）", en: "Ticket paths (comma separated)" },
  asInklingTicketsNote: { zh: "最多 4 个，且必须位于已授权工作区目录内", en: "up to 4, each inside an authorized workspace directory" },
  asInklingRuntime: { zh: "运行时", en: "runtime" },
  asInklingStats: { zh: "JSON / 多模态 / 降级", en: "JSON / media / degraded" },
  asInklingLastUsed: { zh: "最近使用", en: "last used" },
  asInklingNever: { zh: "尚未", en: "never" },
  asInklingPull: { zh: "本地拉取：", en: "Pull locally: " },
  asInklingNote: { zh: "模型只负责只读分析与提案；发信、写日程或控制家居仍须人工审批回执。", en: "The model only reads and proposes; sending, calendar writes or home control still need a human-approved receipt." },
  /* ---- Operations: doctor, sealed recall, voice memos, watchdog ---- */
  opTitle: { zh: "运维与本地记忆", en: "Operations and local memory" },
  opDesc: { zh: "体检、情景检索、语音备忘录与系统看门狗。全部只走 127.0.0.1 与已配置账号；写操作仍须人工审批回执。", en: "Doctor, episodic recall, voice memos and the system watchdog. Everything stays on 127.0.0.1 and already-configured accounts; writes still need a human-approved receipt." },
  opDoctorRun: { zh: "运行全链路体检", en: "Run full-stack doctor" },
  opDoctorNever: { zh: "尚未体检", en: "not run yet" },
  opDoctorIdle: { zh: "点击上方按钮开始；输出已脱敏，不读取邮件正文。", en: "Use the button above; output is redacted and no message body is read." },
  opDoctorOk: { zh: "正常", en: "ok" },
  opDoctorWarning: { zh: "注意", en: "warning" },
  opDoctorFailed: { zh: "失败", en: "failed" },
  opDoctorSkipped: { zh: "未启用", en: "skipped" },
  opHistoryTitle: { zh: "本地情景记忆（加密 FTS5）", en: "Local episodic memory (sealed FTS5)" },
  opHistoryAsk: { zh: "问一句过去的事，例如：上次账单多少？", en: "Ask about the past, e.g. what was the last bill?" },
  opHistoryRun: { zh: "检索并回答", en: "Ask history" },
  opHistoryIndex: { zh: "索引工作区文档", en: "Index workspace" },
  opHistoryNote: { zh: "标题、正文与来源以 AES-GCM 密封；全文索引只看到 HMAC 词元。零字节离开本机。", en: "Titles, bodies and sources are AES-GCM sealed; the full-text index only sees HMAC token digests. Zero bytes leave this Mac." },
  opHistoryEmpty: { zh: "还没有索引条目；可先索引工作区文档或运行一次简报。", en: "No indexed entries yet; index a workspace or run a briefing first." },
  opHistoryNoAnswer: { zh: "没有找到相关记录", en: "Nothing relevant was found" },
  opQueryEmpty: { zh: "请输入问题", en: "Enter a question" },
  opIndexDone: { zh: "索引完成", en: "Index finished" },
  opVoiceTitle: { zh: "语音备忘录（本机转录）", en: "Voice memos (on-device)" },
  opVoiceIdle: { zh: "尚无语音备忘录。手机发来音频后，行动项会先进入待审批。", en: "No voice memos yet. Audio from the phone becomes pending approvals first." },
  opVoiceNote: { zh: "Apple 本机识别或 127.0.0.1 whisper.cpp；转录只留在内存，批准后才写入索引。", en: "Apple on-device speech or 127.0.0.1 whisper.cpp; the transcript stays in memory until an approval writes it." },
  opWatchTitle: { zh: "系统看门狗与开机自启", en: "System watchdog and launch at login" },
  opWatchInstall: { zh: "开机自启", en: "Launch at login" },
  opWatchUninstall: { zh: "关闭开机自启", en: "Remove launch at login" },
  opWatchCheck: { zh: "立即检查", en: "Check now" },
  opWatchRefresh: { zh: "刷新状态", en: "Refresh status" },
  opWatchIdle: { zh: "还没有检查记录", en: "No checks recorded yet" },
  opWatchNote: { zh: "LaunchAgent 使用固定回环参数；异常退出按指数退避重启，告警 30 分钟内去重并推送到手机。", en: "The LaunchAgent uses fixed loopback argv; unexpected exits restart with exponential backoff, and alerts are deduped for 30 minutes and pushed to the phone." },
  opWatchInstalled: { zh: "已安装", en: "installed" },
  opWatchAbsent: { zh: "未安装", en: "not installed" },
  rtTitle: { zh: "统一执行运行时", en: "Unified execution runtime" },
  rtDesc: { zh: "手机、本机控制台、Agent 与 PAP 的每一次引擎执行都汇入这里；可信设备、零信任裁决、审批与取消状态均按运行时的真实上报呈现。", en: "Every engine execution funnelled from the phone, this console, agents and PAP lands here; verified devices, zero-trust decisions, approvals and cancel state are shown exactly as the runtime reports them." },
  rtRefresh: { zh: "刷新运行状态", en: "Refresh runtime status" },
  rtStatActive: { zh: "活动任务", en: "Active tasks" },
  rtStatActiveNote: { zh: "尚未到达终态", en: "not terminal yet" },
  rtStatRunning: { zh: "运行中", en: "Running" },
  rtStatRunningNote: { zh: "占用的引擎槽位", en: "engine slots in use" },
  rtStatApproval: { zh: "待审批", en: "Awaiting approval" },
  rtStatApprovalNote: { zh: "审批卡在手机侧完成", en: "approval cards wait on the phone" },
  rtStatDenied: { zh: "零信任拒绝", en: "Zero-trust refusals" },
  rtStatDeniedNote: { zh: "决策点拒绝次数", en: "refusals by the decision point" },
  rtStatSessions: { zh: "可信会话", en: "Verified sessions" },
  rtStatSessionsNote: { zh: "已验证设备会话", en: "verified device sessions" },
  rtStatAudit: { zh: "审计事件", en: "Sentinel events" },
  rtStatAuditNote: { zh: "结构化安全事件计数", en: "structured security event count" },
  rtTasksTitle: { zh: "活动任务", en: "Active tasks" },
  rtTasksEmpty: { zh: "当前没有活动任务", en: "No active task right now" },
  rtRecentTitle: { zh: "最近终态", en: "Recent terminal" },
  rtRecentEmpty: { zh: "还没有终态任务", en: "No terminal task yet" },
  rtNote: { zh: "运行时不对逐任务 CPU 与内存采样，因此这里不显示占用数字；审批在手机侧完成，取消结果按运行时返回的真实相位呈现。", en: "The runtime does not sample per-task CPU or memory, so no usage numbers are shown; approvals happen on the phone, and cancel results show the phase the runtime actually returned." },
  rtStateHelp: { zh: "状态一句话：排队 / 运行中表示任务正在本机推进；待审批表示任务停在手机上，需要你确认后才会继续。", en: "Status in one line: queued / running means the task is moving on this Mac; awaiting approval means it is paused on your phone until you confirm." },
  rtPhaseHelp: { zh: "取消一句话：点取消后会依次显示「已受理 → 停止中 → 已终止」；若提示「底层推理可能仍在运行」，表示进程内模型无法被强制中断，以运行时相位为准。", en: "Cancel in one line: after you press Cancel the row moves through requested → stopping → terminated; if it warns the underlying inference may keep running, the in-process model cannot be force-stopped and the runtime phase is the truth." },
  rtApprovalHelp: { zh: "审批计数一句话：这个数字是当前在手机上等你确认的任务数；不确认或拒绝，任务不会自己继续。", en: "Approval count in one line: the number of tasks currently waiting for your confirmation on the phone; they do not proceed on their own." },
  rtCancel: { zh: "取消", en: "Cancel" },
  rtUnavailable: { zh: "运行时状态读取失败", en: "Runtime status could not be read" },
  rtBadgeOff: { zh: "未装配", en: "not assembled" },
  rtBadgeIdle: { zh: "空闲", en: "idle" },
  rtBadgeBusy: { zh: "运行中", en: "running" },
  rtMayKeepRunning: { zh: "底层推理可能仍在运行", en: "the underlying inference may keep running" },
  rtStateCreated: { zh: "已创建", en: "created" },
  rtStateQueued: { zh: "排队中", en: "queued" },
  rtStateAwaitingIdentity: { zh: "待身份验证", en: "awaiting identity" },
  rtStateAwaitingAuthorization: { zh: "待授权", en: "awaiting authorization" },
  rtStateAwaitingApproval: { zh: "待审批", en: "awaiting approval" },
  rtStateReady: { zh: "就绪", en: "ready" },
  rtStateRunning: { zh: "运行中", en: "running" },
  rtStateCompleted: { zh: "已完成", en: "completed" },
  rtStateFailed: { zh: "失败", en: "failed" },
  rtStateCancelling: { zh: "取消中", en: "cancelling" },
  rtStateCancelled: { zh: "已取消", en: "cancelled" },
  rtStateExpired: { zh: "已过期", en: "expired" },
  rtOriginPhone: { zh: "手机指令", en: "phone command" },
  rtOriginConsole: { zh: "本机控制台", en: "local console" },
  rtOriginSolo: { zh: "Solo 计划", en: "solo pipeline" },
  rtOriginPap: { zh: "PAP 任务", en: "PAP task" },
  rtOriginAgent: { zh: "Agent 管线", en: "agent pipeline" },
  rtPhaseRequested: { zh: "取消请求已受理", en: "cancellation requested" },
  rtPhaseStopping: { zh: "引擎停止中", en: "execution stopping" },
  rtPhaseTerminated: { zh: "已终止", en: "execution terminated" },
  rtPhaseFailed: { zh: "取消失败", en: "cancellation failed" },
  cmpTitle: { zh: "计算执行器 · 隔离工作区", en: "Compute executor · isolated workspaces" },
  cmpDesc: { zh: "每个任务一个隔离工作区：令牌即权、任务即焚；没有 shell 与 Process，读取范围不越出工作区。", en: "One isolated workspace per task: the capability token is the only key, and the workspace burns with the task; no shell or Process, and reads never leave the workspace." },
  cmpLangNote: { zh: "本卡片覆盖六种目录（en、zh、zh-Hant 由 zh 派生、pt-BR、ko、ar），其余 15 语种回退英文。", en: "This card covers six catalogs (en, zh, zh-Hant derived from zh, pt-BR, ko, ar); the other 15 languages fall back to English." },
  cmpBadgeOn: { zh: "已开启", en: "on" },
  cmpBadgeOff: { zh: "已关闭", en: "off" },
  cmpStatActive: { zh: "活跃工作区", en: "Active" },
  cmpStatActiveNote: { zh: "正在执行", en: "running" },
  cmpStatQueued: { zh: "排队", en: "Queued" },
  cmpStatQueuedNote: { zh: "等待并发名额", en: "waiting for a slot" },
  cmpStatWorkers: { zh: "工作器", en: "Workers" },
  cmpStatWorkersNote: { zh: "就绪", en: "ready" },
  cmpStatZero: { zh: "零留存", en: "Zero-retention" },
  cmpStatZeroNote: { zh: "结束后覆盖抹除", en: "overwritten at finish" },
  cmpProbe: { zh: "验证执行器", en: "Verify executor" },
  cmpRefresh: { zh: "刷新状态", en: "Refresh" },
  cmpPurge: { zh: "清除全部残留", en: "Purge leftovers" },
  cmpProbeNote: { zh: "自检在真实工作区完成一次 创建→摘要→抹除 往返，并用回执密钥签名。", en: "The self-check runs one real create, digest and erase round trip and signs the receipt with the vault key." },
  cmpPolicyTitle: { zh: "执行策略", en: "Execution policy" },
  cmpPolicyNote: { zh: "默认关闭；策略即时写入 config/settings.json。上限随档位：并发 2/4、单工作区 512 MiB 或 2 GiB、运行 15 或 60 分钟。", en: "Off by default; the policy is written to config/settings.json immediately. Caps follow the profile: 2 or 4 concurrent, 512 MiB or 2 GiB per workspace, 15 or 60 minutes." },
  cmpSwitch: { zh: "启用计算执行器", en: "Enable the compute executor" },
  cmpProfile: { zh: "资源档位", en: "Resource profile" },
  cmpProfilePersonal: { zh: "个人节点", en: "Personal node" },
  cmpProfileDedicated: { zh: "专用工作节点", en: "Dedicated worker" },
  cmpRetention: { zh: "默认留存模式", en: "Default retention" },
  cmpRetainZero: { zh: "零留存（覆盖抹除）", en: "Zero-retention (overwrite)" },
  cmpRetainSession: { zh: "结束即删", en: "Delete when finished" },
  cmpRetainRetained: { zh: "保留结果", en: "Keep the result" },
  cmpWorkersTitle: { zh: "工作器状态", en: "Worker status" },
  cmpWorkersNote: { zh: "本地模型走 127.0.0.1 Ollama；自动化只接 MCP 只读工具，写工具一律拒绝且不生成提案。", en: "The local model uses 127.0.0.1 Ollama; automation accepts MCP read-only tools only, and write tools are refused without a proposal." },
  cmpWorkerFile: { zh: "文件任务", en: "File task" },
  cmpWorkerModel: { zh: "本地模型", en: "Local model" },
  cmpWorkerAutomation: { zh: "自动化（MCP 只读）", en: "Automation (MCP read-only)" },
  cmpStateReady: { zh: "就绪", en: "ready" },
  cmpStateOff: { zh: "关闭", en: "off" },
  cmpStateLightweight: { zh: "轻量模式", en: "lightweight" },
  cmpStateUnavailable: { zh: "不可用", en: "unavailable" },
  cmpJobsTitle: { zh: "任务与令牌", en: "Jobs and tokens" },
  cmpJobsIdle: { zh: "没有任务记录", en: "No jobs recorded yet" },
  cmpJobsNote: { zh: "令牌只存摘要，到期或撤销即失效；完成、失败、取消都会立即收回访问权。", en: "Only a token digest is stored; expiry or revocation kills it, and completion, failure or cancellation revokes access immediately." },
  cmpStatusQueued: { zh: "排队", en: "queued" },
  cmpStatusRunning: { zh: "执行中", en: "running" },
  cmpStatusCompleted: { zh: "完成", en: "completed" },
  cmpStatusFailed: { zh: "失败", en: "failed" },
  cmpStatusCancelled: { zh: "已取消", en: "cancelled" },
  cmpJobTerminate: { zh: "终止并抹除", en: "Terminate and erase" },
  cmpJobToken: { zh: "剩余令牌", en: "token left" },
  cmpJobFiles: { zh: "文件", en: "files" },
  cmpErasureTitle: { zh: "抹除回执", en: "Erasure receipts" },
  cmpErasureNote: { zh: "回执覆盖清单摘要并以 HMAC-SHA256 签名，落盘 ledger/compute.json 最近 64 条。", en: "Each receipt covers the manifest digest and is signed with HMAC-SHA256; the last 64 are kept in ledger/compute.json." },
  cmpErasureIdle: { zh: "还没有回执", en: "No receipts yet" },
  cmpErasureRemoved: { zh: "已抹除", en: "erased" },
  cmpErasureKept: { zh: "未抹除", en: "kept" },
  cmpProbeOk: { zh: "自检通过", en: "self-check passed" },
  cmpProbeFailed: { zh: "自检失败", en: "self-check failed" },
  cmpProbeNever: { zh: "尚未运行自检", en: "no self-check yet" },
  cmpFailed: { zh: "计算操作失败", en: "the compute action failed" },
  cmpTerminated: { zh: "已终止并清理", en: "terminated and cleaned up" },
  cmpPolicySaved: { zh: "策略已保存", en: "policy saved" },
  /* ---- Agent lease management: scoped bearer leases ---- */
  alTitle: { zh: "Agent 租约管理 · 签发与吊销", en: "Agent leases · issue and revoke" },
  alDesc: { zh: "为 OpenClaw、Linger 等外部 Agent Host 签发限时、限定引擎的租约；服务端只保存 SHA-256 摘要，明文令牌只在签发时显示一次。", en: "Issue short-lived, engine-scoped leases to external Agent Hosts such as OpenClaw and Linger; the node stores only a SHA-256 digest and shows the plaintext token once at issue time." },
  alBadgeOn: { zh: "已签发", en: "issued" },
  alBadgeOff: { zh: "未启用", en: "off" },
  alStatActive: { zh: "有效租约", en: "Active" },
  alStatActiveNote: { zh: "未到期且未吊销", en: "unexpired, not revoked" },
  alStatTotal: { zh: "租约总数", en: "Total" },
  alStatTotalNote: { zh: "含已失效记录", en: "includes dead records" },
  alStatRevoked: { zh: "已吊销", en: "Revoked" },
  alStatRevokedNote: { zh: "即时失效", en: "dead on the spot" },
  alIssueTitle: { zh: "签发新租约", en: "Issue a lease" },
  alLabelField: { zh: "用途标签", en: "Label" },
  alTTLField: { zh: "有效期", en: "TTL" },
  alTTL1h: { zh: "1 小时", en: "1 hour" },
  alTTL24h: { zh: "24 小时", en: "24 hours" },
  alEnginesField: { zh: "可调用引擎（allowed_engines）", en: "Allowed engines (allowed_engines)" },
  alIssue: { zh: "签发租约", en: "Issue lease" },
  alRevokeAll: { zh: "一键全部吊销", en: "Revoke all" },
  alIssueNote: { zh: "租约只在本机控制台或已批准的手机指令中签发；携带租约调用引擎接口时，过期、吊销或引擎越界一律 403。", en: "Leases are issued only from this local console or an approved phone command; expired, revoked or out-of-scope leases on the engine endpoint are refused with 403." },
  alTokenTitle: { zh: "一次性令牌（仅此一次显示）", en: "One-time token (shown once)" },
  alTokenOnce: { zh: "请立即保存；服务端只留下摘要，关闭后无法再次查看。", en: "Copy it now; the server keeps only a digest and this token can never be shown again." },
  alListTitle: { zh: "已有租约", en: "Existing leases" },
  alListNote: { zh: "吊销即时生效：内存状态与 ledger/agent-leases.json 同步删除，下一次调用即被拒绝。", en: "Revocation takes effect immediately: the record dies in memory and in ledger/agent-leases.json, and the next call is refused." },
  alEmpty: { zh: "还没有租约", en: "No leases yet" },
  alStateActive: { zh: "有效", en: "active" },
  alStateExpired: { zh: "已过期", en: "expired" },
  alStateRevoked: { zh: "已吊销", en: "revoked" },
  alRevoke: { zh: "吊销", en: "Revoke" },
  alExpiresIn: { zh: "剩余", en: "expires in" },
  alUsed: { zh: "已用", en: "used" },
  alLabelRequired: { zh: "请填写用途标签", en: "give the lease a label" },
  alEngineRequired: { zh: "至少选择一个可调用引擎", en: "pick at least one allowed engine" },
  alFailed: { zh: "租约操作失败", en: "the lease action failed" },
  /* ---- P4-01 agent workspace: registry, grants, approvals, tasks, templates ---- */
  wsTitle: { zh: "Agent 工作台 · 注册、授权、审批与任务", en: "Agent workspace · registry, grants, approvals and tasks" },
  wsDesc: { zh: "从注册、授权到执行与回执的一条龙入口：每个动作都走真实的管线与台账，页面不保存任何回执或令牌。", en: "One place from registration and grants through execution and receipts: every action goes through the real pipeline and ledgers, and the page never stores a receipt or a token." },
  wsRefresh: { zh: "刷新工作台", en: "Refresh workspace" },
  wsIdentityNote: { zh: "执行身份：模板执行用这里的 Agent、设备指纹和租约令牌；令牌只在签发时显示一次。", en: "Execution identity: template runs use the agent, device fingerprint and lease token above; the token is shown only once at issue time." },
  wsExecAgentField: { zh: "执行 Agent", en: "Executing agent" },
  wsFingerprintField: { zh: "设备指纹", en: "Device fingerprint" },
  wsLeaseTokenField: { zh: "租约令牌", en: "Lease token" },
  wsAgentTitle: { zh: "注册与生命周期", en: "Registration and lifecycle" },
  wsAgentIdField: { zh: "Agent ID", en: "Agent ID" },
  wsAgentNameField: { zh: "显示名称", en: "Display name" },
  wsRegister: { zh: "注册 Agent", en: "Register agent" },
  wsRegisterNote: { zh: "注册只是台账记录：可执行性来自授权，执行仍由管线逐门校验。", en: "Registration is only a ledger entry: executability comes from a grant, and the pipeline still checks every gate." },
  wsAgentsTitle: { zh: "Agent 列表", en: "Agents" },
  wsAgentsEmpty: { zh: "还没有注册的 Agent", en: "No agents registered yet" },
  wsApprovalsTitle: { zh: "审批收件箱", en: "Approval inbox" },
  wsApprovalsEmpty: { zh: "没有待审批的请求", en: "Nothing is waiting for a decision" },
  wsApprovalsNote: { zh: "批准只登记服务端回执；请求方须以同一 requestId 重新提交，管线才会核销回执并继续执行。", en: "Approving registers a server-side receipt only; the requester must resubmit the same requestId for the pipeline to redeem it and continue." },
  wsGrantIssueTitle: { zh: "签发能力授权", en: "Issue a capability grant" },
  wsGrantAgentField: { zh: "目标 Agent", en: "Target agent" },
  wsGrantFingerprintField: { zh: "绑定设备指纹", en: "Bound device fingerprint" },
  wsGrantLeaseField: { zh: "绑定租约 ID", en: "Bound lease ID" },
  wsGrantRunsField: { zh: "每小时上限", en: "Runs per hour" },
  wsEnginesField: { zh: "允许的引擎", en: "Allowed engines" },
  wsToolsField: { zh: "允许的工具（来自可用模板）", en: "Allowed tools (from available templates)" },
  wsGrantIssue: { zh: "签发授权", en: "Issue grant" },
  wsGrantNote: { zh: "高风险工具会自动要求机主审批；授权版本随签发/吊销递增，旧回执立即失效。", en: "Risky tools force an owner approval; the grant version bumps on every issue or revoke, so stale receipts die at once." },
  wsGrantsTitle: { zh: "授权列表", en: "Grants" },
  wsGrantsEmpty: { zh: "还没有签发过授权", en: "No grants issued yet" },
  wsGrantsNote: { zh: "吊销即时生效：下一次能力评估即拒绝。", en: "Revocation is immediate: the next capability evaluation refuses." },
  wsTasksTitle: { zh: "任务中心", en: "Task center" },
  wsTasksEmpty: { zh: "还没有任务记录", en: "No task records yet" },
  wsTasksNote: { zh: "只读投影；本进程启动前遗留的非终态任务会被标记，需要人工决定如何处置。", en: "A read-only projection; non-terminal tasks left by a previous process are flagged for an explicit operator decision." },
  wsTemplatesTitle: { zh: "任务模板", en: "Task templates" },
  wsTemplatesEmpty: { zh: "没有可用模板", en: "No templates available" },
  wsTemplatesNote: { zh: "模板只填表单，不是授权：执行仍经过租约、能力、审批与回执。", en: "A template only fills a form; execution still passes lease, capability, approval and receipt." },
  wsLoaded: { zh: "工作台已刷新", en: "workspace refreshed" },
  wsFailed: { zh: "工作台操作失败", en: "the workspace action failed" },
  wsBadgePending: { zh: "待审批", en: "pending" },
  wsBadgeReady: { zh: "工作台就绪", en: "workspace ready" },
  wsStatAgents: { zh: "Agent", en: "Agents" },
  wsStatAgentsNote: { zh: "台账中的注册记录", en: "registered ledger records" },
  wsStatGrants: { zh: "有效授权", en: "Live grants" },
  wsStatGrantsNote: { zh: "未吊销的授权", en: "grants not revoked" },
  wsStatPending: { zh: "待审批", en: "Pending" },
  wsStatPendingNote: { zh: "等待机主决定", en: "waiting for the owner" },
  wsStatTasks: { zh: "非终态任务", en: "Open tasks" },
  wsStatTasksNote: { zh: "含需人工处置的标记", en: "includes needs-attention flags" },
  wsStatusActive: { zh: "运行中", en: "active" },
  wsStatusSuspended: { zh: "已暂停", en: "suspended" },
  wsStatusRevoked: { zh: "已吊销", en: "revoked" },
  wsSuspend: { zh: "暂停", en: "Suspend" },
  wsActivate: { zh: "恢复", en: "Activate" },
  wsRevoke: { zh: "吊销", en: "Revoke" },
  wsGrantsCount: { zh: "授权", en: "grants" },
  wsRegisterRequired: { zh: "请填写 Agent ID 与名称", en: "agent id and name are required" },
  wsGrantIdentityRequired: { zh: "请填写目标 Agent、设备指纹与租约 ID", en: "agent, fingerprint and lease id are required" },
  wsGrantScopeRequired: { zh: "请至少勾选一个引擎或工具", en: "pick at least one engine or tool" },
  wsRun: { zh: "执行", en: "Run" },
  wsArgRequired: { zh: "该参数必填", en: "this argument is required" },
  wsExecIdentityRequired: { zh: "先填写执行 Agent 与设备指纹", en: "fill the executing agent and fingerprint first" },
  wsNoLeaseToken: { zh: "先签发租约并把令牌填入执行身份", en: "issue a lease and paste its token into the execution identity first" },
  wsApprovalNeeded: { zh: "已进入审批队列", en: "queued for owner approval" },
  wsExecDone: { zh: "执行完成", en: "run completed" },
  wsDeduplicated: { zh: "幂等重放：返回原回执，未重复执行", en: "idempotent replay: original receipt returned, nothing re-ran" },
  wsStateQueued: { zh: "排队中", en: "queued" },
  wsStateWaiting: { zh: "等待审批", en: "waiting approval" },
  wsStateRunning: { zh: "执行中", en: "running" },
  wsStateSucceeded: { zh: "成功", en: "succeeded" },
  wsStateFailed: { zh: "失败", en: "failed" },
  wsStateCancelled: { zh: "已取消", en: "cancelled" },
  wsStateTimedOut: { zh: "超时", en: "timed out" },
  wsNeedsAttention: { zh: "需人工处置", en: "needs attention" },
  wsRiskSensitive: { zh: "高风险", en: "risky" },
  wsRiskReadOnly: { zh: "只读", en: "read-only" },
  wsApprove: { zh: "批准", en: "Approve" },
  wsTaskLink: { zh: "关联任务", en: "Linked task" },
  wsDeny: { zh: "拒绝", en: "Deny" },
  wsExpiresTag: { zh: "到期", en: "expires" },
  /* ---- Local hardware self-check and on-device benchmark ---- */
  hbTitle: { zh: "本机硬件自检与实测跑分", en: "On-device hardware check and benchmark" },
  hbDesc: { zh: "一键探测 127.0.0.1:11434 上的 Ollama 与本地模型，并用真实芯片、统一内存与实测延迟生成带 measured_on_device 标记的报告。", en: "One click probes Ollama on 127.0.0.1:11434 and the configured local model, then records the real chip, unified memory and measured latency into a report stamped measured_on_device." },
  hbSelfcheck: { zh: "模型自检", en: "Model self-check" },
  hbBenchmark: { zh: "实测跑分", en: "Run benchmark" },
  hbBadgeRunning: { zh: "执行中", en: "running" },
  hbBadgeMeasured: { zh: "已有实测", en: "measured" },
  hbBadgeIdle: { zh: "未自检", en: "not checked" },
  hbBadgeOff: { zh: "未装配", en: "off" },
  hbStatReachable: { zh: "守护进程可达", en: "Reachable" },
  hbStatReachableNote: { zh: "仅 127.0.0.1 探测", en: "loopback probe only" },
  hbStatModel: { zh: "配置模型", en: "Model" },
  hbStatModelNote: { zh: "已安装即就绪", en: "installed means ready" },
  hbStatLatency: { zh: "最短延迟", en: "Best latency" },
  hbStatLatencyNote: { zh: "实测毫秒", en: "measured ms" },
  hbStatMemory: { zh: "常驻内存", en: "Resident memory" },
  hbStatMemoryNote: { zh: "守护进程报告", en: "daemon-reported" },
  hbReachable: { zh: "可达", en: "reachable" },
  hbUnreachable: { zh: "不可达", en: "unreachable" },
  hbInstalled: { zh: "已安装", en: "installed" },
  hbMissing: { zh: "未安装", en: "not installed" },
  hbNoTokens: { zh: "无 token 计数", en: "no token count" },
  hbNoReport: { zh: "还没有报告，先运行一次自检", en: "No report yet; run the self-check first" },
  hbGeneratedAt: { zh: "生成于", en: "generated" },
  hbRunningBench: { zh: "实测跑分进行中，请稍候", en: "benchmark running; this can take a minute" },
  hbRunningCheck: { zh: "正在自检本机模型", en: "checking the local model" },
  hbMarkdownTitle: { zh: "Markdown 报告", en: "Markdown report" },
  hbExportNote: { zh: "报告带 measured_on_device: true；估算档位单独标注，不与实测列混排。", en: "The report carries measured_on_device: true; the estimate tier is filed separately and never mixed into measured columns." },
  hbFailed: { zh: "自检或跑分失败", en: "the check or benchmark failed" },
  /* ---- Optional Delistd connector: public data erasure ---- */
  dlTitle: { zh: "公开数据擦除（Delistd 可选扩展）", en: "Public data erasure (optional Delistd extension)" },
  dlDesc: { zh: "通过本机可选安装的 MIT 开源工具 delistd 扫描公开数据经纪商并提交 GDPR/CCPA 删除请求；Mac Node 不存储您的姓名与电话，每次外发均需手机端批准。", en: "Scan public data brokers and file GDPR/CCPA removal requests through the MIT-licensed delistd tool you install yourself; Mac Node stores neither your name nor your phone, and every outbound call needs phone approval." },
  dlBadgeOn: { zh: "已开启", en: "on" },
  dlBadgeOff: { zh: "已关闭", en: "off" },
  dlBadgeMissing: { zh: "未安装", en: "not installed" },
  dlStatInstalled: { zh: "本机安装", en: "Installed" },
  dlStatInstalledNote: { zh: "只探测固定绝对路径", en: "fixed absolute paths only" },
  dlStatPending: { zh: "待审批外发", en: "Pending calls" },
  dlStatPendingNote: { zh: "逐次手机批准", en: "one phone approval each" },
  dlStatApproval: { zh: "审批策略", en: "Approval" },
  dlStatApprovalNote: { zh: "强制锁定", en: "always locked on" },
  dlStatAuto: { zh: "自动群发", en: "Batch auto-send" },
  dlStatAutoNote: { zh: "不存在", en: "does not exist" },
  dlPolicyTitle: { zh: "连接器策略", en: "Connector policy" },
  dlSwitch: { zh: "启用 Delistd 连接器", en: "Enable the Delistd connector" },
  dlSwitchNote: { zh: "默认关闭；仅在你本机已安装 delistd 且手动开启时才写入一条 MCP 注册，不启动常驻进程。", en: "Off by default; only when delistd is installed on this Mac and you switch it on does it write one MCP registration. No daemon is started." },
  dlApprovalLocked: { zh: "外发必须逐次手机批准（不可关闭）", en: "Outbound calls always need phone approval (locked on)" },
  dlPathLabel: { zh: "二进制路径（可选）", en: "Binary path (optional)" },
  dlPathNote: { zh: "留空则探测 go/bin、.local/bin 与 Homebrew 路径", en: "leave empty to probe go/bin, .local/bin and Homebrew locations" },
  dlDetect: { zh: "重新检测", en: "Detect again" },
  dlToolsTitle: { zh: "工具分级", en: "Tool tiers" },
  dlTierRead: { zh: "只读", en: "read" },
  dlTierWrite: { zh: "外发", en: "outbound" },
  dlTierNote: { zh: "scan_brokers 与 check_removal_status 直接只读执行；send_gdpr_ccpa_request 与 submit_optout_form 一律拦截为待审批提案，未知工具按写类拒绝。", en: "scan_brokers and check_removal_status run as reads; send_gdpr_ccpa_request and submit_optout_form always become pending approvals, and unknown tools are refused as writes." },
  dlSaved: { zh: "已保存", en: "saved" },
  dlFailed: { zh: "Delistd 操作失败", en: "the Delistd action failed" },
  dlNotInstalled: { zh: "未检测到 delistd，请先安装", en: "delistd was not found; install it first" },
  dlLangNote: { zh: "本卡片覆盖六种目录（en、zh、zh-Hant 由 zh 派生、pt-BR、ko、ar），其余 15 语种回退英文。", en: "This card covers six catalogs (en, zh, zh-Hant derived from zh, pt-BR, ko, ar); the other 15 languages fall back to English." },
  cvTitle: { zh: "私人视觉与安防（Frigate / cctvQL 可选扩展）", en: "Private vision & security (optional Frigate / cctvQL extension)" },
  cvDesc: { zh: "通过你自行安装的 MIT 开源 cctvQL 服务，把授权摄像头的健康与事件文本接入本节点；画面、片段与云台操作逐次手机批准，生物识别在 v1 永久禁用，原始视频不出局域网。", en: "Connect authorized cameras' health and event text through the MIT-licensed cctvQL service you install yourself; pixels, clips and PTZ moves need one phone approval each, biometrics are permanently disabled in v1, and raw video never leaves the LAN." },
  cvBadgeOn: { zh: "已开启", en: "on" },
  cvBadgeOff: { zh: "已关闭", en: "off" },
  cvBadgeMissing: { zh: "未检测到 cctvQL", en: "cctvQL not found" },
  cvStatCameras: { zh: "授权摄像头", en: "Authorized cameras" },
  cvStatCamerasNote: { zh: "白名单内的名称", en: "names in the allowlist" },
  cvStatPending: { zh: "待审批操作", en: "Pending actions" },
  cvStatPendingNote: { zh: "逐次手机批准", en: "one phone approval each" },
  cvStatApproval: { zh: "审批策略", en: "Approval" },
  cvStatApprovalNote: { zh: "强制锁定", en: "always locked on" },
  cvStatBio: { zh: "生物识别", en: "Biometrics" },
  cvStatBioNote: { zh: "v1 永久禁用", en: "permanently disabled in v1" },
  cvPolicyTitle: { zh: "连接器策略", en: "Connector policy" },
  cvSwitch: { zh: "启用 Frigate / cctvQL 连接器", en: "Enable the Frigate / cctvQL connector" },
  cvSwitchNote: { zh: "默认关闭；探测只做 stat，不启动进程、不访问网络；开启后仅写入一条 MCP 注册。", en: "Off by default; probing is a stat only, never a process or a network call; enabling writes exactly one MCP registration." },
  cvApprovalLocked: { zh: "截图、片段与云台逐次手机批准（不可关闭）", en: "snapshots, clips and PTZ always need phone approval (locked on)" },
  cvEndpointLabel: { zh: "回环 MCP 端点", en: "Loopback MCP endpoint" },
  cvEndpointNote: { zh: "仅接受 127.0.0.1 回环地址；留空则使用本机 stdio 二进制", en: "only 127.0.0.1 loopback is accepted; leave empty to use the local stdio binary" },
  cvFrigateLabel: { zh: "Frigate 本机地址", en: "Frigate LAN address" },
  cvFrigateNote: { zh: "仅限私有网段（例如 192.168.x.x）；本节点不会拨号，只作为参数传给 cctvql。", en: "private ranges only (for example 192.168.x.x); this node never dials it, it is only passed to cctvql." },
  cvCamerasLabel: { zh: "授权摄像头白名单", en: "Authorized camera allowlist" },
  cvCamerasNote: { zh: "每行一个名称（字母、数字、点、下划线、连字符），最多 32 路；留空则不允许任何按摄像头的调用。", en: "one name per line (letters, digits, dot, underscore, hyphen), at most 32; empty refuses every camera-scoped call." },
  cvPtzLabel: { zh: "允许云台控制（allow_ptz）", en: "Allow PTZ control (allow_ptz)" },
  cvPtzNote: { zh: "默认关闭；开启后 point_camera 仍逐次审批。", en: "off by default; point_camera still needs one approval each." },
  cvDetect: { zh: "重新检测", en: "Detect again" },
  cvSave: { zh: "保存策略", en: "Save policy" },
  cvRevokeAll: { zh: "撤销全部摄像头授权", en: "Revoke every camera" },
  cvToolsTitle: { zh: "工具分级", en: "Tool tiers" },
  cvTierRead: { zh: "只读", en: "read" },
  cvTierAsk: { zh: "逐次批准", en: "approval" },
  cvTierNote: { zh: "五个只读工具在摄像头白名单内直接执行并由 ToolOutputSanitizer 包装；latest_snapshot、read_clip、point_camera 一律拦截为待审批提案；未声明工具按写类拒绝。", en: "the five read tools run within the camera allowlist and are wrapped by ToolOutputSanitizer; latest_snapshot, read_clip and point_camera always become pending approvals; undeclared tools are refused as writes." },
  cvSaved: { zh: "已保存", en: "saved" },
  cvFailed: { zh: "视觉连接器操作失败", en: "the vision connector action failed" },
  cvNotReady: { zh: "未检测到 cctvQL，请先按安装指引安装", en: "cctvQL was not found; install it using the guidance first" },
  cvRevoked: { zh: "摄像头授权已撤销，相关待批项已作废", en: "camera authorizations removed and their pending cards voided" },
  cvLangNote: { zh: "本卡片覆盖六种目录（en、zh、zh-Hant 由 zh 派生、pt-BR、ko、ar），其余 15 语种回退英文。", en: "This card covers six catalogs (en, zh, zh-Hant derived from zh, pt-BR, ko, ar); the other 15 languages fall back to English." },
  imTitle: { zh: "外部 IM 官方桥接（Telegram / WhatsApp / 企业微信）", en: "Official external IM bridges (Telegram / WhatsApp / WeCom)" },
  imDesc: { zh: "通过官方接口接入 Telegram Bot API、WhatsApp Cloud API 与企业微信。三者默认全部关闭；入站正文先剥离控制符并标记为不可信，再转给手机；每一次外发都先变成一张手机审批卡。", en: "Bridge the Telegram Bot API, the WhatsApp Cloud API and WeCom through their official endpoints. All three are off by default; inbound bodies are stripped and fenced as untrusted before they reach your phone, and every outbound body waits for one approval card." },
  imBadgeOn: { zh: "已开启", en: "on" },
  imBadgeOff: { zh: "已关闭", en: "off" },
  imStatPlatforms: { zh: "已开启平台", en: "Platforms on" },
  imStatPlatformsNote: { zh: "共三个", en: "of three" },
  imStatPending: { zh: "待批外发", en: "Pending sends" },
  imStatPendingNote: { zh: "每条一次手机批准", en: "one phone approval each" },
  imStatApproval: { zh: "审批策略", en: "Approval" },
  imStatApprovalNote: { zh: "强制锁定", en: "always locked on" },
  imPolicyTitle: { zh: "桥接策略", en: "Bridge policy" },
  imSecretLabel: { zh: "官方凭据", en: "Official credential" },
  imSecretPlaceholder: { zh: "在此粘贴令牌或密钥", en: "paste the token or secret here" },
  imSaveCredential: { zh: "存入钥匙串", en: "Store in Keychain" },
  imAccountLabel: { zh: "账号 ID", en: "Account ID" },
  imAccountNote: { zh: "WhatsApp 的 phone-number id 或企业微信的 CorpID；Telegram 不需要", en: "the WhatsApp phone-number id or the WeCom CorpID; Telegram needs none" },
  imAgentLabel: { zh: "Agent ID（企业微信）", en: "Agent ID (WeCom)" },
  imAgentNote: { zh: "仅数字", en: "digits only" },
  imConversationLabel: { zh: "默认会话", en: "Default conversation" },
  imConversationNote: { zh: "可选；发送卡会明确显示实际会话", en: "optional; the send card always names the actual conversation" },
  imSaveFields: { zh: "保存字段", en: "Save fields" },
  imEnable: { zh: "开启", en: "Enable" },
  imDisable: { zh: "关闭", en: "Disable" },
  imTest: { zh: "连接测试", en: "Test connection" },
  imRefresh: { zh: "刷新", en: "Refresh" },
  imSwitchNote: { zh: "默认关闭：未开启任何平台前零轮询、零 Webhook 解析、零外发。开启会把该平台的官方域名加入网络白名单；每次外发仍是一张一次性审批卡。", en: "Off by default: no polling, no webhook parsing and no egress until a platform is switched on. Enabling adds that platform's official host to the network allowlist; every send is still a one-shot approval card." },
  imApprovalLocked: { zh: "每次外发都需要手机一次性批准（不可关闭）", en: "Every outbound message needs a one-shot phone approval (locked on)" },
  imSaved: { zh: "已保存", en: "saved" },
  imFailed: { zh: "外部 IM 操作失败", en: "the external IM action failed" },
  imLangNote: { zh: "本卡片覆盖六种目录（en、zh、zh-Hant 由 zh 派生、pt-BR、ko、ar），其余 15 语种回退英文。", en: "This card covers six catalogs (en, zh, zh-Hant derived from zh, pt-BR, ko, ar); the other 15 languages fall back to English." },
  gvTitle: { zh: "设备与能力 · 资源级安全", en: "Devices & capabilities · resource policy" },
  gvDesc: { zh: "五类桥接统一登记为能力目录；相机、麦克风、位置与家居写入默认逐次审批，文件、命令与网络三张白名单彼此独立。", en: "Five bridges register as one capability directory; camera, microphone, location and home writes default to one-shot approval, and the file, command and network allowlists stay independent." },
  gvDevicesTitle: { zh: "已登记设备", en: "Registered devices" },
  gvPendingTitle: { zh: "等待审批", en: "Pending approvals" },
  gvPolicyTitle: { zh: "资源级白名单", en: "Resource allowlists" },
  gvFileTitle: { zh: "文件范围（每行一个绝对路径）", en: "File scope (one absolute path per line)" },
  gvCommandTitle: { zh: "命令前缀（每行一个）", en: "Command prefixes (one per line)" },
  gvNetworkTitle: { zh: "网络域名（每行一个，支持通配）", en: "Network domains (one per line, wildcards allowed)" },
  gvSave: { zh: "保存白名单", en: "Save allowlists" },
  gvApprove: { zh: "批准", en: "Approve" },
  gvReject: { zh: "驳回", en: "Reject" },
  gvRevoke: { zh: "撤销", en: "Revoke" },
  gvNoDevices: { zh: "尚未登记任何桥接", en: "No bridge is registered yet" },
  gvNoPending: { zh: "没有等待中的审批", en: "No approval is waiting" },
  gvAllow: { zh: "允许", en: "Allow" },
  gvAsk: { zh: "逐次询问", en: "Ask each time" },
  gvDeny: { zh: "禁止", en: "Deny" },
  gvSensitive: { zh: "敏感", en: "sensitive" },
  gvSummaryNote: { zh: "能力摘要帧只含标识与权限，不含标签、主机名或文件路径。", en: "The capability summary frame carries ids and policy only — no labels, host names or file paths." },
  gvRowsHint: { zh: "每行一条", en: "one per line" },
  gvRegistryNote: { zh: "权限变更立即生效；撤销会取消该能力的所有待审批卡。", en: "Changes take effect immediately; revoking cancels every pending card for that capability." },
  gvPolicyNote: { zh: "shell 拼接、提权与系统目录删除直接拒绝，不进入审批。", en: "Shell composition, escalation and system-directory deletion are refused outright, never carded." },
  gvSaved: { zh: "已保存", en: "saved" },
  gvFailed: { zh: "操作失败", en: "the action failed" },
  /* Signed auto-update (Sparkle 2). The copy separates what is proven (Ed25519
     enforced by Sparkle, signature tests green) from what is not (a real signed
     online release has never been fetched). */
  suTitle: { zh: "签名在线自动更新", en: "Signed auto-update" },
  suDesc: { zh: "appcast 与更新包都由 Sparkle 对 bundle 内嵌的 Ed25519 公钥验签，更新只从 https 发布源获取；下面显示节点的真实状态。", en: "Both the appcast and the archive are verified by Sparkle against the Ed25519 key baked into the bundle, and updates come only from an https release source; what is shown is the node's live state." },
  suCheck: { zh: "检查更新", en: "Check for updates" },
  suForce: { zh: "强制安装", en: "Force install" },
  suPolicyManual: { zh: "手动（默认）", en: "Manual (default)" },
  suPolicySecurity: { zh: "仅安全补丁", en: "Security-only" },
  suPolicyAuto: { zh: "全自动", en: "Fully automatic" },
  suPolicyNote: { zh: "三档策略持久化在 settings.json；无论哪一档，验签失败都会拒绝安装，任务未排空都会推迟重启。", en: "The three policies persist in settings.json; under every policy a failed signature check refuses the install and undrained tasks postpone the relaunch." },
  suAuditIdle: { zh: "还没有更新审计事件", en: "No update audit events yet" },
  suBoundary: { zh: "诚实边界：本卡片证明框架已接入、验签单测已通过；真实签名公证发布包的线上更新尚未验证。", en: "Honest boundary: this card proves the framework is wired and the signature unit tests pass; a real signed and notarized online release has not been verified." },
  suUnavailable: { zh: "不可用", en: "unavailable" },
  suRefused: { zh: "已拒绝", en: "refused" },
  suBadgeOn: { zh: "已装配", en: "assembled" },
  suBadgeOff: { zh: "未配置", en: "not configured" },
  suVersion: { zh: "当前版本", en: "Version" },
  suBuild: { zh: "构建", en: "build" },
  suPolicy: { zh: "更新策略", en: "Policy" },
  suTasks: { zh: "活跃任务", en: "Active tasks" },
  suRunning: { zh: "运行中", en: "running" },
  suAwaiting: { zh: "待批准", en: "awaiting approval" },
  suLastCheck: { zh: "上次检查", en: "Last check" },
  suDeferred: { zh: "安装已推迟，等待任务排空", en: "install deferred until the queue drains" },
  suIdle: { zh: "无推迟安装", en: "no install is deferred" },
  suPending: { zh: "待安装版本", en: "Pending version" },
  suFeed: { zh: "更新源", en: "Feed" },
  suChecking: { zh: "检查中…", en: "Checking…" },
  suCheckStarted: { zh: "已发起一次更新检查", en: "Started one update check" },
  suCheckFailed: { zh: "更新检查失败", en: "the update check failed" },
  suPolicySaved: { zh: "更新策略已保存", en: "Update policy saved" },
  suPolicyFailed: { zh: "更新策略保存失败", en: "saving the update policy failed" },
  suForceArmed: { zh: "已记录强制安装并放行重启", en: "Forced install recorded; relaunch released" },
  suForceFailed: { zh: "强制安装失败", en: "the forced install failed" },
  /* Out-of-the-box first run. The card is the web half of the same payload the
     native window renders: identity custody, the bound loopback port, the
     hardware-advice tier and the capabilities that work before any model
     package is downloaded. */
  obTitle: { zh: "开箱即用状态", en: "Out-of-the-box status" },
  obDesc: { zh: "首次启动无需任何终端命令：节点身份、监听端口与已就绪能力如下。可选模型包只在你确认后下载。", en: "No terminal commands on first launch: the node identity, the bound port and the ready capabilities below. Optional model packs download only after you say so." },
  obReady: { zh: "已就绪能力（零下载）", en: "Ready capabilities (zero download)" },
  obOptional: { zh: "可选扩展模型包", en: "Optional model packs" },
  obPairing: { zh: "本机配对二维码", en: "This Mac's pairing QR" },
  obRegenerate: { zh: "刷新", en: "Refresh" },
  obBoundary: { zh: "控制台只监听 127.0.0.1；高危操作仍需机主确认（Sentinel Fail-Closed）。", en: "The console binds 127.0.0.1 only; high-risk actions still require the owner's confirmation (Sentinel fail-closed)." },
  obBadgeReady: { zh: "已就绪", en: "ready" },
  obBadgeIncomplete: { zh: "引导未完成", en: "onboarding incomplete" },
  obUnavailable: { zh: "未装配", en: "unavailable" },
  obNoteDone: { zh: "首次引导已完成", en: "First-run onboarding completed" },
  obNoteSkipped: { zh: "首次引导已跳过，可从菜单栏「重新打开新手引导」", en: "First run skipped; reopen it from the menu bar" },
  obNotePending: { zh: "首次引导尚未完成，可在菜单栏或原生窗口继续", en: "First-run onboarding is not complete yet; continue it from the menu bar or the native window" },
  obIdentitySource: { zh: "身份来源", en: "Identity source" },
  obIdentityKeychain: { zh: "macOS 钥匙串", en: "macOS Keychain" },
  obIdentityFile: { zh: "本机文件（钥匙串不可用）", en: "Local file (Keychain unavailable)" },
  obPort: { zh: "控制台端口", en: "Console port" },
  obLocalOnly: { zh: "本机私有模式", en: "Local-only private mode" },
  obChip: { zh: "芯片", en: "Chip" },
  obMemory: { zh: "物理内存", en: "Memory" },
  obDisk: { zh: "可用磁盘", en: "Free disk" },
  obTier: { zh: "推荐算力档", en: "Recommended tier" },
  obNoQR: { zh: "二维码尚未就绪", en: "The QR is not ready yet" }
};

/* ------------------------------------------------------- locale registry */
/* `LOCALES` is replaced at document build time with `ConsoleLanguage
   .displayOrder` — the same 17 languages the POPOPX iOS app ships
   (apps/ios/POPOPX.xcodeproj `knownRegions` without `Base`, which is an Xcode
   artefact rather than a locale) plus `zh-Hant`, which the phone does not
   offer, and `system`, which follows the Mac's per-app language exactly the way
   the phone follows iOS's Display Language setting. Generating it from Swift is
   what keeps the two apps from offering different lists.

   `catalog` is the honest coverage boundary: the hand-written interface copy is
   maintained in Simplified Chinese and English, so every other language in this
   list is offered and stored but rendered from the English catalog until its own
   catalog lands. The page says so out loud instead of pretending.

   `zh-Hant` is the exception, and `HANT` below is how: it is this page's own
   Simplified column converted with Apple's CoreFoundation `Hans-Hant` transform
   (see `TraditionalChinese`), injected at build time. A derived catalog cannot
   fall behind the hand-written one, because it *is* the hand-written one.

   The registry carries 21 language entries plus `system`. Since 2026-11-27
   Brazilian Portuguese, Korean and Arabic read their own full catalogs
   (`PTBR` / `KO` / `AR` below), injected from `ConsoleTranslations`; the other
   fifteen still fall back to English and the page keeps saying so. Arabic is
   the one right-to-left catalog and flips the document's `dir`. */
var LOCALES = /*PPX_LANGS*/[];

var HANT = /*PPX_HANT*/{};

/* Hand-written catalogs for the three languages added on 2026-11-27, injected
   at build time from `ConsoleTranslations`. They are side tables for the same
   reason HANT is: the Simplified/English rows stay the only shape the
   Traditional derivation has to parse, and a language can never fall behind
   silently — the contract test pins each table to the I18N key set. */
var PTBR = /*PPX_PTBR*/{};
var KO = /*PPX_KO*/{};
var AR = /*PPX_AR*/{};

/* The local model list is generated from `ModelCatalog`, so the picker can never
   name a reference the node will not resolve. Nothing machine-dependent is in it:
   the page stays byte-identical on every launch, which is what makes the CSP
   defensible. The verdicts are computed here from the emitted thresholds because
   a static document cannot know this Mac's memory; the authoritative verdict for
   the model actually running arrives on the snapshot as `plan.rationale`. */
var MODELS = /*PPX_MODELS*/{models: [],admission: []};

/* The mail provider templates, generated from `MailProviderPresets`. Every row
   names a host and the two implicit-TLS ports the node actually dials; the note
   says where a provider's own documentation differs (STARTTLS on 587), so the
   page never promises a handshake the transport will not make. */
var MAIL_PRESETS = /*PPX_MAIL*/[];

function localeEntry(code) {
  for (var i = 0; i < LOCALES.length; i += 1) { if (LOCALES[i].code === code) { return LOCALES[i]; } }
  return null;
}

function localeKnown(code) { return code === "system" || localeEntry(code) !== null; }

function normaliseTag(tag) {
  var parts = String(tag || "").toLowerCase().replace(/_/g, "-").split("-");
  if (!parts.length || !parts[0]) { return "en"; }
  /* The phone ships one Chinese catalog, zh-Hans, so zh / zh-CN / zh-Hant all
     resolve to it rather than to a locale that exists in neither app. */
  if (parts[0] === "zh") { return "zh-Hans"; }
  var joined = parts.join("-");
  for (var i = 0; i < LOCALES.length; i += 1) {
    var code = LOCALES[i].code;
    if (code.toLowerCase() === joined || code.toLowerCase() === parts[0]) { return code; }
  }
  return "en";
}

function systemLocale() {
  var tags = [];
  if (navigator.languages && navigator.languages.length) { tags = navigator.languages.slice(); }
  tags.push(navigator.language || "");
  for (var i = 0; i < tags.length; i += 1) {
    var raw = String(tags[i] || "");
    if (!raw) { continue; }
    var code = normaliseTag(raw);
    /* normaliseTag answers "en" for both a real English preference and an
       unknown one; only the first is a decision, the other keeps scanning. */
    if (code !== "en" || raw.toLowerCase().replace(/_/g, "-").indexOf("en") === 0) { return code; }
  }
  return "en";
}

function catalogFor(code) {
  var entry = code === "system" ? localeEntry(systemLocale()) : localeEntry(code);
  if (!entry) { return "en"; }
  return entry.catalog || "en";
}

/* One lookup rule for every surface, so a string cannot be Traditional in a
   label and Simplified in a tooltip. */
function catalogValue(key, catalog) {
  var row = I18N[key];
  if (!row) { return null; }
  if (catalog === "zhHant") { return HANT[key] || row.en || null; }
  if (catalog === "ptBR") { return PTBR[key] || row.en || null; }
  if (catalog === "ko") { return KO[key] || row.en || null; }
  if (catalog === "ar") { return AR[key] || row.en || null; }
  return row[catalog] || row.en || null;
}

function uiIsChinese() { var catalog = catalogFor(S.lang); return catalog === "zh" || catalog === "zhHant"; }

/* Dynamic copy that travels on the snapshot (engine names, checklist titles)
   arrives as `xZh` / `xHant` / `xEn`; the node generates all three because one
   snapshot is broadcast to every tab. */
function snapshotField(object, base) {
  /* Only the Chinese catalogs read the Chinese column; pt-BR, Korean, Arabic
     and the remaining fallback languages read the English one. */
  var suffix = { zh: "Zh", zhHant: "Hant" }[catalogFor(S.lang)] || "En";
  var value = object[base + suffix];
  if (value) { return String(value); }
  return String(object[base + "En"] || object[base + "Zh"] || "");
}

var S = {
  lang: "system",
  langPending: false,
  langAdopted: false,
  snap: null,
  step: 1,
  entries: [],
  seen: {},
  autoScroll: true,
  logStep: 0,
  logFilter: "all",
  form: null,
  formBuilt: false,
  formBase: 0,
  dirty: false,
  saving: false,
  hadTunnel: false,
  expiredRendered: false,
  pvCheck: null,
  doctor: null,
  historyAnswer: null,
  discovery: null,
  hub: null,
  hubPending: false,
  clockOffset: 0,
  es: null,
  esBackoff: 1000,
  esTimer: null,
  refreshTimer: null,
  devOpen: false,
  rawText: "",
  copyable: {},
  modelPull: "",
  modelTimer: null,
  modelWasRunning: false,
  qrNonce: 0,
  qrSVG: null,
  pendingRevoke: null,
  engineKeys: "",
  engineRows: {},
  ehLoading: false,
  ehReport: null,
  ehError: null,
  wfLoading: false,
  wfReport: null,
  wfError: null,
  knLoading: false,
  knReport: null,
  knError: null,
  knHits: null,
  knPendingRemove: "",
  knPendingErase: "",
  knEraseAllArmed: false,
  mtLoading: false,
  mtReport: null,
  mtError: null,
  mtResetArmed: false,
  rtLoading: false,
  rtReport: null,
  rtError: null,
  rtPollTimer: null,
  rtCancelPhase: {},
  suLoading: false,
  suReport: null,
  suError: null,
  suPollTimer: null,
  obLoading: false,
  obReport: null,
  obError: null,
  obPollTimer: null,
  ntLoading: false,
  ntReport: null,
  ntError: null,
  ntClearArmed: false,
  bkSnapLoading: false,
  bkSnapReport: null,
  bkSnapError: null,
  bkPendingVerify: "",
  bkPendingRestore: "",
  bkPendingErase: "",
  chLoading: false,
  chSnapshot: null,
  chError: null,
  chLinkFor: "",
  chLink: "",
  chQRFor: "",
  chQRUrl: "",
  tipLoading: false,
  tipSnapshot: null,
  tipErrorKey: null,
  tipDraft: null,
  tipFormErrorKey: null,
  tipBusy: false,
  tipSetupTimer: null,
  tipRetryTimer: null,
  tipCollectReport: null,
  gauge: null,
  drillResult: null,
  booted: false
};

/* -------------------------------------------------------------- helpers */
function t(key) { var value = catalogValue(key, catalogFor(S.lang)); return value === null ? "" : value; }
function el(id) { return document.getElementById(id); }

function h(tag, attrs, kids) {
  var node = document.createElement(tag);
  if (attrs) {
    Object.keys(attrs).forEach(function (key) {
      var value = attrs[key];
      if (value === null || value === undefined || value === false) { return; }
      if (key === "text") { node.textContent = String(value); }
      else if (key === "cls") { node.className = value; }
      else if (key === "html") { throw new Error("markup injection is not allowed"); }
      else if (key === "on") { Object.keys(value).forEach(function (ev) { node.addEventListener(ev, value[ev]); }); }
      else if (key === "style") { Object.keys(value).forEach(function (p) { node.style.setProperty(p, value[p]); }); }
      else if (key === "onclick" && typeof value === "string") { node.setAttribute("data-ppx-click", value); }
      else if (key === "hidden") { if (value) { node.hidden = true; } }
      else { node.setAttribute(key, String(value)); }
    });
  }
  (Array.isArray(kids) ? kids : (kids === null || kids === undefined ? [] : [kids])).forEach(function (kid) {
    if (kid === null || kid === undefined || kid === false) { return; }
    node.appendChild(typeof kid === "object" ? kid : document.createTextNode(String(kid)));
  });
  return node;
}
function clear(node) { while (node && node.firstChild) { node.removeChild(node.firstChild); } }
/* The CSP no longer admits inline event-handler attributes. Markup carries the
   original intent as data-ppx-click / data-ppx-change ("PPX.name(args)"); these
   delegated listeners resolve the closed grammar below and nothing else. The
   static gate in ConsoleCSPNonceTests enumerates every expression in the
   document against it, so an out-of-grammar handler is a test failure, not a
   dead button in the browser. */
function ppxRun(node, expr) {
  var match = /^PPX\.([A-Za-z0-9_]+)\((.*)\)$/.exec(String(expr || ""));
  if (!match) { return undefined; }
  var fn = PPX[match[1]];
  if (typeof fn !== "function") { return undefined; }
  var args = [];
  var raw = match[2].trim();
  if (raw) {
    raw.split(",").forEach(function (part) {
      part = part.trim();
      if (part === "this") { args.push(node); }
      else if (part === "this.value") { args.push(node.value); }
      else if (part === "true") { args.push(true); }
      else if (part === "false") { args.push(false); }
      else if (/^-?[0-9]+$/.test(part)) { args.push(parseInt(part, 10)); }
      else if (/^'[^']*'$/.test(part)) { args.push(part.slice(1, -1)); }
      else { args.push(undefined); }
    });
  }
  return fn.apply(node, args);
}
function ppxDelegated(event, attribute) {
  var node = event.target && event.target.closest ? event.target.closest("[" + attribute + "]") : null;
  if (node) { ppxRun(node, node.getAttribute(attribute)); }
}
function hydratePpxStyles() {
  document.querySelectorAll("[data-ppx-style]").forEach(function (node) {
    node.style.cssText = node.getAttribute("data-ppx-style") || "";
  });
}
function setText(id, value) { var node = el(id); if (node) { node.textContent = value === null || value === undefined ? "" : String(value); } }
function show(id, on) { var node = el(id); if (node) { node.hidden = !on; } }

function fmt(n, digits) {
  if (n === null || n === undefined || isNaN(Number(n))) { return "—"; }
  var value = Number(n);
  var fixed = digits === undefined ? (value >= 100 || value === Math.trunc(value) ? 0 : 1) : digits;
  return value.toFixed(fixed);
}
function bytes(b) {
  if (b === null || b === undefined || isNaN(Number(b))) { return "—"; }
  var units = ["B", "KB", "MB", "GB", "TB", "PB"];
  var value = Number(b);
  var index = 0;
  while (value >= 1024 && index < units.length - 1) { value /= 1024; index += 1; }
  return (index === 0 ? String(value) : value.toFixed(1)) + " " + units[index];
}
function clockOf(date) {
  if (!date) { return "--:--:--"; }
  function pad(x) { return x < 10 ? "0" + x : String(x); }
  return pad(date.getHours()) + ":" + pad(date.getMinutes()) + ":" + pad(date.getSeconds());
}
function stampOf(date) {
  if (!date) { return t("never"); }
  return clockOf(date);
}
function dateOf(value) { return value ? new Date(value) : null; }
function relTime(date) {
  if (!date) { return t("never"); }
  var seconds = Math.max(0, Math.round((nodeNow() - date.getTime()) / 1000));
  if (seconds < 60) { return seconds + t("secondsUnit") + " " + t("ago"); }
  if (seconds < 3600) { return Math.round(seconds / 60) + "m " + t("ago"); }
  return Math.round(seconds / 3600) + "h " + t("ago");
}
function nodeNow() { return Date.now() + S.clockOffset; }
function dur(seconds) {
  if (seconds === null || seconds === undefined) { return "—"; }
  var s = Math.max(0, Math.round(Number(seconds)));
  var parts = [];
  var d = Math.floor(s / 86400); s -= d * 86400;
  var hh = Math.floor(s / 3600); s -= hh * 3600;
  var mm = Math.floor(s / 60); s -= mm * 60;
  if (d) { parts.push(d + "d"); }
  parts.push((d ? zero2(hh) : String(hh)) + ":" + zero2(mm) + ":" + zero2(s));
  return parts.join(" ");
}
function zero2(x) { return x < 10 ? "0" + x : String(x); }
function anon(path) {
  if (!path) { return ""; }
  return String(path).replace(/^\/Users\/[^/]+/, "~").replace(/^\/home\/[^/]+/, "~");
}
function hashKey(text) {
  var value = String(text === null || text === undefined ? "" : text);
  var hash = 5381;
  for (var i = 0; i < value.length; i += 1) { hash = ((hash << 5) + hash) ^ value.charCodeAt(i); }
  return (hash >>> 0).toString(36);
}
function clone(object) { return JSON.parse(JSON.stringify(object === undefined ? null : object)); }

/* ------------------------------------------------------------------ api */
function APIError(message, status, path) {
  this.name = "APIError";
  this.message = message;
  this.status = status;
  this.path = path;
}
APIError.prototype = Object.create(Error.prototype);

function api(path, options) {
  var opts = options || {};
  var init = { method: opts.method || "GET", headers: {}, cache: "no-store" };
  if (TOKEN) { init.headers["X-PPX-Token"] = TOKEN; }
  if (CSRF) { init.headers["X-PPX-CSRF"] = CSRF; }
  if (opts.accept === "png") { init.headers["Accept"] = "image/png"; }
  else if (opts.raw) { init.headers["Accept"] = "application/json"; }
  else { init.headers["Accept"] = "application/json"; }
  if (opts.json !== undefined) {
    init.headers["Content-Type"] = "application/json";
    init.body = JSON.stringify(opts.json);
  }
  /* `text` posts a document the page did not author as a JSON object — the
     config import route reads the body itself, so the file's own bytes (or its
     decoded text) must reach the wire untouched. */
  if (opts.text !== undefined) {
    init.headers["Content-Type"] = "application/json";
    init.body = String(opts.text);
  }
  /* `body` posts raw bytes — the knowledge upload route reads the file itself
     and names the target in the query, so no wrapper object exists. */
  if (opts.body !== undefined) {
    init.headers["Content-Type"] = "application/octet-stream";
    init.body = opts.body;
  }
  var url = path;
  if (opts.query) {
    var params = new URLSearchParams();
    Object.keys(opts.query).forEach(function (key) { params.set(key, String(opts.query[key])); });
    url = path + (path.indexOf("?") >= 0 ? "&" : "?") + params.toString();
  }
  return fetch(url, init).then(function (response) {
    if (!response.ok) {
      return response.text().then(function (text) {
        var message = text;
        try {
          var parsed = JSON.parse(text);
          if (parsed && parsed.error) { message = String(parsed.error); }
        } catch (ignored) { /* plain text or empty body is fine */ }
        if (response.status === 401) { message = message || "401"; }
        throw new APIError(message || (response.status + " " + response.statusText), response.status, path);
      });
    }
    if (opts.raw) { return response.text(); }
    if (response.status === 204) { return null; }
    var header = (response.headers.get("content-type") || "");
    if (header.indexOf("json") < 0) { return response.text(); }
    return response.json();
  });
}

/* ---------------------------------------------------------------- toast */
function toast(kind, text) {
  var host = el("toasts");
  if (!host) { return; }
  var node = h("div", { cls: "toast", "data-kind": kind }, [
    h("span", { text: text }),
    h("button", { cls: "toast__x", text: "×", aria: { label: "close" }, onclick: "PPX.dismiss(this)" })
  ]);
  host.appendChild(node);
  window.setTimeout(function () { if (node.parentNode) { node.parentNode.removeChild(node); } }, kind === "err" ? 6200 : 4200);
  while (host.children.length > 4) { host.removeChild(host.firstChild); }
}
function fail(kind, error) {
  toast("err", t(kind) + " · " + (error && error.message ? error.message : String(error)));
}

/* --------------------------------------------------------------- icons  */
/* Static, hard-coded path table. Values are constants in this file — never
   remote data — so injecting them as markup cannot carry attacker input. */
var ICONS = {
  done: '<path d="M20 6 9 17l-5-5"/>',
  todo: '<circle cx="12" cy="12" r="8"/><path d="M12 8v4l3 2"/>',
  run: '<circle cx="12" cy="12" r="8" stroke-dasharray="12 8"/>',
  wait: '<path d="M12 3 2 20h20L12 3z"/><path d="M12 10v5"/><path d="M12 17.5v.5"/>',
  brain: '<path d="M9 4a3 3 0 0 1 3 3v10a3 3 0 0 1-6 0V7a3 3 0 0 1 3-3z"/><path d="M15 4a3 3 0 0 0-3 3v10a3 3 0 0 0 6 0V7a3 3 0 0 0-3-3z"/>',
  waves: '<path d="M2 9c2 0 2 2 4 2s2-2 4-2 2 2 4 2 2-2 4-2 2 2 4 2"/><path d="M2 15c2 0 2 2 4 2s2-2 4-2 2 2 4 2 2-2 4-2 2 2 4 2"/>',
  eye: '<path d="M3 12s4-6 9-6 9 6 9 6-4 6-9 6-9-6-9-6z"/><path d="M4 4l16 16"/>',
  film: '<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M8 5v14M16 5v14M3 12h18"/>',
  mesh: '<circle cx="12" cy="5" r="2"/><circle cx="5" cy="18" r="2"/><circle cx="19" cy="18" r="2"/><path d="M12 7 6.5 16M12 7l5.5 9M7 18h10"/>',
  sun: '<path d="M12 5v-2M5 12H3M19 12h-2M6.5 6.5 5 5M17.5 6.5 19 5"/><path d="M4 18h16"/><path d="M12 18a5 5 0 0 0-5-5"/><path d="M12 18a5 5 0 0 1 5-5"/>',
  lock: '<rect x="4" y="10" width="16" height="10" rx="2"/><path d="M8 10V7a4 4 0 0 1 8 0v3"/><path d="M12 14v3"/>',
  hour: '<path d="M7 3h10M7 21h10"/><path d="M8 3v4l4 5 4-5V3"/><path d="M8 21v-4l4-5 4 5v4"/>',
  heart: '<rect x="2" y="4" width="20" height="16" rx="3"/><path d="M12 17s-4-2.6-4-5.2A2.2 2.2 0 0 1 12 10a2.2 2.2 0 0 1 4 1.8C16 14.4 12 17 12 17z"/>',
  tv: '<rect x="2" y="7" width="20" height="13" rx="2"/><path d="M8 3l4 4 4-4"/>',
  shield: '<path d="M12 2.6 4.6 5.4v6.1c0 4.4 3 8.2 7.4 9.9 4.4-1.7 7.4-5.5 7.4-9.9V5.4L12 2.6z"/>',
  chev: '<path d="M9 5l7 7-7 7"/>'
};
function svgIcon(name, size) {
  var path = ICONS[name];
  if (!path) { return h("span", { text: "•" }); }
  var wrap = h("span", { "aria-hidden": "true" });
  /* The only innerHTML use in this file: a constant table above, no remote data. */
  wrap.innerHTML = '<svg viewBox="0 0 24 24" width="' + (size || 18) + '" height="' + (size || 18) +
    '" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">' + path + "</svg>";
  return wrap;
}
var SYMBOL_ICON = {
  "brain.head.profile": "brain",
  "water.waves": "waves",
  "eye.slash": "eye",
  "film.stack": "film",
  "point.3.connected.trianglepath.dotted": "mesh",
  "sun.horizon": "sun",
  "lock.shield": "lock",
  "hourglass": "hour",
  "heart.text.square": "heart",
  "play.tv": "tv"
};

/* --------------------------------------------------------------- i18n IO */
/* Fills the picker from `LOCALES`, which is `ConsoleLanguage.displayOrder`
   injected by the node: the 17 regions the POPOPX iOS app ships plus `system`.
   Re-run on every language flip because the option labels are endonyms, which
   by design never translate — a Hungarian always reads "Magyar". */
function buildLangMenu() {
  var select = el("lang-select");
  if (!select) { return; }
  select.innerHTML = "";
  LOCALES.forEach(function (item) {
    var option = document.createElement("option");
    option.value = item.code;
    option.textContent = item.name;
    if (item.code === S.lang) { option.selected = true; }
    select.appendChild(option);
  });
  select.value = S.lang;
}

function applyLang() {
  var catalog = catalogFor(S.lang);
  var html = document.documentElement;
  html.setAttribute("data-lang", S.lang);
  html.setAttribute("lang", {
    zh: "zh-Hans-CN", zhHant: "zh-Hant-TW", ptBR: "pt-BR", ko: "ko", ar: "ar"
  }[catalog] || "en");
  /* Arabic is the only right-to-left catalog. Setting `dir` on the root is the
     whole layout mirror: the topbar, the step rail and every flex row start at
     the inline edge, and the width-based pull bar is a block box, so it grows
     from the right with no direction-specific rule. Technical literals are
     isolated separately by the bidi block in the stylesheet. */
  html.setAttribute("dir", catalog === "ar" ? "rtl" : "ltr");
  buildLangMenu();
  var missing = [];
  Array.prototype.forEach.call(document.querySelectorAll("[data-i18n]"), function (node) {
    var key = node.getAttribute("data-i18n");
    var value = catalogValue(key, catalog);
    if (value === null) { missing.push(key); return; }
    node.textContent = value;
  });
  Array.prototype.forEach.call(document.querySelectorAll("[data-i18n-ph]"), function (node) {
    var key = node.getAttribute("data-i18n-ph");
    var value = catalogValue(key, catalog);
    if (value !== null) { node.setAttribute("placeholder", value); }
  });
  /* Accessible names are read aloud by VoiceOver, so they are part of the
     catalog too — an English "Language" in a Chinese console is a bug. */
  Array.prototype.forEach.call(document.querySelectorAll("[data-i18n-aria]"), function (node) {
    var key = node.getAttribute("data-i18n-aria");
    var value = catalogValue(key, catalog);
    if (value !== null) { node.setAttribute("aria-label", value); }
  });
  if (missing.length) {
    /* Loud, visible, and never falls back to the raw key on screen. */
    console.error("missing i18n keys", missing.join(", "));
    toast("warn", "i18n " + missing.length);
  }
  /* Re-run the connection chip through its own setter: the label and the title
     are the only two strings there that are not `[data-i18n]` nodes, and
     `setConn` already null-checks both, so a language flip cannot throw. */
  setConn(CONN.state);
  renderAll();
  renderTippingPanel();
}

/* ------------------------------------------------------- connection state */
var CONN = { state: "connecting", lastOk: 0, lastPoll: 0 };
var CHANNELS = ["install", "pairing", "engine", "bridge", "result", "mesh", "sentinel", "settings", "privacy", "update", "discover", "system"];

function connKeyFor(state) { return state === "retry" ? "retryState" : state; }
function setConn(state) {
  CONN.state = state;
  var dot = el("dot"), btn = el("conn");
  if (dot) { dot.setAttribute("data-state", state); }
  if (btn) {
    btn.setAttribute("data-state", state);
    btn.setAttribute("title", t(connKeyFor(state)));
    var label = el("conn-text");
    if (label) { label.textContent = t(connKeyFor(state)); }
  }
  show("offline", state === "offline" || state === "retry");
}

function openSSE() {
  if (S.es) { try { S.es.close(); } catch (ignored) { } S.es = null; }
  setConn(CONN.lastOk ? "connecting" : "connecting");
  /* The session cookie authenticates the stream in the normal case; a token is
     only appended when this page was opened with an explicit tokenised URL. */
  var source = new EventSource(ROUTE.events + (TOKEN ? "?t=" + encodeURIComponent(TOKEN) : ""));
  S.es = source;
  source.onopen = function () {
    S.esBackoff = 1000;
    CONN.lastOk = Date.now();
    setConn("live");
    refreshSnapshot(true);
  };
  source.onerror = function () { scheduleReconnect(); };
  CHANNELS.forEach(function (channel) {
    source.addEventListener(channel, function (event) { onFrame(channel, event.data); });
  });
  source.onmessage = function (event) { onFrame("system", event.data); };
}

/* Exponential backoff. The server advertises `retry: 3000`, but a node that is
   gone must not turn the page into a 1 Hz reconnect loop. */
function scheduleReconnect() {
  if (S.esTimer) { return; }
  if (S.es) { try { S.es.close(); } catch (ignored) { } S.es = null; }
  setConn(CONN.lastOk ? "retry" : "offline");
  var delay = Math.min(30000, S.esBackoff);
  S.esBackoff = Math.min(30000, S.esBackoff * 2);
  S.esTimer = window.setTimeout(function () { S.esTimer = null; openSSE(); }, delay);
}

function onFrame(channel, data) {
  CONN.lastOk = Date.now();
  setConn("live");
  var event = null;
  try { event = JSON.parse(String(data)); } catch (ignored) { event = null; }
  var level = event && event.level ? String(event.level) : "info";
  var message = event && event.message ? String(event.message) : String(data);
  var at = event && event.at ? event.at : null;
  var payload = (event && event.payload) || null;
  if (channel === "install") {
    addLog({
      time: at,
      level: level,
      channel: "install",
      text: message,
      phase: payload && payload.phase ? String(payload.phase) : "",
      seq: payload && payload.seq !== undefined ? Number(payload.seq) : undefined
    });
  }
  if (channel === "pairing") { refreshSnapshot(true); return; }
  queueRefresh();
}

function queueRefresh() {
  if (S.refreshTimer) { window.clearTimeout(S.refreshTimer); }
  S.refreshTimer = window.setTimeout(function () { S.refreshTimer = null; refreshSnapshot(false); }, 140);
}

function refreshSnapshot(force) {
  CONN.lastPoll = Date.now();
  return api(ROUTE.snapshot).then(function (snap) {
    CONN.lastOk = Date.now();
    if (S.es) { setConn("live"); }
    var first = !S.snap;
    S.snap = snap;
    S.clockOffset = new Date(snap.serverTime).getTime() - Date.now();
    if (first) { S.hadTunnel = liveDevices(snap).length > 0; }
    absorbTail(snap);
    if (!S.formBuilt) { buildSettingsForm(snap); }
    /* The node owns the language choice, so the first snapshot after a reload
       wins over the page default; later snapshots must not yank the UI out
       from under someone editing the form or waiting on their own change. */
    if (!S.langAdopted) {
      S.langAdopted = true;
      var saved = (snap.settings || {}).language;
      if (!S.langPending && localeKnown(saved) && saved !== S.lang) { adoptLanguage(saved); }
    }
    renderAll();
  }).catch(function (error) {
    if (!S.snap) { renderFatal(error); }
    setConn(CONN.lastOk ? "offline" : "connecting");
    if (error && error.status === 401) { toast("err", String(error.message)); }
  });
}

/* A reload must still show the installer history: the snapshot carries
   install.tail and the hub replays its backlog, so both are folded in here
   and deduped by sequence number. */
function absorbTail(snap) {
  ((snap.install && snap.install.tail) || []).forEach(function (line) {
    addLog({ time: line.at, level: line.level, channel: "install", phase: line.phase, text: line.text, seq: line.seq });
  });
  (snap.eventsBacklog || []).forEach(function (event) {
    if (event.channel !== "install") { return; }
    addLog({ time: event.at, level: event.level, channel: event.channel, text: event.message, phase: "" });
  });
}

function renderFatal(error) {
  var message = error && error.message ? String(error.message) : String(error);
  ["stats", "gauge", "toolchain", "ladder", "checklist", "pair-body", "devices", "bridge",
    "engines", "mesh", "sentinel", "ark", "drill"].forEach(function (id) {
      var slot = el(id);
      if (!slot) { return; }
      clear(slot);
      slot.appendChild(h("div", { cls: "error" }, [
        h("span", { text: t("loadFailed") }),
        h("span", { cls: "mono", text: message }),
        h("button", { cls: "btn btn--mini", text: t("reloadRetry"), onclick: "PPX.retry()" })
      ]));
    });
  setText("install-badge", t("offline"));
}

/* -------------------------------------------------------------- utilities */
function liveDevices(snap) {
  return ((snap && snap.pairedDevices) || []).filter(function (device) { return !device.revoked; });
}
function runtimeFor(snap, kind) {
  var list = snap.engines || [];
  for (var index = 0; index < list.length; index += 1) {
    if (list[index].kind === kind) { return list[index]; }
  }
  return null;
}
function enabledCount(snap) { return (snap.engines || []).filter(function (item) { return item.enabled; }).length; }
function ollamaReady(snap) {
  var list = snap.toolchain || [];
  for (var index = 0; index < list.length; index += 1) {
    if (String(list[index].name).toLowerCase().indexOf("ollama") >= 0) { return Boolean(list[index].present); }
  }
  return Boolean(snap.install && snap.install.phase === "ready");
}
function ceilingGB() {
  var hardware = S.snap && S.snap.hardware;
  if (!hardware) { return 32; }
  var value = Number(hardware.meshMemoryCeilingGB);
  if (value > 0) { return Math.max(4, Math.round(value)); }
  return Math.max(8, Math.round((Number(hardware.memoryGB) || 16) * 0.55));
}
function phaseKey(phase) {
  var text = String(phase || "idle");
  return "phase" + text.charAt(0).toUpperCase() + text.slice(1);
}
function tierLabel(tier) {
  if (tier === "flagship") { return t("tierCap"); }
  if (tier === "high") { return t("tierQuant"); }
  if (tier === "light") { return t("tierLight"); }
  return t("unknown");
}
function emptyState(key) { return h("div", { cls: "empty" }, h("span", { text: t(key) })); }
function noteLine(key) { return h("p", { cls: "field__note", text: t(key) }); }

/* ------------------------------------------------------------------- log */
function logRank(level) {
  var order = { debug: 0, info: 1, notice: 2, success: 3, warning: 4, error: 5 };
  return order[level] === undefined ? 1 : order[level];
}
function logPasses(entry) { return S.logFilter === "all" ? true : logRank(entry.level) >= logRank(S.logFilter); }
function logNode(entry) {
  var line = h("div", { cls: "line", "data-level": entry.level });
  line.appendChild(h("span", { cls: "line__t", text: clockOf(dateOf(entry.time)) }));
  line.appendChild(h("span", { cls: "line__g", text: LEVEL_GLYPH[entry.level] || "›" }));
  if (entry.phase) { line.appendChild(h("span", { cls: "line__c", text: "[" + entry.phase + "]" })); }
  line.appendChild(h("span", { cls: "line__m", text: String(entry.text) }));
  return line;
}
function seenKey(entry) {
  return entry.seq !== undefined && entry.seq !== null
    ? "seq:" + entry.seq
    : "k:" + entry.channel + ":" + String(entry.time) + ":" + String(entry.text);
}
function addLog(entry) {
  var key = seenKey(entry);
  if (S.seen[key]) { return; }
  S.seen[key] = true;
  S.entries.push(entry);
  if (S.entries.length > LOG_LIMIT) {
    S.entries.splice(0, S.entries.length - LOG_LIMIT);
    if (Object.keys(S.seen).length > LOG_LIMIT * 3) {
      var pruned = {};
      S.entries.forEach(function (kept) { pruned[seenKey(kept)] = true; });
      S.seen = pruned;
    }
  }
  var body = el("log");
  if (!body || S.step !== 1 || !logPasses(entry)) { return; }
  var placeholder = body.querySelector(".empty");
  if (placeholder) { body.removeChild(placeholder); }
  body.appendChild(logNode(entry));
  while (body.children.length > LOG_LIMIT) { body.removeChild(body.firstChild); }
  if (S.autoScroll) { body.scrollTop = body.scrollHeight; }
  setText("logcount", S.entries.length + " " + t("logLines"));
}
function rebuildLog() {
  var body = el("log");
  if (!body) { return; }
  clear(body);
  var shown = 0;
  S.entries.forEach(function (entry) {
    if (!logPasses(entry)) { return; }
    shown += 1;
    body.appendChild(logNode(entry));
  });
  if (!shown) { body.appendChild(emptyState("logEmpty")); }
  if (S.autoScroll) { body.scrollTop = body.scrollHeight; }
  setText("logcount", S.entries.length + " " + t("logLines"));
}
function onLogScroll() {
  var body = el("log");
  if (!body) { return; }
  var gap = body.scrollHeight - body.scrollTop - body.clientHeight;
  S.autoScroll = gap <= 24;
  show("lockbtn", !S.autoScroll);
}

/* ------------------------------------------------------------ top / rail */
function renderTop() {
  var snap = S.snap, node = snap.node || {}, hardware = snap.hardware || {}, install = snap.install || {};
  setText("node-name", node.displayName || "POPOPX Node");
  setText("node-ref", String(node.version || snap.version || "") + " · schema " + String(node.schemaRevision || "?"));
  setText("chip-mem", String(hardware.shortLabel || ((hardware.chipName || "?") + " · " + String(hardware.memoryGB || "?") + " GB")));
  el("chip-mem").setAttribute("title", String(hardware.serialMasked || ""));
  setText("serial-ref", "#" + String(node.nodeId || "").slice(0, 8));
  setText("foot-ref", "node " + String(node.nodeId || "") + " · " + String(snap.consoleURL || ""));
  var badge = el("install-badge");
  badge.textContent = t(phaseKey(install.phase));
  badge.className = "tag " + (install.phase === "ready" ? "tag--ok"
    : install.phase === "failed" ? "tag--bad" : install.running ? "tag--accent" : "tag--off");
}

var RAIL_ICON = { done: "done", run: "run", wait: "wait", todo: "todo" };
function setRail(number, status) {
  var btn = el("rail-" + number);
  if (btn) { btn.setAttribute("data-status", status); }
  var slot = el("railbadge-" + number);
  if (slot) { clear(slot); slot.appendChild(svgIcon(RAIL_ICON[status] || "todo", 16)); }
}
function renderRail() {
  var snap = S.snap, install = snap.install || {}, offer = snap.pairing;
  var devices = liveDevices(snap);
  setRail(1, install.phase === "ready" ? "done" : install.running ? "run" : install.phase === "failed" ? "wait" : "todo");
  setRail(2, devices.length ? "done"
    : !offer ? "run"
      : new Date(offer.expiresAt).getTime() < nodeNow() ? "wait" : "todo");
  setRail(3, enabledCount(snap) > 0 ? "done" : "todo");
  // Step four's badge is the one that should pull an operator back to the page: a
  // proposal is only actionable while its receipt is alive.
  var privacy = snap.privacy || {};
  setRail(4, pvPendingCards().length ? "wait"
    : (privacy.calendarAllowed || privacy.workspaceReadAllowed || privacy.workspaceWriteAllowed) ? "done" : "todo");
  // Step five reads the switches from the saved document, and the *reachability* from the
  // last `/v1/tools/*/status` fetch (`S.hub`). A switch that has no target behind it is off
  // inside the engine even while it is ticked here, which is exactly what the panel's own
  // 「被拒绝 / refused」 rows say, so the badge is allowed to be optimistic and the rows are not.
  setRail(5, hvPendingCards().length ? "wait" : hvAnyOn() ? "done" : "todo");
}

/* -------------------------------------------------------------- step one */
function statCard(key, value, note, small, ltr) {
  return h("div", { cls: "stat" }, [
    h("span", { cls: "stat__k", text: t(key) }),
    h("span", { cls: "stat__v" + (small ? " stat__v--sm" : ""), text: value, dir: ltr ? "ltr" : null }),
    note ? h("span", { cls: "stat__n", text: note }) : null
  ]);
}
function renderStats() {
  var snap = S.snap, hardware = snap.hardware || {}, load = snap.load || {}, plan = snap.plan || {};
  var slot = el("stats");
  clear(slot);
  slot.appendChild(statCard("chip", String(hardware.chipName || t("unknown")), String(hardware.modelIdentifier || ""), true));
  slot.appendChild(statCard("cores",
    String(hardware.performanceCoreCount || 0) + "P · " + String(hardware.efficiencyCoreCount || 0) + "E",
    t("coresNote") + " · " + String(hardware.logicalCPUCount || 0)));
  slot.appendChild(statCard("mem", String(hardware.memoryGB || 0) + " GB", bytes(hardware.memoryTotal && hardware.memoryTotal.bytes), true));
  slot.appendChild(statCard("freeDisk", bytes(hardware.freeDisk && hardware.freeDisk.bytes),
    t("freeDiskNote") + " " + bytes(hardware.totalDisk && hardware.totalDisk.bytes)));
  slot.appendChild(statCard("tier", tierLabel(hardware.tier || plan.tier), String(plan.videoPrecision || ""), true));
  slot.appendChild(statCard("cpu", fmt(load.cpuLoadPercent, 0) + " %",
    t("processes") + " " + String(load.activeProcessCount || 0) + " · " + t("pressure") + " " + t(String(load.memoryPressure || "nominal"))));
}

var SVG_NS = "http://www.w3.org/2000/svg";
function svgShape(name, attrs) {
  var node = document.createElementNS(SVG_NS, name);
  Object.keys(attrs || {}).forEach(function (key) { node.setAttribute(key, String(attrs[key])); });
  return node;
}
function buildGauge() {
  var slot = el("gauge");
  clear(slot);
  var svg = svgShape("svg", { viewBox: "0 0 120 120", role: "img", "aria-label": t("memTitle") });
  var innerArc = svgShape("circle", {
    class: "gauge__ring gauge__arc", cx: 60, cy: 60, r: 42,
    "stroke-dasharray": 263.9, "stroke-dashoffset": 263.9, transform: "rotate(-90 60 60)"
  });
  var outerArc = svgShape("circle", {
    class: "gauge__ring gauge__arc--outer", cx: 60, cy: 60, r: 54,
    "stroke-dasharray": 339.3, "stroke-dashoffset": 339.3, transform: "rotate(-90 60 60)"
  });
  [svgShape("circle", { class: "gauge__ring gauge__bg", cx: 60, cy: 60, r: 54 }),
    outerArc,
    svgShape("circle", { class: "gauge__ring gauge__bg", cx: 60, cy: 60, r: 42 }),
    innerArc].forEach(function (node) { svg.appendChild(node); });
  slot.appendChild(h("div", { cls: "gauge" }, [
    svg,
    h("div", { cls: "gauge__label" }, [
      h("span", { cls: "gauge__pct", id: "gauge-pct" }, "0%"),
      h("span", { cls: "gauge__cap", id: "gauge-cap" }, t("loadingShort")),
      h("span", { cls: "gauge__val", id: "gauge-val" }, "")
    ])
  ]));
  S.gauge = { inner: innerArc, outer: outerArc };
}
function renderGauge() {
  var snap = S.snap, hardware = snap.hardware || {}, load = snap.load || {}, plan = snap.plan || {};
  if (!S.gauge || !el("gauge-pct")) { buildGauge(); }
  var total = Number(hardware.memoryTotal && hardware.memoryTotal.bytes) || 1;
  var used = Number(load.memoryUsed && load.memoryUsed.bytes) || 0;
  var share = Math.max(0, Math.min(1, used / total));
  var resident = Math.max(0, Math.min(1, (Number(plan.expectedResidentGB) || 0) / (Number(hardware.memoryGB) || 1)));
  S.gauge.inner.setAttribute("stroke-dashoffset", String(263.9 * (1 - share)));
  S.gauge.outer.setAttribute("stroke-dashoffset", String(339.3 * (1 - resident)));
  setText("gauge-pct", Math.round(share * 100) + "%");
  setText("gauge-cap", t("usedOf") + " " + bytes(total));
  setText("gauge-val", bytes(used) + " · " + t("thResident") + " " + String(plan.expectedResidentGB || 0) + " GB");
}
function renderToolchain() {
  var list = (S.snap && S.snap.toolchain) || [];
  var slot = el("toolchain");
  clear(slot);
  if (!list.length) { slot.appendChild(emptyState("toolchainEmpty")); return; }
  list.forEach(function (probe) {
    var pill = h("span", { cls: "pill" + (probe.present ? "" : " is-missing"), title: anon(probe.resolvedPath || "") });
    pill.appendChild(h("span", { cls: "pill__led" }));
    pill.appendChild(h("span", { text: String(probe.name || "?") }));
    if (probe.versionLine) { pill.appendChild(h("span", { cls: "pill__ver", text: String(probe.versionLine).slice(0, 34) })); }
    pill.appendChild(h("span", { cls: "tag " + (probe.present ? "tag--ok" : "tag--bad"), text: probe.present ? t("present") : t("missing") }));
    slot.appendChild(pill);
  });
}
var LADDER = [
  { tier: "flagship", band: ">= 96 GB", llm: "qwen3.8:27b-q8_0", video: "ltx-2.5 · BF16", policy: "heavyLocal" },
  { tier: "high", band: "48 - 95 GB", llm: "qwen3.8:27b-q4_k_m", video: "ltx-2.5-mlx-8bit", policy: "heavyLocal" },
  { tier: "light", band: "< 48 GB", llm: "qwen3.8:9b-q4_k_m", video: "ltx-2.5-mlx-4bit", policy: "heavyMesh" }
];
function renderLadder() {
  var snap = S.snap, plan = snap.plan || {}, hardware = snap.hardware || {};
  var slot = el("ladder");
  clear(slot);
  var head = document.createElement("tr");
  ["thBand", "thLLM", "thVideo", "thResident", "thNote"].forEach(function (key) { head.appendChild(h("th", { text: t(key) })); });
  var thead = document.createElement("thead");
  thead.appendChild(head);
  slot.appendChild(thead);
  var body = document.createElement("tbody");
  LADDER.forEach(function (row) {
    var active = String(plan.tier || hardware.tier || "") === row.tier;
    var tr = document.createElement("tr");
    if (active) { tr.className = "is-active"; }
    tr.appendChild(h("td", { cls: "cell-strong", text: row.band }));
    tr.appendChild(h("td", { text: active ? String(plan.llmRef || row.llm) + " · " + String(plan.llmQuantization || "") : row.llm }));
    tr.appendChild(h("td", { text: active ? String(plan.videoRef || "") + " · " + String(plan.videoPrecision || "") : row.video }));
    tr.appendChild(h("td", { text: active ? String(plan.expectedResidentGB || 0) + " GB" : "—" }));
    var policy = active ? (plan.routeHeavyVideoToMesh ? "heavyMesh" : "heavyLocal") : row.policy;
    tr.appendChild(h("td", {}, h("span", { cls: "tag " + (policy === "heavyMesh" ? "tag--warn" : "tag--ok"), text: t(policy) })));
    body.appendChild(tr);
  });
  slot.appendChild(body);
  setText("plan-llm", String(plan.llmRef || "—"));
  setText("plan-note", plan.rationale ? t("planNote") + " · " + String(plan.rationale) : t("noPlan"));
  if (plan.ollamaModelPull) { S.copyable.pull = String(plan.ollamaModelPull); }
  renderModelPicker();
  renderModelCard();
}
function modelById(id) {
  var list = (MODELS && MODELS.models) || [];
  for (var index = 0; index < list.length; index += 1) { if (list[index].id === id) { return list[index]; } }
  return null;
}
/// Matches a reference the node resolved, which may carry a tag the catalog does
/// not know (`inkling-2-mini:q4_k_m` from `config/model_refs.json`), so the base
/// model name is the fallback key.
function modelByRef(ref) {
  var list = (MODELS && MODELS.models) || [];
  var base = String(ref || "").split(":")[0];
  for (var index = 0; index < list.length; index += 1) {
    if (list[index].ref === ref || String(list[index].ref).split(":")[0] === base) { return list[index]; }
  }
  return null;
}
function admissionKey(model, memoryGB) {
  if (memoryGB >= model.co) { return "coResident"; }
  if (memoryGB >= model.rec) { return "recommended"; }
  if (memoryGB > model.swap) { return "constrained"; }
  return "swapWarning";
}
function admissionLabel(key) {
  var list = (MODELS && MODELS.admission) || [];
  var field = { zh: "zh", zhHant: "hant" }[catalogFor(S.lang)] || "en";
  for (var index = 0; index < list.length; index += 1) {
    if (list[index].key === key) { return String(list[index][field] || list[index].en || key); }
  }
  return key;
}
function renderModelPicker() {
  var select = el("model-select");
  if (!select) { return; }
  var snap = S.snap, plan = snap.plan || {}, hardware = snap.hardware || {}, settings = snap.settings || {};
  var memoryGB = Number(hardware.memoryGB) || 0;
  var pinned = String(settings.llmModelOverride || "");
  var list = (MODELS && MODELS.models) || [];
  clear(select);
  select.appendChild(h("option", { value: "", text: t("modelDefault") + (pinned ? "" : "  ·  " + String(plan.llmRef || "")) }));
  list.forEach(function (model) {
    var label = model.name + " · " + model.quant + " · ~" + (Number(model.weight) + Number(model.ctx)) + " GB";
    select.appendChild(h("option", { value: String(model.id), text: label }));
  });
  // The pin is normally an id, but an owner who edited settings.json by hand may
  // have written the tagged reference instead, so both forms select the row.
  select.value = (modelById(pinned) || modelByRef(pinned) || {}).id || "";
  var live = el("model-live");
  var active = modelByRef(plan.llmRef);
  clear(live);
  if (!memoryGB) { setText("model-note", t("noPlan")); el("model-copy").hidden = true; return; }
  if (!active) {
    // A pin the catalog does not know. The node still runs it, so the pull command
    // stays copyable and the note says plainly that no estimate exists for it.
    if (pinned) { live.appendChild(h("span", { cls: "tag tag--accent", text: t("modelPinnedNote") })); }
    setText("model-note", t("modelUnknown"));
    S.modelPull = String(plan.ollamaModelPull || "");
    var ghost = el("model-copy");
    ghost.hidden = !S.modelPull;
    ghost.textContent = t("modelCopyPull");
    return;
  }
  var verdict = admissionKey(active, memoryGB);
  var tagClass = verdict === "swapWarning" ? "tag--bad" : (verdict === "constrained" ? "tag--warn" : "tag--ok");
  live.appendChild(h("span", { cls: "tag " + tagClass, text: t("modelAdmission") + " · " + admissionLabel(verdict) }));
  live.appendChild(h("span", { cls: "tag", text: t("modelResident") + " · " + active.weight + " + " + active.ctx + " ≈ " + (Number(active.weight) + Number(active.ctx)) + " GB" }));
  if (pinned) { live.appendChild(h("span", { cls: "tag tag--accent", text: t("modelPinnedNote") })); }
  var note = snapshotField(active, "note");
  if (verdict === "swapWarning") { note = note + " · " + t("modelSwapWarn"); }
  if (active.hint) { note = note + " · " + t("modelGguf") + " " + active.hint; }
  setText("model-note", note);
  S.modelPull = String(plan.ollamaModelPull || active.pull || "");
  var copy = el("model-copy");
  copy.hidden = false;
  copy.textContent = t("modelCopyPull");
}
/* The model card's copy travels as Zh/En pairs on the snapshot. `zh-Hant` is this
   page's own Simplified column elsewhere, so a Chinese reader keeps Chinese here
   too rather than dropping to English for a dynamic row. */
function modelText(object, base) {
  if (!object) { return ""; }
  var catalog = catalogFor(S.lang);
  if (catalog === "zh" || catalog === "zhHant") { return String(object[base + "Zh"] || object[base + "En"] || ""); }
  return String(object[base + "En"] || object[base + "Zh"] || "");
}
function modelPullRunning(pull) {
  return Boolean(pull) && (pull.state === "pulling" || pull.state === "verifying");
}
function stopModelPoll() {
  if (S.modelTimer) { window.clearInterval(S.modelTimer); S.modelTimer = null; }
}
/* While a pull is running the snapshot's own cadence is too slow and too wide:
   only the pull card changes, so poll the one route and repaint the one card.
   The moment the daemon settles, take a full snapshot so the mode headline and
   the readiness switch flip together with the model that just landed. */
function startModelPoll() {
  if (S.modelTimer) { return; }
  S.modelTimer = window.setInterval(function () {
    api(ROUTE.modelControl, { method: "POST", json: { verb: "status" } }).then(function (report) {
      var pull = (report && report.pull) || {};
      if (S.snap && S.snap.model) { S.snap.model.pull = pull; }
      renderModelCard();
      if (!modelPullRunning(pull)) { stopModelPoll(); refreshSnapshot(true); }
    }).catch(function () { stopModelPoll(); });
  }, 2000);
}
function renderModelCard() {
  var tag = el("model-mode-tag");
  if (!tag) { return; }
  var card = (S.snap && S.snap.model) || {}, mode = card.mode || {}, pull = card.pull || {};
  var lite = mode.mode === "lightweight";
  var health = String(mode.health || "warn");
  tag.className = "tag " + (health === "ok" ? "tag--ok" : (health === "off" ? "tag--off" : "tag--warn"));
  tag.textContent = t("modelMode") + " · " + (lite ? t("modelModeLite") : (mode.modelReady ? t("modelModeEnhanced") : t("modelModeNoModel")));
  setText("model-mode-head", modelText(mode, "headline"));
  var features = el("model-features");
  if (features) {
    clear(features);
    (card.features || []).forEach(function (row) {
      var enabled = row.enabled !== false;
      var chip = h("span", { cls: "tag " + (enabled ? "tag--ok" : "tag--off"), text: (enabled ? "✓ " : "× ") + modelText(row, "title") });
      chip.setAttribute("title", modelText(row, "detail"));
      features.appendChild(chip);
    });
  }
  var running = modelPullRunning(pull);
  show("model-barwrap", running);
  var bar = el("model-bar");
  if (bar) { bar.style.width = String(Math.max(0, Math.min(100, Number(pull.percent) || 0))) + "%"; }
  show("model-cancel-btn", running);
  var pullBtn = el("model-pull-btn");
  if (pullBtn) { pullBtn.classList.toggle("is-disabled", running); }
  setText("model-pull-label", running ? t("modelPulling") : t("modelPullBtn"));
  setText("model-lite-label", lite ? t("modelLiteOff") : t("modelLiteOn"));
  var note;
  if (running) {
    note = t("modelProgress") + " · " + String(Math.round(Number(pull.percent) || 0)) + "%";
    if (pull.totalBytes) {
      note += " · " + bytes(Number(pull.completedBytes) || 0) + " / " + bytes(Number(pull.totalBytes));
    }
    if (pull.status) { note += " · " + String(pull.status); }
  } else if (pull.state === "ready") {
    note = t("modelReadyLabel") + " · " + String(pull.modelRef || "");
    if (pull.totalBytes) { note += " · " + bytes(Number(pull.totalBytes)); }
  } else if (pull.state === "failed" || pull.state === "refused" || pull.state === "cancelled") {
    note = t("modelFailed") + " · " + String(pull.detail || pull.status || "");
  } else {
    note = modelText(card, "guidance");
  }
  setText("model-pull-note", note);
  if (running) { startModelPoll(); } else { stopModelPoll(); }
}
var STATE_ICON = { pending: "todo", running: "run", done: "done", skipped: "todo", failed: "wait" };
function renderChecklist() {
  var install = (S.snap && S.snap.install) || {};
  var steps = install.steps || [];
  var slot = el("checklist");
  clear(slot);
  if (!steps.length) { slot.appendChild(emptyState("stepsEmpty")); return; }
  steps.forEach(function (step) {
    var state = String(step.state || "pending");
    var li = h("li", { "data-state": state });
    li.appendChild(h("span", { cls: "checklist__ico" }, svgIcon(STATE_ICON[state] || "todo", 18)));
    var text = h("div", { cls: "checklist__body" });
    text.appendChild(h("span", { cls: "checklist__title", text: snapshotField(step, "title") || step.id }));
    if (step.detail) { text.appendChild(h("span", { cls: "checklist__detail", text: String(step.detail) })); }
    if (state === "running") {
      var bar = h("div", { cls: "checklist__bar" });
      var fill = h("i");
      fill.style.width = Math.round(Math.max(0, Math.min(1, Number(step.progress) || 0)) * 100) + "%";
      bar.appendChild(fill);
      text.appendChild(bar);
    }
    li.appendChild(text);
    slot.appendChild(li);
  });
}
function renderDeployControls() {
  var install = (S.snap && S.snap.install) || {};
  var running = Boolean(install.running);
  el("btn-deploy").hidden = running;
  show("btn-cancel", running);
  var text;
  if (running) {
    text = t("installing") + " · " + Math.round(Math.max(0, Math.min(1, Number(install.progress) || 0)) * 100) + "%";
  } else if (install.phase === "ready") {
    text = t("installDone");
  } else if (install.phase === "failed") {
    text = t("installFailedWhy") + " · " + String(install.lastError || t("unknown"));
  } else if (install.phase === "cancelled") {
    text = t("phaseCancelled") + " · " + t("idleHint");
  } else {
    text = t("idleHint");
  }
  setText("deploy-hint", text);
  var logSlot = el("log");
  if (logSlot && !logSlot.firstChild) { logSlot.appendChild(emptyState("logEmpty")); }
}

/* -------------------------------------------------------------- step two */
var PAIR_VIEW = { name: "", code: "" };
function renderPairing() {
  var snap = S.snap;
  var slot = el("pair-body");
  var root = el("pair-root");
  var offer = snap.pairing;
  var devices = liveDevices(snap);
  var badge = el("pair-badge");
  /* A code the owner explicitly asked for outranks the bound-device pane:
     minting a second phone's QR must not require revoking the first phone. */
  var showQR = Boolean(offer) && PAIR_VIEW.name === "qr";
  if (devices.length && !showQR) {
    if (!root.classList.contains("is-done")) {
      root.classList.add("is-done");
    }
    S.hadTunnel = true;
    badge.className = "tag tag--ok";
    badge.textContent = t("paired");
    if (offer && offer.nodePublicKey) { S.copyable.pubkey = String(offer.nodePublicKey); }
    if (offer && offer.pairingLink) { S.copyable.link = String(offer.pairingLink); }
    if (PAIR_VIEW.name !== "done") {
      clear(slot);
      renderPairingDiag(offer);
      var first = devices[0];
      var firstKey = first.fingerprint ? String(first.fingerprint) : String(first.publicKey || "").slice(0, 22);
      slot.appendChild(h("div", { cls: "pair-success" }, [
        h("div", { cls: "pair-success__title" }, [svgIcon("done", 20), h("span", { text: t("tunnel") })]),
        h("p", { cls: "dim", text: t("tunnelSub") }),
        h("div", { cls: "chip mono" }, String(first.label || t("unknown")) + " · " + firstKey),
        h("p", { cls: "field__note", text: t("pairHint") }),
        h("div", { cls: "btn-row" }, [
          offer && offer.nodePublicKey ? h("button", { cls: "btn btn--ghost", text: t("copyPubkey"), onclick: "PPX.copyThis('pubkey')" }) : null
        ])
      ]));
      PAIR_VIEW.name = "done";
    }
    return;
  }
  S.hadTunnel = devices.length > 0;
  root.classList.remove("is-done");
  if (!offer) {
    badge.className = "tag tag--off";
    badge.textContent = t("daemonStarting");
    if (PAIR_VIEW.name !== "none") {
      clear(slot);
      PAIR_VIEW.name = "none";
      PAIR_VIEW.code = "";
      renderPairingDiag(null);
      slot.appendChild(emptyState("noPairing"));
    }
    return;
  }
  S.copyable.pubkey = String(offer.nodePublicKey || "");
  if (offer.pairingLink) { S.copyable.link = String(offer.pairingLink); }
  var expired = new Date(offer.expiresAt).getTime() < nodeNow();
  badge.className = "tag " + (offer.used ? "tag--accent" : expired ? "tag--bad" : "tag--ok");
  badge.textContent = offer.used ? t("used") : expired ? t("expired") : t("oneTime");
  var code = String(offer.code || "");
  if (PAIR_VIEW.name !== "qr" || PAIR_VIEW.code !== code) {
    clear(slot);
    PAIR_VIEW.name = "qr";
    PAIR_VIEW.code = code;
    var image = document.createElement("img");
    image.id = "qr-img";
    image.setAttribute("alt", t("qr"));
    image.addEventListener("error", function () { renderQRFallback(); });
    slot.appendChild(h("div", { cls: "qr-box" }, h("div", { cls: "qr-wrap", id: "qr-slot" }, [
      image,
      h("span", { cls: "mute", id: "qr-state", text: t("qrLoading") })
    ])));
    slot.appendChild(h("div", { cls: "btn-row" }, [
      h("span", { cls: "countdown", id: "pair-countdown", text: "" }),
      h("button", { cls: "btn btn--mini", text: t("copyLink"), onclick: "PPX.copyThis('link')" })
    ]));
    slot.appendChild(h("div", { cls: "stack" }, [
      valueBlock("link", offer.pairingLink),
      h("p", { cls: "field__note", text: t("pairLinkNote") }),
      h("p", {
        cls: "field__note",
        text: t("expiry") + " · " + stampOf(dateOf(offer.issuedAt)) + " → " + stampOf(dateOf(offer.expiresAt)) +
          " · " + (offer.oneTime ? t("oneTime") : "")
      }),
      devices.length ? h("p", { cls: "field__note", text: t("pairHint") }) : null
    ]));
    renderPairingDiag(offer);
    loadQR(code);
  }
  updatePairCountdown();
}
/* The raw credential belongs to the developer drawer and nowhere else on the page:
   the signed code and the daemon link both carry the signalling queue address, and
   the drawer body stays hidden until the owner opens it. */
function renderPairingDiag(offer) {
  var host = el("pair-diag");
  if (!host) { return; }
  clear(host);
  if (!offer) {
    S.copyable.code = "";
    S.copyable.uri = "";
    S.copyable.link = "";
    host.appendChild(h("p", { cls: "field__note", text: t("pairDiagEmpty") }));
    return;
  }
  S.copyable.code = String(offer.code || "");
  S.copyable.uri = String(offer.invitationURI || "");
  S.copyable.pubkey = String(offer.nodePublicKey || "");
  S.copyable.link = String(offer.pairingLink || "");
  host.appendChild(valueBlock("code", offer.code));
  host.appendChild(valueBlock("uri", offer.invitationURI));
  host.appendChild(valueBlock("pubkey", offer.nodePublicKey));
}
function loadQR(code) {
  var image = el("qr-img");
  if (!image) { return; }
  image.addEventListener("load", function () {
    var state = el("qr-state");
    if (state) { state.textContent = t("qr"); }
  });
  /* The generate endpoint already answered with the SVG for this exact offer,
     so paint those bytes directly; the PNG route stays the fallback for a page
     that reloaded (or a build whose SVG emitter refused). */
  if (S.qrSVG && S.qrSVG.code === code && S.qrSVG.svg) {
    image.src = "data:image/svg+xml;charset=utf-8," + encodeURIComponent(S.qrSVG.svg);
    return;
  }
  var params = new URLSearchParams();
  if (TOKEN) { params.set("t", TOKEN); }
  params.set("size", "512");
  params.set("v", hashKey(code));
  image.src = ROUTE.pairingQR + "?" + params.toString();
}
function renderQRFallback() {
  var slot = el("qr-slot");
  if (!slot) { return; }
  clear(slot);
  slot.appendChild(h("div", { cls: "error" }, [
    h("span", { text: t("qrLoadFailed") }),
    h("span", { text: t("noQR") }),
    h("button", { cls: "btn btn--mini", text: t("qrRetry"), onclick: "PPX.qrRetry()" })
  ]));
}
function valueBlock(name, value) {
  var labelKey = name === "link" ? "pairLink" : name === "code" ? "code" : name === "uri" ? "uri" : "pubkey";
  var buttonKey = name === "link" ? "copyLink" : name === "code" ? "copyCode" : name === "uri" ? "copyURI" : "copyPubkey";
  return h("div", { cls: "stack" }, [
    h("span", { cls: "field__label", text: t(labelKey) }),
    h("div", { cls: "code", text: String(value || "—") }),
    h("button", { cls: "btn btn--mini", text: t(buttonKey), onclick: "PPX.copyThis('" + name + "')" })
  ]);
}
function updatePairCountdown() {
  if (!S.snap || S.step !== 2 || PAIR_VIEW.name !== "qr") { return; }
  var offer = S.snap.pairing;
  var node = el("pair-countdown");
  if (!offer || !node) { return; }
  var remaining = Math.round((new Date(offer.expiresAt).getTime() - nodeNow()) / 1000);
  if (remaining <= 0) {
    node.textContent = t("expired");
    node.classList.add("is-out");
    if (PAIR_VIEW.name === "qr" && !S.expiredRendered) { S.expiredRendered = true; renderPairing(); }
    return;
  }
  S.expiredRendered = false;
  node.classList.remove("is-out");
  node.textContent = t("expiry") + " " + zero2(Math.floor(remaining / 60)) + ":" + zero2(remaining % 60);
}
function renderDevices() {
  var devices = (S.snap && S.snap.pairedDevices) || [];
  var slot = el("devices");
  clear(slot);
  setText("devices-count", String(devices.filter(function (item) { return !item.revoked; }).length));
  if (!devices.length) { slot.appendChild(emptyState("devicesEmpty")); return; }
  var table = h("table", { cls: "table table--rows" });
  var head = document.createElement("tr");
  ["devices", "deviceFingerprint", "pairedAt", "statusCol", "revoke"].forEach(function (key) { head.appendChild(h("th", { text: t(key) })); });
  var thead = document.createElement("thead");
  thead.appendChild(head);
  table.appendChild(thead);
  var body = document.createElement("tbody");
  devices.forEach(function (device) {
    var row = document.createElement("tr");
    row.appendChild(h("td", {}, [
      h("div", { cls: "cell-strong", text: String(device.label || t("unknown")) }),
      device.deviceModel ? h("div", { cls: "mute", text: String(device.deviceModel) }) : null
    ]));
    var fingerprint = device.fingerprint ? String(device.fingerprint) : String(device.publicKey || "").slice(0, 16);
    row.appendChild(h("td", { cls: "mono mute", title: String(device.publicKey || ""), text: fingerprint }));
    row.appendChild(h("td", { text: stampOf(dateOf(device.pairedAt)) + " · " + relTime(dateOf(device.pairedAt)) }));
    /* "online" is derived, not latched: a device that has not written to the
       node within two minutes is shown offline even if its tunnel still exists. */
    var lastSeen = device.lastSeenAt ? new Date(device.lastSeenAt).getTime() : 0;
    var online = !device.revoked && lastSeen > 0 && (nodeNow() - lastSeen) <= 120000;
    row.appendChild(h("td", {}, h("span", {
      cls: "tag " + (device.revoked ? "tag--bad" : online ? "tag--ok" : "tag--off"),
      text: device.revoked ? t("revokedRow") : online ? t("devOnline") : t("devOffline")
    })));
    row.appendChild(h("td", {}, device.revoked
      ? h("span", { cls: "mute", text: "—" })
      : h("button", {
          cls: "btn btn--mini" + (S.pendingRevoke === device.publicKey ? " is-armed" : ""),
          text: S.pendingRevoke === device.publicKey ? t("revokeConfirm") : t("revoke"),
          "data-key": String(device.publicKey || ""),
          onclick: "PPX.revokeDevice(this)"
        })));
    body.appendChild(row);
  });
  table.appendChild(body);
  slot.appendChild(table);
}
function renderBridge() {
  var bridge = (S.snap && S.snap.bridge) || {};
  var keys = {
    stopped: "daemonStopped", starting: "daemonStarting", running: "daemonRunning",
    degraded: "daemonDegraded", missingBinary: "daemonMissing"
  };
  var tag = el("daemon-tag");
  tag.textContent = t(keys[String(bridge.daemon || "stopped")] || "daemonStopped");
  tag.className = "tag " + (bridge.daemon === "running" ? "tag--ok" : bridge.daemon === "degraded" ? "tag--warn" : "tag--bad");
  var slot = el("bridge");
  clear(slot);
  slot.appendChild(statCard("wsOn", bridge.websocketConnected ? t("yes") : t("no"), t(bridge.websocketConnected ? "wsOn" : "wsOff"), true));
  slot.appendChild(statCard("accepted", String(bridge.acceptedCommands || 0), t("rejected") + " " + String(bridge.rejectedCommands || 0)));
  slot.appendChild(statCard("delivered", String(bridge.deliveredResults || 0), t("outbox") + " " + String(bridge.outboxDepth || 0)));
  slot.appendChild(statCard("uptime", dur(bridge.uptimeSeconds), "port " + String(bridge.controlPort || ""), true, true));
  setText("bridge-binary", bridge.binaryPath
    ? t("daemonPath") + " · " + anon(String(bridge.binaryPath)) + (bridge.lastError ? " · " + t("bridgeErr") + " · " + String(bridge.lastError) : "")
    : bridge.lastError ? t("bridgeErr") + " · " + String(bridge.lastError) : "");
  setText("bridge-install", bridge.binaryPath ? "" : t("daemonInstall"));
}

/* ------------------------------------------------------------- step three */
function renderEngines() {
  var snap = S.snap;
  var slot = el("engines");
  var descriptors = (snap.descriptors || []).slice().sort(function (a, b) { return (a.order || 0) - (b.order || 0); });
  var badge = el("engines-badge");
  badge.textContent = enabledCount(snap) + " / " + (descriptors.length || 10) + " " + t("enginesBadge");
  badge.className = "tag " + (enabledCount(snap) ? "tag--ok" : "tag--off");
  if (!descriptors.length) {
    clear(slot);
    slot.appendChild(emptyState("enginesLoading"));
    S.engineKeys = "";
    return;
  }
  var signature = descriptors.map(function (item) { return item.kind; }).join(",") + "|" + S.lang;
  if (signature === S.engineKeys && S.engineRows.length === descriptors.length) {
    descriptors.forEach(function (descriptor, index) {
      updateEngineRow(S.engineRows[index], descriptor, runtimeFor(snap, descriptor.kind), snap);
    });
    return;
  }
  clear(slot);
  S.engineRows = [];
  descriptors.forEach(function (descriptor) {
    var row = buildEngineRow(descriptor);
    S.engineRows.push(row);
    slot.appendChild(row.root);
    updateEngineRow(row, descriptor, runtimeFor(snap, descriptor.kind), snap);
  });
  S.engineKeys = signature;
}
function buildEngineRow(descriptor) {
  var toggle = h("button", {
    cls: "lg-switch", role: "switch", tabindex: "0", "aria-checked": "false",
    "data-kind": String(descriptor.kind || ""), onclick: "PPX.toggleEngine(this)"
  }, switchParts());
  toggle.addEventListener("keydown", function (event) {
    if (event.key === "Enter" || event.key === " ") { event.preventDefault(); toggle.click(); }
  });
  var icon = h("span", { cls: "engine__ico" });
  var name = h("span", { cls: "engine__name" });
  var alt = h("span", { cls: "engine__alt" });
  var tagline = h("span", { cls: "engine__tag" });
  var counters = h("div", { cls: "engine__meta" });
  var extras = h("div", { cls: "engine__foot" });
  var root = h("article", { cls: "engine" }, [
    h("div", { cls: "engine__top" }, [icon, h("div", { cls: "engine__id" }, [name, alt, tagline])]),
    counters,
    extras,
    h("div", { cls: "engine__foot" }, [toggle, h("span", { cls: "engine__ref", text: String(descriptor.kind || "") })])
  ]);
  return {
    root: root, icon: icon, name: name, alt: alt, tagline: tagline,
    counters: counters, extras: extras, toggle: toggle, kind: String(descriptor.kind || "")
  };
}
function updateEngineRow(row, descriptor, runtime, snap) {
  var state = runtime || {
    enabled: false, busy: false, runs: 0, failures: 0,
    artifactsProduced: 0, lastRunAt: null, lastSummary: null, lastDurationMs: null
  };
  clear(row.icon);
  row.icon.appendChild(svgIcon(SYMBOL_ICON[String(descriptor.symbolName)] || "shield", 30));
  row.name.textContent = snapshotField(descriptor, "title") || String(descriptor.kind || "");
  row.alt.textContent = uiIsChinese() ? String(descriptor.titleEn || "") : String(descriptor.titleZh || "");
  row.tagline.textContent = snapshotField(descriptor, "tagline");
  row.toggle.setAttribute("aria-checked", state.enabled ? "true" : "false");
  row.toggle.setAttribute("aria-label", row.name.textContent);
  row.root.classList.toggle("is-on", Boolean(state.enabled));
  row.root.classList.toggle("is-busy", Boolean(state.busy));
  clear(row.counters);
  [
    [t("runs"), String(state.runs || 0)],
    [t("failures"), String(state.failures || 0)],
    [t("artifacts"), String(state.artifactsProduced || 0)],
    [t("lastRun"), state.lastRunAt ? stampOf(dateOf(state.lastRunAt)) : t("never")],
    [state.busy ? t("busyNow") : t("idleNow"), state.lastDurationMs ? fmt(state.lastDurationMs, 0) + " ms" : ""]
  ].forEach(function (pair) {
    if (pair[1] === "") { return; }
    row.counters.appendChild(h("span", {}, [pair[0] + " ", h("i", { text: pair[1] })]));
  });
  clear(row.extras);
  (descriptor.requires || []).forEach(function (item) {
    row.extras.appendChild(h("span", { cls: "tag", text: t("requires") + " " + String(item) }));
  });
  if (descriptor.deterministic) { row.extras.appendChild(h("span", { cls: "tag tag--accent", text: t("deterministicFlag") })); }
  var needsModels = (descriptor.requires || []).some(function (item) { return String(item).indexOf("ollama") >= 0; });
  if (needsModels && !ollamaReady(snap)) { row.extras.appendChild(h("span", { cls: "tag tag--warn", text: t("needsModels") })); }
  if (state.lastSummary) { row.extras.appendChild(h("span", { cls: "mute", text: String(state.lastSummary).slice(0, 80) })); }
}

/* ---------------------------------------------------- execution receipts */
/* Read-only history of direct engine calls (console, paired phone, agent,
   scheduler). The panel asks the node what already happened; nothing here
   changes state, and an unwired or read-only ledger is shown as such instead
   of a clean-looking empty table. */
function renderEngineHistory() {
  var slot = el("eh-history");
  if (!slot) { return; }
  var badge = el("eh-badge");
  var warning = el("eh-warning");
  if (warning) { clear(warning); warning.hidden = true; }
  if (S.ehLoading && !S.ehReport) {
    skeleton("eh-history", 3, 20);
    if (badge) { badge.textContent = t("loadingShort"); badge.className = "tag tag--off"; }
    return;
  }
  clear(slot);
  if (S.ehError) {
    slot.appendChild(h("div", { cls: "empty" }, h("span", { text: t("ehError") + " · " + String(S.ehError) })));
    if (badge) { badge.textContent = "—"; badge.className = "tag tag--bad"; }
    return;
  }
  var report = S.ehReport;
  if (!report) { return; }
  var records = report.records || [];
  if (warning && report.warning) {
    warning.hidden = false;
    warning.textContent = String(report.warning);
  } else if (warning && report.readOnly) {
    warning.hidden = false;
    warning.textContent = t("ehReadOnly");
  }
  if (badge) {
    badge.textContent = String(records.length);
    badge.className = "tag " + (report.ok ? "tag--ok" : "tag--off");
  }
  if (!records.length) { slot.appendChild(emptyState(report.ok ? "ehEmpty" : "ehUnavailable")); return; }
  var table = h("table", { cls: "table table--rows" });
  var head = document.createElement("tr");
  ["ehTime", "ehEngine", "ehAction", "ehSource", "ehCaller", "ehResult", "ehDuration"].forEach(function (key) {
    head.appendChild(h("th", { text: t(key) }));
  });
  var thead = document.createElement("thead");
  thead.appendChild(head);
  table.appendChild(thead);
  var body = document.createElement("tbody");
  var sourceKeys = { console: "ehSrcConsole", phone: "ehSrcPhone", agent: "ehSrcAgent", scheduler: "ehSrcScheduler" };
  records.forEach(function (record) {
    var row = document.createElement("tr");
    var started = dateOf(record.startedAt);
    row.appendChild(h("td", { text: stampOf(started) + " · " + relTime(started) }));
    row.appendChild(h("td", { cls: "mono", text: String(record.engine || "") }));
    row.appendChild(h("td", { cls: "mono", text: String(record.action || "") }));
    var sourceLabel = t(sourceKeys[String(record.source)] || "");
    row.appendChild(h("td", { text: sourceLabel || String(record.source || "") }));
    row.appendChild(h("td", { cls: "mono mute", text: record.caller ? String(record.caller) : "—" }));
    row.appendChild(h("td", {}, h("span", {
      cls: "tag " + (record.ok ? "tag--ok" : "tag--bad"),
      text: (record.ok ? t("ehOk") : t("ehFailed")) + (record.errorCategory ? " · " + String(record.errorCategory) : "")
    })));
    row.appendChild(h("td", { text: fmt(record.durationMs, 0) + " ms" }));
    body.appendChild(row);
  });
  table.appendChild(body);
  slot.appendChild(table);
}
function fetchEngineHistory(force) {
  if (S.ehLoading) { return; }
  if (!force && S.ehReport) { renderEngineHistory(); return; }
  S.ehLoading = true;
  S.ehError = null;
  renderEngineHistory();
  api(ROUTE.engineHistory, { method: "POST", json: { limit: 20 } }).then(function (report) {
    S.ehLoading = false;
    S.ehReport = report || null;
    renderEngineHistory();
  }).catch(function (error) {
    S.ehLoading = false;
    S.ehError = error && error.message ? String(error.message) : String(error);
    renderEngineHistory();
    fail("ehError", error);
  });
}

/* ------------------------------------------------------------- workflows */
/* Definitions are written by agents or the API; this panel observes them and
   operates runs through the one P4-02 control verb. A manual run never
   executes from the page: it parks at awaiting identity until a lease-holding
   executor picks it up, and the toast repeats the state the node reported
   rather than assuming success. */
var WF_STATE_KEYS = {
  awaitingIdentity: "wfStateAwaitingIdentity", running: "wfStateRunning",
  waitingApproval: "wfStateWaitingApproval", interrupted: "wfStateInterrupted",
  succeeded: "wfStateSucceeded", failed: "wfStateFailed", cancelled: "wfStateCancelled"
};
var WF_TRIGGER_KEYS = { manual: "wfManual", schedule: "wfTriggerSchedule", missed: "wfTriggerMissed" };
function workflowStateLabel(state) {
  var key = WF_STATE_KEYS[String(state)];
  return key ? t(key) : String(state || "");
}
function workflowStateClass(state) {
  var raw = String(state);
  if (raw === "succeeded") { return "tag--ok"; }
  if (raw === "failed") { return "tag--bad"; }
  if (raw === "running") { return "tag--accent"; }
  if (raw === "waitingApproval" || raw === "interrupted") { return "tag--warn"; }
  return "tag--off";
}
function renderWorkflows() {
  var defsSlot = el("wf-defs");
  var runsSlot = el("wf-runs");
  if (!defsSlot || !runsSlot) { return; }
  var badge = el("wf-badge");
  var warning = el("wf-warning");
  if (warning) { clear(warning); warning.hidden = true; }
  if (S.wfLoading && !S.wfReport) {
    skeleton("wf-defs", 2, 18);
    skeleton("wf-runs", 3, 18);
    if (badge) { badge.textContent = t("loadingShort"); badge.className = "tag tag--off"; }
    return;
  }
  clear(defsSlot);
  clear(runsSlot);
  if (S.wfError) {
    defsSlot.appendChild(h("div", { cls: "empty" }, h("span", { text: t("wfError") + " · " + String(S.wfError) })));
    if (badge) { badge.textContent = "—"; badge.className = "tag tag--bad"; }
    return;
  }
  var report = S.wfReport;
  if (!report) { return; }
  var defs = report.workflows || [];
  var runs = report.runs || [];
  if (warning && !report.ok) {
    warning.hidden = false;
    warning.textContent = String(report.detail || t("wfUnavailable"));
  }
  if (badge) {
    badge.textContent = String(defs.length);
    badge.className = "tag " + (report.ok ? "tag--ok" : "tag--off");
  }
  if (!defs.length) { defsSlot.appendChild(emptyState(report.ok ? "wfDefsEmpty" : "wfUnavailable")); }
  else {
    var defsTable = h("table", { cls: "table table--rows" });
    var defsHead = document.createElement("tr");
    ["wfColWorkflow", "wfSchedule", "wfColProgress", "wfColUpdated", "wfRun"].forEach(function (key) {
      defsHead.appendChild(h("th", { text: t(key) }));
    });
    var defsThead = document.createElement("thead");
    defsThead.appendChild(defsHead);
    defsTable.appendChild(defsThead);
    var defsBody = document.createElement("tbody");
    defs.forEach(function (definition) {
      var row = document.createElement("tr");
      row.appendChild(h("td", {}, [
        h("div", { cls: "cell-strong", text: String(definition.name || "") }),
        h("div", { cls: "mono mute", text: String(definition.id || "") })
      ]));
      var schedule = definition.schedule;
      row.appendChild(h("td", { text: schedule
        ? zero2(Number(schedule.hour) || 0) + ":" + zero2(Number(schedule.minute) || 0) + " · " + String(definition.timezone || "UTC")
        : t("wfManual") }));
      var steps = definition.steps || [];
      row.appendChild(h("td", { text: String(steps.length) + " " + t("wfSteps") }));
      row.appendChild(h("td", { text: stampOf(dateOf(definition.updatedAt)) }));
      row.appendChild(h("td", {}, h("button", {
        cls: "btn btn--mini",
        text: t("wfRun"),
        "data-wf": String(definition.id || ""),
        onclick: "PPX.workflowRun(this)"
      })));
      defsBody.appendChild(row);
    });
    defsTable.appendChild(defsBody);
    defsSlot.appendChild(defsTable);
  }
  if (!runs.length) {
    if (report.ok) { runsSlot.appendChild(emptyState("wfRunsEmpty")); }
    return;
  }
  var runsTable = h("table", { cls: "table table--rows" });
  var runsHead = document.createElement("tr");
  ["wfColWorkflow", "wfColTrigger", "wfColState", "wfColProgress", "wfColUpdated", ""].forEach(function (key) {
    runsHead.appendChild(h("th", { text: key ? t(key) : "" }));
  });
  var runsThead = document.createElement("thead");
  runsThead.appendChild(runsHead);
  runsTable.appendChild(runsThead);
  var runsBody = document.createElement("tbody");
  runs.forEach(function (run) {
    var row = document.createElement("tr");
    var nameCell = h("td", {}, [
      h("div", { cls: "cell-strong", text: String(run.workflowName || "") }),
      h("div", { cls: "mono mute", text: String(run.id || "") })
    ]);
    /* Structured failure attribution: the run's own reason plus each step
       that recorded one, kept under the run name so a failed run explains
       itself without opening the node logs. */
    if (run.failureReason) {
      nameCell.appendChild(h("div", {
        cls: "mute", text: t("wfFailure") + " · " + String(run.failureReason)
      }));
    }
    (run.steps || []).forEach(function (step) {
      if (step && step.failureReason) {
        nameCell.appendChild(h("div", {
          cls: "mono mute", text: String(step.stepID || "") + " · " + String(step.failureReason)
        }));
      }
    });
    row.appendChild(nameCell);
    row.appendChild(h("td", { text: t(WF_TRIGGER_KEYS[String(run.trigger)] || "") || String(run.trigger || "") }));
    row.appendChild(h("td", {}, h("span", {
      cls: "tag " + workflowStateClass(run.state),
      text: workflowStateLabel(run.state)
    })));
    var steps = run.steps || [];
    var done = steps.filter(function (step) { return step && step.state === "succeeded"; }).length;
    row.appendChild(h("td", { text: String(done) + " / " + String(steps.length) }));
    row.appendChild(h("td", { text: stampOf(dateOf(run.updatedAt)) + " · " + relTime(dateOf(run.updatedAt)) }));
    var actions = h("td", {});
    var state = String(run.state || "");
    if (state === "waitingApproval") {
      var approvalID = "";
      (run.steps || []).forEach(function (step) {
        if (!approvalID && step && step.approvalRequestID) { approvalID = String(step.approvalRequestID); }
      });
      if (approvalID) {
        actions.appendChild(h("button", {
          cls: "btn btn--mini",
          text: t("wfGoApprove"),
          "data-approval": approvalID,
          onclick: "PPX.wfApprove(this)"
        }));
      }
    }
    if (state === "awaitingIdentity" || state === "interrupted" || state === "waitingApproval") {
      actions.appendChild(h("button", {
        cls: "btn btn--mini",
        text: t("wfResume"),
        "data-run": String(run.id || ""),
        onclick: "PPX.workflowResume(this)"
      }));
    }
    if (state !== "succeeded" && state !== "failed" && state !== "cancelled") {
      actions.appendChild(h("button", {
        cls: "btn btn--mini",
        text: t("wfCancel"),
        "data-run": String(run.id || ""),
        onclick: "PPX.workflowCancel(this)"
      }));
    }
    row.appendChild(actions);
    runsBody.appendChild(row);
  });
  runsTable.appendChild(runsBody);
  runsSlot.appendChild(runsTable);
}
function fetchWorkflows(force) {
  if (S.wfLoading) { return; }
  if (!force && S.wfReport) { renderWorkflows(); return; }
  S.wfLoading = true;
  S.wfError = null;
  renderWorkflows();
  api(ROUTE.workflowControl, { method: "POST", json: { verb: "list", limit: 20 } }).then(function (report) {
    S.wfLoading = false;
    S.wfReport = report || null;
    renderWorkflows();
  }).catch(function (error) {
    S.wfLoading = false;
    S.wfError = error && error.message ? String(error.message) : String(error);
    renderWorkflows();
    fail("wfError", error);
  });
}
function workflowVerb(verb, body, labelKey) {
  body.verb = verb;
  body.limit = 20;
  api(ROUTE.workflowControl, { method: "POST", json: body }).then(function (report) {
    S.wfReport = report || null;
    S.wfError = null;
    renderWorkflows();
    var state = report && report.detail ? String(report.detail) : "";
    var label = WF_STATE_KEYS[state] ? workflowStateLabel(state) : state;
    toast(report && report.ok ? "ok" : "warn", t(labelKey) + (label ? " · " + label : ""));
  }).catch(function (error) {
    fail("wfError", error);
    fetchWorkflows(true);
  });
}

/* ------------------------------------------------------------- knowledge */
/* The local knowledge base (P4-04). Every collection, document, hit and
   count painted here comes from the node's report; a refused verb repeats
   the node's own sentence, a read-only ledger is flagged instead of hiding
   its write buttons' failures, and every hit carries the report's trust tag
   (`untrusted`) because stored text is data, never a directive. */
var KN_UPLOAD_LIMIT = 8 * 1024 * 1024;
function knowledgeAck(report, fallbackKey) {
  var detail = report && report.detail ? String(report.detail) : t(fallbackKey);
  toast(report && report.ok ? "ok" : "warn", detail);
}
function knowledgeTarget() {
  var select = el("kn-target");
  return select ? String(select.value || "") : "";
}
function knowledgeCollectionName(report, id) {
  var found = ((report && report.collections) || []).filter(function (collection) {
    return String(collection.id || "") === String(id || "");
  })[0];
  return found ? String(found.name || found.id || "") : String(id || "");
}
function knowledgeArmRemove(id) {
  if (S.knPendingRemove === id) { return true; }
  S.knPendingRemove = id;
  renderKnowledge();
  window.setTimeout(function () {
    if (S.knPendingRemove === id) { S.knPendingRemove = ""; renderKnowledge(); }
  }, 5000);
  return false;
}
function knowledgeArmErase(id) {
  if (S.knPendingErase === id) { return true; }
  S.knPendingErase = id;
  renderKnowledge();
  window.setTimeout(function () {
    if (S.knPendingErase === id) { S.knPendingErase = ""; renderKnowledge(); }
  }, 5000);
  return false;
}
function renderKnowledgeHits() {
  var slot = el("kn-hits");
  if (!slot) { return; }
  clear(slot);
  if (S.knHits === null || S.knHits === undefined) { return; }
  if (!S.knHits.length) { slot.appendChild(emptyState("knEmptyHits")); return; }
  var table = h("table", { cls: "table table--rows" });
  var head = document.createElement("tr");
  ["knColHit", "knColScore", "knColTrust"].forEach(function (key) {
    head.appendChild(h("th", { text: t(key) }));
  });
  var thead = document.createElement("thead");
  thead.appendChild(head);
  table.appendChild(thead);
  var body = document.createElement("tbody");
  S.knHits.forEach(function (hit) {
    var row = document.createElement("tr");
    row.appendChild(h("td", {}, [
      h("div", { cls: "cell-strong", text: String(hit.title || "") }),
      h("div", { cls: "mono mute", text: String(hit.documentID || "") + " #" + String(hit.chunkIndex) }),
      h("div", { text: String(hit.snippet || ""), dir: "auto", style: { "margin-top": "6px", "white-space": "pre-wrap" } })
    ]));
    row.appendChild(h("td", { cls: "mono", text: fmt(hit.score, 2) }));
    row.appendChild(h("td", {}, h("span", {
      cls: "tag " + (String(hit.trust) === "untrusted" ? "tag--warn" : "tag--off"),
      text: String(hit.trust) === "untrusted" ? t("knTrust") : String(hit.trust || "")
    })));
    body.appendChild(row);
  });
  table.appendChild(body);
  slot.appendChild(table);
}
function renderKnowledge() {
  var collectionsSlot = el("kn-collections");
  var docsSlot = el("kn-docs");
  if (!collectionsSlot || !docsSlot) { return; }
  var badge = el("kn-badge");
  var warning = el("kn-warning");
  if (warning) { clear(warning); warning.hidden = true; }
  if (S.knLoading && !S.knReport) {
    skeleton("kn-collections", 1, 16);
    skeleton("kn-docs", 2, 18);
    if (badge) { badge.textContent = t("loadingShort"); badge.className = "tag tag--off"; }
    return;
  }
  clear(collectionsSlot);
  clear(docsSlot);
  if (S.knError) {
    docsSlot.appendChild(h("div", { cls: "empty" }, h("span", { text: t("knError") + " · " + String(S.knError) })));
    if (badge) { badge.textContent = "—"; badge.className = "tag tag--bad"; }
    renderKnowledgeHits();
    return;
  }
  var report = S.knReport;
  if (!report) { return; }
  var collections = report.collections || [];
  var documents = report.documents || [];
  if (warning) {
    if (!report.ok) {
      warning.hidden = false;
      warning.textContent = String(report.detail || t("knUnavailable"));
    } else if (report.readOnly) {
      warning.hidden = false;
      warning.textContent = t("knReadOnly");
    } else if ((report.warnings || []).length) {
      warning.hidden = false;
      warning.textContent = (report.warnings || []).join(" · ");
    }
  }
  if (badge) {
    badge.textContent = String(documents.length);
    badge.className = "tag " + (report.ok ? "tag--ok" : "tag--off");
  }
  var select = el("kn-target");
  if (select) {
    var previous = String(select.value || "");
    clear(select);
    collections.forEach(function (collection) {
      select.appendChild(h("option", {
        value: String(collection.id || ""),
        text: String(collection.name || collection.id || "")
      }));
    });
    var keep = collections.some(function (collection) { return String(collection.id || "") === previous; });
    if (collections.length) { select.value = keep ? previous : String(collections[0].id || ""); }
  }
  if (!collections.length) { collectionsSlot.appendChild(emptyState("knEmptyCollections")); }
  else {
    var collectionsTable = h("table", { cls: "table table--rows" });
    var collectionsHead = document.createElement("tr");
    ["knColCollection", "knColDocs", "knColActions"].forEach(function (key) {
      collectionsHead.appendChild(h("th", { text: t(key) }));
    });
    var collectionsThead = document.createElement("thead");
    collectionsThead.appendChild(collectionsHead);
    collectionsTable.appendChild(collectionsThead);
    var collectionsBody = document.createElement("tbody");
    collections.forEach(function (collection) {
      var id = String(collection.id || "");
      var count = documents.filter(function (document) {
        return String(document.collectionID || "") === id;
      }).length;
      var row = document.createElement("tr");
      row.appendChild(h("td", {}, [
        h("div", { cls: "cell-strong", text: String(collection.name || "") }),
        h("div", { cls: "mono mute", text: id })
      ]));
      row.appendChild(h("td", { text: String(count) }));
      var armed = S.knPendingErase === id;
      row.appendChild(h("td", {}, h("button", {
        cls: "btn " + (armed ? "btn--bad" : "btn--tiny"),
        text: armed ? t("knConfirm") : t("knEraseCollection"),
        "data-knerase": id,
        onclick: "PPX.knowledgeEraseCollection(this)"
      })));
      collectionsBody.appendChild(row);
    });
    collectionsTable.appendChild(collectionsBody);
    collectionsSlot.appendChild(collectionsTable);
  }
  if (!documents.length) { docsSlot.appendChild(emptyState("knEmptyDocs")); }
  else {
    var table = h("table", { cls: "table table--rows" });
    var head = document.createElement("tr");
    ["knColDoc", "knColCollection", "knColSource", "knColChars", "knColChunks", "knColImported", "knColActions"].forEach(function (key) {
      head.appendChild(h("th", { text: t(key) }));
    });
    var thead = document.createElement("thead");
    thead.appendChild(head);
    table.appendChild(thead);
    var body = document.createElement("tbody");
    documents.forEach(function (document) {
      var id = String(document.id || "");
      var row = document.createElement("tr");
      row.appendChild(h("td", {}, [
        h("div", { cls: "cell-strong", text: String(document.title || "") }),
        h("div", { cls: "mono mute", text: id })
      ]));
      row.appendChild(h("td", { text: knowledgeCollectionName(report, document.collectionID) }));
      row.appendChild(h("td", { cls: "mono mute", text: String(document.source || "") }));
      row.appendChild(h("td", { text: fmt(document.characterCount, 0) }));
      row.appendChild(h("td", { text: fmt(document.chunkCount, 0) }));
      row.appendChild(h("td", { text: stampOf(dateOf(document.importedAt)) + " · " + relTime(dateOf(document.importedAt)) }));
      var armed = S.knPendingRemove === id;
      row.appendChild(h("td", {}, h("button", {
        cls: "btn " + (armed ? "btn--bad" : "btn--tiny"),
        text: armed ? t("knConfirm") : t("knRemove"),
        "data-knremove": id,
        onclick: "PPX.knowledgeRemove(this)"
      })));
      body.appendChild(row);
    });
    table.appendChild(body);
    docsSlot.appendChild(table);
  }
  renderKnowledgeHits();
}
function fetchKnowledge(force) {
  if (S.knLoading) { return; }
  if (!force && S.knReport) { renderKnowledge(); return; }
  S.knLoading = true;
  S.knError = null;
  renderKnowledge();
  api(ROUTE.knowledgeControl, { method: "POST", json: { verb: "list", limit: 50 } }).then(function (report) {
    S.knLoading = false;
    S.knReport = report || null;
    renderKnowledge();
  }).catch(function (error) {
    S.knLoading = false;
    S.knError = error && error.message ? String(error.message) : String(error);
    renderKnowledge();
    fail("knError", error);
  });
}
function knowledgeSend(verb, extra, fallbackKey) {
  var payload = { verb: verb };
  Object.keys(extra || {}).forEach(function (key) { payload[key] = extra[key]; });
  return api(ROUTE.knowledgeControl, { method: "POST", json: payload }).then(function (report) {
    S.knReport = report || null;
    S.knError = null;
    if (verb === "remove" || verb === "erase") { S.knHits = null; }
    renderKnowledge();
    knowledgeAck(report, fallbackKey);
    return report;
  }).catch(function (error) {
    fail("knError", error);
    fetchKnowledge(true);
  });
}
function knowledgeCreate() {
  var id = String((el("kn-cid") || {}).value || "").trim();
  if (!id) { toast("warn", t("knNeedID")); return; }
  knowledgeSend("createCollection", {
    collectionID: id,
    name: String((el("kn-cname") || {}).value || "").trim(),
    summary: String((el("kn-csummary") || {}).value || "").trim()
  }, "knSaved").then(function (report) {
    if (report && report.ok) {
      ["kn-cid", "kn-cname", "kn-csummary"].forEach(function (id) {
        var field = el(id);
        if (field) { field.value = ""; }
      });
    }
  });
}
function knowledgeImportText() {
  var collection = knowledgeTarget();
  if (!collection) { toast("warn", t("knNeedCollection")); return; }
  var text = String((el("kn-text") || {}).value || "");
  if (!text.trim()) { toast("warn", t("knNeedText")); return; }
  knowledgeSend("import", {
    collectionID: collection,
    title: String((el("kn-title") || {}).value || "").trim(),
    text: text
  }, "knImported").then(function (report) {
    if (report && report.ok) {
      ["kn-title", "kn-text"].forEach(function (id) {
        var field = el(id);
        if (field) { field.value = ""; }
      });
    }
  });
}
function knowledgeUploadFile(file) {
  if (!file) { return; }
  var collection = knowledgeTarget();
  if (!collection) { toast("warn", t("knNeedCollection")); return; }
  if (Number(file.size) > KN_UPLOAD_LIMIT) { toast("warn", t("knFileTooLarge")); return; }
  var reader = new FileReader();
  reader.onload = function () {
    api(ROUTE.knowledgeUpload, {
      method: "POST",
      query: { collection: collection, filename: String(file.name || "upload.txt") },
      body: reader.result
    }).then(function (report) {
      S.knReport = report || null;
      S.knError = null;
      renderKnowledge();
      knowledgeAck(report, "knUploaded");
    }).catch(function (error) {
      fail("knError", error);
      fetchKnowledge(true);
    });
  };
  reader.onerror = function () { toast("err", t("knFileRead")); };
  reader.readAsArrayBuffer(file);
}
function knowledgeFolder() {
  var collection = knowledgeTarget();
  if (!collection) { toast("warn", t("knNeedCollection")); return; }
  var path = String((el("kn-folder") || {}).value || "").trim();
  if (!path) { toast("warn", t("knNeedFolder")); return; }
  knowledgeSend("importFolder", { collectionID: collection, path: path }, "knImported");
}
function knowledgeSearch() {
  var collection = knowledgeTarget();
  if (!collection) { toast("warn", t("knNeedCollection")); return; }
  var query = String((el("kn-query") || {}).value || "").trim();
  if (!query) { toast("warn", t("knNeedQuery")); return; }
  api(ROUTE.knowledgeControl, {
    method: "POST",
    json: { verb: "search", collectionID: collection, query: query, limit: 20 }
  }).then(function (report) {
    S.knReport = report || null;
    S.knError = null;
    S.knHits = (report && report.hits) || [];
    renderKnowledge();
    knowledgeAck(report, "knSearchDone");
  }).catch(function (error) { fail("knError", error); });
}
function knowledgeRemove(button) {
  var id = String((button && button.getAttribute("data-knremove")) || "");
  if (!id) { return; }
  if (!knowledgeArmRemove(id)) { return; }
  S.knPendingRemove = "";
  knowledgeSend("remove", { documentID: id }, "knRemoved");
}
function knowledgeEraseCollection(button) {
  var id = String((button && button.getAttribute("data-knerase")) || "");
  if (!id) { return; }
  if (!knowledgeArmErase(id)) { return; }
  S.knPendingErase = "";
  knowledgeSend("erase", { collectionID: id }, "knErased");
}
function knowledgeEraseAll() {
  if (!S.knEraseAllArmed) {
    S.knEraseAllArmed = true;
    toast("warn", t("knConfirmEraseAll"));
    window.setTimeout(function () { S.knEraseAllArmed = false; }, 5000);
    return;
  }
  S.knEraseAllArmed = false;
  knowledgeSend("erase", {}, "knErased");
}

/* -------------------------------------------------------- metrics (P4-09) */
/* Every number here is a count the node already wrote down — tasks the ledger
   settled, workflow runs started, engine receipts appended, plus one gauge
   sample per ticker pass. The page renders and re-renders; it never adds. */
function renderMetrics() {
  var stats = el("mt-stats");
  var samplesSlot = el("mt-samples");
  var badge = el("mt-badge");
  var warning = el("mt-warning");
  if (!stats || !samplesSlot) { return; }
  if (warning) { clear(warning); warning.hidden = true; }
  if (S.mtLoading && !S.mtReport) {
    skeleton("mt-stats", 1, 14);
    if (badge) { badge.textContent = t("loadingShort"); badge.className = "tag tag--off"; }
    return;
  }
  clear(stats);
  clear(samplesSlot);
  if (S.mtError) {
    samplesSlot.appendChild(h("div", { cls: "empty" }, h("span", { text: String(S.mtError) })));
    if (badge) { badge.textContent = "—"; badge.className = "tag tag--bad"; }
    return;
  }
  var report = S.mtReport;
  if (!report) { return; }
  var counters = report.counters || {};
  var samples = report.samples || [];
  var last = samples.length ? samples[samples.length - 1] : null;
  if (warning) {
    if (!report.ok) {
      warning.hidden = false;
      warning.textContent = String(report.detail || t("mtError"));
    } else if (report.readOnly) {
      warning.hidden = false;
      warning.textContent = t("mtReadOnly");
    } else if (report.warning) {
      warning.hidden = false;
      warning.textContent = String(report.warning);
    }
  }
  if (badge) {
    badge.textContent = fmt(counters.taskTotal, 0);
    badge.className = "tag " + (report.ok ? "tag--ok" : "tag--off");
  }
  stats.appendChild(statCard("mtTaskTotal", fmt(counters.taskTotal, 0), null, false, true));
  stats.appendChild(statCard("mtTaskFailed", fmt(counters.taskFailed, 0), null, false, true));
  stats.appendChild(statCard("mtTaskCancelled", fmt(counters.taskCancelled, 0), null, false, true));
  stats.appendChild(statCard("mtWorkflows", fmt(counters.workflowExecutions, 0), null, false, true));
  stats.appendChild(statCard("mtEngines", fmt(counters.engineInvocations, 0), null, false, true));
  stats.appendChild(statCard("mtApproval", last ? fmt(last.approvalPending, 0) : "—", null, false, true));
  stats.appendChild(statCard("mtQueue", last ? fmt(last.schedulerQueueDepth, 0) : "—", null, false, true));
  if (!samples.length) { samplesSlot.appendChild(emptyState("mtEmptySamples")); return; }
  samples.slice(-10).reverse().forEach(function (sample) {
    samplesSlot.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "mono mute", text: stampOf(dateOf(sample.at)) + " · " + relTime(dateOf(sample.at)) }),
      h("span", { text: t("mtApproval") + " " + fmt(sample.approvalPending, 0) }),
      h("span", { text: t("mtQueue") + " " + fmt(sample.schedulerQueueDepth, 0) })
    ]));
  });
}
function fetchMetrics(force) {
  if (S.mtLoading) { return Promise.resolve(S.mtReport); }
  if (!force && S.mtReport) { renderMetrics(); return Promise.resolve(S.mtReport); }
  S.mtLoading = true;
  S.mtError = null;
  renderMetrics();
  return api(ROUTE.metricsControl, { method: "POST", json: { verb: "status" } }).then(function (report) {
    S.mtLoading = false;
    S.mtReport = report || null;
    renderMetrics();
    return report;
  }).catch(function (error) {
    S.mtLoading = false;
    S.mtError = error && error.message ? String(error.message) : String(error);
    renderMetrics();
    fail("mtError", error);
  });
}
function metricsCopy() {
  var text = S.mtReport && S.mtReport.text ? String(S.mtReport.text) : "";
  if (text) { copyText(text); return; }
  fetchMetrics(true).then(function () {
    if (S.mtReport && S.mtReport.text) { copyText(String(S.mtReport.text)); }
  });
}
function metricsReset() {
  if (!S.mtResetArmed) {
    S.mtResetArmed = true;
    toast("warn", t("mtResetArmed"));
    window.setTimeout(function () { S.mtResetArmed = false; }, 5000);
    return;
  }
  S.mtResetArmed = false;
  api(ROUTE.metricsControl, { method: "POST", json: { verb: "reset" } }).then(function (report) {
    S.mtReport = report || null;
    S.mtError = null;
    renderMetrics();
    var detail = report && report.detail ? String(report.detail) : t("mtResetDone");
    toast(report && report.ok ? "ok" : "warn", detail);
  }).catch(function (error) {
    fail("mtError", error);
    fetchMetrics(true);
  });
}

/* --------------------------------------------------- notifications (P4-07) */
/* The inbox the node keeps. Delivery is a state on each row — delivered,
   muted, permission denied, unavailable or failed — because a 200 only says
   the row was recorded, never that a banner appeared. */
var NT_STATE_KEYS = {
  delivered: "ntDelivered",
  muted: "ntMuted",
  permissionDenied: "ntPermissionDenied",
  unavailable: "ntUnavailable",
  failed: "ntFailed"
};
function ntDeliveryLabel(state) {
  var key = NT_STATE_KEYS[String(state || "")];
  return key ? t(key) : String(state || "—");
}
function ntDeliveryClass(state) {
  var value = String(state || "");
  if (value === "delivered") { return "tag--ok"; }
  if (value === "permissionDenied" || value === "failed") { return "tag--bad"; }
  return "tag--off";
}
function renderNotifications() {
  var switchSlot = el("nt-switch");
  var categoriesSlot = el("nt-categories");
  var recordsSlot = el("nt-records");
  var badge = el("nt-badge");
  var warning = el("nt-warning");
  if (!switchSlot || !categoriesSlot || !recordsSlot) { return; }
  if (warning) { clear(warning); warning.hidden = true; }
  if (S.ntLoading && !S.ntReport) {
    skeleton("nt-records", 2, 16);
    if (badge) { badge.textContent = t("loadingShort"); badge.className = "tag tag--off"; }
    return;
  }
  clear(switchSlot);
  clear(categoriesSlot);
  clear(recordsSlot);
  if (S.ntError) {
    recordsSlot.appendChild(h("div", { cls: "empty" }, h("span", { text: String(S.ntError) })));
    if (badge) { badge.textContent = "—"; badge.className = "tag tag--bad"; }
    return;
  }
  var report = S.ntReport;
  if (!report) { return; }
  var settings = report.settings || {};
  var muted = settings.muted || [];
  var records = report.records || [];
  if (warning) {
    if (!report.ok) {
      warning.hidden = false;
      warning.textContent = String(report.detail || t("ntUnavailable"));
    } else if (report.readOnly) {
      warning.hidden = false;
      warning.textContent = t("ntReadOnly");
    } else if (report.warning) {
      warning.hidden = false;
      warning.textContent = String(report.warning);
    }
  }
  if (badge) {
    badge.textContent = fmt(records.length, 0);
    badge.className = "tag " + (report.ok ? "tag--ok" : "tag--off");
  }
  switchSlot.appendChild(switchRow("ntEnabled", settings.enabled !== false, function (value) {
    notificationsSend("setenabled", { enabled: value }, "ntEnabledSaved");
  }));
  var days = el("nt-days");
  if (days && settings.retentionDays) { days.value = String(settings.retentionDays); }
  CHANNELS.forEach(function (channel) {
    var isMuted = muted.indexOf(channel) >= 0;
    var toggle = switchControl(!isMuted, function (on) {
      notificationsSend(on ? "unmute" : "mute", { category: channel }, on ? "ntUnmutedNow" : "ntMutedNow");
    }, channel);
    categoriesSlot.appendChild(h("div", { cls: "switch-row" }, [
      h("span", { cls: "switch-row__label", text: channel }),
      toggle
    ]));
  });
  if (!records.length) { recordsSlot.appendChild(emptyState("ntEmpty")); return; }
  var table = h("table", { cls: "table table--rows" });
  var head = document.createElement("tr");
  ["ntColTime", "ntColCategory", "ntColLevel", "ntColMessage", "ntColDelivery"].forEach(function (key) {
    head.appendChild(h("th", { text: t(key) }));
  });
  var thead = document.createElement("thead");
  thead.appendChild(head);
  table.appendChild(thead);
  var body = document.createElement("tbody");
  records.forEach(function (record) {
    var row = document.createElement("tr");
    row.appendChild(h("td", { text: stampOf(dateOf(record.createdAt)) + " · " + relTime(dateOf(record.createdAt)) }));
    row.appendChild(h("td", { cls: "mono", text: String(record.category || "") }));
    row.appendChild(h("td", {}, h("span", { cls: "tag tag--off", text: String(record.level || "") })));
    row.appendChild(h("td", {}, [
      h("div", { cls: "cell-strong", text: String(record.title || "") }),
      h("div", { dir: "auto", text: String(record.message || "") })
    ]));
    row.appendChild(h("td", {}, h("span", {
      cls: "tag " + ntDeliveryClass(record.delivery),
      text: ntDeliveryLabel(record.delivery)
    })));
    body.appendChild(row);
  });
  table.appendChild(body);
  recordsSlot.appendChild(table);
}
function fetchNotifications(force) {
  if (S.ntLoading) { return Promise.resolve(S.ntReport); }
  if (!force && S.ntReport) { renderNotifications(); return Promise.resolve(S.ntReport); }
  S.ntLoading = true;
  S.ntError = null;
  renderNotifications();
  return api(ROUTE.notificationsControl, { method: "POST", json: { verb: "list", limit: 50 } }).then(function (report) {
    S.ntLoading = false;
    S.ntReport = report || null;
    renderNotifications();
    return report;
  }).catch(function (error) {
    S.ntLoading = false;
    S.ntError = error && error.message ? String(error.message) : String(error);
    renderNotifications();
    fail("ntError", error);
  });
}
function notificationsSend(verb, extra, fallbackKey) {
  var payload = { verb: verb, limit: 50 };
  Object.keys(extra || {}).forEach(function (key) { payload[key] = extra[key]; });
  return api(ROUTE.notificationsControl, { method: "POST", json: payload }).then(function (report) {
    S.ntReport = report || null;
    S.ntError = null;
    renderNotifications();
    var detail = report && report.detail ? String(report.detail) : t(fallbackKey);
    toast(report && report.ok ? "ok" : "warn", detail);
    return report;
  }).catch(function (error) {
    fail("ntError", error);
    fetchNotifications(true);
  });
}
function notificationsTest() {
  notificationsSend("test", {}, "ntTestSent").then(function (report) {
    if (report && report.ok && report.delivery) {
      toast("info", t("ntDelivery") + " · " + ntDeliveryLabel(report.delivery));
    }
  });
}
function notificationsRetention() {
  var field = el("nt-days");
  var days = parseInt(field ? field.value : "", 10);
  if (!days || days < 1 || days > 30) { toast("warn", t("ntRetentionRange")); return; }
  notificationsSend("retention", { days: days }, "ntRetentionSaved");
}
function notificationsClear() {
  if (!S.ntClearArmed) {
    S.ntClearArmed = true;
    toast("warn", t("ntClearArmed"));
    window.setTimeout(function () { S.ntClearArmed = false; }, 5000);
    return;
  }
  S.ntClearArmed = false;
  notificationsSend("clear", {}, "ntCleared");
}

/* -------------------------------------------------------- backup (P4-08) */
/* Snapshots are files under `backups/` written by the node. Restore and erase
   are two-click actions and name one snapshot; a successful restore reports
   `requiresRestart`, and the panel repeats it as a standing note. */
function backupArm(field, name) {
  if (S[field] === name) { return true; }
  S[field] = name;
  renderBackupSnapshots();
  window.setTimeout(function () {
    if (S[field] === name) { S[field] = ""; renderBackupSnapshots(); }
  }, 5000);
  return false;
}
function renderBackupSnapshots() {
  var slot = el("bk-snapshots");
  var warning = el("bk-snap-warning");
  if (!slot) { return; }
  if (warning) { clear(warning); warning.hidden = true; }
  clear(slot);
  if (S.bkSnapLoading && !S.bkSnapReport) {
    skeleton("bk-snapshots", 2, 14);
    return;
  }
  if (S.bkSnapError) {
    slot.appendChild(h("div", { cls: "empty" }, h("span", { text: String(S.bkSnapError) })));
    return;
  }
  var report = S.bkSnapReport;
  if (!report) { return; }
  var snapshots = report.snapshots || [];
  if (warning && (report.warnings || []).length) {
    warning.hidden = false;
    warning.textContent = (report.warnings || []).join(" · ");
  }
  if (!snapshots.length) { slot.appendChild(emptyState("bkEmpty")); return; }
  var table = h("table", { cls: "table table--rows" });
  var head = document.createElement("tr");
  ["bkColName", "bkColItems", "bkColBytes", "bkColCreated", "bkColActions"].forEach(function (key) {
    head.appendChild(h("th", { text: t(key) }));
  });
  var thead = document.createElement("tr");
  thead.appendChild(head);
  var theadWrap = document.createElement("thead");
  theadWrap.appendChild(thead);
  table.appendChild(theadWrap);
  var body = document.createElement("tbody");
  snapshots.forEach(function (snapshot) {
    var name = String(snapshot.name || "");
    var row = document.createElement("tr");
    row.appendChild(h("td", { cls: "mono", text: name }));
    row.appendChild(h("td", { text: fmt(snapshot.itemCount, 0) }));
    row.appendChild(h("td", { text: bytes(snapshot.totalBytes) }));
    row.appendChild(h("td", { text: stampOf(dateOf(snapshot.createdAt)) + " · " + relTime(dateOf(snapshot.createdAt)) }));
    var verifyArmed = S.bkPendingVerify === name;
    var restoreArmed = S.bkPendingRestore === name;
    var eraseArmed = S.bkPendingErase === name;
    row.appendChild(h("td", {}, [
      h("button", {
        cls: "btn btn--tiny",
        text: verifyArmed ? t("bkConfirmVerify") : t("bkVerify"),
        "data-bksnap": name,
        onclick: "PPX.backupVerify(this)"
      }),
      h("button", {
        cls: "btn " + (restoreArmed ? "btn--bad" : "btn--tiny"),
        text: restoreArmed ? t("bkConfirmRestore") : t("bkRestore"),
        "data-bksnap": name,
        onclick: "PPX.backupRestore(this)"
      }),
      h("button", {
        cls: "btn " + (eraseArmed ? "btn--bad" : "btn--tiny"),
        text: eraseArmed ? t("bkConfirmErase") : t("bkErase"),
        "data-bksnap": name,
        onclick: "PPX.backupErase(this)"
      })
    ]));
    body.appendChild(row);
  });
  table.appendChild(body);
  slot.appendChild(table);
}
function fetchBackupSnapshots(force) {
  if (S.bkSnapLoading) { return Promise.resolve(S.bkSnapReport); }
  if (!force && S.bkSnapReport) { renderBackupSnapshots(); return Promise.resolve(S.bkSnapReport); }
  S.bkSnapLoading = true;
  S.bkSnapError = null;
  renderBackupSnapshots();
  return api(ROUTE.backupControl, { method: "POST", json: { verb: "list" } }).then(function (report) {
    S.bkSnapLoading = false;
    S.bkSnapReport = report || null;
    renderBackupSnapshots();
    return report;
  }).catch(function (error) {
    S.bkSnapLoading = false;
    S.bkSnapError = error && error.message ? String(error.message) : String(error);
    renderBackupSnapshots();
    fail("bkError", error);
  });
}
function backupAck(report, fallbackKey) {
  var detail = report && report.detail ? String(report.detail) : t(fallbackKey);
  if (report && report.ok && report.requiresRestart) { detail = detail + " · " + t("bkRestart"); }
  toast(report && report.ok ? "ok" : "warn", detail);
}
function backupCreate() {
  api(ROUTE.backupCreate, { method: "POST" }).then(function (report) {
    S.bkSnapReport = report || null;
    S.bkSnapError = null;
    renderBackupSnapshots();
    backupAck(report, "bkSnapshotCreated");
  }).catch(function (error) {
    fail("bkError", error);
    fetchBackupSnapshots(true);
  });
}
function backupSend(verb, name, fallbackKey) {
  api(ROUTE.backupControl, { method: "POST", json: { verb: verb, snapshot: name, confirm: verb === "restore" || verb === "erase" ? true : undefined } }).then(function (report) {
    S.bkSnapReport = report || null;
    S.bkSnapError = null;
    renderBackupSnapshots();
    backupAck(report, fallbackKey);
  }).catch(function (error) {
    fail("bkError", error);
    fetchBackupSnapshots(true);
  });
}
function backupVerify(button) {
  var name = String((button && button.getAttribute("data-bksnap")) || "");
  if (!name) { return; }
  if (!backupArm("bkPendingVerify", name)) { return; }
  S.bkPendingVerify = "";
  backupSend("verify", name, "bkVerified");
}
function backupRestore(button) {
  var name = String((button && button.getAttribute("data-bksnap")) || "");
  if (!name) { return; }
  if (!backupArm("bkPendingRestore", name)) { return; }
  S.bkPendingRestore = "";
  backupSend("restore", name, "bkRestored");
}
function backupErase(button) {
  var name = String((button && button.getAttribute("data-bksnap")) || "");
  if (!name) { return; }
  if (!backupArm("bkPendingErase", name)) { return; }
  S.bkPendingErase = "";
  backupSend("erase", name, "bkErased");
}

/* --------------------------------------------------- POPOPX Channels */
/* Everything below reads the node's owner snapshot; the page never counts
   channels itself. Mutations post exactly one control verb, and the node's
   typed refusal (400/403/404/409/413/416/503) is what the toast repeats. */
function chData() { return S.chSnapshot || {}; }
function chShort(text) {
  var value = String(text || "");
  return value.length > 24 ? value.slice(0, 21) + "…" : value;
}
function chInput(id) {
  var node = el(id);
  return node ? String(node.value || "").trim() : "";
}
function chMintLink(channel) {
  return api(ROUTE.channelControl, { method: "POST", json: { verb: "link", channel: channel } });
}
function channelSend(fields, okKey) {
  return api(ROUTE.channelControl, { method: "POST", json: fields }).then(function (report) {
    toast("ok", t(okKey) + (report && report.detail ? " · " + String(report.detail) : ""));
    fetchChannels(true);
    return report;
  }).catch(function (error) {
    fail("chError", error);
    return null;
  });
}
function renderChannelsPanel() {
  var stats = el("ch-stats");
  var badge = el("ch-badge");
  var warning = el("ch-warning");
  if (!stats) { return; }
  if (warning) { warning.hidden = true; warning.textContent = ""; }
  if (S.chLoading && !S.chSnapshot) {
    skeleton("ch-stats", 2, 14);
    if (badge) { badge.textContent = t("loadingShort"); badge.className = "tag tag--off"; }
    return;
  }
  clear(stats);
  var snap = chData();
  var totals = snap.totals || {};
  if (badge) {
    badge.textContent = snap.available === false ? "—" : fmt(totals.channels, 0);
    badge.className = "tag " + (snap.available === false ? "tag--off" : "tag--ok");
  }
  if (warning) {
    if (snap.available === false) { warning.hidden = false; warning.textContent = t("chUnavailable"); }
    else if (snap.warning) { warning.hidden = false; warning.textContent = String(snap.warning); }
    else if (S.chError) { warning.hidden = false; warning.textContent = String(S.chError); }
  }
  stats.appendChild(statCard("chStatChannels", fmt(totals.channels, 0), null, false, true));
  stats.appendChild(statCard("chStatVideos", fmt(totals.videos, 0), null, false, true));
  stats.appendChild(statCard("chStatSubscribers", fmt(totals.subscribers, 0), null, false, true));
  stats.appendChild(statCard("chStatBytes", bytes(totals.bytes), null, true, true));
  stats.appendChild(statCard("chStatOpenTasks", fmt(totals.openTasks, 0), null, false, true));
  stats.appendChild(statCard("chStatTips", fmt(totals.tips, 0), null, false, true));
  var channels = snap.channels || [];
  var channelSlot = el("ch-channels");
  if (channelSlot) {
    clear(channelSlot);
    if (!channels.length) { channelSlot.appendChild(emptyState("chEmpty")); }
    channels.forEach(function (card) {
      var id = String(card.id || "");
      channelSlot.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "mono", text: id }),
        h("strong", { text: String(card.title || id) }),
        h("span", { cls: "tag", text: card.access === "members" ? t("chAccessMembers") : t("chAccessFree") }),
        h("span", { cls: "tag" + (card.allowPublicDirect ? " tag--off" : " tag--ok"), text: card.allowPublicDirect ? t("chDirectStateOn") : t("chDirectStateDefault") }),
        card.watchedFolderName ? h("span", { cls: "mono mute", text: t("chWatchBadge") + " " + String(card.watchedFolderName) }) : null,
        h("span", { cls: "mono mute", text: chShort(card.fingerprint) }),
        h("span", { cls: "mute", text: t("chStatVideos") + " " + fmt(card.videoCount, 0)
          + " · " + t("chStatSubscribers") + " " + fmt(card.subscriberCount, 0)
          + " · " + t("chStatOpenTasks") + " " + fmt(card.openTaskCount, 0)
          + (card.payoutKind ? " · " + String(card.payoutKind) : "") }),
        h("button", {
          cls: "btn btn--tiny", text: t("chLinkCopy"),
          "data-ch": id, onclick: "PPX.channelLink(this)"
        }),
        h("button", {
          cls: "btn btn--tiny", text: t("chQR"),
          "data-ch": id, onclick: "PPX.channelQR(this)"
        }),
        h("button", {
          cls: "btn btn--tiny",
          text: card.access === "members" ? t("chAccessFree") : t("chAccessMembers"),
          "data-ch": id, "data-access": String(card.access || ""),
          onclick: "PPX.channelAccess(this)"
        })
      ]));
      if (S.chLinkFor === id && (S.chLink || (S.chQRFor === id && S.chQRUrl))) {
        var block = h("div", { cls: "stack" });
        if (S.chLink) {
          block.appendChild(h("span", { cls: "mono", text: t("chLinkTitle") }));
          block.appendChild(h("div", { cls: "mono", text: String(S.chLink) }));
        }
        if (S.chQRFor === id && S.chQRUrl) {
          block.appendChild(h("img", { src: String(S.chQRUrl), alt: t("chQR"), width: "320", height: "320" }));
        }
        channelSlot.appendChild(block);
      }
    });
  }
  var videos = snap.videos || [];
  var videoSlot = el("ch-videos");
  if (videoSlot) {
    clear(videoSlot);
    if (!videos.length) { videoSlot.appendChild(emptyState("chNoVideos")); }
    videos.forEach(function (video) {
      videoSlot.appendChild(h("div", { cls: "list__row" }, [
        h("strong", { text: String(video.title || video.id || "") }),
        h("span", { cls: "mono mute", text: String(video.channel || "") + " / " + String(video.id || "") }),
        h("span", { cls: "tag", text: video.access === "members" ? t("chAccessMembers") : t("chAccessFree") }),
        h("span", { cls: "mono mute", text: dur(Number(video.durationMs || 0) / 1000)
          + " · " + fmt(video.segmentCount, 0) + " · " + bytes(video.totalBytes) }),
        h("span", { cls: "mono mute", text: chShort(video.merkleRoot) })
      ]));
    });
  }
  var subscribers = snap.subscribers || [];
  var subSlot = el("ch-subscribers");
  if (subSlot) {
    clear(subSlot);
    if (!subscribers.length) { subSlot.appendChild(emptyState("chNoSubs")); }
    subscribers.forEach(function (sub) {
      var revoked = sub.status === "revoked";
      subSlot.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "mono", text: String(sub.channel || "") }),
        h("strong", { text: String(sub.displayName || chShort(sub.fingerprint)) }),
        h("span", { cls: "tag" + (sub.status === "active" ? " tag--ok" : revoked ? " tag--bad" : " tag--off"), text: String(sub.status || "") }),
        h("span", { cls: "mono mute", text: sub.paidUntil ? t("chMemberUntil") + " " + String(sub.paidUntil) : String(sub.fingerprint || "") }),
        h("button", {
          cls: "btn btn--tiny", text: t("chApprove"),
          "data-ch": String(sub.channel || ""), "data-key": String(sub.publicKey || ""),
          onclick: "PPX.channelApprove(this)"
        }),
        h("button", {
          cls: "btn btn--tiny", text: t("chRevoke"),
          "data-ch": String(sub.channel || ""), "data-key": String(sub.publicKey || ""),
          onclick: "PPX.channelRevoke(this)"
        })
      ]));
    });
  }
  var earnings = snap.earnings || [];
  var earnSlot = el("ch-earnings");
  if (earnSlot) {
    clear(earnSlot);
    if (!earnings.length) { earnSlot.appendChild(emptyState("chNoEarnings")); }
    earnings.forEach(function (row) {
      earnSlot.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "mono mute", text: stampOf(dateOf(row.at)) }),
        h("span", { cls: "mono", text: String(row.channel || "") }),
        h("span", { text: String(row.kind || "") }),
        h("span", { cls: "mono mute", text: String(row.sku || "") + (row.quantity > 1 ? " ×" + String(row.quantity) : "") }),
        h("span", { cls: "mute", text: String(row.note || "") })
      ]));
    });
  }
  var tasks = snap.tasks || [];
  var taskSlot = el("ch-tasks");
  if (taskSlot) {
    clear(taskSlot);
    if (!tasks.length) { taskSlot.appendChild(emptyState("chNoTasks")); }
    tasks.forEach(function (task) {
      taskSlot.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "mono", text: String(task.task || "") }),
        h("span", { text: String(task.kind || "") }),
        h("span", { cls: "tag" + (task.status === "open" ? " tag--off" : " tag--ok"), text: String(task.status || "") }),
        h("span", { cls: "mute", text: String(task.reward || "") + (task.rewardDays ? " · " + String(task.rewardDays) : "") }),
        h("span", { cls: "mono mute", text: String(task.deadline || "") }),
        h("span", { cls: "mute", text: task.rejection ? String(task.rejection) : (task.outputSha256 ? chShort(task.outputSha256) : "") })
      ]));
    });
  }
  var mirrors = snap.mirrors || [];
  var mirrorSlot = el("ch-mirrors");
  if (mirrorSlot) {
    clear(mirrorSlot);
    if (!mirrors.length) { mirrorSlot.appendChild(emptyState("chNoMirrors")); }
    mirrors.forEach(function (mirror) {
      mirrorSlot.appendChild(h("div", { cls: "list__row" }, [
        h("strong", { text: String(mirror.displayName || mirror.node || "") }),
        h("span", { cls: "mono mute", text: String(mirror.node || "") }),
        h("span", { cls: "mute", text: String(mirror.announcements || 0) }),
        h("span", { cls: "mono mute", text: mirror.lastSeenAt ? String(mirror.lastSeenAt) : "—" })
      ]));
    });
  }
  renderBTCPay();
}
function fetchChannels(force) {
  if (S.chLoading) { return Promise.resolve(S.chSnapshot); }
  if (!force && S.chSnapshot) { renderChannelsPanel(); return Promise.resolve(S.chSnapshot); }
  S.chLoading = true;
  S.chError = null;
  renderChannelsPanel();
  return api(ROUTE.channels, { method: "GET" }).then(function (snapshot) {
    S.chLoading = false;
    S.chSnapshot = snapshot || null;
    renderChannelsPanel();
    return S.chSnapshot;
  }).catch(function (error) {
    S.chLoading = false;
    S.chError = error && error.message ? String(error.message) : String(error);
    renderChannelsPanel();
  });
}
function channelCreate() {
  var id = chInput("ch-id");
  if (!id) { toast("warn", t("chError")); return; }
  channelSend({
    verb: "create_channel",
    channel: id,
    title: chInput("ch-name") || id,
    detail: chInput("ch-desc") || undefined,
    access: chInput("ch-access") || "free"
  }, "chCreated");
}
function channelPublish() {
  var channel = chInput("ch-pub-channel");
  var name = chInput("ch-pub-name");
  if (!channel || !name) { toast("warn", t("chPublishFailed")); return; }
  channelSend({
    verb: "publish",
    channel: channel,
    name: name,
    title: chInput("ch-pub-title") || undefined
  }, "chPublished");
}
function channelPublishInbox() {
  var channel = chInput("ch-pub-channel");
  if (!channel) { toast("warn", t("chPublishFailed")); return; }
  channelSend({ verb: "publish_inbox", channel: channel }, "chPublished");
}
function channelLink(button) {
  var id = String((button && button.getAttribute("data-ch")) || "");
  if (!id) { return; }
  chMintLink(id).then(function (report) {
    var link = report && report.link ? String(report.link) : "";
    if (!link) { toast("warn", t("chError")); return; }
    S.chLinkFor = id;
    S.chLink = link;
    copyText(link);
    toast("ok", t("chLinkMinted"));
    renderChannelsPanel();
  }).catch(function (error) { fail("chError", error); });
}
function channelQR(button) {
  var id = String((button && button.getAttribute("data-ch")) || "");
  if (!id) { return; }
  var ready = (S.chLinkFor === id && S.chLink)
    ? Promise.resolve(S.chLink)
    : chMintLink(id).then(function (report) { return report && report.link ? String(report.link) : ""; });
  ready.then(function (link) {
    if (!link) { toast("err", t("chQRFailed")); return null; }
    S.chLinkFor = id;
    S.chLink = link;
    var params = new URLSearchParams();
    params.set("link", link);
    params.set("size", "320");
    if (TOKEN) { params.set("t", TOKEN); }
    return fetch(ROUTE.channelLink + "?" + params.toString(), { cache: "no-store" }).then(function (response) {
      if (!response.ok) { throw new Error(String(response.status)); }
      return response.blob();
    }).then(function (blob) {
      if (S.chQRUrl) { URL.revokeObjectURL(S.chQRUrl); }
      S.chQRUrl = URL.createObjectURL(blob);
      S.chQRFor = id;
      renderChannelsPanel();
    });
  }).catch(function (error) {
    toast("err", t("chQRFailed") + " · " + (error && error.message ? String(error.message) : String(error)));
  });
}
function channelAccess(button) {
  var channel = String((button && button.getAttribute("data-ch")) || "");
  var access = String((button && button.getAttribute("data-access")) || "");
  if (!channel) { return; }
  channelSend({
    verb: "set_access",
    channel: channel,
    access: access === "members" ? "free" : "members"
  }, "chSubActed");
}
function channelApprove(button) { chSubAction(button, "approve_subscriber"); }
function channelRevoke(button) { chSubAction(button, "revoke_subscriber"); }
function chSubAction(button, verb) {
  var channel = String((button && button.getAttribute("data-ch")) || "");
  var key = String((button && button.getAttribute("data-key")) || "");
  if (!channel || !key) { toast("warn", t("chSubActFailed")); return; }
  channelSend({ verb: verb, channel: channel, publicKey: key }, "chSubActed");
}
function channelApproveByKey() { chSubByKey("approve_subscriber"); }
function channelRevokeByKey() { chSubByKey("revoke_subscriber"); }
function chSubByKey(verb) {
  var channel = chInput("ch-sub-channel");
  var key = chInput("ch-sub-key");
  if (!channel || !key) { toast("warn", t("chSubActFailed")); return; }
  channelSend({ verb: verb, channel: channel, publicKey: key }, "chSubActed");
}
function channelReceipt() { chReceipt(); }
function chReceipt() {
  var channel = chInput("ch-rc-channel");
  var subscriber = chInput("ch-rc-subscriber");
  var receipt = chInput("ch-rc-token");
  if (!channel || !subscriber || !receipt) { toast("warn", t("chReceiptFailed")); return; }
  api(ROUTE.channelReceipt, { method: "POST", json: {
    channel: channel, subscriber: subscriber, receipt: receipt
  } }).then(function (outcome) {
    var note = el("ch-rc-note");
    var parts = [
      t("chRedeemed"),
      t("chKind") + " · " + String(outcome && outcome.kind ? outcome.kind : ""),
      t("chMemberUntil") + " · " + String(outcome && outcome.memberUntil ? outcome.memberUntil : "—"),
      t("chEnvelopes") + " · " + fmt(outcome && outcome.envelopes ? outcome.envelopes.length : 0, 0)
    ];
    if (note) { note.hidden = false; note.textContent = parts.join("  ·  "); }
    toast("ok", t("chRedeemed"));
    fetchChannels(true);
  }).catch(function (error) { fail("chReceiptFailed", error); });
}
function channelTrustMirror() {
  var key = chInput("ch-mirror-key");
  if (!key) { toast("warn", t("chError")); return; }
  var fields = { verb: "trust_mirror", publicKey: key };
  var name = chInput("ch-mirror-node");
  if (name) { fields.displayName = name; }
  channelSend(fields, "chMirrorTrusted");
}
/* ------------------------------------ external video ingest & watched folder */
function chIngestNote(message) {
  var note = el("ch-ingest-note");
  if (!note) { return; }
  note.hidden = !message;
  note.textContent = message ? String(message) : "";
}
function channelIngestPick() {
  var input = el("ch-ingest-file");
  if (input) { input.click(); }
}
function channelIngestFile(input) {
  var file = input && input.files && input.files[0] ? input.files[0] : null;
  if (input) { input.value = ""; }
  if (file) { channelIngestUpload(file); }
}
function chIngestAllowed(name) {
  var lower = String(name || "").toLowerCase();
  return [".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi"].some(function (ext) {
    return lower.length > ext.length && lower.slice(-ext.length) === ext;
  });
}
function chIngestBase64(buffer) {
  var bytes = new Uint8Array(buffer);
  var pieces = [];
  var step = 0x4000;
  for (var index = 0; index < bytes.length; index += step) {
    pieces.push(String.fromCharCode.apply(null, bytes.subarray(index, index + step)));
  }
  return btoa(pieces.join(""));
}
function channelIngestUpload(file) {
  if (!file) { return; }
  var channel = chInput("ch-ingest-channel");
  if (!channel) { toast("warn", t("chChannelNeeded")); return; }
  if (!chIngestAllowed(file.name)) { toast("warn", t("chIngestUnsupported")); return; }
  var total = Math.floor(Number(file.size));
  if (!(total > 0)) { toast("warn", t("chIngestFailed")); return; }
  var chunkSize = 2 * 1024 * 1024;
  var uploadId = "up" + Date.now().toString(36) + Math.random().toString(36).slice(2, 10);
  var title = chInput("ch-ingest-title");
  var coverRaw = chInput("ch-ingest-cover");
  var cover = coverRaw === "" ? undefined : Number(coverRaw);
  if (cover !== undefined && (isNaN(cover) || cover < 0)) { toast("warn", t("chIngestFailed")); return; }
  var offset = 0;
  function progress() {
    var pct = total > 0 ? Math.min(100, Math.round((offset / total) * 100)) : 100;
    chIngestNote(t("chIngestUploading") + " · " + String(pct) + "% · " + String(file.name || ""));
  }
  function sendChunk() {
    if (offset >= total) { return Promise.resolve(null); }
    var end = Math.min(total, offset + chunkSize);
    var start = offset;
    return file.slice(start, end).arrayBuffer().then(function (buffer) {
      var fields = {
        verb: "ingest_chunk",
        channel: channel,
        name: String(file.name || ""),
        uploadId: uploadId,
        uploadOffset: start,
        uploadTotal: total,
        uploadData: chIngestBase64(buffer)
      };
      if (title) { fields.title = title; }
      if (cover !== undefined) { fields.coverAt = cover; }
      return api(ROUTE.channelControl, { method: "POST", json: fields });
    }).then(function (report) {
      offset = end;
      progress();
      if (offset >= total) { return report; }
      return sendChunk();
    });
  }
  progress();
  sendChunk().then(function (report) {
    chIngestNote(report && report.detail ? String(report.detail) : t("chIngestUploaded"));
    toast("ok", t("chIngestUploaded"));
    fetchChannels(true);
  }).catch(function (error) {
    chIngestNote(error && error.message ? String(error.message) : String(error));
    fail("chIngestFailed", error);
  });
}
function wireChannelDrop() {
  var zone = el("ch-ingest-drop");
  if (!zone || zone.getAttribute("data-wired") === "1") { return; }
  zone.setAttribute("data-wired", "1");
  zone.addEventListener("dragover", function (event) {
    event.preventDefault();
    zone.style.borderColor = "var(--accent)";
  });
  zone.addEventListener("dragleave", function () {
    zone.style.borderColor = "";
  });
  zone.addEventListener("drop", function (event) {
    event.preventDefault();
    zone.style.borderColor = "";
    var files = event.dataTransfer && event.dataTransfer.files ? event.dataTransfer.files : null;
    if (files && files.length) { channelIngestUpload(files[0]); }
  });
}
function channelWatchSet() {
  var channel = chInput("ch-watch-channel");
  var path = chInput("ch-watch-path");
  if (!channel) { toast("warn", t("chChannelNeeded")); return; }
  if (!path) { toast("warn", t("chWatchNeedPath")); return; }
  channelSend({ verb: "set_watched_folder", channel: channel, path: path }, "chWatchLinked");
}
function channelWatchScan() {
  var channel = chInput("ch-watch-channel");
  if (!channel) { toast("warn", t("chChannelNeeded")); return; }
  channelSend({ verb: "scan_watched_folder", channel: channel }, "chWatchScanned");
}
function channelWatchClear() {
  var channel = chInput("ch-watch-channel");
  if (!channel) { toast("warn", t("chChannelNeeded")); return; }
  channelSend({ verb: "clear_watched_folder", channel: channel }, "chWatchCleared");
}
function channelDirectSave() {
  var channel = chInput("ch-direct-channel");
  if (!channel) { toast("warn", t("chChannelNeeded")); return; }
  channelSend({
    verb: "set_direct_connect",
    channel: channel,
    enabled: chInput("ch-direct-enabled") !== "off"
  }, "chDirectSaved");
}
/* ------------------------------------------- payout settings (BTCPay) */
/* Every request carries the channel and one action; the node refuses before
   the network on secret-shaped input, and the API key itself never appears in
   a response, an error or this page. Transient results (address previews,
   test-invoice QR) live in S and survive panel re-renders. */
function chPayNote(message) {
  var note = el("ch-pay-note");
  if (!note) { return; }
  note.hidden = !message;
  note.textContent = message ? String(message) : "";
}
function chPayRequest(action, extra) {
  var channel = chInput("ch-pay-channel");
  if (!channel) { toast("warn", t("chPayChannelNeeded")); return null; }
  var body = { channel: channel, action: action };
  if (extra) {
    Object.keys(extra).forEach(function (key) {
      if (extra[key] !== undefined && extra[key] !== "") { body[key] = extra[key]; }
    });
  }
  return api(ROUTE.channelBTCPay, { method: "POST", json: body });
}
function chPayFail(error) {
  chPayNote(error && error.message ? String(error.message) : String(error));
  fail("chPayFailed", error);
}
function channelPayout() {
  var channel = chInput("ch-payout-channel");
  var address = chInput("ch-payout-address");
  if (!channel || !address) { toast("warn", t("chPayoutFailed")); return; }
  var kind = chInput("ch-payout-kind") || "bitcoin";
  channelSend({ verb: "set_payout", channel: channel, kind: kind, address: address }, "chPayoutSaved")
    .then(function (report) {
      var note = el("ch-payout-note");
      if (note && report) {
        note.hidden = false;
        note.textContent = t("chPayoutSaved") + " · " + String(report.status || kind);
      }
    });
}
function channelPayBind() {
  var wallet = chInput("ch-pay-wallet");
  if (!wallet) { toast("warn", t("chPayWalletNeeded")); return; }
  var pending = chPayRequest("bind", {
    derivationScheme: wallet, server: chInput("ch-pay-server")
  });
  if (!pending) { return; }
  S.chPayAddresses = [];
  S.chPayInvoice = null;
  pending.then(function (outcome) {
    chPayNote(t("chPayBound") + (outcome && outcome.detail ? " · " + String(outcome.detail) : ""));
    toast("ok", t("chPayBound"));
    fetchChannels(true);
  }).catch(chPayFail);
}
function channelPayReplace() {
  var wallet = chInput("ch-pay-wallet");
  if (!wallet) { toast("warn", t("chPayWalletNeeded")); return; }
  var pending = chPayRequest("replace_wallet", { derivationScheme: wallet });
  if (!pending) { return; }
  if (chPayArm("chPayReplaceArmed", wallet, "chPayReplace")) {
    pending.then(function (outcome) {
      chPayNote(t("chPayWalletReplaced") + (outcome && outcome.detail ? " · " + String(outcome.detail) : ""));
      toast("ok", t("chPayWalletReplaced"));
      fetchChannels(true);
    }).catch(chPayFail);
  }
}
function chPayArm(key, token, labelKey) {
  if (S[key] === token) { S[key] = ""; return true; }
  S[key] = token;
  toast("warn", t(labelKey) + " · " + t("chPayArmConfirm"));
  return false;
}
function channelPayUnbind() {
  var channel = chInput("ch-pay-channel");
  if (!channel) { toast("warn", t("chPayChannelNeeded")); return; }
  if (!chPayArm("chPayUnbindArmed", channel, "chPayUnbind")) { return; }
  var pending = chPayRequest("unbind");
  if (!pending) { return; }
  pending.then(function (outcome) {
    S.chPayAddresses = [];
    S.chPayInvoice = null;
    chPayNote(t("chPayUnbound") + (outcome && outcome.detail ? " · " + String(outcome.detail) : ""));
    toast("ok", t("chPayUnbound"));
    fetchChannels(true);
  }).catch(chPayFail);
}
function channelPayPreview() {
  var pending = chPayRequest("preview");
  if (!pending) { return; }
  pending.then(function (outcome) {
    S.chPayAddresses = (outcome && outcome.addresses) || [];
    chPayNote(outcome && outcome.detail ? String(outcome.detail) : "");
    renderChannelsPanel();
  }).catch(chPayFail);
}
function channelPayInvoices() {
  var pending = chPayRequest("invoices");
  if (!pending) { return; }
  chPayNote(t("chPaySyncing"));
  pending.then(function (outcome) {
    var unlocked = outcome && outcome.autoUnlocked ? Number(outcome.autoUnlocked) : 0;
    chPayNote(t("chPaySynced") + " · " + t("chPayUnlocked") + " " + fmt(unlocked, 0)
      + (outcome && outcome.detail ? " · " + String(outcome.detail) : ""));
    toast("ok", t("chPaySynced"));
    fetchChannels(true);
  }).catch(chPayFail);
}
function channelPayTest() {
  var pending = chPayRequest("test_invoice");
  if (!pending) { return; }
  pending.then(function (outcome) {
    S.chPayInvoice = (outcome && outcome.invoice) || null;
    chPayNote(t("chPayTestCreated") + (outcome && outcome.detail ? " · " + String(outcome.detail) : ""));
    toast("ok", t("chPayTestCreated"));
    renderChannelsPanel();
    fetchChannels(true);
  }).catch(chPayFail);
}
function channelCompute() {
  var channel = chInput("ch-compute-channel");
  if (!channel) { toast("warn", t("chError")); return; }
  channelSend({
    verb: "set_compute_tipping",
    channel: channel,
    enabled: chInput("ch-compute") !== "off"
  }, "chComputeSaved");
}
function chPayStatusClass(status) {
  var value = String(status || "").toLowerCase();
  if (value === "settled") { return " tag--ok"; }
  if (value === "expired" || value === "invalid") { return " tag--bad"; }
  return " tag--off";
}
function renderBTCPay() {
  var cards = chData().btcpay || [];
  var slot = el("ch-pay-invoices");
  if (slot) {
    clear(slot);
    if (!cards.length) { slot.appendChild(emptyState("chPayNoBinding")); }
    cards.forEach(function (card) {
      slot.appendChild(h("div", { cls: "list__row" }, [
        h("strong", { text: String(card.channel || "") }),
        h("span", { cls: "tag tag--ok", text: t("chPayBoundTag") }),
        h("span", { cls: "mono mute", text: String(card.storeName || card.storeID || "") }),
        h("span", { cls: "mono mute", text: String(card.server || "") }),
        h("span", { cls: "mono mute", text: String(card.walletKind || "") + " · " + chShort(card.walletFingerprint) }),
        h("span", { cls: "mute", text: card.secretsPersistent === false ? t("chPayMemoryOnly") : t("chPayKeychain") }),
        h("span", { cls: "mono mute", text: card.lastSyncedAt ? String(card.lastSyncedAt) : t("chPayNeverSynced") })
      ]));
      (card.invoices || []).forEach(function (row) {
        slot.appendChild(h("div", { cls: "list__row" }, [
          h("span", { cls: "mono mute", text: String(row.invoiceID || "") }),
          h("span", { cls: "tag" + chPayStatusClass(row.status), text: String(row.status || "") }),
          h("span", { cls: "mono", text: fmt(row.amountSats, 0) + " sats" }),
          h("span", { cls: "mute", text: String(row.kind || "") }),
          h("span", { cls: "mono mute", text: String(row.sku || "") }),
          h("span", { cls: "mute", text: row.processedAt ? t("chPayProcessed") + (row.note ? " · " + String(row.note) : "") : String(row.note || "") })
        ]));
      });
    });
  }
  var addressSlot = el("ch-pay-addresses");
  if (addressSlot) {
    clear(addressSlot);
    (S.chPayAddresses || []).forEach(function (preview) {
      var row = h("div", { cls: "list__row" }, [
        h("span", { cls: "mono", text: String(preview.address || "") })
      ]);
      if (preview.qrPNGBase64) {
        row.appendChild(h("img", {
          src: "data:image/png;base64," + String(preview.qrPNGBase64),
          alt: t("chQR"), width: "160", height: "160"
        }));
      }
      addressSlot.appendChild(row);
    });
  }
  var qrSlot = el("ch-pay-invoice-qr");
  if (qrSlot) {
    clear(qrSlot);
    var preview = S.chPayInvoice;
    if (preview) {
      var block = h("div", { cls: "stack" });
      block.appendChild(h("span", { cls: "mono mute", text: String(preview.invoiceID || "") }));
      if (preview.checkoutLink) {
        block.appendChild(h("div", { cls: "mono", text: String(preview.checkoutLink) }));
      }
      if (preview.qrPNGBase64) {
        block.appendChild(h("img", {
          src: "data:image/png;base64," + String(preview.qrPNGBase64),
          alt: t("chQR"), width: "320", height: "320"
        }));
      }
      qrSlot.appendChild(block);
    }
  }
}

/* ----------------------------------------------- tip payments wizard */
var TIP_COINS = ["USDT-TRC20", "USDT-POLYGON", "LTC", "BTC"];
var TIP_DEFAULT_LIMITS = { "USDT-TRC20": "100", "USDT-POLYGON": "100", "LTC": "1", "BTC": "0.01" };
function tipCoinId(coin) { return String(coin || "").replace(/[^A-Za-z0-9]/g, "_"); }
function tipInput(id) { var node = el(id); return node ? String(node.value || "").trim() : ""; }
function tipStamp(value) {
  var date = dateOf(value);
  if (!date) { return "—"; }
  function pad(x) { return x < 10 ? "0" + x : String(x); }
  return date.getFullYear() + "-" + pad(date.getMonth() + 1) + "-" + pad(date.getDate()) + " " + clockOf(date);
}
function tipCoinConfig(coin) {
  var config = (S.tipSnapshot && S.tipSnapshot.coins) || [];
  var found = null;
  config.forEach(function (row) { if (row && String(row.coin || "") === coin) { found = row; } });
  return found;
}
function tipDraftState() {
  if (!S.tipDraft) { S.tipDraft = { enabled: {}, address: {}, limit: {} }; }
  return S.tipDraft;
}
function tipEnsureDraft(snap) {
  if (!snap) { return null; }
  var draft = tipDraftState();
  TIP_COINS.forEach(function (coin) {
    var row = tipCoinConfig(coin) || {};
    if (draft.enabled[coin] === undefined) { draft.enabled[coin] = Boolean(row.enabled); }
    if (draft.address[coin] === undefined) { draft.address[coin] = String(row.address || ""); }
    if (draft.limit[coin] === undefined) { draft.limit[coin] = String(row.limit || TIP_DEFAULT_LIMITS[coin] || ""); }
  });
  return draft;
}
function tipOrderLabel(status) {
  var map = { UNPAID: "tipOrderUnpaid", PARTIAL: "tipOrderPartial", PAID: "tipOrderPaid", EXPIRED: "tipOrderExpired" };
  return map[status] ? t(map[status]) : "—";
}
function tipOrderKind(status) {
  if (status === "PAID") { return "ok"; }
  if (status === "PARTIAL") { return "warn"; }
  if (status === "EXPIRED") { return "off"; }
  return "";
}
function tipDeliveryLabel(status) {
  var map = { NONE: "tipDeliveryNone", PENDING: "tipDeliveryPending", DELIVERED: "tipDeliveryDelivered", FAILED: "tipDeliveryFailed" };
  return map[status] ? t(map[status]) : "—";
}
function tipDeliveryKind(status) {
  if (status === "DELIVERED") { return "ok"; }
  if (status === "FAILED") { return "bad"; }
  if (status === "PENDING") { return "warn"; }
  return "off";
}
function tipReadinessKey(readiness) {
  if (readiness === "ready") { return "tipReadinessReady"; }
  if (readiness === "syncing") { return "tipReadinessSyncing"; }
  return "tipReadinessOffline";
}
function tipReadinessKind(readiness) {
  if (readiness === "ready") { return "ok"; }
  if (readiness === "syncing") { return "warn"; }
  return "bad";
}
function tipFriendlyErrorKey(error) {
  if (!error || typeof error.status !== "number" || error.status === 0) { return "tipErrorNetwork"; }
  if (error.status === 400 || error.status === 403 || error.status === 409 || error.status === 422) { return "tipErrorInput"; }
  return "tipErrorUnexpected";
}
function tipGatewayPhase(snap) {
  var setup = (snap && snap.setup) || null;
  var gateway = (snap && snap.gateway) || {};
  if (setup && setup.active) { return setup.phase === "activating" ? "activating" : "preparing"; }
  if (setup && setup.phase === "failed") { return "failed"; }
  if (gateway.initialized) { return "ready"; }
  if (setup && setup.phase === "ready") { return "ready"; }
  return "idle";
}
function tipShowCollect(report) { S.tipCollectReport = report || null; }
function tipEnsureSetupPolling(active) {
  if (active && !S.tipSetupTimer) {
    S.tipSetupTimer = window.setTimeout(function () {
      S.tipSetupTimer = null;
      fetchTipping(true);
    }, 900);
  } else if (!active && S.tipSetupTimer) {
    window.clearTimeout(S.tipSetupTimer);
    S.tipSetupTimer = null;
  }
}
function renderTippingPanel() {
  var snap = S.tipSnapshot;
  var gateway = (snap && snap.gateway) || {};
  var stats = (snap && snap.stats) || {};
  var selfCheck = (snap && snap.selfCheck) || {};
  var setup = (snap && snap.setup) || null;
  var loaded = Boolean(snap);
  var phase = tipGatewayPhase(snap);
  var active = phase === "preparing" || phase === "activating";
  var unlocked = phase === "ready";

  var badge = el("tip-badge");
  if (badge) {
    var badgeLabel = t("loadingShort"), badgeKind = "off";
    if (snap) {
      if (!snap.available) { badgeLabel = t("tipUnavailableShort"); badgeKind = "bad"; }
      else if (gateway.running) { badgeLabel = t("tipRunning"); badgeKind = "ok"; }
      else if (gateway.initialized) { badgeLabel = t("tipStopped"); badgeKind = "warn"; }
      else if (phase === "preparing") { badgeLabel = t("tipStagePreparing"); badgeKind = "accent"; }
      else if (phase === "activating") { badgeLabel = t("tipStageActivating"); badgeKind = "accent"; }
      else if (phase === "failed") { badgeLabel = t("tipStageFailed"); badgeKind = "bad"; }
      else { badgeLabel = t("tipUninitialized"); badgeKind = "off"; }
    }
    badge.className = "tag tag--" + badgeKind;
    badge.textContent = badgeLabel;
  }

  var warning = el("tip-warning");
  if (warning) {
    var warningText = "";
    if (S.tipErrorKey) { warningText = t(S.tipErrorKey); }
    else if (phase === "failed") { warningText = t("tipSetupFailed"); }
    else if (snap && snap.available === false) { warningText = t("tipUnavailable"); }
    warning.textContent = warningText;
    warning.hidden = !warningText;
  }

  var quick = el("tip-quick-start");
  if (quick) {
    quick.hidden = unlocked || active;
    quick.disabled = Boolean(S.tipBusy) || !loaded;
  }

  var progress = el("tip-progress");
  var showProgress = loaded && phase !== "idle";
  if (progress) { progress.hidden = !showProgress; }
  if (showProgress) {
    var order = { preparing: 0, activating: 1, ready: 2 };
    var current = order[phase];
    var failedIndex = Math.max(0, Math.min(2, (Number(setup && setup.step) || 1) - 1));
    var pct = phase === "ready" ? 100 : Math.round((((phase === "failed" ? failedIndex + 1 : (current === undefined ? 1 : current + 1))) / 3) * 100);
    var bar = el("tip-progress-bar");
    if (bar) { bar.style.width = pct + "%"; }
    var stagesSlot = el("tip-stages");
    if (stagesSlot) {
      clear(stagesSlot);
      ["tipStagePreparing", "tipStageActivating", "tipStageReady"].forEach(function (key, index) {
        var kind = "off";
        if (phase === "failed") {
          kind = index < failedIndex ? "ok" : (index === failedIndex ? "bad" : "off");
        } else if (phase === "ready") {
          kind = "ok";
        } else if (current !== undefined) {
          kind = index < current ? "ok" : (index === current ? "accent" : "off");
        }
        stagesSlot.appendChild(h("div", { cls: "list__row" }, [
          pvTag(t(key), kind)
        ]));
      });
    }
  }

  var adminBox = el("tip-admin-box");
  if (adminBox) {
    adminBox.hidden = !(phase === "preparing" && setup && setup.requiresAdminAuthorization);
  }
  tipEnsureSetupPolling(Boolean(snap && snap.available) && active);

  var lockedNote = el("tip-locked-note");
  if (lockedNote) { lockedNote.hidden = unlocked || !loaded; }
  var walletStep = el("tip-wallet-step");
  if (walletStep) { walletStep.hidden = !unlocked; }

  var walletNote = el("tip-wallet-note");
  if (walletNote) {
    var walletText = S.tipFormErrorKey ? t(S.tipFormErrorKey) : "";
    walletNote.textContent = walletText;
    walletNote.hidden = !walletText;
  }

  var draft = unlocked ? tipEnsureDraft(snap) : null;

  var coinSlot = el("tip-coins");
  if (coinSlot) {
    clear(coinSlot);
    TIP_COINS.forEach(function (coin) {
      var row = tipCoinConfig(coin) || {};
      var box = h("input", { type: "checkbox", id: "tip-coin-" + tipCoinId(coin) });
      box.checked = Boolean(draft && draft.enabled[coin]);
      box.addEventListener("change", function () {
        tipDraftState().enabled[coin] = Boolean(box.checked);
      });
      var configured = Boolean(row.enabled && row.address && row.limit);
      coinSlot.appendChild(h("div", { cls: "list__row" }, [
        h("label", { cls: "check" }, [box, h("span", { cls: "mono", text: coin })]),
        pvTag(t(configured ? "tipConfigured" : "tipNotConfigured"), configured ? "ok" : "off")
      ]));
    });
  }

  var walletSlot = el("tip-wallets");
  if (walletSlot) {
    clear(walletSlot);
    TIP_COINS.forEach(function (coin) {
      var key = tipCoinId(coin);
      var address = h("input", {
        type: "text", id: "tip-addr-" + key, dir: "ltr", spellcheck: "false",
        placeholder: t("tipAddrPlaceholder"), "aria-label": coin + " " + t("tipAddrPlaceholder")
      });
      address.value = String((draft && draft.address[coin]) || "");
      address.addEventListener("input", function () {
        tipDraftState().address[coin] = address.value;
      });
      walletSlot.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "mono", text: coin }), address
      ]));
    });
  }

  var limitSlot = el("tip-limits");
  if (limitSlot) {
    clear(limitSlot);
    TIP_COINS.forEach(function (coin) {
      var key = tipCoinId(coin);
      var limit = h("input", {
        type: "text", id: "tip-limit-" + key, dir: "ltr", spellcheck: "false",
        placeholder: t("tipLimitPlaceholder"), "aria-label": coin + " " + t("tipLimitLabel")
      });
      limit.value = String((draft && draft.limit[coin]) || TIP_DEFAULT_LIMITS[coin] || "");
      limit.addEventListener("input", function () {
        tipDraftState().limit[coin] = limit.value;
      });
      limitSlot.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "mono", text: coin }), limit
      ]));
    });
  }

  var saveWallets = el("tip-save-wallets");
  if (saveWallets) { saveWallets.disabled = Boolean(S.tipBusy) || !unlocked; }

  var statsSlot = el("tip-stats");
  if (statsSlot) {
    clear(statsSlot);
    if (S.tipLoading && !snap) {
      statsSlot.appendChild(emptyState("loadingShort"));
    } else if (!snap || !snap.available) {
      statsSlot.appendChild(emptyState("tipUnavailable"));
    } else {
      var totals = (stats.totalByCoin || []).map(function (row) {
        return String(row.coin || "") + " " + String(row.amount || "");
      }).join(" · ");
      var statusValue;
      if (phase === "preparing") { statusValue = t("tipStagePreparing"); }
      else if (phase === "activating") { statusValue = t("tipStageActivating"); }
      else { statusValue = gateway.initialized ? (gateway.running ? t("tipRunning") : t("tipStopped")) : t("tipUninitialized"); }
      statsSlot.appendChild(statCard("tipStatStatus", statusValue,
        t("tipStatPendingNote") + " " + String(stats.pendingOrders || 0) + " · " + String(stats.partialOrders || 0), true));
      statsSlot.appendChild(statCard("tipStatPaid", String(stats.totalPaidOrders || 0),
        t("tipStatDeliveredNote") + " " + String(stats.deliveredReceipts || 0), true));
      statsSlot.appendChild(statCard("tipStatVolume", totals || "—", "", true, true));
    }
  }

  var checkSlot = el("tip-checks");
  if (checkSlot) {
    clear(checkSlot);
    var checkRows = selfCheck.coins || [];
    if (!checkRows.length) {
      checkSlot.appendChild(emptyState("tipChecksEmpty"));
    } else {
      checkRows.forEach(function (row) {
        var readiness = String(row.readiness || "offline");
        checkSlot.appendChild(h("div", { cls: "list__row" }, [
          h("span", { cls: "mono", text: String(row.coin || "") }),
          pvTag(t(tipReadinessKey(readiness)), tipReadinessKind(readiness))
        ]));
      });
      checkSlot.appendChild(h("p", { cls: "field__note", text: t("tipCheckedAt") + " " + tipStamp(selfCheck.checkedAt) }));
    }
  }

  var collectNote = el("tip-collect-note");
  if (collectNote) {
    var report = S.tipCollectReport;
    if (!report) {
      collectNote.textContent = "";
      collectNote.hidden = true;
    } else {
      var collectRows = report.rows || [];
      var parts = collectRows.map(function (row) {
        return String(row.coin || "") + " " + t(row.ok ? "tipCollectRowOk" : "tipCollectRowFailed");
      });
      var allOK = collectRows.length > 0 && collectRows.every(function (row) { return Boolean(row.ok); });
      parts.push(t(allOK || (report.ok && !collectRows.length) ? "tipCollectDone" : "tipCollectPartial"));
      collectNote.textContent = parts.join(" · ");
      collectNote.hidden = false;
    }
  }

  var recentSlot = el("tip-recent");
  if (recentSlot) {
    clear(recentSlot);
    var recent = (snap && snap.recent) || [];
    if (!recent.length) {
      recentSlot.appendChild(emptyState("tipRecentEmpty"));
    } else {
      recentSlot.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "field__label", text: t("tipColTime") }),
        h("span", { cls: "field__label", text: t("tipColCoin") }),
        h("span", { cls: "field__label", text: t("tipColAmount") }),
        h("span", { cls: "field__label", text: t("tipColStatus") }),
        h("span", { cls: "field__label", text: t("tipColDelivery") })
      ]));
      recent.forEach(function (row) {
        recentSlot.appendChild(h("div", { cls: "list__row" }, [
          h("span", { cls: "mono", text: tipStamp(row.paidAt || row.createdAt) }),
          h("span", { cls: "mono", text: String(row.coin || "") }),
          h("span", { cls: "mono", text: String(row.amount || "") }),
          pvTag(tipOrderLabel(row.chainStatus), tipOrderKind(row.chainStatus)),
          pvTag(tipDeliveryLabel(row.deliveryStatus), tipDeliveryKind(row.deliveryStatus))
        ]));
      });
    }
  }
}
function fetchTipping(force) {
  if (S.tipLoading) { return Promise.resolve(S.tipSnapshot); }
  if (!force && S.tipSnapshot) { renderTippingPanel(); return Promise.resolve(S.tipSnapshot); }
  S.tipLoading = true;
  renderTippingPanel();
  return api(ROUTE.tippingSnapshot, { method: "GET" }).then(function (snapshot) {
    S.tipLoading = false;
    S.tipSnapshot = snapshot || null;
    S.tipErrorKey = null;
    if (S.tipRetryTimer) { window.clearTimeout(S.tipRetryTimer); S.tipRetryTimer = null; }
    renderTippingPanel();
    return S.tipSnapshot;
  }).catch(function (error) {
    S.tipLoading = false;
    S.tipErrorKey = tipFriendlyErrorKey(error);
    if (!S.tipRetryTimer) {
      S.tipRetryTimer = window.setTimeout(function () {
        S.tipRetryTimer = null;
        fetchTipping(true);
      }, 4000);
    }
    renderTippingPanel();
  });
}
function tipSend(fields, okKey) {
  if (S.tipBusy) { return Promise.resolve(null); }
  var walletSave = Boolean(fields && fields.verb === "save_and_start");
  S.tipBusy = true;
  S.tipErrorKey = null;
  if (walletSave) { S.tipFormErrorKey = null; }
  renderTippingPanel();
  return api(ROUTE.tippingControl, { method: "POST", json: fields }).then(function (report) {
    S.tipBusy = false;
    if (report && report.snapshot) { S.tipSnapshot = report.snapshot; }
    if (walletSave) { S.tipDraft = null; S.tipFormErrorKey = null; }
    if (report && report.collect) { tipShowCollect(report.collect); }
    if (report && report.ok === false) {
      var key = walletSave ? "tipErrorUnexpected" : (fields && fields.verb === "manual_collect" ? "tipCollectPartial" : "tipErrorUnexpected");
      if (walletSave) { S.tipFormErrorKey = key; } else { S.tipErrorKey = key; }
      toast("warn", t(key));
    } else if (okKey) {
      toast("ok", t(okKey));
    }
    renderTippingPanel();
    return report;
  }).catch(function (error) {
    S.tipBusy = false;
    var key = tipFriendlyErrorKey(error);
    if (walletSave) { S.tipFormErrorKey = key; } else { S.tipErrorKey = key; }
    toast("err", t("tipError") + " · " + t(key));
    renderTippingPanel();
    return null;
  });
}
function tipQuickStart() {
  return tipSend({ verb: "one_click_enable" }, "");
}
function tipSaveWallets() {
  if (S.tipBusy) { return Promise.resolve(null); }
  var draft = tipDraftState();
  var coins = TIP_COINS.filter(function (coin) { return Boolean(draft.enabled[coin]); });
  function reject(key) {
    S.tipFormErrorKey = key;
    toast("warn", t(key));
    renderTippingPanel();
    return null;
  }
  if (!coins.length) { return Promise.resolve(reject("tipCoinsRequired")); }
  var wallets = [];
  for (var index = 0; index < coins.length; index += 1) {
    var coin = coins[index];
    var address = String(draft.address[coin] || "").trim();
    if (!address) { return Promise.resolve(reject("tipAddressRequired")); }
    var limit = String(draft.limit[coin] || "").trim();
    if (!limit) { limit = String(TIP_DEFAULT_LIMITS[coin] || ""); }
    var numeric = Number(limit);
    if (!limit || !isFinite(numeric) || numeric <= 0 || !/^[0-9]+(\.[0-9]+)?$/.test(limit)) {
      return Promise.resolve(reject("tipLimitInvalid"));
    }
    wallets.push({ coin: coin, address: address, limit: limit, autoCollect: true });
  }
  S.tipFormErrorKey = null;
  return tipSend({ verb: "save_and_start", wallets: wallets }, "tipSaveStartDone");
}
function tipLifecycle(verb) {
  var action = String(verb || "");
  if (action !== "start" && action !== "stop" && action !== "restart") { return Promise.resolve(null); }
  return tipSend({ verb: action }, "tipLifecycleDone");
}
function tipSelfCheck() { return tipSend({ verb: "self_check" }, "tipCheckDone"); }
function tipCollect() { return tipSend({ verb: "manual_collect" }, "tipCollectDone"); }
function tipPoll() { return tipSend({ verb: "poll" }, "tipPollDone"); }
function tippingRefresh(force) { return fetchTipping(force !== false); }

/* ------------------------------------------------------- settings document */
function ensureForm(snap) {
  if (!S.form) {
    S.form = clone(snap.settings || {});
    S.formBase = (snap.settings || {}).revision || 0;
  }
  if (!S.formBuilt) { buildSettingsForm(); S.formBuilt = true; }
}
function markDirty() { S.dirty = true; renderSaveBar(); }
function adoptLanguage(code) {
  var known = localeKnown(code);
  var next = known ? String(code) : "en";
  if (S.lang && S.lang !== "system" && !known) { next = S.lang; }
  S.lang = next;
  S.langPending = false;
  var select = el("lang-select");
  if (select) { select.value = next; }
  document.documentElement.setAttribute("lang", next);
  applyLang();
}
function nodeRevision() { return S.snap && S.snap.settings ? Number(S.snap.settings.revision) : Number(S.formBase) || 0; }
function fieldWrap(labelKey, control, noteNode) {
  return h("label", { cls: "field" }, [
    h("span", { cls: "field__label", text: t(labelKey) }),
    control,
    noteNode || null
  ]);
}
function note(text) { return h("span", { cls: "field__note", text: text }); }
function numField(labelKey, read, write, min, max, noteText, onAfter) {
  var input = h("input", { type: "number", dir: "ltr", min: String(min), max: String(max), step: "1", value: String(read()) });
  var holder = note(noteText === null || noteText === undefined ? "" : noteText);
  input.addEventListener("input", function () {
    var raw = Number(input.value);
    if (isNaN(raw)) { return; }
    var value = Math.max(min, Math.min(max, Math.round(raw)));
    write(value);
    if (onAfter) { holder.textContent = onAfter(value); }
    markDirty();
  });
  return fieldWrap(labelKey, input, noteText === null ? null : holder);
}
function textField(labelKey, read, write, placeholderKey, noteText) {
  /* Free text follows its own first strong character: an Arabic name reads
     right-to-left while a path, host or id reads left-to-right. Technical
     fields below pin `ltr` instead of guessing. */
  var input = h("input", { type: "text", dir: "auto", spellcheck: "false", value: String(read() === undefined || read() === null ? "" : read()) });
  if (placeholderKey) { input.setAttribute("placeholder", t(placeholderKey)); }
  input.addEventListener("input", function () { write(input.value); markDirty(); });
  return fieldWrap(labelKey, input, noteText ? note(t(noteText)) : null);
}
function urlField(labelKey, read, write, placeholder, noteText) {
  var input = h("input", { type: "text", dir: "ltr", spellcheck: "false", value: String(read() || ""), inputmode: "url" });
  if (placeholder) { input.setAttribute("placeholder", placeholder); }
  input.addEventListener("input", function () { write(input.value); markDirty(); });
  return fieldWrap(labelKey, input, noteText ? note(t(noteText)) : null);
}
function secretField(labelKey, read, write) {
  var input = h("input", { type: "password", dir: "ltr", spellcheck: "false", value: String(read() || ""), autocomplete: "off" });
  input.addEventListener("input", function () { write(input.value); markDirty(); });
  var button = h("button", { cls: "btn btn--tiny", text: t("secretShow"), type: "button" });
  button.addEventListener("click", function () {
    if (input.type === "password") { input.type = "text"; button.textContent = t("secretHide"); }
    else { input.type = "password"; button.textContent = t("secretShow"); }
  });
  return fieldWrap(labelKey, h("div", { cls: "list__row" }, [input, button]), null);
}
/* Glisse's switch, ported to the embedded document: the library's own
   stylesheet draws the bed, track, fill and lens thumb, and aria-checked is
   the whole rest state, so no springs are needed to switch it. */
function switchParts() {
  function bed(extra) {
    return h("span", { cls: "lg-switch-bed" + (extra || ""), "aria-hidden": "true" }, [
      h("span", { cls: "lg-switch-track" }, h("span", { cls: "lg-switch-fill" }))
    ]);
  }
  return [
    bed(""),
    bed(" lg-switch-inset"),
    h("span", { cls: "lg-switch-thumb", "aria-hidden": "true" }, h("span", { cls: "lg-thumb-face" }))
  ];
}
function switchControl(checked, onToggle, ariaLabel) {
  var button = h("button", {
    type: "button", role: "switch", cls: "lg-switch",
    "aria-checked": checked ? "true" : "false"
  }, switchParts());
  if (ariaLabel) { button.setAttribute("aria-label", ariaLabel); }
  button.addEventListener("click", function () {
    if (button.disabled) { return; }
    var next = button.getAttribute("aria-checked") !== "true";
    button.setAttribute("aria-checked", next ? "true" : "false");
    onToggle(next);
  });
  return button;
}
function switchRow(labelKey, checked, onToggle, disabled) {
  var label = t(labelKey);
  var toggle = switchControl(Boolean(checked), onToggle, label);
  toggle.disabled = Boolean(disabled);
  return h("div", { cls: "switch-row" }, [h("span", { cls: "switch-row__label", text: label }), toggle]);
}
function checkField(labelKey, read, write) {
  return switchRow(labelKey, read(), function (value) { write(value); markDirty(); });
}
/* Glisse's segmented control, ported to vanilla: a radiogroup on the field's
   glass whose thumb slides by --lg-index. A `null` index leaves it unselected
   until the operator picks a preset. */
function segmentedControl(labelKey, items, selectedIndex, onPick) {
  var bar = h("div", {
    cls: "lg-segmented", role: "radiogroup", "data-size": "md", "aria-label": t(labelKey)
  });
  bar.style.setProperty("--lg-tabs", String(items.length));
  bar.style.setProperty("--lg-index", String(Math.max(selectedIndex, 0)));
  if (selectedIndex < 0) { bar.setAttribute("data-hidden", ""); }
  bar.appendChild(h("span", { cls: "lg-glass lg-tab-bar-glass", "aria-hidden": "true" }));
  bar.appendChild(h("span", { cls: "lg-segmented-thumb", "aria-hidden": "true" }));
  var row = h("span", { cls: "lg-tab-labels", role: "none" });
  var buttons = [];
  function choose(index, focus) {
    buttons.forEach(function (button, at) {
      var on = at === index;
      button.setAttribute("aria-checked", on ? "true" : "false");
      button.setAttribute("tabindex", on ? "0" : "-1");
      if (on) { button.setAttribute("data-selected", ""); } else { button.removeAttribute("data-selected"); }
    });
    bar.style.setProperty("--lg-index", String(Math.max(index, 0)));
    bar.removeAttribute("data-hidden");
    if (focus) { buttons[index].focus(); }
    onPick(items[index], index);
  }
  items.forEach(function (item, index) {
    var button = h("button", {
      type: "button", role: "radio", cls: "lg-tab",
      "aria-checked": index === selectedIndex ? "true" : "false",
      tabindex: index === selectedIndex ? "0" : (selectedIndex < 0 && index === 0 ? "0" : "-1")
    }, h("span", { cls: "lg-tab-face" }, h("span", { cls: "lg-tab-text", text: item })));
    if (index === selectedIndex) { button.setAttribute("data-selected", ""); }
    button.addEventListener("click", function () { choose(index, false); });
    button.addEventListener("keydown", function (event) {
      if (["ArrowLeft", "ArrowRight", "Home", "End"].indexOf(event.key) < 0) { return; }
      event.preventDefault();
      var next = event.key === "Home" ? 0 : event.key === "End" ? items.length - 1 :
        (index + (event.key === "ArrowRight" ? 1 : items.length - 1)) % items.length;
      choose(next, true);
    });
    buttons.push(button);
    row.appendChild(button);
  });
  bar.appendChild(row);
  return bar;
}
function hourSelect(value, write) {
  var select = h("select");
  for (var hour = 0; hour < 24; hour += 1) {
    var option = h("option", { value: String(hour), text: zero2(hour) + ":00" });
    if (hour === Number(value)) { option.selected = true; }
    select.appendChild(option);
  }
  select.addEventListener("change", function () { write(Number(select.value)); markDirty(); });
  return select;
}
function weekdayPicker(item) {
  var host = h("div", { cls: "weekdays" });
  [1, 2, 3, 4, 5, 6, 0].forEach(function (day) {
    var labels = WEEKDAYS[catalogFor(S.lang)] || WEEKDAYS.en;
    var button = h("button", { type: "button", text: labels[day], title: labels[day] });
    button.classList.toggle("is-on", (item.weekdays || []).indexOf(day) >= 0);
    button.addEventListener("click", function () {
      var list = (item.weekdays || []).slice();
      var position = list.indexOf(day);
      if (position >= 0) { list.splice(position, 1); } else { list.push(day); }
      list.sort(function (a, b) { return a - b; });
      item.weekdays = list;
      button.classList.toggle("is-on", list.indexOf(day) >= 0);
      markDirty();
    });
    host.appendChild(button);
  });
  return host;
}
function buildMeshForm() {
  var slot = el("mesh");
  clear(slot);
  var mesh = S.form.mesh = S.form.mesh || {};
  slot.appendChild(checkField("shareEnable", function () { return mesh.sharingEnabled; }, function (value) { mesh.sharingEnabled = value; }));
  slot.appendChild(h("hr", { cls: "hair" }));
  var ceiling = ceilingGB();
  var grid = h("div", { cls: "fields" });
  grid.appendChild(numField("maxMem", function () { return mesh.maxMemoryGB || 8; }, function (value) { mesh.maxMemoryGB = value; },
    4, ceiling, t("maxMemHint") + " " + ceiling + " GB"));
  grid.appendChild(numField("maxJobs", function () { return mesh.maxConcurrentJobs || 1; }, function (value) { mesh.maxConcurrentJobs = value; }, 1, 8, null));
  grid.appendChild(numField("minFree", function () { return mesh.minFreeDiskGB || 10; }, function (value) { mesh.minFreeDiskGB = value; }, 10, 4096, null));
  slot.appendChild(grid);
  slot.appendChild(checkField("ownerPresent", function () { return mesh.requireOwnerPresent; }, function (value) { mesh.requireOwnerPresent = value; }));
  slot.appendChild(h("hr", { cls: "hair" }));
  slot.appendChild(h("span", { cls: "field__label", text: t("windows") }));
  slot.appendChild(h("div", { id: "windows-list", cls: "list" }));
  renderWindowList();
  slot.appendChild(h("button", { cls: "btn btn--mini", text: t("windowAdd"), type: "button", onclick: "PPX.windowAdd()" }));
  slot.appendChild(h("div", { id: "mesh-live", cls: "stack" }));
}
function renderWindowList() {
  var host = el("windows-list");
  if (!host) { return; }
  clear(host);
  var mesh = S.form.mesh;
  mesh.idleWindows = mesh.idleWindows || [];
  mesh.idleWindows.forEach(function (item, index) {
    host.appendChild(h("div", { cls: "list__row" }, [
      hourSelect(item.startHour, function (value) { item.startHour = value; }),
      h("span", { cls: "mute", text: "→" }),
      hourSelect(item.endHour, function (value) { item.endHour = value; }),
      weekdayPicker(item),
      h("button", { cls: "btn btn--tiny", text: t("windowRemove"), type: "button", onclick: "PPX.windowRemove(" + index + ")" })
    ]));
  });
  if (!mesh.idleWindows.length) { host.appendChild(note(t("windowEmpty"))); }
}
function buildSentinelForm() {
  var slot = el("sentinel");
  clear(slot);
  var sentinel = S.form.sentinel = S.form.sentinel || {};
  var flags = h("div", { cls: "list" });
  flags.appendChild(checkField("clipboard", function () { return sentinel.clipboardClear; }, function (value) { sentinel.clipboardClear = value; }));
  flags.appendChild(checkField("lockScreen", function () { return sentinel.lockScreen; }, function (value) { sentinel.lockScreen = value; }));
  flags.appendChild(checkField("sleepDisplays", function () { return sentinel.sleepDisplays; }, function (value) { sentinel.sleepDisplays = value; }));
  slot.appendChild(flags);
  slot.appendChild(h("hr", { cls: "hair" }));
  slot.appendChild(h("span", { cls: "field__label", text: t("mounts") }));
  slot.appendChild(h("div", { id: "mount-list", cls: "list" }));
  renderMountList();
  slot.appendChild(h("button", { cls: "btn btn--mini", text: t("mountAdd"), type: "button", onclick: "PPX.mountAdd()" }));
  slot.appendChild(note(t("mountHint")));
  slot.appendChild(h("hr", { cls: "hair" }));
  var grid = h("div", { cls: "fields fields--wide" });
  grid.appendChild(urlField("hookUrl", function () { return sentinel.webhookURL; }, function (value) { sentinel.webhookURL = value; }, "http://homeassistant.local:8123/api/webhook/…", "hookUrl"));
  grid.appendChild(secretField("hookSecret", function () { return sentinel.webhookSecret; }, function (value) { sentinel.webhookSecret = value; }));
  slot.appendChild(grid);
  slot.appendChild(textField("phrases", function () { return (sentinel.triggerPhrases || []).join(", "); },
    function (value) {
      sentinel.triggerPhrases = value.split(",").map(function (item) { return item.trim(); }).filter(function (item) { return item.length; });
    }, null, null));
  slot.appendChild(h("div", { id: "sentinel-live", cls: "engine__meta" }));
  slot.appendChild(h("button", { cls: "btn btn--primary", text: t("drill"), type: "button", onclick: "PPX.drill()" }));
}
function renderMountList() {
  var host = el("mount-list");
  if (!host) { return; }
  clear(host);
  var sentinel = S.form.sentinel;
  sentinel.unmountPaths = sentinel.unmountPaths || [];
  sentinel.unmountPaths.forEach(function (item, index) {
    var input = h("input", { type: "text", spellcheck: "false", value: String(item) });
    input.addEventListener("input", function () { sentinel.unmountPaths[index] = input.value; markDirty(); });
    host.appendChild(h("div", { cls: "list__row" }, [
      input,
      h("button", { cls: "btn btn--tiny", text: t("windowRemove"), type: "button", onclick: "PPX.mountRemove(" + index + ")" })
    ]));
  });
  if (!sentinel.unmountPaths.length) { host.appendChild(note(t("mountEmpty"))); }
}
function buildArkForm() {
  var slot = el("ark");
  clear(slot);
  var ark = S.form.ark = S.form.ark || {};
  var grid = h("div", { cls: "fields" });
  grid.appendChild(numField("beat", function () { return ark.heartbeatIntervalHours || 1; }, function (value) { ark.heartbeatIntervalHours = value; }, 1, 8760, null));
  grid.appendChild(numField("missed", function () { return ark.missedHeartbeatsBeforeRelease || 1; }, function (value) { ark.missedHeartbeatsBeforeRelease = value; }, 1, 24, null));
  grid.appendChild(numField("lockDur", function () { return ark.timelockSeconds || 60; }, function (value) { ark.timelockSeconds = value; }, 60, 315360000,
    t("lockDays") + " " + Math.round((Number(ark.timelockSeconds) || 0) / 86400) + " " + t("daysUnit"),
    function (value) { return t("lockDays") + " " + Math.round(value / 86400) + " " + t("daysUnit"); }));
  slot.appendChild(grid);
  var people = h("div", { cls: "fields fields--wide" });
  people.appendChild(textField("beneficiary", function () { return ark.beneficiaryName; }, function (value) { ark.beneficiaryName = value; }, null, null));
  people.appendChild(textField("beneficiaryQueue", function () { return ark.beneficiaryQueue; }, function (value) { ark.beneficiaryQueue = value; }, "smp://…", null));
  slot.appendChild(people);
  slot.appendChild(h("hr", { cls: "hair" }));
  /* The capsule folder is fixed by the node and is not a field of ArkConfig,
     so it is shown read-only: an editable box here would be a control the
     engine never reads back, and a page cannot host NSOpenPanel. */
  slot.appendChild(fieldWrap("directory", h("span", { cls: "mono", text: "vault/sealed/" }), note(t("dirHint"))));
  slot.appendChild(h("div", { cls: "btn-row" }, [
    h("button", { cls: "btn btn--mini", text: t("dirReveal"), type: "button", onclick: "PPX.revealDir()" })
  ]));
  slot.appendChild(note(t("dirUnsupported")));
  slot.appendChild(h("hr", { cls: "hair" }));
  slot.appendChild(h("span", { cls: "field__label", text: t("archives") }));
  slot.appendChild(h("div", { id: "ark-live", cls: "stack" }));
}

function buildSettingsForm() {
  if (!S.form) { return; }
  buildMeshForm();
  buildSentinelForm();
  buildArkForm();
  buildPrivacyForm();
}
function renderSettingsViews() {
  var snap = S.snap;
  var mesh = snap.mesh || {};
  var meshTag = el("mesh-tag");
  meshTag.textContent = mesh.sharingEnabled ? t("meshOn") : t("meshOff");
  meshTag.className = "tag " + (mesh.sharingEnabled ? (mesh.acceptingNow ? "tag--ok" : "tag--accent") : "tag--off");
  var live = el("mesh-live");
  if (live) {
    clear(live);
    live.appendChild(h("div", { cls: "engine__meta" }, [
      h("span", {}, [t(mesh.acceptingNow ? "acceptingNow" : "notAcceptingNow"), h("i", { text: mesh.acceptingNow ? t("yes") : t("no") })]),
      h("span", {}, [t("activeJobs") + " ", h("i", { text: String(mesh.activeJobs || 0) })]),
      h("span", {}, [t("accrued") + " ", h("i", { text: String(mesh.accruedPoints || 0) })]),
      h("span", {}, [t("settled") + " ", h("i", { text: String(mesh.completedJobs || 0) })]),
      h("span", {}, [t("meshSandbox") + " ", h("i", { text: bytes(mesh.sandboxBytesUsed) })]),
      h("span", {}, [t("nextWindow") + " ", h("i", { text: String(mesh.nextWindowLabel || t("never")) })])
    ]));
  }
  var sentinelDocument = snap.settings ? snap.settings.sentinel : null;
  var sentinelTag = el("sentinel-tag");
  var armed = Boolean(sentinelDocument && ((sentinelDocument.unmountPaths || []).length ||
    sentinelDocument.webhookURL || sentinelDocument.clipboardClear || sentinelDocument.lockScreen));
  sentinelTag.textContent = armed ? t("sentinelOn") : t("sentinelOff");
  sentinelTag.className = "tag " + (armed ? "tag--ok" : "tag--off");
  var sentinelLive = el("sentinel-live");
  if (sentinelLive) {
    clear(sentinelLive);
    var last = (snap.lockdowns || [])[0];
    sentinelLive.appendChild(h("span", { cls: "tag", text: t("receiptTrigger") + " " + (last ? String(last.trigger) : t("never")) }));
    sentinelLive.appendChild(h("span", { cls: "tag", text: t("receiptElapsed") + " " + (last ? String(last.elapsedMs) + " ms" : "—") }));
    sentinelLive.appendChild(h("span", { cls: "tag", text: t("modelFree") + " " + (last && last.modelInvolved ? t("no") : t("yes")) }));
  }
  var ark = snap.settings ? snap.settings.ark : null;
  var arkTag = el("ark-tag");
  var deadline = ark && ark.lastHeartbeatAt
    ? new Date(ark.lastHeartbeatAt).getTime() +
      (Number(ark.heartbeatIntervalHours || 72) * Math.max(1, Number(ark.missedHeartbeatsBeforeRelease || 4)) * 3600000)
    : null;
  var overdue = deadline !== null && deadline < nodeNow();
  arkTag.textContent = overdue ? t("arkAlert") : t("arkOk");
  arkTag.className = "tag " + (overdue ? "tag--bad" : "tag--ok");
  var arkLive = el("ark-live");
  if (arkLive) {
    clear(arkLive);
    if (deadline !== null) {
      arkLive.appendChild(h("div", { cls: "engine__meta" }, [
        h("span", {}, [t("graceDue") + " ", h("i", { text: stampOf(new Date(deadline)) + " · " + relTime(new Date(deadline)) })])
      ]));
    }
    var vaults = snap.vaults || [];
    if (!vaults.length) { arkLive.appendChild(emptyState("archivesEmpty")); }
    else {
      var table = h("table", { cls: "table" });
      var head = document.createElement("tr");
      ["archives", "archiveSealedAt", "archiveOpens", "archiveFingerprint", "archiveSealed"].forEach(function (key) {
        head.appendChild(h("th", { text: t(key) }));
      });
      var thead = document.createElement("thead");
      thead.appendChild(head);
      table.appendChild(thead);
      var body = document.createElement("tbody");
      vaults.forEach(function (vault) {
        var openable = new Date(vault.earliestOpenAt).getTime() <= nodeNow();
        var row = document.createElement("tr");
        row.appendChild(h("td", {}, [
          h("div", { cls: "cell-strong", text: String(vault.label || t("unknown")) }),
          h("div", { cls: "mono mute", text: anon(String(vault.path || "")) })
        ]));
        row.appendChild(h("td", { text: stampOf(dateOf(vault.sealedAt)) }));
        row.appendChild(h("td", { text: stampOf(dateOf(vault.earliestOpenAt)) }));
        row.appendChild(h("td", { cls: "mono", text: String(vault.derivedKeyFingerprint || "").slice(0, 12) + " · " + String(vault.rounds || 0) }));
        row.appendChild(h("td", {}, h("span", {
          cls: "tag " + (openable || vault.released ? "tag--ok" : "tag--off"),
          text: vault.released ? t("released") : openable ? t("archiveOpen") : t("archiveSealed")
        })));
        body.appendChild(row);
      });
      table.appendChild(body);
      arkLive.appendChild(table);
    }
  }
  renderLockdowns();
}
var RECEIPT_FIELDS = [
  ["trigger", null], ["clipboardCleared", "receiptClip"], ["screenLocked", "receiptScreen"],
  ["displaysSlept", "sleepDisplays"], ["unmounted", "receiptUnmount"], ["mountFailures", "receiptMountFail"],
  ["webhookStatus", "receiptWebhook"], ["webhookTarget", "receiptWebhook"], ["elapsedMs", "receiptElapsed"],
  ["modelInvolved", "modelUsed"]
];
function receiptValue(value) {
  if (Array.isArray(value)) { return value.map(function (item) { return anon(String(item)); }).join(", ") || "—"; }
  if (value === true) { return t("yes"); }
  if (value === false) { return t("no"); }
  if (value === null || value === undefined) { return "—"; }
  return anon(String(value));
}
function receiptCard(receipt, accent) {
  var card = h("div", { cls: "stat" });
  if (accent) { card.style.setProperty("border-color", "rgba(139,108,255,.5)"); }
  card.appendChild(h("span", {
    cls: "stat__k",
    text: stampOf(dateOf(receipt.triggeredAt)) + " · " + String(receipt.trigger || "")
  }));
  card.appendChild(h("span", {
    cls: "stat__v stat__v--sm mono",
    text: String(receipt.elapsedMs || 0) + " ms · " + (receipt.modelInvolved ? t("modelUsed") : t("modelFree"))
  }));
  var detail = [];
  RECEIPT_FIELDS.forEach(function (pair) {
    if (!pair[1] || receipt[pair[0]] === undefined) { return; }
    detail.push(t(pair[1]) + " " + receiptValue(receipt[pair[0]]));
  });
  card.appendChild(h("span", { cls: "stat__n", text: detail.join("  ·  ") }));
  return card;
}
function renderLockdowns() {
  var slot = el("drill");
  clear(slot);
  if (S.drillResult) { slot.appendChild(drillCard(S.drillResult)); }
  var receipts = (S.snap && S.snap.lockdowns) || [];
  if (!receipts.length && !S.drillResult) { slot.appendChild(emptyState("receiptEmpty")); return; }
  receipts.slice(0, 6).forEach(function (receipt) { slot.appendChild(receiptCard(receipt, false)); });
}
function drillCard(result) {
  var card = h("div", { cls: "stat" });
  card.style.setProperty("border-color", result.ok ? "rgba(63,214,143,.5)" : "rgba(255,107,120,.5)");
  card.appendChild(h("span", { cls: "stat__k", text: (result.ok ? "✓ " : "✕ ") + String(result.headline || t("unknown")) }));
  card.appendChild(h("span", {
    cls: "stat__v stat__v--sm mono",
    text: String(result.durationMs || 0) + " ms · " + (result.deterministic ? t("modelFree") : t("modelUsed"))
  }));
  if (result.body) { card.appendChild(h("span", { cls: "stat__n", text: String(result.body) })); }
  var metrics = result.metrics || {};
  var receipt = metrics.receipt || metrics.lockdown || metrics.LockdownReceipt || null;
  if (receipt && typeof receipt === "object") {
    Object.keys(receipt).sort().forEach(function (key) {
      card.appendChild(h("div", { cls: "engine__meta" }, [
        h("span", { text: key }), h("i", { text: receiptValue(receipt[key]) })
      ]));
    });
  }
  (result.artifacts || []).forEach(function (path) {
    card.appendChild(h("span", { cls: "mono mute", text: anon(String(path)) }));
  });
  return card;
}
var SAVE_BARS = [
  ["save-text", "save-rev", "btn-save"],
  ["pv-save-text", "pv-save-rev", "pv-save"],
  ["hv-save-text", "hv-save-rev", "hv-save"]
];
/* Three steps post the same settings document, so every bar must tell the truth about it:
   leaving one static would let a panel claim 「已保存」 while another was still dirty. */
function renderSaveBar() {
  var label = S.saving ? t("saving") : (S.dirty ? t("dirty") : t("saved"));
  var kind = S.saving || S.dirty ? "savebar__text is-dirty" : "savebar__text";
  SAVE_BARS.forEach(function (bar) {
    var text = el(bar[0]);
    if (!text) { return; }
    text.textContent = label;
    text.className = kind;
    setText(bar[1], t("revision") + " " + String(S.formBase) + " · " + t("now") + " " + String(nodeRevision()));
    var button = el(bar[2]);
    if (!button) { return; }
    button.textContent = S.saving ? t("saving") : t("save");
    button.classList.toggle("is-disabled", S.saving || !S.dirty);
  });
}

/* -------------------------------------------------------------- step four */
/* The privacy panel renders the snapshot's own cards. The node discards event titles,
   locations and attendees before it encodes them, so this page has no raw calendar text
   to leak even if a caller injected one: every string below is a bucket count, a stamp,
   or a ref the node minted. */
function pvSnap() { return (S.snap && S.snap.privacy) || {}; }
/* Called only from renderers and from `buildSettingsForm`, never the other way round:
   `ensureForm` is what invokes the builders, so a builder that asked for the form again
   would recurse. */
function pvConfig() {
  if (!S.form) { return null; }
  // Seeded from the config the engine is actually running, never from a copy of Swift's
  // defaults written down here.
  if (!S.form.privacyBridges) { S.form.privacyBridges = clone(pvSnap().bridges || {}); }
  return S.form.privacyBridges;
}
function pvWhen(iso) {
  var date = dateOf(iso);
  if (!date) { return t("never"); }
  function pad(x) { return x < 10 ? "0" + x : String(x); }
  return pad(date.getMonth() + 1) + "-" + pad(date.getDate()) + " " + pad(date.getHours()) + ":" + pad(date.getMinutes());
}
/* Spelled out one `t()` call per value so the catalog gate in the contract test can see
   every key: a lookup table would hide a missing string behind a silent empty label. */
function pvActionLabel(action) {
  if (action === "create") { return t("pvActCreate"); }
  if (action === "reschedule") { return t("pvActReschedule"); }
  if (action === "cancel") { return t("pvActCancel"); }
  if (action === "write") { return t("pvActWrite"); }
  if (action === "organize") { return t("pvActOrganize"); }
  if (action === "invoke") { return t("pvActInvoke"); }
  return String(action || "—");
}
function pvStateLabel(state) {
  if (state === "pending_user_approval") { return t("pvStatePending"); }
  if (state === "approved") { return t("pvStateApproved"); }
  if (state === "executed") { return t("pvStateExecuted"); }
  if (state === "rejected") { return t("pvStateRejected"); }
  if (state === "expired") { return t("pvStateExpired"); }
  if (state === "failed") { return t("pvStateFailed"); }
  if (state === "cancelled") { return t("pvStateCancelled"); }
  return String(state || "—");
}
function pvDomainLabel(domain) {
  if (domain === "calendar") { return t("pvDomainCal"); }
  if (domain === "workspace") { return t("pvDomainWs"); }
  // The ledger stores the audit domain, so a hub card says `smartHome` where the owner
  // typed `home`. Listing both here is what keeps a device proposal from being filed
  // under "workspace" on the page the owner uses to approve it.
  if (domain === "mcp") { return t("pvDomainMCP"); }
  if (domain === "smartHome" || domain === "home") { return t("pvDomainHome"); }
  return String(domain || "—");
}
function pvTag(text, kind) { return h("span", { cls: "tag" + (kind ? " tag--" + kind : ""), text: text }); }
function pvPendingCards() {
  return (pvSnap().pendingProposals || []).filter(function (card) { return card.state === "pending_user_approval"; });
}

/* ---------------------------------------------------------------- the form */
function buildPrivacyForm() {
  var access = el("pv-access"), rules = el("pv-rules");
  var cfg = pvConfig();
  if (cfg) {
    if (access) {
      clear(access);
      var box = h("div", { cls: "list" });
      box.appendChild(checkField("pvCalSwitch", function () { return cfg.allowCalendarAccess; },
        function (value) { cfg.allowCalendarAccess = value; }));
      box.appendChild(checkField("pvReadSwitch", function () { return cfg.allowWorkspaceRead; },
        function (value) { cfg.allowWorkspaceRead = value; }));
      box.appendChild(checkField("pvWriteSwitch", function () { return cfg.allowWorkspaceWrite; },
        function (value) { cfg.allowWorkspaceWrite = value; }));
      box.appendChild(checkField("pvNotifySwitch", function () { return cfg.notifyOnProposal; },
        function (value) { cfg.notifyOnProposal = value; }));
      access.appendChild(box);
    }
    if (rules) { buildPrivacyRules(rules, cfg); }
  }
  renderPvDirRows();
}
function buildPrivacyRules(slot, cfg) {
  clear(slot);
  var grid = h("div", { cls: "fields" });
  grid.appendChild(numField("pvWorkStart", function () { return Number(cfg.workingStartHour) || 9; },
    function (value) { cfg.workingStartHour = value; }, 0, 23, null));
  grid.appendChild(numField("pvWorkEnd", function () { return Number(cfg.workingEndHour) || 18; },
    function (value) { cfg.workingEndHour = value; }, 1, 24, null));
  grid.appendChild(numField("pvDuration", function () { return Number(cfg.defaultDurationMinutes) || 30; },
    function (value) { cfg.defaultDurationMinutes = value; }, 5, 720, null));
  grid.appendChild(numField("pvBuffer", function () { return Number(cfg.bufferMinutes) || 0; },
    function (value) { cfg.bufferMinutes = value; }, 0, 240, null));
  slot.appendChild(grid);
  var lunch = h("div", { cls: "fields" });
  lunch.appendChild(numField("pvLunchStart", function () { return Number(cfg.lunchStartHour) || 12; },
    function (value) { cfg.lunchStartHour = value; }, 0, 23, null));
  lunch.appendChild(numField("pvLunchEnd", function () { return Number(cfg.lunchEndHour) || 13; },
    function (value) { cfg.lunchEndHour = value; }, 1, 24, null));
  slot.appendChild(lunch);
  slot.appendChild(checkField("pvBlockLunch", function () { return cfg.blockLunch; },
    function (value) { cfg.blockLunch = value; }));
  slot.appendChild(h("span", { cls: "field__label", text: t("pvWorkdays") }));
  slot.appendChild(pvWorkdayPicker(cfg));
  slot.appendChild(h("hr", { cls: "hair" }));
  slot.appendChild(textField("pvZone", function () { return cfg.timezoneIdentifier; },
    function (value) { cfg.timezoneIdentifier = value; }, null, "pvZoneNote"));
  slot.appendChild(textField("pvCallTemplate", function () { return cfg.callLinkTemplate; },
    function (value) { cfg.callLinkTemplate = value; }, null, "pvCallNote"));
}
/* The node stores ISO weekdays (1 = Monday … 7 = Sunday) while the shared weekday strip
   is Apple's 0-based, Sunday-first order, so the two are converted at this edge only. */
function pvWorkdayPicker(cfg) {
  var host = h("div", { cls: "weekdays" });
  var labels = WEEKDAYS[catalogFor(S.lang)] || WEEKDAYS.en;
  function local(days) { return (days || []).map(function (day) { return day % 7; }); }
  [1, 2, 3, 4, 5, 6, 0].forEach(function (day) {
    var button = h("button", { type: "button", text: labels[day], title: labels[day] });
    button.classList.toggle("is-on", local(cfg.workdays).indexOf(day) >= 0);
    button.addEventListener("click", function () {
      var list = local(cfg.workdays);
      var position = list.indexOf(day);
      if (position >= 0) { list.splice(position, 1); } else { list.push(day); }
      cfg.workdays = list.map(function (value) { return value === 0 ? 7 : value; }).sort(function (a, b) { return a - b; });
      button.classList.toggle("is-on", list.indexOf(day) >= 0);
      markDirty();
    });
    host.appendChild(button);
  });
  return host;
}
function renderPvDirRows() {
  var host = el("pv-dirs"), cfg = pvConfig();
  if (!host || !cfg) { return; }
  clear(host);
  cfg.workspaceDirectories = cfg.workspaceDirectories || [];
  cfg.workspaceDirectories.forEach(function (item, index) {
    var input = h("input", { type: "text", spellcheck: "false", value: String(item), placeholder: "~/Documents/…" });
    input.addEventListener("input", function () { cfg.workspaceDirectories[index] = input.value; markDirty(); });
    host.appendChild(h("div", { cls: "list__row" }, [
      input,
      h("button", { cls: "btn btn--tiny", text: t("pvDirRemove"), type: "button", onclick: "PPX.pvRemoveDir(" + index + ")" })
    ]));
  });
  if (!cfg.workspaceDirectories.length) { host.appendChild(note(t("pvDirEmpty"))); }
}

/* ------------------------------------------------------------- the readouts */
function renderPrivacyStats() {
  var privacy = pvSnap(), slot = el("pv-stats");
  if (!slot) { return; }
  clear(slot);
  slot.appendChild(h("div", { cls: "stat" }, [
    h("span", { cls: "stat__k", text: t("pvStatPending") }),
    h("span", { cls: "stat__v", text: String(pvPendingCards().length) })
  ]));
  slot.appendChild(h("div", { cls: "stat" }, [
    h("span", { cls: "stat__k", text: t("pvStatBookings") }),
    h("span", { cls: "stat__v", text: String((privacy.bookings || []).length) })
  ]));
  slot.appendChild(h("div", { cls: "stat" }, [
    h("span", { cls: "stat__k", text: t("pvStatDirs") }),
    h("span", { cls: "stat__v stat__v--sm", text: String((privacy.reachableDirectories || []).length) + " / " + String(privacy.directoryCeiling || 0) }),
    h("span", { cls: "stat__n", text: t("pvStatDirsNote") })
  ]));
  var badge = el("pv-badge");
  if (badge) {
    var pending = pvPendingCards().length;
    badge.textContent = pending ? t("pvBadgePending") + " " + String(pending) : t("pvBadgeQuiet");
    badge.className = "tag" + (pending ? " tag--warn" : " tag--off");
  }
  var tag = el("pv-prop-tag");
  if (tag) {
    var count = pvPendingCards().length;
    tag.textContent = String(count);
    tag.className = "tag" + (count ? " tag--warn" : "");
  }
}
function renderPrivacyControls() {
  var privacy = pvSnap(), cfg = pvConfig();
  var state = String(privacy.eventAuthorization || "notDetermined");
  var granted = state === "authorized" || state === "fullAccess";
  var tag = el("pv-auth-tag");
  if (tag) {
    tag.textContent = state;
    tag.className = "tag " + (granted ? "tag--ok" : state === "notDetermined" ? "tag--off" : "tag--bad");
  }
  var checkOut = el("pv-check-out");
  if (checkOut) { checkOut.textContent = pvCheckText(); }
  var ask = el("pv-ask");
  if (ask) {
    ask.classList.toggle("is-disabled", !(cfg && cfg.allowCalendarAccess));
    ask.textContent = granted ? t("pvAuthAgain") : t("pvAskAccess");
  }
  var add = el("pv-adddir");
  if (add) {
    var dirs = (cfg && cfg.workspaceDirectories) || [];
    add.classList.toggle("is-disabled", dirs.length >= Number(privacy.directoryCeiling || 0));
  }
  var known = el("pv-dirs-known");
  if (known) {
    clear(known);
    var reachable = privacy.reachableDirectories || [];
    (privacy.directories || []).forEach(function (path) {
      var open = reachable.indexOf(path) >= 0;
      known.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot" + (open ? " dot--ok" : " dot--bad"), title: open ? t("pvDirOpen") : t("pvDirClosed") }),
        h("span", { cls: "pv-line mono", text: path })
      ]));
    });
    if (!(privacy.directories || []).length) { known.appendChild(h("div", { cls: "pv-line", text: t("pvDirNoneSaved") })); }
  }
}
function renderPrivacyProposals() {
  var host = el("pv-proposals");
  if (!host) { return; }
  clear(host);
  var cards = pvSnap().pendingProposals || [];
  if (!cards.length) { host.appendChild(h("div", { cls: "empty", text: t("pvNone") })); return; }
  cards.forEach(function (card) { host.appendChild(pvProposalCard(card)); });
}
/* One card, built by both panels. The hub panel filters the same ledger list down to its
   two domains, and a second copy of this markup is how the two would drift into two
   different answers about whether a proposal was clickable. */
function pvProposalCard(card) {
    var pending = card.state === "pending_user_approval";
    var box = h("div", { cls: "pv-card" + (pending ? "" : " is-spent") });
    box.appendChild(h("div", { cls: "pv-top" }, [
      h("span", { cls: "pv-title", text: pvActionLabel(card.action) }),
      pvTag(pvDomainLabel(card.domain)),
      pvTag(pvStateLabel(card.state), pending ? "warn" : card.state === "executed" ? "ok" : "off"),
      h("span", {
        cls: "pv-ttl" + (pending && Number(card.secondsLeft) > 0 && Number(card.secondsLeft) < 60 ? " is-soon" : ""),
        text: pending ? dur(card.secondsLeft) : ""
      })
    ]));
    if (card.title) { box.appendChild(h("div", { cls: "pv-line", text: String(card.title) })); }
    if (card.startISO) {
      box.appendChild(h("div", { cls: "pv-meta", text: pvWhen(card.startISO) + (card.endISO ? " → " + pvWhen(card.endISO) : "") }));
    }
    if (card.path) { box.appendChild(h("div", { cls: "pv-meta", text: anon(card.path) })); }
    if (card.detail) { box.appendChild(h("div", { cls: "pv-line", text: String(card.detail).slice(0, 300) })); }
    if (card.bookingRef) { box.appendChild(h("div", { cls: "pv-meta", text: String(card.bookingRef) })); }
    var acts = h("div", { cls: "pv-acts" });
    if (pending) {
      ["approve", "reject"].forEach(function (verb) {
        acts.appendChild(h("button", {
          cls: "btn btn--mini " + (verb === "approve" ? "btn--ok" : "btn--bad"),
          text: verb === "approve" ? t("pvApprove") : t("pvReject"),
          type: "button",
          "data-id": String(card.id || ""), "data-domain": String(card.domain || ""), "data-verb": verb,
          "data-label": verb === "approve" ? t("pvApprove") : t("pvReject"),
          onclick: "PPX.pvDecide(this)"
        }));
      });
      if (!card.canApprove) { acts.appendChild(note(t("pvCannotApprove"))); }
    }
    box.appendChild(acts);
    return box;
}
function renderPrivacyBookings() {
  var host = el("pv-bookings");
  if (!host) { return; }
  clear(host);
  var rows = pvSnap().bookings || [];
  var tag = el("pv-book-tag");
  if (tag) { tag.textContent = String(rows.length); }
  if (!rows.length) { host.appendChild(h("div", { cls: "empty", text: t("pvNoBookings") })); return; }
  rows.forEach(function (row) {
    host.appendChild(h("div", { cls: "pv-card is-live" }, [
      h("div", { cls: "pv-top" }, [
        h("span", { cls: "pv-title", text: pvActionLabel(row.action) }),
        pvTag("#" + String(row.sequence || 1), "accent"),
        h("span", { cls: "pv-ttl mono", text: String(row.ref || "") })
      ]),
      row.title ? h("div", { cls: "pv-line", text: String(row.title) }) : null,
      h("div", { cls: "pv-meta", text: pvWhen(row.startISO) + (row.endISO ? " → " + pvWhen(row.endISO) : "") })
    ]));
  });
}
function renderPrivacyAudit() {
  var host = el("pv-audit");
  if (!host) { return; }
  clear(host);
  var rows = pvSnap().auditLog || [];
  if (!rows.length) { host.appendChild(h("div", { cls: "empty", text: t("pvNoAudit") })); return; }
  rows.forEach(function (row) {
    host.appendChild(h("div", { cls: "pv-log__row" }, [
      h("span", { cls: "pv-log__at", text: pvWhen(row.at) }),
      h("span", { cls: "pv-log__tx", text: [pvDomainLabel(row.domain), pvActionLabel(row.action), row.outcome, row.detail]
        .filter(function (piece) { return piece !== null && piece !== undefined && String(piece).length; })
        .join(" · ") })
    ]));
  });
}
function renderStep4() {
  ensureForm(S.snap);
  renderPrivacyStats();
  renderPrivacyControls();
  renderPrivacyProposals();
  renderPrivacyBookings();
  renderPrivacyAudit();
  renderSaveBar();
}
/* A second label, ticked down here rather than re-fetched: the poll carries the whole
   card list, and rebuilding it every second would drop an armed confirmation button. */
function updatePvCountdown() {
  if (S.step !== 4) { return; }
  var cards = pvSnap().pendingProposals || [];
  var index = 0;
  Array.prototype.forEach.call(document.querySelectorAll("#pv-proposals .pv-ttl"), function (node) {
    var card = cards[index]; index += 1;
    if (!card || card.state !== "pending_user_approval" || !card.expiresISO) { return; }
    var left = Math.round((new Date(card.expiresISO).getTime() - nodeNow()) / 1000);
    if (isNaN(left)) { return; }
    node.textContent = left > 0 ? dur(left) : t("pvTtlOver");
    node.classList.toggle("is-soon", left > 0 && left < 60);
  });
}

/* ---------------------------------------------------------------- step five */
/* The two hub cards. Everything here is read from the node: the switches come from the saved
   settings document, the capability rows from the discovery actor, the bridge lines from the
   same `/v1/tools/…/status` routes a paired phone calls. The page holds no endpoint it did not
   get from the node, and no secret it ever shows back. */
function hvSaved() { return (S.snap && S.snap.settings && S.snap.settings.hubBridges) || {}; }
function hvConfig() {
  if (!S.form) { return null; }
  if (!S.form.hubBridges) { S.form.hubBridges = clone(hvSaved()); }
  var cfg = S.form.hubBridges;
  cfg.discovery = cfg.discovery || clone(hvSaved().discovery || {});
  cfg.smartHome = cfg.smartHome || clone(hvSaved().smartHome || {});
  cfg.calDav = cfg.calDav || clone(hvSaved().calDav || {});
  cfg.smartHome.exposedEntities = cfg.smartHome.exposedEntities || [];
  cfg.discovery.lanTargets = cfg.discovery.lanTargets || [];
  return cfg;
}
function hvAnyOn() {
  var cfg = (S.form && S.form.hubBridges) || hvSaved();
  return Boolean(cfg.allowMcpBridge || cfg.allowSmartHomeBridge || cfg.allowCalDavBridge);
}
function hvPendingCards() {
  return ((pvSnap().pendingProposals) || []).filter(function (card) {
    return card.domain === "mcp" || card.domain === "smartHome" || card.domain === "home";
  });
}
function hvKindLabel(kind) {
  if (kind === "ollama") { return t("hvKindEngine"); }
  if (kind === "model") { return t("hvKindModel"); }
  if (kind === "workspace") { return t("hvKindWorkspace"); }
  if (kind === "calendar") { return t("hvKindCalendar"); }
  if (kind === "lanService") { return t("hvKindLan"); }
  if (kind === "refusal") { return t("hvKindRefused"); }
  return String(kind || "—");
}
/* Written out one `t()` per value, for the same reason `pvStateLabel` is: a lookup table
   hides a missing string behind an empty cell, and the catalog gate cannot see it. */
function hvStateLabel(state) {
  if (state === "present") { return t("hvStatePresent"); }
  if (state === "absent") { return t("hvStateAbsent"); }
  if (state === "installed") { return t("hvStateInstalled"); }
  if (state === "authorized") { return t("hvStateAuthorized"); }
  if (state === "denied") { return t("hvStateDenied"); }
  if (state === "off") { return t("hvStateOff"); }
  if (state === "reachable") { return t("hvStateReachable"); }
  if (state === "silent") { return t("hvStateSilent"); }
  if (state === "refused") { return t("hvStateRefused"); }
  if (state === "fullAccess") { return t("hvStateFull"); }
  if (state === "writeAccess") { return t("hvStateWrite"); }
  if (state === "restricted") { return t("hvStateRestricted"); }
  if (state === "notDetermined") { return t("hvStateNotAsked"); }
  if (state === "noGateway") { return t("hvStateNoBridge"); }
  return String(state || "—");
}
function hvStateKind(state) {
  if (state === "present" || state === "installed" || state === "authorized"
    || state === "reachable" || state === "fullAccess" || state === "writeAccess") { return "ok"; }
  if (state === "denied" || state === "refused" || state === "restricted") { return "bad"; }
  return "off";
}
function hvPoll() {
  api(ROUTE.discoveryCapabilities).then(function (reply) {
    S.discovery = reply || {};
    renderDiscovery();
  }).catch(function () { /* the card keeps its last answer; a failed poll is not a finding */ });
  hvStatus();
}
function hvScan() {
  var button = el("hv-scan");
  if (button) { button.classList.add("is-disabled"); button.textContent = t("hvScanning"); }
  function done() {
    if (button) {
      button.classList.remove("is-disabled");
      button.textContent = t("hvScan");
    }
  }
  api(ROUTE.discoveryScan, { method: "POST", json: {} }).then(function (reply) {
    S.discovery = reply || {};
    renderDiscovery();
    done();
  }).catch(function (error) {
    done();
    fail("hvScanFailed", error);
  });
}
function hvStatus() {
  S.hubPending = true;
  renderHubStatus();
  var jobs = [
    ["mcp", ROUTE.toolMCPStatus],
    ["home", ROUTE.toolHomeStatus],
    ["calDav", ROUTE.toolCalDavStatus]
  ];
  var settled = 0;
  function settle() {
    settled += 1;
    if (settled >= jobs.length) { S.hubPending = false; }
    renderHubStatus();
  }
  jobs.forEach(function (job) {
    api(job[1], { method: "POST", json: {} }).then(function (reply) {
      S.hub = S.hub || {};
      S.hub[job[0]] = { ok: true, data: reply || {} };
      settle();
    }).catch(function (error) {
      S.hub = S.hub || {};
      S.hub[job[0]] = {
        ok: false,
        // A refused bridge answers 403 with `refusal`, and that sentence names the missing
        // switch. Swallowing it into "403" would leave the owner guessing which of the three.
        message: String((error && error.message) || job[0])
      };
      settle();
    });
  });
}
/* The credential path is console-only and one-way: the value goes out in a POST body, the
   reply carries only the Keychain reference, and nothing is written into `S.form`, so the
   settings document the save bar posts can never carry a token. Implemented as `hvStore`,
   next to the draft holder it reads. */
/* --------------------------------------------------- global intelligence map */
/* One card, two sources of truth: the saved document says what the owner asked for,
   the snapshot says what the node measured. Every button posts one verb; the bridge
   re-checks each precondition, so a stale page cannot start a program that was just
   switched off. Credentials follow the hub card's one-way path: the value leaves in a
   POST body and only a Keychain reference comes back. */
var GE_BUSY = false;
var GE_SOURCES = [
  { id: "aisstream", env: "AISSTREAM_API_KEY" },
  { id: "opensky-client-id", env: "OPENSKY_CLIENT_ID" },
  { id: "opensky-client-secret", env: "OPENSKY_CLIENT_SECRET" }
];
function geSaved() { return (S.snap && S.snap.settings && S.snap.settings.godsEye) || {}; }
function geSnap() { return (S.snap && S.snap.godsEye) || {}; }
function geConfig() {
  if (!S.form) { return null; }
  if (!S.form.godsEye) { S.form.godsEye = clone(geSaved()); }
  var cfg = S.form.godsEye;
  if (cfg.mode !== "pinnedSource") { cfg.mode = "existing"; }
  if (!cfg.pinnedVersion) { cfg.pinnedVersion = "1.0.0"; }
  if (!cfg.port) { cfg.port = 18931; }
  cfg.credentials = cfg.credentials || {};
  return cfg;
}
function geCredSlot(id) {
  var cfg = geConfig();
  if (!cfg) { return { enabled: false, reference: "" }; }
  if (!cfg.credentials[id]) { cfg.credentials[id] = { enabled: false, reference: "" }; }
  return cfg.credentials[id];
}
function geModeLabel(mode) { return mode === "pinnedSource" ? t("geModePinned") : t("geModeExisting"); }
function geToolLabel(safety) { return safety === "readOnly" ? t("geToolRead") : t("geToolWrite"); }
function geRow(label, value, mono) {
  return h("div", { cls: "list__row" }, [
    h("span", { cls: "pv-line", text: label }),
    h("span", { cls: "pv-meta" + (mono ? " mono" : ""), text: String(value === undefined || value === null || value === "" ? "—" : value) })
  ]);
}
function renderGodsEye() {
  var snap = geSnap();
  var badge = el("ge-badge");
  if (badge) {
    badge.textContent = snap.enabled ? (snap.running ? t("geBadgeRunning") : t("geBadgeOn")) : t("geBadgeOff");
    badge.className = "tag" + (snap.enabled && (snap.running || snap.installVerified) ? " tag--ok" : " tag--off");
  }
  var stats = el("ge-stats");
  if (stats) {
    clear(stats);
    stats.appendChild(statCard("geStatNode", snap.nodeOK ? "v" + String(snap.nodeMajor || "") : t("geAbsent"),
      String(snap.nodeVersion || snap.nodeDetail || ""), true));
    stats.appendChild(statCard("geStatInstall",
      snap.installVerified ? String(snap.installedVersion || snap.pinnedVersion || "") : t("geUnverified"),
      snap.installVerified ? "" : String(snap.installDetail || ""), true));
    stats.appendChild(statCard("geStatPort", String(snap.bindHost || "127.0.0.1") + ":" + String(snap.port || 0),
      snap.running ? t("geRunning") : t("geStopped"), true, true));
    stats.appendChild(statCard("geStatHealth",
      snap.healthStatus === null || snap.healthStatus === undefined ? "—" : String(snap.healthStatus),
      snap.lastHealthAt ? pvWhen(snap.lastHealthAt) : "", true));
  }
  var state = el("ge-state");
  if (state) {
    clear(state);
    state.appendChild(geRow(t("geStatePath"), snap.installPath || t("geNoPath"), true));
    state.appendChild(geRow(t("geStateMode"), geModeLabel(snap.mode) + " · " + String(snap.pinnedVersion || ""), false));
    state.appendChild(geRow(t("geStateProcess"),
      snap.running ? "pid " + String(snap.pid || "") + (snap.startedAt ? " · " + pvWhen(snap.startedAt) : "") : t("geStopped"), false));
    state.appendChild(geRow(t("geStateVerified"),
      snap.installVerified
        ? String(snap.installDetail || "") + (snap.verifiedAt ? " · " + pvWhen(snap.verifiedAt) : "")
        : t("geUnverified"), false));
    if (snap.lastError) { state.appendChild(geRow(t("geStateError"), String(snap.lastError).slice(0, 240), false)); }
  }
  setText("ge-bound", String(snap.boundary || ""));
  setText("ge-policy", String(snap.dataPolicy || ""));
  setText("ge-licence", String(snap.licence || ""));
  var mcpTag = el("ge-mcp-tag");
  if (mcpTag) {
    mcpTag.textContent = snap.mcpRegistered ? t("geMcpRegistered") : t("geMcpOff");
    mcpTag.className = "tag" + (snap.mcpRegistered ? " tag--ok" : " tag--off");
  }
  var tools = el("ge-tools");
  if (tools) {
    clear(tools);
    var rows = snap.mcpTools || [];
    if (!rows.length) { tools.appendChild(h("div", { cls: "empty", text: t("geToolsIdle") })); }
    rows.forEach(function (row) {
      var readOnly = row.safety === "readOnly";
      tools.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--" + (readOnly ? "ok" : "bad") }),
        h("span", { cls: "pv-line mono", text: String(row.name || "") }),
        pvTag(geToolLabel(row.safety), readOnly ? "ok" : "warn")
      ]));
    });
  }
  var mcpNote = el("ge-mcp-note");
  if (mcpNote) { mcpNote.textContent = String(snap.mcpDetail || ""); }
}
function geModeSelect(cfg) {
  var select = h("select");
  [["existing", t("geModeExisting")], ["pinnedSource", t("geModePinned")]].forEach(function (pair) {
    select.appendChild(h("option", { value: pair[0], text: pair[1] }));
  });
  select.value = cfg.mode === "pinnedSource" ? "pinnedSource" : "existing";
  select.addEventListener("change", function () { cfg.mode = select.value; markDirty(); });
  return select;
}
function buildGodsEyeControls() {
  var host = el("ge-switch"), fields = el("ge-fields"), cfg = geConfig();
  if (!cfg) { return; }
  if (host) {
    clear(host);
    host.appendChild(checkField("geSwitch", function () { return cfg.enabled; },
      function (value) { cfg.enabled = value; }));
  }
  if (!fields) { return; }
  clear(fields);
  fields.appendChild(fieldWrap("geMode", geModeSelect(cfg), note(t("geModeNote"))));
  fields.appendChild(textField("gePath", function () { return cfg.installPath; },
    function (value) { cfg.installPath = value; }, "gePathPlaceholder", "gePathNote"));
  fields.appendChild(textField("geVersion", function () { return cfg.pinnedVersion; },
    function (value) { cfg.pinnedVersion = value; }, null, "geVersionNote"));
  fields.appendChild(numField("gePort", function () { return cfg.port || 18931; },
    function (value) { cfg.port = value; }, 1024, 65535, t("gePortNote")));
  fields.appendChild(textField("geNodePath", function () { return cfg.nodePath; },
    function (value) { cfg.nodePath = value; }, "geNodePlaceholder", "geNodeNote"));
  fields.appendChild(urlField("geRepo", function () { return cfg.repositoryURL; },
    function (value) { cfg.repositoryURL = value; }, "https://github.com/", "geRepoNote"));
  fields.appendChild(textField("geRef", function () { return cfg.pinnedRef; },
    function (value) { cfg.pinnedRef = value; }, null, "geRefNote"));
  fields.appendChild(textField("geCommit", function () { return cfg.pinnedCommit; },
    function (value) { cfg.pinnedCommit = value; }, null, "geCommitNote"));
  fields.appendChild(checkField("gePull", function () { return cfg.allowSourcePull; },
    function (value) { cfg.allowSourcePull = value; }));
}
function renderGodsEyeCredentials() {
  var host = el("ge-creds"), cfg = geConfig(), snap = geSnap();
  if (!host || !cfg) { return; }
  clear(host);
  var byID = {};
  (snap.credentials || []).forEach(function (row) { byID[String(row.id || "")] = row; });
  GE_SOURCES.forEach(function (source) {
    var row = byID[source.id] || {};
    var slot = geCredSlot(source.id);
    var input = h("input", { type: "password", spellcheck: "false", autocomplete: "off", placeholder: source.env });
    var store = h("button", { cls: "btn btn--tiny", text: t("geCredStore"), type: "button" });
    store.addEventListener("click", function () { geStoreCredential(source.id, input, store); });
    var on = h("input", { type: "checkbox" });
    on.checked = Boolean(slot.enabled || row.enabled);
    on.addEventListener("change", function () {
      geCredSlot(source.id).enabled = on.checked;
      markDirty();
    });
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "pv-line mono", text: source.env }),
      pvTag(row.stored ? t("geCredStored") : t("geCredMissing"), row.stored ? "ok" : "off"),
      h("label", { cls: "check" }, [on, h("span", { text: t("geSourceOn") })]),
      input,
      store
    ]));
  });
}
function geStoreCredential(sourceId, input, button) {
  var secret = String(input.value || "");
  if (!secret) { toast("warn", t("geCredEmpty")); return; }
  if (button) { button.classList.add("is-disabled"); }
  api(ROUTE.godsEyeCredential, { method: "POST", json: { source: sourceId, secret: secret } })
    .then(function (reply) {
      input.value = "";
      if (button) { button.classList.remove("is-disabled"); }
      var ok = Boolean(reply && reply.ok);
      toast(ok ? "ok" : "err",
        String((reply && reply.detail) || t(ok ? "geCredStored" : "geCredFailed")) + " · " + String((reply && reply.reference) || ""));
      return refreshSnapshot(true);
    })
    .catch(function (error) {
      input.value = "";
      if (button) { button.classList.remove("is-disabled"); }
      fail("geCredFailed", error);
    });
}
function geInvoke(verb) {
  if (GE_BUSY) { return; }
  if (S.dirty) { toast("warn", t("geSaveFirst")); return; }
  var button = el(verb === "start" ? "ge-start" : verb === "stop" ? "ge-stop" : verb === "health" ? "ge-health" : null);
  GE_BUSY = true;
  if (button) { button.classList.add("is-disabled"); }
  function done() {
    GE_BUSY = false;
    if (button) { button.classList.remove("is-disabled"); }
  }
  api(ROUTE.godsEyeControl, { method: "POST", json: { verb: verb } }).then(function (report) {
    done();
    if (report && report.godsEye) { S.snap.godsEye = report.godsEye; }
    renderGodsEye();
    var ok = Boolean(report && report.ok);
    var outcome = String((report && report.outcome) || "");
    toast(ok ? "ok" : outcome === "disabled" ? "warn" : "err",
      String((report && report.detail) || t(ok ? "geActionDone" : "geActionFailed")));
    return refreshSnapshot(true);
  }).catch(function (error) { done(); fail("geActionFailed", error); });
}
function geStart() { geInvoke("start"); }
function geStop() { geInvoke("stop"); }
function geHealth() { geInvoke("health"); }
/* ------------------------------------------ private assistant (personal) */
var AS_REPAIR_LIMIT = 32;
function asSnap() { return (S.snap && S.snap.assistant) || {}; }
function asSaved() { return (S.snap && S.snap.settings && S.snap.settings.assistant) || {}; }
function asConfig() {
  if (!S.form) { return null; }
  if (!S.form.assistant) {
    var saved = asSaved();
    S.form.assistant = {
      enabled: Boolean(saved.enabled),
      briefing: clone(saved.briefing || { enabled: false, hour: 8, minute: 0 }),
      patrol: clone(saved.patrol || { enabled: false, intervalMinutes: 30, offlineMinutes: 15 }),
      mail: clone(saved.mail || {}),
      inkling: clone(saved.inkling || {}),
      repairs: clone(saved.repairs || [])
    };
  }
  var cfg = S.form.assistant;
  cfg.briefing = cfg.briefing || { enabled: false, hour: 8, minute: 0 };
  cfg.patrol = cfg.patrol || { enabled: false, intervalMinutes: 30, offlineMinutes: 15 };
  cfg.mail = cfg.mail || {};
  if (!cfg.mail.imapPort) { cfg.mail.imapPort = 993; }
  if (!cfg.mail.smtpPort) { cfg.mail.smtpPort = 465; }
  if (!cfg.mail.imapPasswordRef) { cfg.mail.imapPasswordRef = "assistant/mail/imap-password"; }
  if (!cfg.mail.smtpPasswordRef) { cfg.mail.smtpPasswordRef = "assistant/mail/smtp-password"; }
  if (!cfg.mail.lookbackDays) { cfg.mail.lookbackDays = 3; }
  if (!cfg.mail.maxMessages) { cfg.mail.maxMessages = 12; }
  cfg.inkling = cfg.inkling || {};
  if (cfg.inkling.enabled === undefined) { cfg.inkling.enabled = true; }
  if (cfg.inkling.allowMultimodal === undefined) { cfg.inkling.allowMultimodal = true; }
  if (cfg.inkling.structuredJSON === undefined) { cfg.inkling.structuredJSON = true; }
  if (!cfg.inkling.ollamaEndpoint) { cfg.inkling.ollamaEndpoint = "http://127.0.0.1:11434"; }
  if (!cfg.inkling.mlxEndpoint) { cfg.inkling.mlxEndpoint = "http://127.0.0.1:8080"; }
  if (!cfg.inkling.model) { cfg.inkling.model = "inkling-2-mini"; }
  if (!Array.isArray(cfg.inkling.ticketPaths)) { cfg.inkling.ticketPaths = []; }
  cfg.repairs = cfg.repairs || [];
  return cfg;
}
/* One `t()` per fixed value: a lookup table would hide a missing label behind an
   empty string the catalog gate cannot see. */
function asConnectorLabel(kind) {
  if (kind === "calendar") { return t("asKindCalendar"); }
  if (kind === "calDav") { return t("asKindCalDav"); }
  if (kind === "smartHome") { return t("asKindSmartHome"); }
  if (kind === "mcp") { return t("asKindMcp"); }
  if (kind === "godsEye") { return t("asKindGodsEye"); }
  if (kind === "mail") { return t("asKindMail"); }
  return t("asKindOther");
}
function asPermLabel(permission) {
  if (permission === "write") { return t("asPermWrite"); }
  if (permission === "admin") { return t("asPermAdmin"); }
  if (permission === "propose") { return t("asPermPropose"); }
  return t("asPermRead");
}
function asPermKind(permission) {
  return permission === "write" || permission === "admin" ? "warn"
    : permission === "propose" ? "accent" : "ok";
}
function renderAssistant() {
  var snap = asSnap(), badge = el("as-badge");
  var pending = snap.pending || [];
  if (badge) {
    badge.textContent = snap.enabled
      ? (pending.length ? t("asBadgePending") + " " + String(pending.length) : t("asBadgeOn"))
      : t("asBadgeOff");
    badge.className = "tag" + (snap.enabled ? (pending.length ? " tag--warn" : " tag--ok") : " tag--off");
  }
  var stats = el("as-stats");
  if (stats) {
    clear(stats);
    var mail = snap.mail || {};
    var enabledConnectors = (snap.connectors || []).filter(function (row) { return row.enabled; });
    stats.appendChild(statCard("asStatPending", String(pending.length), t("asStatPendingNote"), false));
    stats.appendChild(statCard("asStatDrafts", String((snap.drafts || []).length), t("asStatDraftsNote"), false));
    stats.appendChild(statCard("asStatConnectors", String(enabledConnectors.length), t("asStatConnectorsNote"), false));
    stats.appendChild(statCard("asStatMail",
      mail.imapStored && mail.smtpStored ? t("asMailReady") : t("asMailMissing"),
      String(mail.lastError || "").slice(0, 80), false));
  }
  setText("as-last-report", String(snap.lastReport || ""));
  setText("as-boundary", String(snap.boundary || ""));
  var pendingTag = el("as-pending-tag");
  if (pendingTag) {
    pendingTag.textContent = String(pending.length);
    pendingTag.className = "tag" + (pending.length ? " tag--warn" : "");
  }
  var auditTag = el("as-audit-tag");
  if (auditTag) { auditTag.textContent = String((snap.audit || []).length); }
}
function asInklingStateLabel(state) {
  if (state === "ready") { return t("asInklingReady"); }
  if (state === "model_missing") { return t("asInklingModelMissing"); }
  if (state === "runtime_missing") { return t("asInklingRuntimeMissing"); }
  if (state === "refused") { return t("asInklingRefused"); }
  if (state === "off") { return t("asInklingOff"); }
  return t("asInklingUnknown");
}
function renderAssistantInkling() {
  var host = el("as-inkling"), badge = el("as-inkling-state");
  if (!host) { return; }
  var snap = asSnap(), card = snap.inkling || {}, cfg = asConfig() || {};
  var inkling = cfg.inkling || {}, state = String(card.state || "unknown");
  if (badge) {
    badge.textContent = asInklingStateLabel(state);
    badge.className = "tag" + (state === "ready" ? " tag--ok"
      : state === "refused" ? " tag--bad"
      : state === "off" ? " tag--off" : " tag--warn");
  }
  clear(host);
  var dot = state === "ready" ? "ok" : state === "refused" ? "bad" : state === "off" ? "off" : "warn";
  host.appendChild(h("div", { cls: "list__row" }, [
    h("span", { cls: "dot dot--" + dot }),
    h("span", { cls: "pv-line", text: String(card.displayName || "Inkling 2 Mini") }),
    pvTag(String(card.license || ""), "accent"),
    h("span", { cls: "pv-meta mono", text: String(card.model || inkling.model || "") })
  ]));
  host.appendChild(h("div", { cls: "list__row" }, [
    h("span", { cls: "pv-meta", text: t("asInklingRuntime") }),
    pvTag(String(card.runtime || "—"), state === "ready" ? "ok" : "off"),
    h("span", { cls: "pv-meta mono", text: "ollama " + String(card.ollamaEndpoint || inkling.ollamaEndpoint || "") }),
    h("span", { cls: "pv-meta mono", text: "mlx " + String(card.mlxEndpoint || inkling.mlxEndpoint || "") })
  ]));
  var multimodalOn = inkling.allowMultimodal !== false;
  var jsonOn = inkling.structuredJSON !== false;
  host.appendChild(h("div", { cls: "list__row" }, [
    pvTag(t("asInklingMultimodal") + (multimodalOn ? " · on" : " · off"), multimodalOn ? "ok" : "off"),
    pvTag(t("asInklingJSON") + (jsonOn ? " · on" : " · off"), jsonOn ? "ok" : "off"),
    h("span", { cls: "pv-meta", text: t("asInklingStats") + " " + String(card.jsonRuns || 0)
      + " / " + String(card.mediaRuns || 0) + " / " + String(card.degradedRuns || 0) }),
    h("span", { cls: "pv-meta", text: t("asInklingLastUsed") + " " + (card.lastUsedAt ? pvWhen(card.lastUsedAt) : t("asInklingNever")) })
  ]));
  setText("as-inkling-detail", String(card.lastDetail || ""));
  setText("as-inkling-pull",
    card.pullCommand && state !== "ready" && state !== "off" ? t("asInklingPull") + String(card.pullCommand) : "");
}
/* The provider templates fill host and port in one click. They only ever write
   the four server fields; the username, the Keychain references and the
   lookback stay the owner's. The note is the preset's own honest text — for
   iCloud, Outlook and Proton Bridge it says their documentation uses STARTTLS
   on a port this node does not dial, rather than pretending otherwise. */
function mailPresetField(cfg, refs) {
  var select = h("select", { id: "as-mail-preset" });
  select.appendChild(h("option", { value: "", text: t("asMailPresetNone") }));
  MAIL_PRESETS.forEach(function (preset) {
    select.appendChild(h("option", { value: String(preset.id), text: String(preset.name) }));
  });
  var detail = note(t("asMailPresetHint"));
  select.addEventListener("change", function () {
    var preset = null;
    MAIL_PRESETS.forEach(function (row) { if (String(row.id) === select.value) { preset = row; } });
    if (!preset) { detail.textContent = t("asMailPresetHint"); return; }
    cfg.mail.imapHost = String(preset.imapHost || "");
    cfg.mail.imapPort = Number(preset.imapPort) || 993;
    cfg.mail.smtpHost = String(preset.smtpHost || "");
    cfg.mail.smtpPort = Number(preset.smtpPort) || 465;
    [["imapHost", "imapHost"], ["imapPort", "imapPort"], ["smtpHost", "smtpHost"], ["smtpPort", "smtpPort"]].forEach(function (pair) {
      var input = refs[pair[0]] ? refs[pair[0]].querySelector("input") : null;
      if (input) { input.value = String(cfg.mail[pair[1]]); }
    });
    detail.textContent = t("asMailPresetApplied") + " · " + modelText(preset, "app") + " " + modelText(preset, "note");
    markDirty();
  });
  return fieldWrap("asMailPreset", select, detail);
}
function buildAssistantControls() {
  var host = el("as-switches"), fields = el("as-fields"), cfg = asConfig();
  if (!cfg) { return; }
  if (host) {
    clear(host);
    var box = h("div", { cls: "list" });
    box.appendChild(checkField("asMaster", function () { return cfg.enabled; },
      function (value) { cfg.enabled = value; renderAssistant(); }));
    box.appendChild(checkField("asBriefingSwitch", function () { return cfg.briefing.enabled; },
      function (value) { cfg.briefing.enabled = value; }));
    box.appendChild(checkField("asPatrolSwitch", function () { return cfg.patrol.enabled; },
      function (value) { cfg.patrol.enabled = value; }));
    box.appendChild(checkField("asMailSwitch", function () { return cfg.mail.enabled; },
      function (value) { cfg.mail.enabled = value; }));
    host.appendChild(box);
  }
  var modelSwitches = el("as-inkling-switches");
  if (modelSwitches) {
    clear(modelSwitches);
    modelSwitches.appendChild(checkField("asInklingEnable", function () { return cfg.inkling.enabled !== false; },
      function (value) { cfg.inkling.enabled = value; renderAssistantInkling(); }));
    modelSwitches.appendChild(checkField("asInklingMultimodal", function () { return cfg.inkling.allowMultimodal !== false; },
      function (value) { cfg.inkling.allowMultimodal = value; renderAssistantInkling(); }));
    modelSwitches.appendChild(checkField("asInklingJSON", function () { return cfg.inkling.structuredJSON !== false; },
      function (value) { cfg.inkling.structuredJSON = value; renderAssistantInkling(); }));
  }
  if (!fields) { return; }
  clear(fields);
  var briefHourField = numField("asBriefHour", function () { return Number(cfg.briefing.hour) || 0; },
    function (value) { cfg.briefing.hour = value; }, 0, 23, t("asBriefHourNote"));
  var briefMinuteField = numField("asBriefMinute", function () { return Number(cfg.briefing.minute) || 0; },
    function (value) { cfg.briefing.minute = value; }, 0, 59, t("asBriefMinuteNote"));
  var briefHours = [7, 8, 9];
  var briefHour = Number(cfg.briefing.hour) || 0;
  var briefMinute = Number(cfg.briefing.minute) || 0;
  fields.appendChild(h("div", { cls: "seg-field" }, [
    h("span", { cls: "field__label", text: t("asBriefPreset") }),
    segmentedControl("asBriefPreset",
      briefHours.map(function (hour) { return zero2(hour) + ":00"; }),
      briefMinute === 0 ? briefHours.indexOf(briefHour) : -1,
      function (value) {
        var hour = Number(String(value).slice(0, 2));
        cfg.briefing.hour = hour;
        cfg.briefing.minute = 0;
        var hourInput = briefHourField.querySelector("input");
        var minuteInput = briefMinuteField.querySelector("input");
        if (hourInput) { hourInput.value = String(hour); }
        if (minuteInput) { minuteInput.value = "0"; }
        markDirty();
      })
  ]));
  fields.appendChild(briefHourField);
  fields.appendChild(briefMinuteField);
  fields.appendChild(numField("asPatrolInterval", function () { return Number(cfg.patrol.intervalMinutes) || 30; },
    function (value) { cfg.patrol.intervalMinutes = value; }, 5, 1440, t("asPatrolIntervalNote")));
  fields.appendChild(numField("asPatrolOffline", function () { return Number(cfg.patrol.offlineMinutes) || 15; },
    function (value) { cfg.patrol.offlineMinutes = value; }, 1, 240, t("asPatrolOfflineNote")));
  var imapHostField = textField("asImapHost", function () { return cfg.mail.imapHost; },
    function (value) { cfg.mail.imapHost = value; }, null, "asImapHostNote");
  var imapPortField = numField("asImapPort", function () { return Number(cfg.mail.imapPort) || 993; },
    function (value) { cfg.mail.imapPort = value; }, 1, 65535, t("asPortNote"));
  var smtpHostField = textField("asSmtpHost", function () { return cfg.mail.smtpHost; },
    function (value) { cfg.mail.smtpHost = value; }, null, "asSmtpHostNote");
  var smtpPortField = numField("asSmtpPort", function () { return Number(cfg.mail.smtpPort) || 465; },
    function (value) { cfg.mail.smtpPort = value; }, 1, 65535, t("asPortNote"));
  fields.appendChild(mailPresetField(cfg, {
    imapHost: imapHostField, imapPort: imapPortField, smtpHost: smtpHostField, smtpPort: smtpPortField
  }));
  fields.appendChild(imapHostField);
  fields.appendChild(imapPortField);
  fields.appendChild(smtpHostField);
  fields.appendChild(smtpPortField);
  fields.appendChild(textField("asMailUser", function () { return cfg.mail.username; },
    function (value) { cfg.mail.username = value; }, null, "asMailUserNote"));
  fields.appendChild(textField("asMailFrom", function () { return cfg.mail.fromAddress; },
    function (value) { cfg.mail.fromAddress = value; }, null, "asMailFromNote"));
  fields.appendChild(numField("asLookback", function () { return Number(cfg.mail.lookbackDays) || 3; },
    function (value) { cfg.mail.lookbackDays = value; }, 1, 14, t("asLookbackNote")));
  fields.appendChild(numField("asMaxMessages", function () { return Number(cfg.mail.maxMessages) || 12; },
    function (value) { cfg.mail.maxMessages = value; }, 1, 30, t("asMaxMessagesNote")));
  fields.appendChild(urlField("asInklingOllama", function () { return cfg.inkling.ollamaEndpoint; },
    function (value) { cfg.inkling.ollamaEndpoint = value; renderAssistantInkling(); }, null, "asInklingEndpointNote"));
  fields.appendChild(urlField("asInklingMlx", function () { return cfg.inkling.mlxEndpoint; },
    function (value) { cfg.inkling.mlxEndpoint = value; renderAssistantInkling(); }, null, "asInklingEndpointNote"));
  fields.appendChild(textField("asInklingModel", function () { return cfg.inkling.model; },
    function (value) { cfg.inkling.model = value; renderAssistantInkling(); }, null, "asInklingModelNote"));
  fields.appendChild(textField("asInklingTickets", function () { return cfg.inkling.ticketPaths.join(", "); },
    function (value) {
      cfg.inkling.ticketPaths = value.split(",").map(function (part) {
        return String(part || "").trim();
      }).filter(function (part) { return part.length > 0; }).slice(0, 4);
      renderAssistantInkling();
    }, null, "asInklingTicketsNote"));
}
function renderAssistantConnectors() {
  var host = el("as-connectors"), rows = asSnap().connectors || [];
  if (!host) { return; }
  clear(host);
  if (!rows.length) { host.appendChild(h("div", { cls: "empty", text: t("asConnectorsIdle") })); return; }
  rows.forEach(function (row) {
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "dot dot--" + (row.enabled ? (row.ready ? "ok" : "warn") : "off") }),
      h("span", { cls: "pv-line", text: asConnectorLabel(row.kind) }),
      pvTag(asPermLabel(row.permission), asPermKind(row.permission)),
      h("span", { cls: "pv-meta", text: String(row.detail || "") })
    ]));
  });
}
function renderAssistantRepairs() {
  var host = el("as-repairs"), cfg = asConfig();
  if (!host || !cfg) { return; }
  clear(host);
  cfg.repairs.forEach(function (rule, index) {
    var watch = h("input", { type: "text", spellcheck: "false", value: String(rule.watchEntity || ""), placeholder: "binary_sensor.gateway" });
    watch.addEventListener("input", function () { rule.watchEntity = watch.value; markDirty(); });
    var service = h("input", { type: "text", spellcheck: "false", value: String(rule.repairDomain || "") + "." + String(rule.repairService || ""), placeholder: "homeassistant.turn_on" });
    service.addEventListener("input", function () {
      var raw = service.value.trim();
      var dot = raw.indexOf(".");
      rule.repairDomain = dot > 0 ? raw.slice(0, dot) : "homeassistant";
      rule.repairService = dot > 0 ? raw.slice(dot + 1) : raw;
      markDirty();
    });
    var entity = h("input", { type: "text", spellcheck: "false", value: String(rule.repairEntity || ""), placeholder: "switch.gateway_power" });
    entity.addEventListener("input", function () { rule.repairEntity = entity.value; markDirty(); });
    var minutes = h("input", { type: "number", min: "1", max: "240", step: "1", value: String(Number(rule.offlineMinutes) || 15) });
    minutes.addEventListener("input", function () {
      var value = Math.max(1, Math.min(240, Math.round(Number(minutes.value) || 15)));
      rule.offlineMinutes = value;
      markDirty();
    });
    var on = switchControl(rule.enabled !== false, function (next) { rule.enabled = next; markDirty(); }, t("asRepairOn"));
    host.appendChild(h("div", { cls: "list__row" }, [
      watch, service, entity, minutes, on,
      h("button", { cls: "btn btn--tiny", text: t("hvRemove"), type: "button", onclick: "PPX.asRemoveRepair(" + index + ")" })
    ]));
  });
  if (!cfg.repairs.length) { host.appendChild(note(t("asRepairsEmpty"))); }
  var add = el("as-addrepair");
  if (add) { add.classList.toggle("is-disabled", cfg.repairs.length >= AS_REPAIR_LIMIT); }
}
function renderAssistantCredentials() {
  var host = el("as-creds"), snap = asSnap(), mail = snap.mail || {};
  if (!host) { return; }
  clear(host);
  var rows = [
    ["imap", t("asCredImap"), Boolean(mail.imapStored), String(mail.imapPasswordRef || "")],
    ["smtp", t("asCredSmtp"), Boolean(mail.smtpStored), String(mail.smtpPasswordRef || "")]
  ];
  rows.forEach(function (row) {
    var input = h("input", { type: "password", spellcheck: "false", autocomplete: "off", placeholder: t("asCredPlaceholder") });
    var button = h("button", { cls: "btn btn--tiny", text: t("asCredStore"), type: "button" });
    button.addEventListener("click", function () { asStoreCredential(row[0], input, button); });
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "pv-line", text: row[1] }),
      pvTag(row[2] ? t("asCredStored") : t("asCredMissing"), row[2] ? "ok" : "off"),
      h("span", { cls: "pv-meta mono", text: row[3] }),
      input,
      button
    ]));
  });
}
function asStoreCredential(kind, input, button) {
  var secret = String(input.value || "");
  if (!secret) { toast("warn", t("asCredEmpty")); return; }
  if (button) { button.classList.add("is-disabled"); }
  api(ROUTE.assistantMailCredential, { method: "POST", json: { kind: kind, secret: secret } }).then(function (reply) {
    input.value = "";
    if (button) { button.classList.remove("is-disabled"); }
    if (reply && reply.assistant) { S.snap.assistant = reply.assistant; }
    renderAssistant();
    renderAssistantCredentials();
    var ok = Boolean(reply && reply.ok);
    toast(ok ? "ok" : "err",
      String((reply && reply.detail) || t(ok ? "asCredStored" : "asCredFailed")) + " · " + String((reply && reply.reference) || ""));
    return refreshSnapshot(true);
  }).catch(function (error) {
    input.value = "";
    if (button) { button.classList.remove("is-disabled"); }
    fail("asCredFailed", error);
  });
}
function renderAssistantPending() {
  var host = el("as-pending"), cards = asSnap().pending || [];
  if (!host) { return; }
  clear(host);
  if (!cards.length) { host.appendChild(h("div", { cls: "empty", text: t("asPendingIdle") })); return; }
  cards.forEach(function (card) {
    var approve = h("button", { cls: "btn btn--mini", text: t("pvApprove"), type: "button" });
    approve.addEventListener("click", function () { asDecide(card.id, "approve"); });
    var reject = h("button", { cls: "btn btn--tiny", text: t("pvReject"), type: "button" });
    reject.addEventListener("click", function () { asDecide(card.id, "reject"); });
    if (!card.canApprove) { approve.classList.add("is-disabled"); }
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "dot dot--warn" }),
      h("span", { cls: "pv-line", text: String(card.title || "") }),
      pvTag(String(card.kind || ""), "warn"),
      h("span", { cls: "pv-meta", text: String(card.target || "") }),
      h("span", { cls: "pv-meta mono", text: String(card.digest || "").slice(0, 24) }),
      h("span", { cls: "pv-meta", text: t("asTtl") + " " + String(card.secondsLeft || 0) + "s" }),
      approve, reject
    ]));
    if (card.detail) { host.appendChild(h("div", { cls: "pv-meta", text: String(card.detail).slice(0, 240) })); }
  });
}
function renderAssistantAudit() {
  var host = el("as-audit"), rows = asSnap().audit || [];
  if (!host) { return; }
  clear(host);
  if (!rows.length) { host.appendChild(h("div", { cls: "empty", text: t("asAuditIdle") })); return; }
  rows.forEach(function (row) {
    var outcome = String(row.outcome || "");
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "pv-meta mono", text: pvWhen(row.at) }),
      h("span", { cls: "pv-line mono", text: String(row.event || "") }),
      pvTag(outcome, outcome === "ok" ? "ok" : outcome === "failed" ? "bad" : "warn"),
      h("span", { cls: "pv-meta", text: String(row.detail || "").slice(0, 160) })
    ]));
  });
}
function asRun(verb) {
  if (S.dirty) { toast("warn", t("asSaveFirst")); return; }
  if (!asSnap().enabled) { toast("warn", t("asSaveFirst")); return; }
  api(ROUTE.assistantControl, { method: "POST", json: { verb: verb } }).then(function (report) {
    if (report && report.assistant) { S.snap.assistant = report.assistant; }
    renderAssistant();
    renderAssistantInkling();
    renderAssistantConnectors();
    renderAssistantPending();
    renderAssistantAudit();
    var ok = Boolean(report && report.ok);
    toast(ok ? "ok" : "warn", String((report && report.detail) || t(ok ? "asRunDone" : "asRunFailed")));
    return refreshSnapshot(true);
  }).catch(function (error) { fail("asRunFailed", error); });
}
function asDecide(id, verb) {
  api(ROUTE.assistantDecision, { method: "POST", json: { id: id, verb: verb } }).then(function (report) {
    if (report && report.assistant) { S.snap.assistant = report.assistant; }
    renderAssistant();
    renderAssistantConnectors();
    renderAssistantPending();
    renderAssistantAudit();
    var ok = Boolean(report && report.ok);
    toast(ok ? "ok" : "err", String((report && report.detail) || t(ok ? "asDecisionDone" : "asDecisionFailed")));
    return refreshSnapshot(true);
  }).catch(function (error) { fail("asDecisionFailed", error); });
}
function asAddRepair() {
  var cfg = asConfig();
  if (!cfg) { return; }
  if (cfg.repairs.length >= AS_REPAIR_LIMIT) { toast("warn", t("asRepairsFull")); return; }
  cfg.repairs.push({
    watchEntity: "", repairEntity: "", repairDomain: "homeassistant",
    repairService: "turn_on", offlineMinutes: 15, enabled: true
  });
  markDirty();
  renderAssistantRepairs();
}
function asRemoveRepair(index) {
  var cfg = asConfig();
  if (!cfg) { return; }
  cfg.repairs.splice(index, 1);
  markDirty();
  renderAssistantRepairs();
}
/* ---- Ephemeral compute: isolated workspaces, worker scheduler, secure cleanup ---- */
var CMP_BUSY = false;
function cmpSnap() { return (S.snap && S.snap.compute) || {}; }
function cmpWorkerLabel(kind) {
  if (kind === "local_model") { return t("cmpWorkerModel"); }
  if (kind === "automation") { return t("cmpWorkerAutomation"); }
  return t("cmpWorkerFile");
}
function cmpWorkerStateLabel(state) {
  if (state === "ready") { return t("cmpStateReady"); }
  if (state === "lightweight") { return t("cmpStateLightweight"); }
  if (state === "unavailable") { return t("cmpStateUnavailable"); }
  return t("cmpStateOff");
}
function cmpWorkerStateKind(state) {
  return state === "ready" ? "ok" : state === "lightweight" ? "warn"
    : state === "unavailable" ? "bad" : "off";
}
function cmpRetentionLabel(mode) {
  if (mode === "session") { return t("cmpRetainSession"); }
  if (mode === "retained") { return t("cmpRetainRetained"); }
  return t("cmpRetainZero");
}
function cmpStatusLabel(status) {
  if (status === "running") { return t("cmpStatusRunning"); }
  if (status === "queued") { return t("cmpStatusQueued"); }
  if (status === "completed") { return t("cmpStatusCompleted"); }
  if (status === "cancelled") { return t("cmpStatusCancelled"); }
  return t("cmpStatusFailed");
}
function cmpStatusKind(status) {
  return status === "completed" ? "ok" : status === "running" ? "accent"
    : status === "queued" ? "warn" : status === "cancelled" ? "off" : "bad";
}
function renderCompute() {
  var snap = cmpSnap(), badge = el("cmp-badge");
  if (badge) {
    badge.textContent = snap.enabled ? t("cmpBadgeOn") : t("cmpBadgeOff");
    badge.className = "tag" + (snap.enabled ? " tag--ok" : " tag--off");
  }
  var stats = el("cmp-stats");
  if (stats) {
    clear(stats);
    var workers = snap.workers || [];
    var ready = workers.filter(function (row) { return row.state === "ready"; }).length;
    stats.appendChild(statCard("cmpStatActive", String(snap.activeWorkspaces || 0), t("cmpStatActiveNote"), false));
    stats.appendChild(statCard("cmpStatQueued", String(snap.queuedJobs || 0), t("cmpStatQueuedNote"), false));
    stats.appendChild(statCard("cmpStatWorkers", String(ready) + " / " + String(workers.length), t("cmpStatWorkersNote"), false));
    stats.appendChild(statCard("cmpStatZero", String(snap.zeroRetentionCount || 0), t("cmpStatZeroNote"), false));
  }
  setText("cmp-boundary", String(snap.boundary || ""));
  var probe = snap.lastProbe;
  setText("cmp-probe", probe
    ? (probe.ok ? t("cmpProbeOk") : t("cmpProbeFailed")) + " · " + pvWhen(probe.at)
      + " · " + String(probe.digest || "").slice(0, 16) + " · " + bytes(probe.bytes)
    : t("cmpProbeNever"));
  var workerHost = el("cmp-workers");
  if (workerHost) {
    clear(workerHost);
    workers.forEach(function (row) {
      var state = String(row.state || "off");
      workerHost.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--" + cmpWorkerStateKind(state) }),
        h("span", { cls: "pv-line", text: cmpWorkerLabel(String(row.kind || "")) }),
        pvTag(cmpWorkerStateLabel(state), cmpWorkerStateKind(state)),
        h("span", { cls: "pv-meta", text: String(row.detail || "").slice(0, 160) })
      ]));
    });
  }
  var jobs = snap.jobs || [];
  var jobsTag = el("cmp-jobs-tag");
  if (jobsTag) {
    jobsTag.textContent = String(jobs.length);
    jobsTag.className = "tag" + (snap.activeWorkspaces ? " tag--warn" : "");
  }
  var jobHost = el("cmp-jobs");
  if (jobHost) {
    clear(jobHost);
    if (!jobs.length) { jobHost.appendChild(h("div", { cls: "empty", text: t("cmpJobsIdle") })); }
    jobs.forEach(function (row) {
      var status = String(row.status || "");
      var terminate = h("button", { cls: "btn btn--tiny", text: t("cmpJobTerminate"), type: "button" });
      if (!row.canTerminate) { terminate.classList.add("is-disabled"); }
      terminate.addEventListener("click", function () {
        cmpControl("terminate", String(row.taskID || ""));
      });
      jobHost.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--" + (status === "running" ? "ok" : status === "queued" ? "warn" : status === "failed" ? "bad" : "off") }),
        h("span", { cls: "pv-line mono", text: String(row.taskID || "") }),
        pvTag(cmpWorkerLabel(String(row.worker || "")), "accent"),
        pvTag(cmpStatusLabel(status), cmpStatusKind(status)),
        pvTag(cmpRetentionLabel(String(row.retention || "")), row.retention === "retained" ? "warn" : "ok"),
        h("span", { cls: "pv-meta mono", text: t("cmpJobFiles") + " " + String(row.files || 0) + " · " + bytes(row.bytes || 0) }),
        h("span", { cls: "pv-meta mono", text: t("cmpJobToken") + " " + String(row.tokenExpiresInSeconds || 0) + "s" }),
        terminate
      ]));
      if (row.detail) {
        jobHost.appendChild(h("div", { cls: "pv-meta", text: String(row.detail).slice(0, 240) }));
      }
    });
  }
  var erasures = snap.erasures || [];
  var erasureTag = el("cmp-erasure-tag");
  if (erasureTag) { erasureTag.textContent = String(erasures.length); }
  var erasureHost = el("cmp-erasures");
  if (erasureHost) {
    clear(erasureHost);
    if (!erasures.length) { erasureHost.appendChild(h("div", { cls: "empty", text: t("cmpErasureIdle") })); }
    erasures.forEach(function (row) {
      erasureHost.appendChild(h("div", { cls: "list__row" }, [
        pvTag(row.removed ? t("cmpErasureRemoved") : t("cmpErasureKept"), row.removed ? "ok" : "bad"),
        h("span", { cls: "pv-line mono", text: String(row.taskID || "") }),
        pvTag(cmpRetentionLabel(String(row.mode || "")), "accent"),
        h("span", { cls: "pv-meta mono", text: String(row.files || 0) + " · " + bytes(row.bytes || 0) }),
        h("span", { cls: "pv-meta mono", text: String(row.digest || "").slice(0, 16) }),
        h("span", { cls: "pv-meta mono", text: String(row.receipt || "").slice(0, 12) }),
        h("span", { cls: "pv-meta", text: pvWhen(row.issuedAt) })
      ]));
    });
  }
}
function buildComputeControls() {
  var host = el("cmp-switch"), fields = el("cmp-fields"), snap = cmpSnap();
  if (host) {
    clear(host);
    host.appendChild(switchRow("cmpSwitch", snap.enabled, function (next) {
      cmpConfigure({ enabled: next });
    }));
  }
  if (!fields) { return; }
  clear(fields);
  var profileSelect = h("select");
  [["personal_node", t("cmpProfilePersonal")], ["dedicated_worker", t("cmpProfileDedicated")]].forEach(function (pair) {
    profileSelect.appendChild(h("option", { value: pair[0], text: pair[1] }));
  });
  profileSelect.value = snap.profile === "dedicated_worker" ? "dedicated_worker" : "personal_node";
  profileSelect.addEventListener("change", function () { cmpConfigure({ profile: profileSelect.value }); });
  fields.appendChild(fieldWrap("cmpProfile", profileSelect, null));
  var retentionSelect = h("select");
  [["zero_retention", t("cmpRetainZero")], ["session", t("cmpRetainSession")], ["retained", t("cmpRetainRetained")]].forEach(function (pair) {
    retentionSelect.appendChild(h("option", { value: pair[0], text: pair[1] }));
  });
  retentionSelect.value = String(snap.defaultRetention || "zero_retention");
  retentionSelect.addEventListener("change", function () { cmpConfigure({ retention: retentionSelect.value }); });
  fields.appendChild(fieldWrap("cmpRetention", retentionSelect, null));
}
function cmpPost(json, done) {
  api(ROUTE.computeControl, { method: "POST", json: json }).then(function (report) {
    if (report && report.compute) { S.snap.compute = report.compute; }
    renderCompute();
    buildComputeControls();
    if (done) { done(report); }
  }).catch(function (error) { fail("cmpFailed", error); });
}
function cmpConfigure(patch) {
  var body = { verb: "configure" };
  Object.keys(patch).forEach(function (key) { body[key] = patch[key]; });
  cmpPost(body, function (report) {
    var ok = Boolean(report && report.ok);
    toast(ok ? "ok" : "warn", String((report && report.detail) || t(ok ? "cmpPolicySaved" : "cmpFailed")));
  });
}
function cmpControl(verb, taskID) {
  if (CMP_BUSY) { return; }
  CMP_BUSY = true;
  var body = { verb: verb };
  if (taskID) { body.taskID = taskID; }
  api(ROUTE.computeControl, { method: "POST", json: body }).then(function (report) {
    CMP_BUSY = false;
    if (report && report.compute) { S.snap.compute = report.compute; }
    renderCompute();
    buildComputeControls();
    var ok = Boolean(report && report.ok);
    toast(ok ? "ok" : "warn",
      String((report && report.outcome) || verb) + (report && report.detail ? " · " + String(report.detail) : ""));
    if (ok && verb === "terminate") { toast("ok", t("cmpTerminated")); }
  }).catch(function (error) {
    CMP_BUSY = false;
    fail("cmpFailed", error);
  });
}
/* ---- Agent leases: scoped bearer leases for external Agent Hosts ---- */
var AL_BUSY = false;
function alSnap() { return (S.snap && S.snap.agentLeases) || {}; }
function alStateLabel(state) {
  if (state === "active") { return t("alStateActive"); }
  if (state === "revoked") { return t("alStateRevoked"); }
  return t("alStateExpired");
}
function alStateKind(state) {
  return state === "active" ? "ok" : state === "revoked" ? "bad" : "off";
}
function alEngineTitle(row) {
  var pick = { zh: "titleZh", zhHant: "titleHant" }[catalogFor(S.lang)] || "titleEn";
  return String(row[pick] || row.titleEn || row.kind || "");
}
function alEngines() {
  var host = el("al-engines"), picked = [];
  if (!host) { return picked; }
  Array.prototype.forEach.call(host.querySelectorAll("input[type=checkbox]"), function (box) {
    if (box.checked) { picked.push(String(box.value)); }
  });
  return picked;
}
function renderAgentLeases() {
  var snap = alSnap(), badge = el("al-badge");
  if (badge) {
    badge.textContent = snap.enabled
      ? t("alBadgeOn") + " " + String(snap.activeCount || 0)
      : t("alBadgeOff");
    badge.className = "tag" + (snap.enabled ? (snap.activeCount ? " tag--ok" : " tag--warn") : " tag--off");
  }
  var stats = el("al-stats");
  if (stats) {
    clear(stats);
    var rows = snap.leases || [];
    var revoked = rows.filter(function (row) { return row.state === "revoked"; }).length;
    stats.appendChild(statCard("alStatActive", String(snap.activeCount || 0), t("alStatActiveNote"), false));
    stats.appendChild(statCard("alStatTotal", String(rows.length), t("alStatTotalNote"), false));
    stats.appendChild(statCard("alStatRevoked", String(revoked), t("alStatRevokedNote"), false));
  }
  setText("al-boundary", String(snap.boundary || ""));
  var tag = el("al-list-tag");
  if (tag) { tag.textContent = String((snap.leases || []).length); }
  var host = el("al-list");
  if (!host) { return; }
  clear(host);
  var leases = snap.leases || [];
  if (!leases.length) { host.appendChild(h("div", { cls: "empty", text: t("alEmpty") })); }
  leases.forEach(function (row) {
    var state = String(row.state || "");
    var revoke = h("button", { cls: "btn btn--tiny", text: t("alRevoke"), type: "button" });
    if (state !== "active") { revoke.classList.add("is-disabled"); }
    revoke.addEventListener("click", function () { alControl("revoke", String(row.id || "")); });
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "dot dot--" + alStateKind(state) }),
      h("span", { cls: "pv-line mono", text: String(row.id || "") }),
      h("span", { cls: "pv-line", text: String(row.label || "") }),
      pvTag(alStateLabel(state), alStateKind(state)),
      h("span", { cls: "pv-meta mono", text: t("alExpiresIn") + " " + String(row.expiresInSeconds || 0) + "s" }),
      h("span", { cls: "pv-meta mono", text: (row.engines || []).join(", ") }),
      h("span", { cls: "pv-meta mono", text: String(row.tokenFingerprint || "") }),
      h("span", { cls: "pv-meta", text: t("alUsed") + " " + String(row.useCount || 0) + (row.lastUsedAt ? " · " + pvWhen(row.lastUsedAt) : "") }),
      revoke
    ]));
  });
}
function buildLeaseControls() {
  var host = el("al-engines");
  if (!host) { return; }
  var previous = alEngines();
  var fresh = !host.querySelector("input[type=checkbox]");
  clear(host);
  var descriptors = (S.snap && S.snap.descriptors) || [];
  var wrap = h("div", { cls: "fields" });
  descriptors.forEach(function (row) {
    var kind = String(row.kind || "");
    var box = h("input", { type: "checkbox" });
    box.value = kind;
    box.checked = fresh ? kind === "edge_compute_mesh" : previous.indexOf(kind) >= 0;
    wrap.appendChild(h("label", { cls: "check" }, [box, h("span", { text: alEngineTitle(row) })]));
  });
  host.appendChild(wrap);
}
function alControl(verb, leaseID) {
  if (AL_BUSY) { return; }
  AL_BUSY = true;
  var body = { verb: verb };
  if (leaseID) { body.leaseID = leaseID; }
  api(ROUTE.agentLeaseControl, { method: "POST", json: body }).then(function (report) {
    AL_BUSY = false;
    if (report && report.leases) { S.snap.agentLeases = report.leases; }
    renderAgentLeases();
    buildLeaseControls();
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || verb));
  }).catch(function (error) { AL_BUSY = false; fail("alFailed", error); });
}
function alIssue() {
  if (AL_BUSY) { return; }
  var labelEl = el("al-label"), ttlEl = el("al-ttl");
  var label = String((labelEl && labelEl.value) || "").trim();
  var engines = alEngines();
  if (!label) { toast("warn", t("alLabelRequired")); return; }
  if (!engines.length) { toast("warn", t("alEngineRequired")); return; }
  AL_BUSY = true;
  api(ROUTE.agentLeaseControl, { method: "POST", json: {
    verb: "issue",
    label: label,
    ttlSeconds: Number((ttlEl && ttlEl.value) || 3600),
    engines: engines
  } }).then(function (report) {
    AL_BUSY = false;
    if (report && report.leases) { S.snap.agentLeases = report.leases; }
    renderAgentLeases();
    buildLeaseControls();
    var slot = el("al-token");
    if (slot) {
      clear(slot);
      if (report && report.token) {
        slot.appendChild(h("div", { cls: "field__label", text: t("alTokenTitle") }));
        slot.appendChild(h("div", { cls: "pv-line mono", text: String(report.token) }));
        slot.appendChild(h("p", { cls: "field__note", text: t("alTokenOnce") }));
      }
    }
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || ""));
  }).catch(function (error) { AL_BUSY = false; fail("alFailed", error); });
}
/* ---- Agent workspace: registry, grants, approvals, tasks and templates ----
   The page is a client of the same routes an external Agent Host uses: it can
   register, issue and revoke, decide pending approvals and submit template
   runs, but every gate (lease, capability, approval redemption, idempotency)
   re-validates inside the pipeline, so nothing here is an authority. */
var WS_BUSY = false;
var WS_STATE = { loaded: false, agents: [], grants: [], pending: [], tasks: [], templates: [], highlight: null, pendingFocus: null };
function wsStateTerminal(state) {
  return state === "succeeded" || state === "failed" || state === "cancelled" || state === "timedOut";
}
function wsStateKind(state) {
  if (state === "succeeded") { return "ok"; }
  if (state === "failed" || state === "cancelled" || state === "timedOut") { return "bad"; }
  return "warn";
}
function wsStateLabel(state) {
  if (state === "queued") { return t("wsStateQueued"); }
  if (state === "waitingApproval") { return t("wsStateWaiting"); }
  if (state === "running") { return t("wsStateRunning"); }
  if (state === "succeeded") { return t("wsStateSucceeded"); }
  if (state === "failed") { return t("wsStateFailed"); }
  if (state === "cancelled") { return t("wsStateCancelled"); }
  return t("wsStateTimedOut");
}
function wsStatusLabel(status) {
  if (status === "active") { return t("wsStatusActive"); }
  if (status === "suspended") { return t("wsStatusSuspended"); }
  return t("wsStatusRevoked");
}
function wsChecked(host) {
  var picked = [];
  if (!host) { return picked; }
  Array.prototype.forEach.call(host.querySelectorAll("input[type=checkbox]"), function (box) {
    if (box.checked) { picked.push(String(box.value)); }
  });
  return picked;
}
function wsEngineRows() {
  var kinds = [], seen = {};
  function add(kind) {
    var value = String(kind || "");
    if (value && !seen[value]) { seen[value] = true; kinds.push(value); }
  }
  ((S.snap && S.snap.descriptors) || []).forEach(function (row) { add(row.kind); });
  WS_STATE.templates.forEach(function (tpl) { add(tpl.engine); });
  return kinds;
}
function wsEngineTitle(kind) {
  var rows = (S.snap && S.snap.descriptors) || [];
  for (var i = 0; i < rows.length; i += 1) {
    if (String(rows[i].kind || "") === kind) { return alEngineTitle(rows[i]); }
  }
  return kind;
}
function buildWorkspaceControls() {
  var engineHost = el("ws-grant-engines");
  if (engineHost) {
    var previous = wsChecked(engineHost);
    var fresh = !engineHost.querySelector("input[type=checkbox]");
    clear(engineHost);
    var wrap = h("div", { cls: "fields" });
    wsEngineRows().forEach(function (kind) {
      var box = h("input", { type: "checkbox" });
      box.value = kind;
      box.checked = fresh ? false : previous.indexOf(kind) >= 0;
      wrap.appendChild(h("label", { cls: "check" }, [box, h("span", { text: wsEngineTitle(kind) })]));
    });
    engineHost.appendChild(wrap);
  }
  var toolHost = el("ws-grant-tools");
  if (toolHost) {
    var picked = wsChecked(toolHost);
    var toolFresh = !toolHost.querySelector("input[type=checkbox]");
    clear(toolHost);
    var toolWrap = h("div", { cls: "fields" });
    var seen = {};
    WS_STATE.templates.forEach(function (tpl) {
      var id = String(tpl.toolID || "");
      if (!id || seen[id]) { return; }
      seen[id] = true;
      var box = h("input", { type: "checkbox" });
      box.value = id;
      box.checked = toolFresh ? false : picked.indexOf(id) >= 0;
      box.addEventListener("change", function () {
        if (!box.checked || !engineHost) { return; }
        /* Picking a tool also ticks the engine the grant must declare; the
           service still validates it, this only spares a round trip. */
        Array.prototype.forEach.call(engineHost.querySelectorAll("input[type=checkbox]"), function (candidate) {
          if (String(candidate.value) === String(tpl.engine || "")) { candidate.checked = true; }
        });
      });
      toolWrap.appendChild(h("label", { cls: "check" }, [box, h("span", { cls: "mono", text: id })]));
    });
    toolHost.appendChild(toolWrap);
  }
}
function wsLoadAll() {
  return api(ROUTE.agentRegistry, { method: "POST", json: { verb: "list" } }).then(function (registry) {
    WS_STATE.agents = (registry && registry.agents) || [];
    return api(ROUTE.agentGrant, { method: "POST", json: { verb: "list" } });
  }).then(function (grants) {
    WS_STATE.grants = (grants && grants.grants) || [];
    return api(ROUTE.agentApproval, { method: "POST", json: { verb: "list" } });
  }).then(function (approvals) {
    WS_STATE.pending = (approvals && approvals.pending) || [];
    return api(ROUTE.agentTasks, { method: "POST", json: { verb: "list", limit: 50 } });
  }).then(function (tasks) {
    WS_STATE.tasks = (tasks && tasks.tasks) || [];
    return api(ROUTE.agentTemplates, { method: "POST" });
  }).then(function (templates) {
    WS_STATE.templates = Array.isArray(templates) ? templates : [];
  });
}
function wsRefresh(manual) {
  if (WS_BUSY) { return; }
  WS_BUSY = true;
  wsLoadAll().then(function () {
    WS_BUSY = false;
    WS_STATE.loaded = true;
    renderWorkspace();
    buildWorkspaceControls();
    if (WS_STATE.pendingFocus) {
      var focus = WS_STATE.pendingFocus;
      WS_STATE.pendingFocus = null;
      wsApplyFocus(focus);
    }
    if (manual) { toast("ok", t("wsLoaded")); }
  }).catch(function (error) {
    WS_BUSY = false;
    fail("wsFailed", error);
  });
}
function wsAfterMutation(report, verb) {
  WS_BUSY = false;
  renderWorkspace();
  buildWorkspaceControls();
  /* A decision can release a workflow step parked at waitingApproval, and a
     run submission can create one. Refresh the runs only when that panel has
     already been loaded, so the workspace never boots the workflow fetch. */
  if (S.wfReport) { fetchWorkflows(true); }
  toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || verb));
}
function wsRegistryControl(verb, agentID) {
  if (WS_BUSY) { return; }
  WS_BUSY = true;
  api(ROUTE.agentRegistry, { method: "POST", json: { verb: verb, agentId: agentID } }).then(function (report) {
    WS_STATE.agents = (report && report.agents) || [];
    wsAfterMutation(report, verb);
  }).catch(function (error) { WS_BUSY = false; fail("wsFailed", error); });
}
function wsRegister() {
  if (WS_BUSY) { return; }
  var idEl = el("ws-register-id"), nameEl = el("ws-register-name");
  var agentID = String((idEl && idEl.value) || "").trim();
  var name = String((nameEl && nameEl.value) || "").trim();
  if (!agentID || !name) { toast("warn", t("wsRegisterRequired")); return; }
  WS_BUSY = true;
  api(ROUTE.agentRegistry, { method: "POST", json: { verb: "register", agentId: agentID, name: name } }).then(function (report) {
    WS_STATE.agents = (report && report.agents) || [];
    wsAfterMutation(report, "register");
  }).catch(function (error) { WS_BUSY = false; fail("wsFailed", error); });
}
function wsDecide(verb, requestID) {
  if (WS_BUSY) { return; }
  WS_BUSY = true;
  api(ROUTE.agentApproval, { method: "POST", json: { verb: verb, requestId: requestID } }).then(function (report) {
    WS_STATE.pending = (report && report.pending) || [];
    wsAfterMutation(report, verb);
  }).catch(function (error) { WS_BUSY = false; fail("wsFailed", error); });
}
/* The closeout jump: a workflow run parked at waitingApproval or a task
   carrying an approvalRequestID can land the owner on the inbox row instead
   of asking them to re-find it. The row is re-painted with the is-target
   outline, then the highlight clears itself so a later replay doesn't
   fake a still-live request. */
function wsFocusApproval(requestID) {
  var id = String(requestID || "");
  PPX.step(4);
  if (!id) { return; }
  if (!WS_STATE.loaded) {
    /* First visit: there is no pending list to look in yet. Hand the id to
       the load that is already running (or start one), never guess. */
    WS_STATE.pendingFocus = id;
    if (!WS_BUSY) { wsRefresh(false); }
    return;
  }
  wsApplyFocus(id);
}
function wsApplyFocus(id) {
  var known = WS_STATE.pending.some(function (row) { return String(row.id || "") === id; });
  if (!known) { toast("warn", t("wfApprovalGone") + " · " + id); return; }
  WS_STATE.highlight = id;
  renderWorkspaceApprovals();
  var target = null;
  Array.prototype.forEach.call(document.querySelectorAll("[data-approval-id]"), function (row) {
    if (row.getAttribute("data-approval-id") === id) { target = row; }
  });
  if (!target) { return; }
  target.scrollIntoView({ block: "center" });
  window.setTimeout(function () {
    if (WS_STATE.highlight !== id) { return; }
    WS_STATE.highlight = null;
    renderWorkspaceApprovals();
  }, 3600);
}
function wsIssueGrant() {
  if (WS_BUSY) { return; }
  var agent = String(((el("ws-grant-agent") || {}).value) || "").trim();
  var fingerprint = String(((el("ws-grant-fingerprint") || {}).value) || "").trim();
  var lease = String(((el("ws-grant-lease") || {}).value) || "").trim();
  if (!agent || !fingerprint || !lease) { toast("warn", t("wsGrantIdentityRequired")); return; }
  var engines = wsChecked(el("ws-grant-engines"));
  var tools = wsChecked(el("ws-grant-tools"));
  if (!engines.length && !tools.length) { toast("warn", t("wsGrantScopeRequired")); return; }
  var runsEl = el("ws-grant-runs");
  var runs = Number((runsEl && runsEl.value) || 60);
  if (!isFinite(runs) || runs < 1) { runs = 60; }
  WS_BUSY = true;
  api(ROUTE.agentGrant, { method: "POST", json: {
    verb: "issue", agentId: agent, deviceFingerprint: fingerprint, leaseId: lease,
    engines: engines, tools: tools, maxRunsPerHour: Math.floor(runs)
  } }).then(function (report) {
    WS_STATE.grants = (report && report.grants) || [];
    wsAfterMutation(report, "issue");
  }).catch(function (error) { WS_BUSY = false; fail("wsFailed", error); });
}
function wsRevokeGrant(grantID) {
  if (WS_BUSY) { return; }
  WS_BUSY = true;
  api(ROUTE.agentGrant, { method: "POST", json: { verb: "revoke", grantId: grantID } }).then(function (report) {
    WS_STATE.grants = (report && report.grants) || [];
    wsAfterMutation(report, "revoke");
  }).catch(function (error) { WS_BUSY = false; fail("wsFailed", error); });
}
function wsRunTemplate(tpl, inputs) {
  var agentEl = el("ws-exec-agent"), fpEl = el("ws-exec-fingerprint"), leaseEl = el("ws-exec-lease");
  var agent = String((agentEl && agentEl.value) || "").trim();
  var fingerprint = String((fpEl && fpEl.value) || "").trim();
  var lease = String((leaseEl && leaseEl.value) || "").trim();
  if (!agent || !fingerprint) { toast("warn", t("wsExecIdentityRequired")); return; }
  if (!lease) { toast("warn", t("wsNoLeaseToken")); return; }
  var args = {};
  Object.keys(tpl.defaultArguments || {}).forEach(function (key) { args[key] = tpl.defaultArguments[key]; });
  for (var i = 0; i < inputs.length; i += 1) {
    var value = String(inputs[i].input.value || "").trim();
    if (!value) { toast("warn", t("wsArgRequired") + ": " + inputs[i].name); inputs[i].input.focus(); return; }
    args[inputs[i].name] = value;
  }
  var requestId = "ws-" + String(tpl.id || "template") + "-" + Date.now().toString(36);
  api(ROUTE.agentInvoke, { method: "POST", json: {
    requestId: requestId, agentId: agent, deviceFingerprint: fingerprint,
    lease: lease, toolId: String(tpl.toolID || ""), arguments: args
  } }).then(function (report) {
    var outcome = String((report && report.outcome) || "");
    if (outcome === "waitingApproval") {
      toast("warn", t("wsApprovalNeeded") + " · " + String(report.approvalRequestId || ""));
    } else if (outcome === "completed") {
      toast("ok", t("wsExecDone") + " · " + String(report.taskId || ""));
    } else {
      toast("ok", t("wsDeduplicated"));
    }
    wsRefresh(false);
  }).catch(function (error) { fail("wsFailed", error); wsRefresh(false); });
}
function renderWorkspaceAgents() {
  var tag = el("ws-agents-tag");
  if (tag) { tag.textContent = String(WS_STATE.agents.length); }
  var host = el("ws-agents");
  if (!host) { return; }
  clear(host);
  if (!WS_STATE.agents.length) { host.appendChild(h("div", { cls: "empty", text: t("wsAgentsEmpty") })); }
  WS_STATE.agents.forEach(function (row) {
    var status = String(row.status || "");
    var kind = status === "active" ? "ok" : status === "suspended" ? "warn" : "bad";
    var controls = [];
    if (status !== "revoked") {
      var toggle = h("button", { cls: "btn btn--tiny", type: "button", text: status === "active" ? t("wsSuspend") : t("wsActivate") });
      toggle.addEventListener("click", function () {
        wsRegistryControl(status === "active" ? "suspend" : "activate", String(row.id || ""));
      });
      controls.push(toggle);
      var revoke = h("button", { cls: "btn btn--tiny", type: "button", text: t("wsRevoke") });
      revoke.addEventListener("click", function () { wsRegistryControl("revoke", String(row.id || "")); });
      controls.push(revoke);
    }
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "dot dot--" + kind }),
      h("span", { cls: "pv-line mono", text: String(row.id || "") }),
      h("span", { cls: "pv-line", text: String(row.name || "") }),
      pvTag(wsStatusLabel(status), kind),
      h("span", { cls: "pv-meta mono", text: "v" + String(row.capabilityVersion || 0) }),
      h("span", { cls: "pv-meta mono", text: t("wsGrantsCount") + " " + String(row.grantCount || 0) }),
      h("span", { cls: "pv-meta", text: pvWhen(row.registeredAt) })
    ].concat(controls)));
  });
}
function renderWorkspaceApprovals() {
  var tag = el("ws-approvals-tag");
  if (tag) {
    tag.textContent = String(WS_STATE.pending.length);
    tag.className = "tag" + (WS_STATE.pending.length ? " tag--warn" : "");
  }
  var host = el("ws-approvals");
  if (!host) { return; }
  clear(host);
  if (!WS_STATE.pending.length) { host.appendChild(h("div", { cls: "empty", text: t("wsApprovalsEmpty") })); }
  WS_STATE.pending.forEach(function (row) {
    var approve = h("button", { cls: "btn btn--tiny", type: "button", text: t("wsApprove") });
    approve.addEventListener("click", function () { wsDecide("approve", String(row.id || "")); });
    var deny = h("button", { cls: "btn btn--tiny", type: "button", text: t("wsDeny") });
    deny.addEventListener("click", function () { wsDecide("deny", String(row.id || "")); });
    var cells = [
      h("span", { cls: "dot dot--warn" }),
      h("span", { cls: "pv-line mono", text: String(row.toolID || "") }),
      h("span", { cls: "pv-line", text: String(row.agentID || "") })
    ];
    if (row.taskID) {
      /* Informational linkage only: the task id this approval was raised for,
         so the owner sees which run a decision unblocks. */
      cells.push(h("span", { cls: "pv-meta mono", text: t("wsTaskLink") + " · " + String(row.taskID) }));
    }
    cells.push(pvTag(String(row.risk || ""), "warn"));
    cells.push(h("span", { cls: "pv-meta mono", text: String(row.id || "") }));
    cells.push(h("span", { cls: "pv-meta", text: t("wsExpiresTag") + " " + pvWhen(row.expiresAt) }));
    cells.push(approve);
    cells.push(deny);
    var targeted = Boolean(WS_STATE.highlight) && String(row.id || "") === String(WS_STATE.highlight);
    host.appendChild(h("div", {
      cls: "list__row" + (targeted ? " is-target" : ""),
      "data-approval-id": String(row.id || "")
    }, cells));
  });
}
function renderWorkspaceGrants() {
  var tag = el("ws-grants-tag");
  if (tag) { tag.textContent = String(WS_STATE.grants.length); }
  var host = el("ws-grants");
  if (!host) { return; }
  clear(host);
  if (!WS_STATE.grants.length) { host.appendChild(h("div", { cls: "empty", text: t("wsGrantsEmpty") })); }
  WS_STATE.grants.forEach(function (row) {
    var revoked = Boolean(row.revokedAt);
    var revoke = h("button", { cls: "btn btn--tiny", type: "button", text: t("wsRevoke") });
    if (revoked) { revoke.classList.add("is-disabled"); }
    revoke.addEventListener("click", function () { if (!revoked) { wsRevokeGrant(String(row.id || "")); } });
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "dot dot--" + (revoked ? "bad" : "ok") }),
      h("span", { cls: "pv-line mono", text: String(row.agentID || "") }),
      h("span", { cls: "pv-meta mono", text: "v" + String(row.capabilityVersion || 0) }),
      h("span", { cls: "pv-meta mono", text: (row.engines || []).join(", ") }),
      h("span", { cls: "pv-meta mono", text: (row.tools || []).join(", ") }),
      h("span", { cls: "pv-meta mono", text: String(row.maxRunsPerHour || 0) + "/h" }),
      pvTag(revoked ? t("wsStatusRevoked") : t("wsStatusActive"), revoked ? "bad" : "ok"),
      h("span", { cls: "pv-meta", text: row.expiresAt ? t("wsExpiresTag") + " " + pvWhen(row.expiresAt) : "" }),
      revoke
    ]));
  });
}
function renderWorkspaceTasks() {
  var tag = el("ws-tasks-tag");
  if (tag) { tag.textContent = String(WS_STATE.tasks.length); }
  var host = el("ws-tasks");
  if (!host) { return; }
  clear(host);
  if (!WS_STATE.tasks.length) { host.appendChild(h("div", { cls: "empty", text: t("wsTasksEmpty") })); }
  WS_STATE.tasks.forEach(function (row) {
    var state = String(row.state || "");
    var cells = [
      h("span", { cls: "dot dot--" + wsStateKind(state) }),
      h("span", { cls: "pv-line mono", text: String(row.toolID || "") }),
      h("span", { cls: "pv-line", text: String(row.agentID || "") }),
      pvTag(wsStateLabel(state), wsStateKind(state)),
      h("span", { cls: "pv-meta", text: pvWhen(row.createdAt) })
    ];
    if (row.needsAttention) { cells.push(pvTag(t("wsNeedsAttention"), "warn")); }
    if (row.approvalRequestID) {
      cells.push(h("span", { cls: "pv-meta mono", text: String(row.approvalRequestID) }));
      var jump = h("button", { cls: "btn btn--tiny", type: "button", text: t("wfGoApprove") });
      jump.addEventListener("click", function () { wsFocusApproval(String(row.approvalRequestID)); });
      cells.push(jump);
    }
    if (row.failureReason) { cells.push(h("span", { cls: "pv-meta", text: String(row.failureReason) })); }
    host.appendChild(h("div", { cls: "list__row" }, cells));
  });
}
function renderWorkspaceTemplates() {
  var tag = el("ws-templates-tag");
  if (tag) { tag.textContent = String(WS_STATE.templates.length); }
  var host = el("ws-templates");
  if (!host) { return; }
  clear(host);
  if (!WS_STATE.templates.length) { host.appendChild(h("div", { cls: "empty", text: t("wsTemplatesEmpty") })); }
  var zh = catalogFor(S.lang) === "zh" || catalogFor(S.lang) === "zhHant";
  WS_STATE.templates.forEach(function (tpl) {
    var inputs = [];
    (tpl.requiredArguments || []).forEach(function (arg) {
      var name = String(arg || "");
      var input = h("input", { type: "text", dir: "ltr", spellcheck: "false", maxlength: "200", placeholder: name });
      if (tpl.defaultArguments && tpl.defaultArguments[name] !== undefined) {
        input.value = String(tpl.defaultArguments[name]);
      }
      inputs.push({ name: name, input: input });
    });
    var run = h("button", { cls: "btn btn--tiny", type: "button", text: t("wsRun") });
    run.addEventListener("click", function () { wsRunTemplate(tpl, inputs); });
    var sensitive = String(tpl.risk || "") === "sensitive";
    var row = h("div", { cls: "list__row" }, [
      h("span", { cls: "pv-line mono", text: String(tpl.toolID || "") }),
      h("span", { cls: "pv-line", text: zh ? String(tpl.titleZh || "") : String(tpl.titleEn || "") }),
      pvTag(sensitive ? t("wsRiskSensitive") : t("wsRiskReadOnly"), sensitive ? "warn" : "ok"),
      h("span", { cls: "pv-meta", text: zh ? String(tpl.summaryZh || "") : String(tpl.summaryEn || "") })
    ]);
    inputs.forEach(function (field) { row.appendChild(field.input); });
    row.appendChild(run);
    host.appendChild(row);
  });
}
function renderWorkspace() {
  if (!WS_STATE.loaded && !WS_BUSY) { wsRefresh(false); }
  var badge = el("ws-badge");
  if (badge) {
    if (!WS_STATE.loaded) {
      badge.textContent = "—";
      badge.className = "tag tag--off";
    } else {
      var pending = WS_STATE.pending.length;
      badge.textContent = pending ? t("wsBadgePending") + " " + String(pending) : t("wsBadgeReady");
      badge.className = "tag" + (pending ? " tag--warn" : " tag--ok");
    }
  }
  var stats = el("ws-stats");
  if (stats) {
    clear(stats);
    var liveGrants = WS_STATE.grants.filter(function (row) { return !row.revokedAt; }).length;
    var openTasks = WS_STATE.tasks.filter(function (row) { return !wsStateTerminal(String(row.state || "")); }).length;
    stats.appendChild(statCard("wsStatAgents", String(WS_STATE.agents.length), t("wsStatAgentsNote"), false));
    stats.appendChild(statCard("wsStatGrants", String(liveGrants), t("wsStatGrantsNote"), false));
    stats.appendChild(statCard("wsStatPending", String(WS_STATE.pending.length), t("wsStatPendingNote"), false));
    stats.appendChild(statCard("wsStatTasks", String(openTasks), t("wsStatTasksNote"), false));
  }
  renderWorkspaceAgents();
  renderWorkspaceApprovals();
  renderWorkspaceGrants();
  renderWorkspaceTasks();
  renderWorkspaceTemplates();
}
/* ---- Hardware self-check and on-device benchmark ---- */
var HB_BUSY = false;
function hbSnap() { return (S.snap && S.snap.hardwareBench) || {}; }
function hbShortestLatency(report) {
  var shortest = null;
  ((report && report.measurements) || []).forEach(function (row) {
    var value = Number(row.latencyMs);
    if (!isFinite(value)) { return; }
    if (shortest === null || value < shortest) { shortest = value; }
  });
  return shortest;
}
function renderHardwareBench() {
  var snap = hbSnap(), report = snap.report || null, badge = el("hb-badge");
  if (badge) {
    badge.textContent = snap.enabled
      ? (snap.running ? t("hbBadgeRunning") : report ? t("hbBadgeMeasured") : t("hbBadgeIdle"))
      : t("hbBadgeOff");
    badge.className = "tag" + (snap.running ? " tag--warn"
      : report && report.ollamaReachable ? " tag--ok" : " tag--off");
  }
  var stats = el("hb-stats");
  if (stats) {
    clear(stats);
    var shortest = hbShortestLatency(report);
    stats.appendChild(statCard("hbStatReachable", report ? (report.ollamaReachable ? t("yes") : t("no")) : "—", t("hbStatReachableNote"), false));
    stats.appendChild(statCard("hbStatModel", report ? (report.modelAvailable ? t("yes") : t("no")) : "—", t("hbStatModelNote"), false));
    stats.appendChild(statCard("hbStatLatency", shortest === null ? "—" : String(shortest) + " ms", t("hbStatLatencyNote"), false));
    stats.appendChild(statCard("hbStatMemory", report && report.memoryFootprintBytes ? bytes(report.memoryFootprintBytes) : "—", t("hbStatMemoryNote"), false));
  }
  setText("hb-boundary", String(snap.boundary || ""));
  var host = el("hb-models");
  if (host) {
    clear(host);
    if (!report) {
      host.appendChild(h("div", { cls: "empty", text: t("hbNoReport") }));
    } else {
      host.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--" + (report.ollamaReachable ? "ok" : "bad") }),
        h("span", { cls: "pv-line mono", text: String(report.ollamaEndpoint || "") }),
        pvTag(report.ollamaReachable ? t("hbReachable") : t("hbUnreachable"), report.ollamaReachable ? "ok" : "bad")
      ]));
      host.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--" + (report.modelAvailable ? "ok" : "warn") }),
        h("span", { cls: "pv-line mono", text: String(report.configuredModel || "") }),
        pvTag(report.modelAvailable ? t("hbInstalled") : t("hbMissing"), report.modelAvailable ? "ok" : "warn")
      ]));
      (report.installedModels || []).forEach(function (name) {
        host.appendChild(h("div", { cls: "list__row" }, [
          h("span", { cls: "dot dot--off" }),
          h("span", { cls: "pv-line mono", text: String(name) })
        ]));
      });
      (report.measurements || []).forEach(function (row) {
        var tps = row.tokensPerSecond === null || row.tokensPerSecond === undefined
          ? t("hbNoTokens")
          : Number(row.tokensPerSecond).toFixed(2) + " tok/s";
        host.appendChild(h("div", { cls: "list__row" }, [
          pvTag(String(row.name || ""), "accent"),
          h("span", { cls: "pv-meta mono", text: String(row.latencyMs) + " ms" }),
          h("span", { cls: "pv-meta mono", text: String(row.generatedTokens || 0) + " tok" }),
          h("span", { cls: "pv-meta mono", text: tps })
        ]));
      });
    }
  }
  setText("hb-suggestion", report ? String(report.suggestion || "") : "");
  var area = el("hb-markdown");
  if (area) { area.value = report ? String(report.markdown || "") : ""; }
  var status = el("hb-status");
  if (status) {
    status.textContent = report
      ? t("hbGeneratedAt") + " " + pvWhen(report.generatedAt) + " · " + String(report.chipName || "")
        + " · " + String(report.memoryGiB || 0) + " GB"
      : t("hbNoReport");
  }
}
function hbRun(includeBenchmark) {
  if (HB_BUSY) { return; }
  HB_BUSY = true;
  toast("ok", t(includeBenchmark ? "hbRunningBench" : "hbRunningCheck"));
  api(ROUTE.hardwareBenchControl, { method: "POST", json: {
    verb: includeBenchmark ? "benchmark" : "selfcheck",
    includeBenchmark: Boolean(includeBenchmark)
  } }).then(function (report) {
    HB_BUSY = false;
    if (report && report.bench) { S.snap.hardwareBench = report.bench; }
    renderHardwareBench();
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || ""));
  }).catch(function (error) { HB_BUSY = false; fail("hbFailed", error); });
}
/* ---- Optional Delistd connector: public data erasure ---- */
var DL_BUSY = false;
function dlSnap() { return (S.snap && S.snap.delistd) || {}; }
function renderDelistd() {
  var snap = dlSnap(), badge = el("dl-badge");
  if (badge) {
    badge.textContent = !snap.installed ? t("dlBadgeMissing") : (snap.enabled ? t("dlBadgeOn") : t("dlBadgeOff"));
    badge.className = "tag" + (!snap.installed ? " tag--warn" : snap.enabled ? " tag--ok" : " tag--off");
  }
  var stats = el("dl-stats");
  if (stats) {
    clear(stats);
    stats.appendChild(statCard("dlStatInstalled", snap.installed ? t("yes") : t("no"), t("dlStatInstalledNote"), false));
    stats.appendChild(statCard("dlStatPending", String(snap.pendingProposals || 0), t("dlStatPendingNote"), false));
    stats.appendChild(statCard("dlStatApproval", t("dlBadgeOn"), t("dlStatApprovalNote"), false));
    stats.appendChild(statCard("dlStatAuto", t("no"), t("dlStatAutoNote"), false));
  }
  setText("dl-state", String(snap.detail || "") + (snap.binaryPath ? " · " + String(snap.binaryPath) : ""));
  var install = el("dl-install");
  if (install) {
    install.hidden = Boolean(snap.installed);
    install.textContent = snap.installed ? "" : String(snap.installRecipe || "");
  }
  var tools = snap.tools || [], host = el("dl-tools");
  if (host) {
    clear(host);
    tools.forEach(function (row) {
      var outbound = String(row.safety || "") === "mutating";
      host.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--" + (outbound ? "warn" : "ok") }),
        h("span", { cls: "pv-line mono", text: String(row.name || "") }),
        pvTag(outbound ? t("dlTierWrite") : t("dlTierRead"), outbound ? "warn" : "ok"),
        h("span", { cls: "pv-meta", text: String(row.meaning || "") })
      ]));
    });
  }
  setText("dl-boundary", String(snap.boundary || ""));
  setText("dl-pii", String(snap.piiPolicy || ""));
  setText("dl-approval-policy", String(snap.approvalPolicy || ""));
}
function buildDelistdControls() {
  var snap = dlSnap(), host = el("dl-switch"), approval = el("dl-approval"), fields = el("dl-fields");
  if (host) {
    clear(host);
    host.appendChild(switchRow("dlSwitch", snap.enabled, function (next) {
      dlToggle(next);
    }, !snap.installed && !snap.enabled));
  }
  if (approval) {
    clear(approval);
    approval.appendChild(switchRow("dlApprovalLocked", true, function () {}, true));
  }
  if (!fields) { return; }
  clear(fields);
  var pathInput = h("input", { type: "text", dir: "ltr", spellcheck: "false", value: String(snap.binaryPath || ""), placeholder: "/opt/homebrew/bin/delistd" });
  fields.appendChild(fieldWrap("dlPathLabel", pathInput, note(t("dlPathNote"))));
}
function dlPost(json, done) {
  api(ROUTE.delistdControl, { method: "POST", json: json }).then(function (report) {
    DL_BUSY = false;
    if (report && report.delistd) { S.snap.delistd = report.delistd; }
    renderDelistd();
    buildDelistdControls();
    if (done) { done(report); }
  }).catch(function (error) { DL_BUSY = false; fail("dlFailed", error); });
}
function dlToggle(on) {
  if (DL_BUSY) { return; }
  DL_BUSY = true;
  var fields = el("dl-fields"), pathInput = fields ? fields.querySelector("input[type=text]") : null;
  var binaryPath = pathInput ? String(pathInput.value || "").trim() : "";
  dlPost({ verb: on ? "enable" : "disable", binaryPath: binaryPath }, function (report) {
    var ok = Boolean(report && report.ok);
    var outcome = String((report && report.outcome) || "");
    toast(ok ? "ok" : "warn", String((report && report.detail)
      || t(outcome === "not-installed" ? "dlNotInstalled" : ok ? "dlSaved" : "dlFailed")));
    return refreshSnapshot(true);
  });
}
function dlDetect() {
  if (DL_BUSY) { return; }
  DL_BUSY = true;
  dlPost({ verb: "detect" }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("dlSaved")));
    return refreshSnapshot(true);
  });
}
function dlControl(verb) {
  if (DL_BUSY) { return; }
  DL_BUSY = true;
  dlPost({ verb: verb }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || verb));
  });
}
/* ---- Optional Frigate / cctvQL vision connector ---- */
var CV_BUSY = false;
function cvSnap() { return (S.snap && S.snap.cctvql) || {}; }
function renderCctvQL() {
  var snap = cvSnap(), badge = el("cv-badge");
  if (badge) {
    badge.textContent = !snap.installed ? t("cvBadgeMissing") : (snap.enabled ? t("cvBadgeOn") : t("cvBadgeOff"));
    badge.className = "tag" + (!snap.installed ? " tag--warn" : snap.enabled ? " tag--ok" : " tag--off");
  }
  var stats = el("cv-stats");
  if (stats) {
    clear(stats);
    stats.appendChild(statCard("cvStatCameras", String((snap.cameras || []).length), t("cvStatCamerasNote"), false));
    stats.appendChild(statCard("cvStatPending", String(snap.pendingProposals || 0), t("cvStatPendingNote"), false));
    stats.appendChild(statCard("cvStatApproval", snap.approvalRequired ? t("cvBadgeOn") : t("cvBadgeOff"), t("cvStatApprovalNote"), false));
    stats.appendChild(statCard("cvStatBio", t("no"), t("cvStatBioNote"), false));
  }
  setText("cv-state", String(snap.detail || "")
    + (snap.transport ? " · " + String(snap.transport) : "")
    + (snap.binaryPath ? " · " + String(snap.binaryPath) : ""));
  var install = el("cv-install");
  if (install) {
    install.hidden = Boolean(snap.installed);
    install.textContent = snap.installed ? "" : String(snap.installRecipe || "");
  }
  var tools = snap.tools || [], host = el("cv-tools");
  if (host) {
    clear(host);
    tools.forEach(function (row) {
      var sensitive = String(row.safety || "") === "mutating";
      var permitted = Boolean(row.permitted);
      host.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--" + (!permitted ? "off" : sensitive ? "warn" : "ok") }),
        h("span", { cls: "pv-line mono", text: String(row.name || "") }),
        pvTag(sensitive ? t("cvTierAsk") : t("cvTierRead"), permitted ? (sensitive ? "warn" : "ok") : "off"),
        h("span", { cls: "pv-meta", text: String(row.meaning || "") })
      ]));
    });
  }
  setText("cv-boundary", String(snap.boundary || ""));
  setText("cv-bio", String(snap.biometricsPolicy || ""));
  setText("cv-approval-policy", String(snap.approvalPolicy || ""));
}
function buildCctvQLControls() {
  var snap = cvSnap(), host = el("cv-switch"), approval = el("cv-approval"), fields = el("cv-fields");
  if (host) {
    clear(host);
    host.appendChild(switchRow("cvSwitch", snap.enabled, function (next) {
      cvToggle(next);
    }, !snap.installed && !snap.enabled));
  }
  if (approval) {
    clear(approval);
    approval.appendChild(switchRow("cvApprovalLocked", true, function () {}, true));
  }
  if (!fields) { return; }
  clear(fields);
  var endpointInput = h("input", { type: "text", dir: "ltr", spellcheck: "false", value: String(snap.endpoint || ""), placeholder: "http://127.0.0.1:8765/mcp" });
  fields.appendChild(fieldWrap("cvEndpointLabel", endpointInput, note(t("cvEndpointNote"))));
  var frigateInput = h("input", { type: "text", dir: "ltr", spellcheck: "false", value: String(snap.frigateURL || ""), placeholder: "http://192.168.1.10:5000" });
  fields.appendChild(fieldWrap("cvFrigateLabel", frigateInput, note(t("cvFrigateNote"))));
  var camerasInput = h("textarea", { dir: "ltr", spellcheck: "false", rows: "3" });
  camerasInput.value = (snap.cameras || []).join("\n");
  fields.appendChild(fieldWrap("cvCamerasLabel", camerasInput, note(t("cvCamerasNote"))));
  var ptz = h("input", { type: "checkbox" });
  ptz.checked = Boolean(snap.allowPTZ);
  fields.appendChild(h("label", { cls: "check" }, [ptz, h("span", { text: t("cvPtzLabel") })]));
  fields.appendChild(note(t("cvPtzNote")));
}
function cvFields() {
  var fields = el("cv-fields");
  if (!fields) { return {}; }
  var inputs = fields.querySelectorAll("input[type=text]");
  var camerasArea = fields.querySelector("textarea");
  var checkboxes = fields.querySelectorAll("input[type=checkbox]");
  var cameraList = String(camerasArea ? camerasArea.value : "").split("\n")
    .map(function (line) { return String(line).trim(); })
    .filter(function (line) { return line.length > 0; });
  return {
    endpoint: inputs.length > 0 ? String(inputs[0].value || "").trim() : "",
    frigateURL: inputs.length > 1 ? String(inputs[1].value || "").trim() : "",
    cameras: cameraList,
    allowPTZ: checkboxes.length > 0 ? Boolean(checkboxes[0].checked) : false
  };
}
function cvPost(json, done) {
  api(ROUTE.cctvqlControl, { method: "POST", json: json }).then(function (report) {
    CV_BUSY = false;
    if (report && report.cctvql) { S.snap.cctvql = report.cctvql; }
    renderCctvQL();
    buildCctvQLControls();
    if (done) { done(report); }
  }).catch(function (error) { CV_BUSY = false; fail("cvFailed", error); });
}
function cvToggle(on) {
  if (CV_BUSY) { return; }
  CV_BUSY = true;
  var fields = cvFields();
  var body = { verb: on ? "enable" : "disable" };
  if (on) {
    body.endpoint = fields.endpoint;
    body.frigateURL = fields.frigateURL;
    body.cameras = fields.cameras;
    body.allowPTZ = fields.allowPTZ;
  }
  cvPost(body, function (report) {
    var ok = Boolean(report && report.ok);
    var outcome = String((report && report.outcome) || "");
    toast(ok ? "ok" : "warn", String((report && report.detail)
      || t(outcome === "not-installed" ? "cvNotReady" : ok ? "cvSaved" : "cvFailed")));
    return refreshSnapshot(true);
  });
}
function cvDetect() {
  if (CV_BUSY) { return; }
  CV_BUSY = true;
  cvPost({ verb: "detect" }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("cvSaved")));
    return refreshSnapshot(true);
  });
}
function cvSave() {
  if (CV_BUSY) { return; }
  CV_BUSY = true;
  var fields = cvFields();
  cvPost({
    verb: "configure",
    endpoint: fields.endpoint,
    frigateURL: fields.frigateURL,
    cameras: fields.cameras,
    allowPTZ: fields.allowPTZ
  }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("cvSaved")));
    return refreshSnapshot(true);
  });
}
function cvRevokeAll() {
  if (CV_BUSY) { return; }
  CV_BUSY = true;
  cvPost({ verb: "revoke_cameras" }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("cvRevoked")));
    return refreshSnapshot(true);
  });
}
function cvControl(verb) {
  if (CV_BUSY) { return; }
  CV_BUSY = true;
  cvPost({ verb: verb }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || verb));
  });
}
/* ---- Optional external IM bridges (Telegram / WhatsApp / WeCom) ---- */
var IM_BUSY = false;
function imSnap() { return (S.snap && S.snap.externalIM) || {}; }
function imRow(platform) {
  var rows = imSnap().platforms || [];
  for (var i = 0; i < rows.length; i++) {
    if (String(rows[i].platform || "") === platform) { return rows[i]; }
  }
  return {};
}
function imKinds(platform) {
  if (platform === "telegram") { return ["token"]; }
  if (platform === "whatsapp") { return ["token", "appSecret", "verifyToken"]; }
  return ["token", "callbackToken", "encodingAESKey"];
}
function imDisplay(row) {
  return [row.tokenDisplay, row.appSecretDisplay, row.verifyTokenDisplay,
    row.callbackTokenDisplay, row.encodingAESKeyDisplay]
    .map(function (value) { return String(value || ""); })
    .filter(function (value) { return value.length > 0 && value !== "—"; })
    .join(" · ");
}
function renderExternalIM() {
  var snap = imSnap(), badge = el("im-badge");
  if (badge) {
    var on = Number(snap.enabledCount || 0) > 0;
    badge.textContent = on ? t("imBadgeOn") : t("imBadgeOff");
    badge.className = "tag " + (on ? "tag--ok" : "tag--off");
  }
  var stats = el("im-stats");
  if (stats) {
    clear(stats);
    stats.appendChild(statCard("imStatPlatforms", String(snap.enabledCount || 0), t("imStatPlatformsNote"), false));
    stats.appendChild(statCard("imStatPending", String(snap.pendingCount || 0), t("imStatPendingNote"), false));
    stats.appendChild(statCard("imStatApproval", snap.approvalRequired ? t("imBadgeOn") : t("imBadgeOff"), t("imStatApprovalNote"), false));
  }
  setText("im-state", String(snap.detail || ""));
  setText("im-boundary", String(snap.boundary || ""));
  setText("im-approval-policy", String(snap.outboundPolicy || ""));
}
function buildExternalIMControls() {
  var host = el("im-rows");
  if (!host) { return; }
  clear(host);
  (imSnap().platforms || []).forEach(function (row) {
    var platform = String(row.platform || "");
    var state = row.enabled ? t("imBadgeOn") : t("imBadgeOff");
    var inbound = row.inboundReady ? "inbound ready" : "inbound missing: " + (row.missingInbound || []).join(", ");
    var head = h("div", { cls: "panel__head" }, [
      h("h3", { text: String(row.displayName || platform) }),
      pvTag(state, row.enabled ? "ok" : "off")
    ]);
    var detail = h("p", { cls: "field__note mono", text: String(row.officialHost || "") + " · " + String(row.inboundTransport || "") + " · " + inbound });
    var stored = h("p", { cls: "field__note mono", text: imDisplay(row) || "—" });

    var secretSelect = h("select", {});
    imKinds(platform).forEach(function (kind) {
      secretSelect.appendChild(h("option", { value: kind, text: kind }));
    });
    var secretInput = h("input", { type: "password", dir: "ltr", spellcheck: "false", autocomplete: "off", placeholder: t("imSecretPlaceholder"), id: "im-secret-" + platform });
    var secretButton = h("button", { cls: "btn btn--mini", text: t("imSaveCredential") });
    secretButton.addEventListener("click", function () {
      imSaveCredential(platform, secretSelect.value, secretInput);
    });
    var secretFields = h("div", { cls: "fields" }, [
      h("label", { cls: "field" }, [
        h("span", { cls: "field__label", text: t("imSecretLabel") }),
        secretSelect,
        secretInput
      ])
    ]);

    var accountInput = h("input", { type: "text", dir: "ltr", spellcheck: "false", value: String(row.accountID || ""), id: "im-account-" + platform });
    var agentInput = h("input", { type: "text", dir: "ltr", spellcheck: "false", value: String(row.agentID || ""), id: "im-agent-" + platform });
    var convInput = h("input", { type: "text", dir: "ltr", spellcheck: "false", value: String(row.defaultConversation || ""), id: "im-conv-" + platform });
    var fields = h("div", { cls: "fields" }, [
      fieldWrap("imAccountLabel", accountInput, note(t("imAccountNote"))),
      fieldWrap("imAgentLabel", agentInput, note(t("imAgentNote"))),
      fieldWrap("imConversationLabel", convInput, note(t("imConversationNote")))
    ]);
    var saveFields = h("button", { cls: "btn btn--mini", text: t("imSaveFields") });
    saveFields.addEventListener("click", function () {
      imSaveFields(platform, accountInput, agentInput, convInput);
    });

    var toggle = h("button", {
      cls: "btn btn--mini",
      text: row.enabled ? t("imDisable") : t("imEnable")
    });
    toggle.addEventListener("click", function () {
      imToggle(platform, !row.enabled, accountInput, agentInput, convInput);
    });
    var test = h("button", { cls: "btn btn--tiny", text: t("imTest") });
    test.addEventListener("click", function () { imTest(platform); });

    host.appendChild(h("div", { cls: "stack" }, [
      head,
      detail,
      stored,
      secretFields,
      h("div", { cls: "btn-row" }, [secretButton]),
      fields,
      h("div", { cls: "btn-row" }, [saveFields, toggle, test])
    ]));
    host.appendChild(h("hr", { cls: "hair" }));
  });
}
function imPost(json, done) {
  api(ROUTE.externalIMControl, { method: "POST", json: json }).then(function (report) {
    IM_BUSY = false;
    if (report && report.externalIM) { S.snap.externalIM = report.externalIM; }
    renderExternalIM();
    buildExternalIMControls();
    if (done) { done(report); }
  }).catch(function (error) { IM_BUSY = false; fail("imFailed", error); });
}
function imSaveCredential(platform, kind, input) {
  if (IM_BUSY) { return; }
  var secret = String(input && input.value || "");
  if (!secret) { toast("warn", t("imFailed")); return; }
  IM_BUSY = true;
  imPost({ verb: "credential", platform: platform, secretKind: String(kind || "token"), secret: secret }, function (report) {
    if (report && report.ok && input) { input.value = ""; }
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("imSaved")));
    return refreshSnapshot(true);
  });
}
function imSaveFields(platform, accountInput, agentInput, convInput) {
  if (IM_BUSY) { return; }
  IM_BUSY = true;
  imPost({
    verb: "configure",
    platform: platform,
    accountID: String(accountInput && accountInput.value || ""),
    agentID: String(agentInput && agentInput.value || ""),
    defaultConversation: String(convInput && convInput.value || "")
  }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("imSaved")));
    return refreshSnapshot(true);
  });
}
function imToggle(platform, on, accountInput, agentInput, convInput) {
  if (IM_BUSY) { return; }
  IM_BUSY = true;
  var body = { verb: on ? "enable" : "disable", platform: platform };
  if (on) {
    body.accountID = String(accountInput && accountInput.value || "");
    body.agentID = String(agentInput && agentInput.value || "");
    body.defaultConversation = String(convInput && convInput.value || "");
  }
  imPost(body, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("imSaved")));
    return refreshSnapshot(true);
  });
}
function imTest(platform) {
  if (IM_BUSY) { return; }
  IM_BUSY = true;
  imPost({ verb: "test", platform: platform }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("imFailed")));
    return refreshSnapshot(true);
  });
}
function imRefresh() {
  if (IM_BUSY) { return; }
  IM_BUSY = true;
  imPost({ verb: "status" }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("imSaved")));
  });
}
/* ---- Governance: device capabilities and resource allowlists ---- */
var GV_BUSY = false;
function gvRegistry() { return (S.snap && S.snap.deviceRegistry) || {}; }
function gvPolicy() { return (S.snap && S.snap.resourcePolicy) || {}; }
function gvPermLabel(value) {
  if (value === "allow") { return t("gvAllow"); }
  if (value === "deny") { return t("gvDeny"); }
  return t("gvAsk");
}
function gvPermKind(value) {
  if (value === "allow") { return "ok"; }
  if (value === "deny") { return "bad"; }
  return "warn";
}
function gvConnectionKind(status) {
  if (status === "connected" || status === "ready") { return "ok"; }
  if (status === "disabled") { return "off"; }
  return "warn";
}
function renderGovernance() {
  var reg = gvRegistry(), pol = gvPolicy();
  var devices = reg.devices || [], pending = reg.pendingApprovals || [];
  var badge = el("gv-badge");
  if (badge) {
    badge.textContent = String(devices.length) + " · " + String(pending.length);
    badge.className = "tag" + (pending.length ? " tag--warn" : devices.length ? " tag--ok" : " tag--off");
  }
  var tag = el("gv-pending-tag");
  if (tag) { tag.textContent = String(pending.length); tag.className = "tag" + (pending.length ? " tag--warn" : ""); }
  var host = el("gv-devices");
  if (host) {
    clear(host);
    if (!devices.length) { host.appendChild(h("div", { cls: "empty", text: t("gvNoDevices") })); }
    devices.forEach(function (device) {
      host.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--" + gvConnectionKind(device.connection && device.connection.status) }),
        h("span", { cls: "pv-line", text: String(device.label || device.device_id || "") }),
        pvTag(String(device.device_type || ""), "off")
      ]));
      if (device.connection && device.connection.detail) {
        host.appendChild(h("div", { cls: "pv-meta", text: String(device.connection.detail).slice(0, 240) }));
      }
      (device.capabilities || []).forEach(function (cap) {
        var select = document.createElement("select");
        ["allow", "ask", "deny"].forEach(function (value) {
          var option = document.createElement("option");
          option.value = value;
          option.textContent = gvPermLabel(value);
          if (String(cap.permissions) === value) { option.selected = true; }
          select.appendChild(option);
        });
        select.disabled = GV_BUSY;
        select.addEventListener("change", function () {
          gvPermission(String(device.device_id || ""), String(cap.id || ""), select.value);
        });
        var row = h("div", { cls: "list__row" }, [
          h("span", { cls: "pv-line mono", text: String(cap.id || "") }),
          pvTag(gvPermLabel(String(cap.permissions || "ask")), gvPermKind(String(cap.permissions || "ask")))
        ]);
        if (cap.sensitive) { row.appendChild(pvTag(t("gvSensitive"), "warn")); }
        row.appendChild(select);
        if (cap.sensitive) {
          var revoke = h("button", { cls: "btn btn--tiny", type: "button", text: t("gvRevoke") });
          revoke.disabled = GV_BUSY;
          revoke.addEventListener("click", function () {
            gvPermission(String(device.device_id || ""), String(cap.id || ""), "deny");
          });
          row.appendChild(revoke);
        }
        host.appendChild(row);
      });
    });
  }
  var pendingHost = el("gv-pending");
  if (pendingHost) {
    clear(pendingHost);
    if (!pending.length) { pendingHost.appendChild(h("div", { cls: "empty", text: t("gvNoPending") })); }
    pending.forEach(function (card) {
      var approve = h("button", { cls: "btn btn--tiny", type: "button", text: t("gvApprove") });
      var reject = h("button", { cls: "btn btn--tiny", type: "button", text: t("gvReject") });
      approve.disabled = GV_BUSY || !card.canApprove;
      reject.disabled = GV_BUSY;
      approve.addEventListener("click", function () { gvDecide(String(card.id || ""), "approve"); });
      reject.addEventListener("click", function () { gvDecide(String(card.id || ""), "reject"); });
      pendingHost.appendChild(h("div", { cls: "pv-card" }, [
        h("div", { cls: "pv-line", text: String(card.title || "") }),
        h("div", { cls: "pv-meta", text: String(card.detail || "") }),
        h("div", { cls: "pv-meta mono", text: String(card.target || "") }),
        h("div", { cls: "pv-meta mono", text: String(card.digest || "") + " · " + String(card.secondsLeft || 0) + "s" }),
        h("div", { cls: "btn-row" }, [approve, reject])
      ]));
    });
  }
  setText("gv-boundary", String(pol.boundary || reg.boundary || ""));
}
function buildGovernanceControls() {
  var pol = gvPolicy();
  var rows = [
    ["gv-file", (pol.fileRoots || []).join("\n")],
    ["gv-command", (pol.commandPrefixes || []).join("\n")],
    ["gv-network", (pol.networkDomains || []).join("\n")]
  ];
  rows.forEach(function (row) {
    var area = el(row[0]);
    if (!area || document.activeElement === area) { return; }
    area.value = row[1];
  });
}
function gvPost(json, done) {
  api(ROUTE.deviceRegistryControl, { method: "POST", json: json }).then(function (report) {
    GV_BUSY = false;
    if (report && report.registry) { S.snap.deviceRegistry = report.registry; }
    renderGovernance();
    buildGovernanceControls();
    if (done) { done(report); }
  }).catch(function (error) { GV_BUSY = false; fail("gvFailed", error); });
}
function gvPolicyPost(json, done) {
  api(ROUTE.resourcePolicyControl, { method: "POST", json: json }).then(function (report) {
    GV_BUSY = false;
    if (report && report.policy) { S.snap.resourcePolicy = report.policy; }
    renderGovernance();
    buildGovernanceControls();
    if (done) { done(report); }
  }).catch(function (error) { GV_BUSY = false; fail("gvFailed", error); });
}
function gvPermission(deviceID, capability, permission) {
  if (GV_BUSY || !deviceID || !capability) { return; }
  GV_BUSY = true;
  gvPost({ verb: "permission", deviceID: deviceID, capability: capability, permission: permission }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("gvSaved")));
    return refreshSnapshot(true);
  });
}
function gvDecide(id, verb) {
  if (GV_BUSY || !id) { return; }
  GV_BUSY = true;
  gvPost({ verb: verb, approvalID: id }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || verb));
    return refreshSnapshot(true);
  });
}
function gvRefresh() {
  if (GV_BUSY) { return; }
  GV_BUSY = true;
  gvPost({ verb: "refresh" }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("gvSaved")));
  });
}
function gvSavePolicy() {
  if (GV_BUSY) { return; }
  GV_BUSY = true;
  function lines(id) {
    var area = el(id);
    if (!area) { return []; }
    return String(area.value || "").split("\n")
      .map(function (line) { return String(line).trim(); })
      .filter(function (line) { return line.length > 0; });
  }
  gvPolicyPost({
    verb: "update",
    fileRoots: lines("gv-file"),
    commandPrefixes: lines("gv-command"),
    networkDomains: lines("gv-network")
  }, function (report) {
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("gvSaved")));
    return refreshSnapshot(true);
  });
}
/* ---- Operations: doctor, sealed recall, voice memos, watchdog ---- */
function opDoctorStateLabel(state) {
  if (state === "ok") { return t("opDoctorOk"); }
  if (state === "warning") { return t("opDoctorWarning"); }
  if (state === "failed") { return t("opDoctorFailed"); }
  return t("opDoctorSkipped");
}
function opDoctorStateKind(state) {
  if (state === "ok") { return "ok"; }
  if (state === "warning") { return "warn"; }
  if (state === "failed") { return "bad"; }
  return "off";
}
function renderDoctor() {
  var host = el("op-doctor"), badge = el("op-doctor-tag"), report = S.doctor;
  if (!host) { return; }
  if (badge) {
    badge.textContent = report ? String(report.headline || t("opDoctorOk")) : t("opDoctorNever");
    badge.className = "tag" + (report ? (report.ok ? " tag--ok" : " tag--bad") : " tag--off");
  }
  clear(host);
  if (!report) { host.appendChild(h("div", { cls: "empty", text: t("opDoctorIdle") })); }
  else {
    (report.checks || []).forEach(function (row) {
      var state = String(row.state || "skipped");
      host.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--" + opDoctorStateKind(state) }),
        h("span", { cls: "pv-line", text: String(row.title || row.id || "") }),
        pvTag(opDoctorStateLabel(state), opDoctorStateKind(state)),
        h("span", { cls: "pv-meta mono", text: String(row.durationMS || 0) + " ms" }),
        h("span", { cls: "pv-meta", text: String(row.detail || "").slice(0, 240) })
      ]));
    });
  }
  setText("op-doctor-detail", report ? String(report.boundary || "") : "");
}
function renderRAG() {
  var host = el("op-rag"), badge = el("op-rag-tag");
  if (!host) { return; }
  var card = asSnap().rag || {};
  if (badge) {
    badge.textContent = card.healthy ? (String(card.entries || 0) + " · FTS5") : (card.failureReason ? t("opHistoryNoAnswer") : "—");
    badge.className = "tag" + (card.healthy ? " tag--ok" : " tag--off");
  }
  clear(host);
  host.appendChild(h("div", { cls: "list__row" }, [
    h("span", { cls: "pv-line", text: String(card.entries || 0) + " 条 / entries" }),
    pvTag("docs " + String(card.documents || 0), "accent"),
    pvTag("brief " + String(card.briefings || 0), "accent"),
    pvTag("bills " + String(card.bills || 0), "accent"),
    pvTag("alerts " + String(card.alerts || 0), "accent"),
    pvTag("voice " + String(card.voices || 0), "accent"),
    pvTag(card.encrypted ? "AES-GCM" : "plain", card.encrypted ? "ok" : "bad"),
    pvTag(card.fts5 ? "FTS5" : "no fts5", card.fts5 ? "ok" : "bad"),
    h("span", { cls: "pv-meta", text: card.lastIndexedAt ? pvWhen(card.lastIndexedAt) : "" })
  ]));
  if (card.failureReason) { host.appendChild(h("div", { cls: "pv-meta", text: String(card.failureReason) })); }
}
function renderHistoryAnswer() {
  var host = el("op-history"), answer = S.historyAnswer;
  if (!host) { return; }
  clear(host);
  if (!answer) { host.appendChild(h("div", { cls: "empty", text: t("opHistoryEmpty") })); return; }
  host.appendChild(h("div", { cls: "list__row" }, [
    h("span", { cls: "dot dot--" + (answer.ok ? "ok" : "warn") }),
    h("span", { cls: "pv-line", text: String(answer.question || "") }),
    h("span", { cls: "pv-meta", text: String(answer.answer || t("opHistoryNoAnswer")).slice(0, 480) })
  ]));
  (answer.citations || []).forEach(function (row) {
    host.appendChild(h("div", { cls: "list__row" }, [
      pvTag(String(row.kind || ""), "accent"),
      h("span", { cls: "pv-line", text: String(row.title || "") }),
      h("span", { cls: "pv-meta", text: String(row.snippet || "").slice(0, 220) }),
      h("span", { cls: "pv-meta mono", text: Number(row.score || 0).toFixed(3) }),
      h("span", { cls: "pv-meta", text: pvWhen(row.occurredAt) })
    ]));
  });
  setText("op-history-note", String(answer.boundary || ""));
}
function renderVoice() {
  var host = el("op-voice"), badge = el("op-voice-tag");
  if (!host) { return; }
  var card = asSnap().voice || {};
  if (badge) {
    badge.textContent = card.enabled ? String(card.engine || "on-device") : "off";
    badge.className = "tag" + (card.enabled ? " tag--ok" : " tag--off");
  }
  clear(host);
  if (!card.ingested) {
    host.appendChild(h("div", { cls: "empty", text: t("opVoiceIdle") }));
  }
  host.appendChild(h("div", { cls: "list__row" }, [
    h("span", { cls: "pv-line", text: String(card.engine || "—") }),
    pvTag(card.onDevice ? "on-device" : "loopback", card.onDevice ? "ok" : "accent"),
    pvTag(t("asStatPending") + " " + String(card.pendingActions || 0), card.pendingActions ? "warn" : "off"),
    h("span", { cls: "pv-meta", text: String(card.ingested || 0) + " ingested" }),
    h("span", { cls: "pv-meta", text: card.lastIngestedAt ? pvWhen(card.lastIngestedAt) : "" }),
    h("span", { cls: "pv-meta", text: String(card.lastDetail || "").slice(0, 200) })
  ]));
}
function renderWatchdog() {
  var host = el("op-watch"), badge = el("op-watch-tag"), slot = el("op-watch-switch");
  if (!host) { return; }
  var card = (S.snap && S.snap.watchdog) || {};
  if (badge) {
    badge.textContent = card.installed ? t("opWatchInstalled") : t("opWatchAbsent");
    badge.className = "tag" + (card.installed ? " tag--ok" : " tag--off");
  }
  if (slot) {
    clear(slot);
    var input = h("input", { type: "checkbox" });
    input.checked = Boolean(card.installed);
    input.addEventListener("change", function () { opWatch(input.checked ? "install" : "uninstall"); });
    slot.appendChild(h("label", { cls: "check" }, [input, h("span", { text: t("opWatchInstall") })]));
  }
  clear(host);
  var rows = card.checks || [];
  if (!rows.length) { host.appendChild(h("div", { cls: "empty", text: t("opWatchIdle") })); }
  rows.forEach(function (row) {
    var state = String(row.state || "skipped");
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "dot dot--" + opDoctorStateKind(state) }),
      h("span", { cls: "pv-line", text: String(row.title || row.id || "") }),
      pvTag(opDoctorStateLabel(state), opDoctorStateKind(state)),
      h("span", { cls: "pv-meta", text: String(row.detail || "").slice(0, 200) })
    ]));
  });
  var detail = String(card.lastDetail || "");
  if (card.lastCheckAt) { detail += " · " + pvWhen(card.lastCheckAt); }
  if (card.restartCount) { detail += " · restarts " + String(card.restartCount); }
  if (card.pendingRestartAt) { detail += " · next " + pvWhen(card.pendingRestartAt); }
  setText("op-watch-detail", detail);
}
function renderOperations() {
  renderDoctor();
  renderRAG();
  renderHistoryAnswer();
  renderVoice();
  renderWatchdog();
}
function opDoctor() {
  api(ROUTE.assistantDoctor, { method: "POST" }).then(function (report) {
    S.doctor = report || null;
    renderDoctor();
    var ok = Boolean(report && report.ok);
    toast(ok ? "ok" : "warn", String((report && report.headline) || t(ok ? "opDoctorOk" : "opDoctorFailed")));
  }).catch(function (error) { fail("opDoctorFailed", error); });
}
function opHistory() {
  var input = el("op-history-query");
  var query = String((input && input.value) || "").trim();
  if (!query) { toast("warn", t("opQueryEmpty")); return; }
  api(ROUTE.assistantHistory, { method: "POST", json: { query: query } }).then(function (answer) {
    S.historyAnswer = answer || null;
    renderHistoryAnswer();
    toast(answer && answer.ok ? "ok" : "warn", String((answer && answer.answer) || t("opHistoryNoAnswer")).slice(0, 120));
  }).catch(function (error) { fail("opHistoryNoAnswer", error); });
}
function opIndex() {
  if (S.dirty) { toast("warn", t("asSaveFirst")); return; }
  api(ROUTE.assistantControl, { method: "POST", json: { verb: "indexHistory" } }).then(function (report) {
    if (report && report.assistant) { S.snap.assistant = report.assistant; }
    renderAssistant();
    renderRAG();
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || t("opIndexDone")));
    return refreshSnapshot(true);
  }).catch(function (error) { fail("opIndexDone", error); });
}
function opWatch(verb) {
  api(ROUTE.watchdogControl, { method: "POST", json: { verb: verb } }).then(function (report) {
    if (report && report.watchdog && S.snap) { S.snap.watchdog = report.watchdog; }
    renderWatchdog();
    toast(report && report.ok ? "ok" : "warn", String((report && report.detail) || verb));
    return refreshSnapshot(true);
  }).catch(function (error) { fail("opWatchTitle", error); });
}

/* -------------------------------------------- unified execution runtime (P0) */
/* The card renders the runtime's own answer from `/api/runtime/status` and
   nothing it did not send. Approvals are granted on the phone; per-task CPU
   and memory are not sampled anywhere in this node, and the note under the
   list says so instead of painting an estimate. The poll runs only while
   this step is on screen. */
function rtStateLabel(state) {
  if (state === "created") { return t("rtStateCreated"); }
  if (state === "queued") { return t("rtStateQueued"); }
  if (state === "awaitingIdentity") { return t("rtStateAwaitingIdentity"); }
  if (state === "awaitingAuthorization") { return t("rtStateAwaitingAuthorization"); }
  if (state === "awaitingApproval") { return t("rtStateAwaitingApproval"); }
  if (state === "ready") { return t("rtStateReady"); }
  if (state === "running") { return t("rtStateRunning"); }
  if (state === "completed") { return t("rtStateCompleted"); }
  if (state === "failed") { return t("rtStateFailed"); }
  if (state === "cancelling") { return t("rtStateCancelling"); }
  if (state === "cancelled") { return t("rtStateCancelled"); }
  if (state === "expired") { return t("rtStateExpired"); }
  return String(state || "—");
}
function rtStateKind(state) {
  if (state === "completed") { return "ok"; }
  if (state === "running") { return "accent"; }
  if (state === "failed" || state === "expired") { return "bad"; }
  if (state === "awaitingApproval" || state === "awaitingIdentity" || state === "awaitingAuthorization") { return "warn"; }
  return "off";
}
function rtStateDot(state) {
  if (state === "completed" || state === "running") { return "ok"; }
  if (state === "failed" || state === "expired") { return "bad"; }
  return "off";
}
function rtOriginLabel(origin) {
  if (origin === "phone_command") { return t("rtOriginPhone"); }
  if (origin === "local_console") { return t("rtOriginConsole"); }
  if (origin === "solo_pipeline") { return t("rtOriginSolo"); }
  if (origin === "pap_task") { return t("rtOriginPap"); }
  if (origin === "agent_pipeline") { return t("rtOriginAgent"); }
  return String(origin || "—");
}
function rtPhaseLabel(phase) {
  if (phase === "cancellation_requested") { return t("rtPhaseRequested"); }
  if (phase === "execution_stopping") { return t("rtPhaseStopping"); }
  if (phase === "execution_terminated") { return t("rtPhaseTerminated"); }
  if (phase === "cancellation_failed") { return t("rtPhaseFailed"); }
  return String(phase || "—");
}
function rtRow(row, withCancel) {
  var state = String(row.state || ""), taskID = String(row.taskID || "");
  var cells = [
    h("span", { cls: "dot dot--" + rtStateDot(state) }),
    h("span", { cls: "pv-line mono", text: taskID }),
    h("span", { cls: "pv-line mono", text: String(row.engine || "—") + "." + String(row.action || "—") }),
    pvTag(rtOriginLabel(String(row.origin || "")), "accent"),
    pvTag(rtStateLabel(state), rtStateKind(state)),
    h("span", { cls: "pv-meta mono", text: String(row.deviceID || "—") }),
    h("span", { cls: "pv-meta", text: withCancel ? (row.startedAt ? pvWhen(row.startedAt) : "") : (row.finishedAt || row.startedAt ? pvWhen(row.finishedAt || row.startedAt) : "") }),
    h("span", { cls: "pv-meta", text: String(row.detail || "").slice(0, 160) })
  ];
  var answered = S.rtCancelPhase[taskID];
  if (answered) {
    cells.push(pvTag(rtPhaseLabel(String(answered.phase || "")), answered.engineMayKeepRunning ? "warn" : "off"));
    if (answered.engineMayKeepRunning) { cells.push(h("span", { cls: "pv-meta", text: t("rtMayKeepRunning") })); }
  }
  if (withCancel) {
    var cancel = h("button", { cls: "btn btn--tiny", type: "button", text: t("rtCancel"), onclick: "PPX.rtCancel(this)" });
    cancel.setAttribute("data-task", taskID);
    if (!taskID || state === "cancelling") { cancel.classList.add("is-disabled"); }
    cells.push(cancel);
  }
  return h("div", { cls: "list__row" }, cells);
}
function renderRuntime() {
  var stats = el("rt-stats"), tasksSlot = el("rt-tasks"), recentSlot = el("rt-recent");
  var badge = el("rt-badge"), warning = el("rt-warning");
  if (!stats || !tasksSlot || !recentSlot) { return; }
  if (warning) { clear(warning); warning.hidden = true; }
  if (S.rtLoading && !S.rtReport) {
    if (badge) { badge.textContent = t("loadingShort"); badge.className = "tag tag--off"; }
    return;
  }
  clear(stats);
  clear(tasksSlot);
  clear(recentSlot);
  if (S.rtError) {
    if (badge) { badge.textContent = "—"; badge.className = "tag tag--bad"; }
    tasksSlot.appendChild(h("div", { cls: "empty" }, h("span", { text: String(S.rtError) })));
    setText("rt-active-count", "—");
    setText("rt-recent-count", "—");
    return;
  }
  var report = S.rtReport;
  if (!report) { return; }
  var active = report.activeTasks || [], recent = report.recentTerminal || [];
  var counts = report.stateCounts || {};
  var decisions = report.decisionCounters || {};
  var principals = report.principalCounters || {};
  if (badge) {
    if (!report.assembled) { badge.textContent = t("rtBadgeOff"); badge.className = "tag tag--bad"; }
    else if (active.length) { badge.textContent = t("rtBadgeBusy") + " " + String(active.length); badge.className = "tag tag--ok"; }
    else { badge.textContent = t("rtBadgeIdle"); badge.className = "tag tag--off"; }
  }
  if (warning) {
    if (!report.assembled) {
      warning.hidden = false;
      warning.textContent = String(report.note || t("rtBadgeOff"));
    } else if (report.runtimeWarning) {
      warning.hidden = false;
      warning.textContent = String(report.runtimeWarning);
    }
  }
  stats.appendChild(statCard("rtStatActive", String(active.length), t("rtStatActiveNote"), false, true));
  stats.appendChild(statCard("rtStatRunning", String(Number(counts.running || 0)), t("rtStatRunningNote"), false, true));
  stats.appendChild(statCard("rtStatApproval", String(Number(counts.awaitingApproval || 0)), t("rtStatApprovalNote"), false, true));
  stats.appendChild(statCard("rtStatDenied", String(Number(decisions.refused || 0)), t("rtStatDeniedNote"), false, true));
  stats.appendChild(statCard("rtStatSessions", String(Number(principals.sessions || 0)), t("rtStatSessionsNote"), false, true));
  stats.appendChild(statCard("rtStatAudit", String(Number(report.sentinelEventCount || 0)), t("rtStatAuditNote"), false, true));
  setText("rt-active-count", String(active.length));
  setText("rt-recent-count", String(recent.length));
  if (!active.length) { tasksSlot.appendChild(emptyState("rtTasksEmpty")); }
  active.forEach(function (row) { tasksSlot.appendChild(rtRow(row, true)); });
  if (!recent.length) { recentSlot.appendChild(emptyState("rtRecentEmpty")); }
  recent.slice(0, 8).forEach(function (row) { recentSlot.appendChild(rtRow(row, false)); });
}
function rtLoad(force) {
  if (S.rtLoading) { return; }
  if (!force && S.rtReport) { renderRuntime(); return; }
  S.rtLoading = true;
  renderRuntime();
  api(ROUTE.runtimeStatus).then(function (report) {
    S.rtLoading = false;
    S.rtReport = report || null;
    S.rtError = null;
    renderRuntime();
  }).catch(function (error) {
    S.rtLoading = false;
    S.rtError = error && error.message ? String(error.message) : String(error);
    renderRuntime();
  });
}
function rtStartPoll() {
  rtLoad(true);
  if (!S.rtPollTimer) {
    S.rtPollTimer = window.setInterval(function () { rtLoad(true); }, 5000);
  }
}
function rtStopPoll() {
  if (S.rtPollTimer) { window.clearInterval(S.rtPollTimer); S.rtPollTimer = null; }
}
function rtRefresh() { rtLoad(true); }
function rtCancel(button) {
  var taskID = String((button && button.getAttribute("data-task")) || "");
  if (!taskID || (button && button.classList.contains("is-disabled"))) { return; }
  if (button) { button.classList.add("is-disabled"); }
  api(ROUTE.runtimeCancel, { method: "POST", json: { taskID: taskID } }).then(function (report) {
    S.rtCancelPhase[taskID] = report || null;
    var phase = String((report && report.phase) || "");
    var detail = String((report && report.detail) || "").slice(0, 140);
    var suffix = report && report.engineMayKeepRunning ? " · " + t("rtMayKeepRunning") : "";
    toast(phase === "cancellation_failed" ? "err" : "warn", rtPhaseLabel(phase) + (detail ? " · " + detail : "") + suffix);
    return rtLoad(true);
  }).catch(function (error) {
    if (button) { button.classList.remove("is-disabled"); }
    fail("rtUnavailable", error);
  });
}

function renderStep5() {
  ensureForm(S.snap);
  renderHubStats();
  renderDiscovery();
  buildHubControls();
  renderHubEntityRows();
  renderHubTargetRows();
  renderHubStatus();
  renderHubProposals();
  renderUpdatePanel();
  buildUpdateControls();
  renderSparklePanel();
  renderDiscoverPanel();
  buildDiscoverControls();
  renderDiscoverSources();
  renderGodsEye();
  buildGodsEyeControls();
  renderGodsEyeCredentials();
  renderAssistant();
  renderAssistantInkling();
  buildAssistantControls();
  renderAssistantConnectors();
  renderAssistantRepairs();
  renderAssistantCredentials();
  renderAssistantPending();
  renderAssistantAudit();
  renderCompute();
  buildComputeControls();
  renderAgentLeases();
  buildLeaseControls();
  renderWorkspace();
  buildWorkspaceControls();
  renderHardwareBench();
  renderDelistd();
  buildDelistdControls();
  renderCctvQL();
  buildCctvQLControls();
  renderExternalIM();
  buildExternalIMControls();
  renderGovernance();
  buildGovernanceControls();
  renderOperations();
  renderTippingPanel();
  renderRuntime();
  renderSaveBar();
}
function renderHubStats() {
  var disc = S.discovery || {}, slot = el("hv-stats");
  if (!slot) { return; }
  clear(slot);
  var caps = disc.capabilities || [];
  slot.appendChild(statCard("hvStatCaps", String(caps.length), "", false));
  var refused = caps.filter(function (row) { return row.state === "refused"; }).length;
  slot.appendChild(statCard("hvStatRefused", String(refused), t("hvStatRefusedNote"), false));
  var hub = S.hub || {};
  var mcp = (hub.mcp && hub.mcp.data) || {};
  slot.appendChild(statCard("hvStatServers", String(mcp.serverCount || 0) + " · " + String(mcp.connectedCount || 0),
    t("hvStatServersNote"), false));
  var home = ((hub.home && hub.home.data) || {});
  slot.appendChild(statCard("hvStatEntities", String(home.entityCount || 0),
    t("hvStatEntitiesNote"), false));
  var badge = el("hv-badge");
  if (badge) {
    var pending = hvPendingCards().length;
    badge.textContent = pending ? t("hvBadgePending") + " " + String(pending)
      : hvAnyOn() ? t("hvBadgeOn") : t("hvBadgeOff");
    badge.className = "tag" + (pending ? " tag--warn" : hvAnyOn() ? " tag--ok" : " tag--off");
  }
  var tag = el("hv-prop-tag");
  if (tag) {
    var count = hvPendingCards().length;
    tag.textContent = String(count);
    tag.className = "tag" + (count ? " tag--warn" : "");
  }
}
function renderDiscovery() {
  var host = el("hv-caps"), tag = el("hv-disc-tag"), bound = el("hv-bound");
  var disc = S.discovery || {}, caps = disc.capabilities || [];
  if (tag) {
    tag.textContent = disc.scanning ? t("hvScanning") : caps.length ? String(caps.length) : t("hvDiscIdle");
    tag.className = "tag" + (disc.scanning ? " tag--warn" : "");
  }
  if (bound) {
    bound.textContent = String(disc.boundary || t("hvBoundary"))
      + (disc.scannedAt ? " · " + pvWhen(disc.scannedAt) : "");
  }
  if (!host) { return; }
  clear(host);
  if (!caps.length) { host.appendChild(h("div", { cls: "empty", text: t("hvDiscIdle") })); return; }
  caps.forEach(function (row) {
    var box = h("div", { cls: "list__row" }, [
      h("span", { cls: "dot dot--" + hvStateKind(row.state) }),
      h("span", { cls: "pv-line", text: String(row.label || "") }),
      pvTag(hvKindLabel(row.kind)),
      pvTag(hvStateLabel(row.state), hvStateKind(row.state))
    ]);
    host.appendChild(box);
    if (row.detail) { host.appendChild(h("div", { cls: "pv-meta", text: String(row.detail).slice(0, 240) })); }
    if (row.origin) { host.appendChild(h("div", { cls: "pv-meta mono", text: String(row.origin) })); }
  });
}
function buildHubControls() {
  var host = el("hv-switches"), fields = el("hv-fields"), cfg = hvConfig();
  if (!cfg) { return; }
  if (host) {
    clear(host);
    var box = h("div", { cls: "list" });
    box.appendChild(checkField("hvMcpSwitch", function () { return cfg.allowMcpBridge; },
      function (value) { cfg.allowMcpBridge = value; }));
    box.appendChild(checkField("hvHomeSwitch", function () { return cfg.allowSmartHomeBridge; },
      function (value) { cfg.allowSmartHomeBridge = value; }));
    box.appendChild(checkField("hvCalDavSwitch", function () { return cfg.allowCalDavBridge; },
      function (value) { cfg.allowCalDavBridge = value; }));
    box.appendChild(checkField("hvAutoScan", function () { return cfg.discovery.autoScanOnLaunch; },
      function (value) { cfg.discovery.autoScanOnLaunch = value; }));
    box.appendChild(checkField("hvReadonly", function () { return cfg.smartHome.readOnlyMode; },
      function (value) { cfg.smartHome.readOnlyMode = value; }));
    box.appendChild(checkField("hvTelemetry", function () { return cfg.smartHome.allowMqttTelemetry; },
      function (value) { cfg.smartHome.allowMqttTelemetry = value; }));
    host.appendChild(box);
  }
  if (fields) {
    clear(fields);
    fields.appendChild(urlField("hvHaUrl", function () { return cfg.smartHome.homeAssistantUrl; },
      function (value) { cfg.smartHome.homeAssistantUrl = value; }, "http://homeassistant.local:8123", "hvHaNote"));
    fields.appendChild(secretField("hvHaToken", function () { return ""; }, function (value) {
      hvDraftToken("homeToken", value);
    }));
    fields.appendChild(textField("hvMqttHost", function () { return cfg.smartHome.mqttHost; },
      function (value) { cfg.smartHome.mqttHost = value; }, "hvMqttHostPlaceholder", "hvMqttNote"));
    fields.appendChild(numField("hvMqttPort", function () { return Number(cfg.smartHome.mqttPort) || 1883; },
      function (value) { cfg.smartHome.mqttPort = value; }, 1, 65535, null));
    fields.appendChild(secretField("hvMqttPassword", function () { return ""; }, function (value) {
      hvDraftToken("mqttPassword", value);
    }));
    var store = h("div", { cls: "btn-row" }, [
      h("button", { cls: "btn btn--mini", type: "button", text: t("hvSecretSave"), onclick: "PPX.hvStoreHome()" })
    ]);
    fields.appendChild(store);
    fields.appendChild(h("hr", { cls: "hair" }));
    var calId = h("input", { type: "text", spellcheck: "false", id: "hv-caldav-id", placeholder: "icloud" });
    calId.addEventListener("input", function () { hvDraftCalDavId(calId.value); });
    fields.appendChild(fieldWrap("hvCalDavId", calId, note(t("hvCalDavIdNote"))));
    var calSecret = h("input", { type: "password", spellcheck: "false", id: "hv-caldav-secret", autocomplete: "off" });
    fields.appendChild(fieldWrap("hvCalDavPassword", calSecret, note(t("hvCalDavPasswordNote"))));
    fields.appendChild(h("div", { cls: "btn-row" }, [
      h("button", { cls: "btn btn--mini", type: "button", text: t("hvSecretSave"), onclick: "PPX.hvStoreCalDav()" })
    ]));
  }
}
/* A typed credential is held only in this closure until the 「存入钥匙串」 click posts it. It is
   deliberately not copied into `S.form`, so a 「保存」 of the settings document cannot put it in a
   file, and a page reload drops it. */
var HV_DRAFT = { homeToken: "", mqttPassword: "", calDavId: "" };
function hvDraftToken(kind, value) { HV_DRAFT[kind] = value; }
function hvDraftCalDavId(value) { HV_DRAFT.calDavId = value; }
function renderHubEntityRows() {
  var host = el("hv-entities"), cfg = hvConfig();
  if (!host || !cfg) { return; }
  clear(host);
  var list = cfg.smartHome.exposedEntities;
  list.forEach(function (item, index) {
    var input = h("input", { type: "text", spellcheck: "false", value: String(item), placeholder: "light.study_desk" });
    input.addEventListener("input", function () { list[index] = input.value; markDirty(); });
    host.appendChild(h("div", { cls: "list__row" }, [
      input,
      h("button", { cls: "btn btn--tiny", text: t("hvRemove"), type: "button", onclick: "PPX.hvRemoveEntity(" + index + ")" })
    ]));
  });
  if (!list.length) { host.appendChild(note(t("hvEntityEmpty"))); }
  var add = el("hv-addentity");
  if (add) { add.classList.toggle("is-disabled", list.length >= HV_ENTITY_LIMIT); }
}
function renderHubTargetRows() {
  var host = el("hv-targets"), cfg = hvConfig();
  if (!host || !cfg) { return; }
  clear(host);
  var list = cfg.discovery.lanTargets;
  list.forEach(function (item, index) {
    var input = h("input", { type: "text", spellcheck: "false", value: String(item), placeholder: "homeassistant.local:8123" });
    input.addEventListener("input", function () { list[index] = input.value; markDirty(); });
    host.appendChild(h("div", { cls: "list__row" }, [
      input,
      h("button", { cls: "btn btn--tiny", text: t("hvRemove"), type: "button", onclick: "PPX.hvRemoveTarget(" + index + ")" })
    ]));
  });
  if (!list.length) { host.appendChild(note(t("hvTargetEmpty"))); }
  var add = el("hv-addtarget");
  if (add) { add.classList.toggle("is-disabled", list.length >= HV_TARGET_LIMIT); }
}
function renderHubStatus() {
  var host = el("hv-status");
  if (!host) { return; }
  clear(host);
  var rows = [
    ["mcp", t("hvBridgeMCP")],
    ["home", t("hvBridgeHome")],
    ["calDav", t("hvBridgeCalDav")]
  ];
  rows.forEach(function (row) {
    var entry = (S.hub || {})[row[0]];
    if (!entry) {
      host.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot" }),
        h("span", { cls: "pv-line", text: row[1] }),
        pvTag(S.hubPending ? t("hvChecking") : t("hvStatusIdle"), "off")
      ]));
      return;
    }
    if (!entry.ok) {
      host.appendChild(h("div", { cls: "list__row" }, [
        h("span", { cls: "dot dot--bad" }),
        h("span", { cls: "pv-line", text: row[1] }),
        pvTag(t("hvStateOff"), "off")
      ]));
      host.appendChild(h("div", { cls: "pv-meta", text: String(entry.message || "").slice(0, 240) }));
      return;
    }
    var data = entry.data || {};
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "dot dot--ok" }),
      h("span", { cls: "pv-line", text: row[1] }),
      pvTag(hvBridgeSummary(row[0], data), "ok")
    ]));
    (data.servers || data.entities || []).slice(0, 6).forEach(function (card) {
      host.appendChild(h("div", { cls: "pv-meta", text: hvCardLine(row[0], card) }));
    });
    if (data.gate) { host.appendChild(h("div", { cls: "pv-meta", text: String(data.gate) })); }
    if (data.redaction) { host.appendChild(h("div", { cls: "pv-meta", text: String(data.redaction) })); }
    if (row[0] === "mcp" && (data.entryRejections || []).length) {
      host.appendChild(h("div", { cls: "pv-meta", text: t("hvRejectedEntries") + " " + String(data.entryRejections.length) }));
    }
  });
}
/* One `t()` per bridge rather than a table, so a missing label is a visible empty string the
   catalog gate can catch instead of a row that silently renders English. */
function hvBridgeSummary(kind, data) {
  if (kind === "mcp") {
    return String(data.serverCount || 0) + " · " + String(data.connectedCount || 0) + " · " + String(data.toolCount || 0);
  }
  if (kind === "home") {
    var status = data.status || {};
    return String(status.homeAssistantConfigured ? t("hvHaOk") : t("hvHaAbsent")) + " · "
      + String(status.mqttConnected ? t("hvMqttOk") : t("hvMqttAbsent"));
  }
  return String(data.busyCount || 0) + " · " + String(data.busyMinutes || 0) + " · " + String(data.serverCount || 0);
}
function hvCardLine(kind, card) {
  if (kind === "home") { return String(card.entityID || "") + " · " + String(card.state || ""); }
  return String(card.id || card.label || "") + " · "
    + (card.connected === undefined ? "" : String(card.connected)) + " · "
    + String(card.reason || card.detail || "");
}
function renderHubProposals() {
  var host = el("hv-proposals");
  if (!host) { return; }
  clear(host);
  var cards = hvPendingCards();
  if (!cards.length) { host.appendChild(h("div", { cls: "empty", text: t("hvPropNone") })); return; }
  cards.forEach(function (card) { host.appendChild(pvProposalCard(card)); });
}

function hvStore(kind, field) {
  var input = el(field);
  if (!input) { return; }
  var secret = String(input.value || "");
  HV_DRAFT[kind] = "";
  if (!secret) { toast("warn", t("hvSecretEmpty")); return; }
  var server = kind === "calDav" ? String(HV_DRAFT.calDavId || "") : "";
  if (kind === "calDav" && !server) { toast("warn", t("hvServerRequired")); return; }
  api(ROUTE.hubCredential, { method: "POST", json: { bridge: kind, serverId: server, secret: secret } })
    .then(function (reply) {
      input.value = "";
      toast("ok", t("hvSecretStored") + " · " + String((reply && reply.reference) || ""));
      // The node wrote the reference into the settings document, so the page adopts what
      // it says rather than guessing where the reference belongs.
      refreshSnapshot(true);
      hvStatus();
    })
    .catch(function (error) { input.value = ""; fail("hvSecretFailed", error); });
}
function hvStoreHome() {
  var wrote = false;
  if (HV_DRAFT.homeToken) { hvStore("homeToken", "hvHaToken"); wrote = true; }
  if (HV_DRAFT.mqttPassword) { hvStore("mqttPassword", "hvMqttPassword"); wrote = true; }
  if (!wrote) { toast("warn", t("hvSecretEmpty")); }
}
function hvStoreCalDav() {
  hvStore("calDav", "hv-caldav-secret");
}
function hvAddEntity() {
  var cfg = hvConfig();
  if (!cfg) { return; }
  if (cfg.smartHome.exposedEntities.length >= HV_ENTITY_LIMIT) { toast("warn", t("hvEntityLimit")); return; }
  cfg.smartHome.exposedEntities.push("");
  markDirty();
  renderHubEntityRows();
}
function hvRemoveEntity(index) {
  var cfg = hvConfig();
  if (!cfg) { return; }
  cfg.smartHome.exposedEntities.splice(index, 1);
  markDirty();
  renderHubEntityRows();
}
function hvAddTarget() {
  var cfg = hvConfig();
  if (!cfg) { return; }
  if (cfg.discovery.lanTargets.length >= HV_TARGET_LIMIT) { toast("warn", t("hvTargetLimit")); return; }
  cfg.discovery.lanTargets.push("");
  markDirty();
  renderHubTargetRows();
}
function hvRemoveTarget(index) {
  var cfg = hvConfig();
  if (!cfg) { return; }
  cfg.discovery.lanTargets.splice(index, 1);
  markDirty();
  renderHubTargetRows();
}

/* ------------------------------------------ signed updates & discover feed */
/* The update feed is the node's, not the page's. The manifest URL and public key are
   typed here and stored in the settings document; the console never receives a receipt,
   because the route mints it inside the node from the click itself. The four ceilings
   are the node's numbers (`DiscoverConfig`), copied here so the page refuses to add a
   row the node would silently drop. */
var DC_FOLDER_LIMIT = 4;
var DC_FEED_LIMIT = 8;
var DC_MCP_LIMIT = 4;
function upSaved() { return (S.snap && S.snap.settings && S.snap.settings.updates) || {}; }
function upConfig() {
  if (!S.form) { return null; }
  if (!S.form.updates) { S.form.updates = clone(upSaved()); }
  var cfg = S.form.updates;
  cfg.packageHosts = cfg.packageHosts || [];
  if (cfg.intervalMinutes === undefined) { cfg.intervalMinutes = 360; }
  if (cfg.snoozeHours === undefined) { cfg.snoozeHours = 24; }
  return cfg;
}
function upSnap() { return (S.snap && S.snap.update) || {}; }
function dcSaved() { return (S.snap && S.snap.settings && S.snap.settings.discover) || {}; }
function dcConfig() {
  if (!S.form) { return null; }
  if (!S.form.discover) { S.form.discover = clone(dcSaved()); }
  var cfg = S.form.discover;
  cfg.folders = cfg.folders || [];
  cfg.feeds = cfg.feeds || [];
  cfg.mcpSources = cfg.mcpSources || [];
  if (cfg.intervalMinutes === undefined) { cfg.intervalMinutes = 60; }
  if (cfg.maxItems === undefined) { cfg.maxItems = 20; }
  return cfg;
}
function dcSnap() { return (S.snap && S.snap.discover) || {}; }

function renderUpdatePanel() {
  var upd = upSnap(), release = upd.available;
  var badge = el("up-badge");
  if (badge) {
    badge.textContent = release ? t("upBadgeReady") + " " + String(release.version || "")
      : upd.enabled ? (upd.usable ? t("upBadgeOn") : t("upBadgeIncomplete")) : t("upBadgeOff");
    badge.className = "tag" + (release ? " tag--warn" : upd.enabled && upd.usable ? " tag--ok" : " tag--off");
  }
  var stats = el("up-stats");
  if (stats) {
    clear(stats);
    stats.appendChild(statCard("upCurrent", String(upd.currentVersion || "—"),
      upd.installedVersion ? t("upInstalled") + " " + String(upd.installedVersion) : "", true));
    stats.appendChild(statCard("upKey", String(upd.keyFingerprint || "—"), String(upd.manifestHost || ""), true));
    stats.appendChild(statCard("upLastCheck", upd.lastCheckAt ? pvWhen(upd.lastCheckAt) : t("never"), "", true));
  }
  var bound = el("up-bound");
  if (bound) {
    var lines = [String(upd.boundary || "")];
    if (upd.lastIgnored) { lines.push(t("upIgnored") + " · " + String(upd.lastIgnored)); }
    if (upd.lastError) { lines.push(String(upd.lastError)); }
    bound.textContent = lines.filter(function (line) { return line.length; }).join(" · ");
  }
  var host = el("up-pending");
  if (host) {
    clear(host);
    if (!release) { host.appendChild(h("div", { cls: "empty", text: t("upNoPending") })); }
    else { host.appendChild(upPendingCard(upd, release)); }
  }
  var check = el("up-check");
  if (check && !check.dataset.busy) { check.textContent = t("upCheck"); }
}
function upPendingCard(upd, release) {
  var pkg = release.package || {};
  var box = h("div", { cls: "pv-card is-live" });
  box.appendChild(h("div", { cls: "pv-top" }, [
    h("span", { cls: "pv-title", text: String(release.version || "") }),
    pvTag(t("upPendingTitle"), "warn"),
    upd.snoozedUntil ? pvTag(t("upSnooze") + " · " + pvWhen(upd.snoozedUntil), "off") : null
  ]));
  var meta = [];
  if (release.build) { meta.push(t("upBuild") + " " + String(release.build)); }
  if (release.releasedAt) { meta.push(t("upReleased") + " " + String(release.releasedAt)); }
  if (pkg.sha256) { meta.push(t("upPackage") + " " + String(pkg.sha256).slice(0, 12) + " · " + bytes(pkg.size)); }
  if (meta.length) { box.appendChild(h("div", { cls: "pv-meta", text: meta.join("  ·  ") })); }
  var summary = release.summary || [];
  if (summary.length) {
    box.appendChild(h("div", { cls: "pv-meta", text: t("upSummary") }));
    summary.slice(0, 8).forEach(function (line) {
      box.appendChild(h("div", { cls: "pv-line", text: String(line).slice(0, 200) }));
    });
  }
  var acts = h("div", { cls: "pv-acts" });
  ["approve", "snooze"].forEach(function (verb) {
    acts.appendChild(h("button", {
      cls: "btn btn--mini " + (verb === "approve" ? "btn--ok" : "btn--ghost"),
      text: verb === "approve" ? t("upApprove") : t("upSnooze"),
      type: "button",
      onclick: "PPX.upDecide(this, '" + verb + "')"
    }));
  });
  box.appendChild(acts);
  return box;
}
function buildUpdateControls() {
  var host = el("up-switch"), fields = el("up-fields"), cfg = upConfig();
  if (!cfg) { return; }
  if (host) {
    clear(host);
    host.appendChild(checkField("upEnabled", function () { return cfg.enabled; },
      function (value) { cfg.enabled = value; }));
  }
  if (!fields) { return; }
  clear(fields);
  fields.appendChild(urlField("upManifestURL", function () { return cfg.manifestURL; },
    function (value) { cfg.manifestURL = value; }, "https://downloads.popopx.chat/manifest.json", "upManifestNote"));
  fields.appendChild(textField("upPublicKey", function () { return cfg.publicKey; },
    function (value) { cfg.publicKey = value; }, null, "upKeyNote"));
  var hosts = h("input", {
    type: "text", spellcheck: "false",
    value: String((cfg.packageHosts || []).join(", ")), placeholder: "cdn.popopx.chat"
  });
  hosts.addEventListener("input", function () {
    cfg.packageHosts = hosts.value.split(",")
      .map(function (part) { return part.trim(); })
      .filter(function (part) { return part.length; });
    markDirty();
  });
  fields.appendChild(fieldWrap("upPackageHosts", hosts, note(t("upPackageNote"))));
  fields.appendChild(numField("upInterval", function () { return cfg.intervalMinutes || 360; },
    function (value) { cfg.intervalMinutes = value; }, 15, 10080, null));
  fields.appendChild(numField("upSnoozeHours", function () { return cfg.snoozeHours || 24; },
    function (value) { cfg.snoozeHours = value; }, 1, 168, null));
}

/* The Sparkle card. The node started the updater only after the feed URL and the
   Ed25519 public key passed validation; this panel never dials by itself — the
   status route is a cached read, and the check route starts one real cycle. The
   force button exists only while a drain deferral is pending: pressing it is the
   owner's explicit override of "wait until running tasks finish". */
function suSnap() { return S.suReport || null; }
function suPolicyLabel(policy) {
  if (policy === "auto") { return t("suPolicyAuto"); }
  if (policy === "security_only") { return t("suPolicySecurity"); }
  return t("suPolicyManual");
}
function renderSparklePanel() {
  var su = suSnap();
  var badge = el("su-badge");
  if (badge) {
    if (S.suError) { badge.textContent = t("suUnavailable"); badge.className = "tag tag--warn"; }
    else if (!su) { badge.textContent = t("loadingShort"); badge.className = "tag tag--off"; }
    else if (su.refusal) { badge.textContent = t("suRefused"); badge.className = "tag tag--warn"; }
    else if (su.configured) { badge.textContent = t("suBadgeOn"); badge.className = "tag tag--ok"; }
    else { badge.textContent = t("suBadgeOff"); badge.className = "tag tag--off"; }
  }
  var stats = el("su-stats");
  if (stats) {
    clear(stats);
    if (S.suError) {
      stats.appendChild(statCard("suVersion", "—", String(S.suError), true));
    } else if (su) {
      stats.appendChild(statCard("suVersion", String(su.currentVersion || "—"),
        t("suBuild") + " " + String(su.buildSHA || "—"), true));
      stats.appendChild(statCard("suPolicy", suPolicyLabel(String(su.policy || "manual")), "", true));
      stats.appendChild(statCard("suTasks", String(su.activeTasks || 0),
        t("suRunning") + " " + String(su.runningTasks || 0) + " · "
          + t("suAwaiting") + " " + String(su.awaitingApprovalTasks || 0), false));
      stats.appendChild(statCard("suLastCheck", su.lastCheckAt ? pvWhen(su.lastCheckAt) : t("never"),
        String(su.lastOutcome || ""), true));
    }
  }
  var host = el("su-status");
  if (host) {
    clear(host);
    if (S.suError) { host.appendChild(h("div", { cls: "empty", text: String(S.suError) })); }
    else if (!su) { host.appendChild(h("div", { cls: "empty", text: t("loading") })); }
    else {
      var lines = [];
      if (su.refusal) { lines.push(String(su.refusal)); }
      else {
        lines.push(t("suPolicy") + " · " + suPolicyLabel(String(su.policy || "manual")));
        lines.push(su.installDeferred
          ? t("suDeferred") + " · " + String(su.activeTasks || 0)
          : t("suIdle"));
      }
      if (su.pendingVersion) { lines.push(t("suPending") + " " + String(su.pendingVersion)); }
      if (su.lastError) { lines.push(String(su.lastError)); }
      if (su.feedHost) {
        lines.push(t("suFeed") + " " + String(su.feedHost)
          + (su.keyFingerprint ? " · " + String(su.keyFingerprint) : ""));
      }
      host.appendChild(h("div", { cls: "pv-line", text: lines.join("  ·  ") }));
    }
  }
  var check = el("su-check");
  if (check && !check.dataset.busy) {
    check.textContent = t("suCheck");
    check.disabled = !(su && su.configured);
  }
  var force = el("su-force");
  if (force) {
    force.textContent = t("suForce");
    force.disabled = !(su && su.configured && su.installDeferred);
  }
  ["manual", "security_only", "auto"].forEach(function (policy) {
    var button = el("su-policy-" + policy);
    if (button) { button.classList.toggle("is-on", Boolean(su && String(su.policy || "") === policy)); }
  });
  var audit = el("su-audit");
  if (audit) {
    clear(audit);
    var events = (su && su.auditEvents) || [];
    if (!events.length) { audit.appendChild(h("div", { cls: "empty", text: t("suAuditIdle") })); }
    else {
      events.slice(-8).reverse().forEach(function (event) {
        var severity = String(event.severity || "info");
        audit.appendChild(h("div", { cls: "pv-card" }, [
          h("div", { cls: "pv-top" }, [
            h("span", { cls: "pv-title mono", text: String(event.kind || "") }),
            pvTag(severity, severity === "critical" || severity === "warning" ? "warn" : "accent")
          ]),
          h("div", { cls: "pv-line", text: String(event.detail || "").slice(0, 220) }),
          h("div", { cls: "pv-meta mono", text: String(event.at || "") })
        ]));
      });
    }
  }
}
function suLoad(force) {
  if (S.suLoading) { return; }
  if (!force && S.suReport) { renderSparklePanel(); return; }
  S.suLoading = true;
  renderSparklePanel();
  api(ROUTE.sparkleStatus).then(function (report) {
    S.suLoading = false;
    S.suReport = report || null;
    S.suError = null;
    renderSparklePanel();
  }).catch(function (error) {
    S.suLoading = false;
    S.suError = error && error.message ? String(error.message) : String(error);
    renderSparklePanel();
  });
}
function suStartPoll() {
  suLoad(true);
  if (!S.suPollTimer) {
    S.suPollTimer = window.setInterval(function () { suLoad(true); }, 5000);
  }
}
function suStopPoll() {
  if (S.suPollTimer) { window.clearInterval(S.suPollTimer); S.suPollTimer = null; }
}
function suCheck() {
  var button = el("su-check");
  if (button) {
    button.dataset.busy = "1";
    button.disabled = true;
    button.textContent = t("suChecking");
  }
  function done() {
    if (!button) { return; }
    button.dataset.busy = "";
    button.disabled = false;
    button.textContent = t("suCheck");
  }
  api(ROUTE.sparkleCheck, { method: "POST", json: {} }).then(function (report) {
    done();
    S.suReport = report || S.suReport;
    renderSparklePanel();
    if (report && report.refusal) { toast("warn", String(report.refusal)); }
    else if (report && report.lastError) { toast("err", String(report.lastError)); }
    else { toast("ok", t("suCheckStarted")); }
  }).catch(function (error) { done(); fail("suCheckFailed", error); });
}
function suPolicy(policy) {
  api(ROUTE.sparklePolicy, { method: "POST", json: { policy: String(policy) } }).then(function (report) {
    S.suReport = report || S.suReport;
    renderSparklePanel();
    toast("ok", t("suPolicySaved") + " · " + suPolicyLabel(String(policy)));
  }).catch(function (error) { fail("suPolicyFailed", error); });
}
function suForce() {
  var button = el("su-force");
  if (button) { button.disabled = true; }
  api(ROUTE.sparkleForce, { method: "POST", json: {} }).then(function (report) {
    S.suReport = report || S.suReport;
    renderSparklePanel();
    toast("ok", t("suForceArmed"));
  }).catch(function (error) {
    if (button) { button.disabled = false; }
    fail("suForceFailed", error);
  });
}

/* The out-of-the-box card: the web half of the same payload the native
   first-run window renders. The URI is the strict popopx://node/<id>?fp=…
   form; the PNG route draws it without any credential in the link. */
function obSnap() { return S.obReport || null; }
function obZh() { return String(S.lang || "").toLowerCase().indexOf("zh") === 0; }
function obTier(report) {
  if (!report) { return "—"; }
  return (obZh() ? report.tierTitleZh : report.tierTitleEn) || String(report.tier || "—");
}
function obPills(host, items, tone) {
  clear(host);
  (items || []).forEach(function (item) {
    var label = (obZh() ? item.titleZh : item.titleEn) || String(item.id || "");
    var detail = (obZh() ? item.detailZh : item.detailEn) || "";
    var pill = h("span", { cls: "pill" + (tone ? " " + tone : ""), text: label });
    if (detail) { pill.title = detail; }
    host.appendChild(pill);
  });
  if (!host.childNodes.length) { host.appendChild(h("span", { cls: "mute", text: "—" })); }
}
function renderOnboardingPanel() {
  var report = obSnap();
  var badge = el("ob-badge");
  if (badge) {
    if (S.obError) { badge.textContent = t("obUnavailable"); badge.className = "tag tag--warn"; }
    else if (!report) { badge.textContent = t("loadingShort"); badge.className = "tag tag--off"; }
    else if (!report.available) { badge.textContent = t("obUnavailable"); badge.className = "tag tag--warn"; }
    else if (report.completed) { badge.textContent = t("obBadgeReady"); badge.className = "tag tag--ok"; }
    else { badge.textContent = t("obBadgeIncomplete"); badge.className = "tag tag--warn"; }
  }
  var tag = el("ob-id-tag");
  if (tag) { tag.textContent = report && report.nodeID ? String(report.nodeID) : "—"; }
  var stats = el("ob-stats");
  if (stats) {
    clear(stats);
    if (S.obError) {
      stats.appendChild(statCard("obTier", "—", String(S.obError), true));
    } else if (report) {
      stats.appendChild(statCard("obChip", String(report.chipName || "—"),
        report.isAppleSilicon ? "Apple Silicon" : String(report.cpuArchitecture || ""), true));
      stats.appendChild(statCard("obMemory", String(report.memoryGB || 0) + " GB", "", false));
      stats.appendChild(statCard("obDisk", String(report.freeDiskGB || 0) + " GB", "", false));
      stats.appendChild(statCard("obTier", obTier(report), String(report.tier || ""), true));
    }
  }
  var advice = el("ob-advice");
  if (advice && report) {
    advice.textContent = (obZh() ? report.recommendationZh : report.recommendationEn) || "";
  }
  obPills(el("ob-ready"), report ? report.readyCapabilities : [], "pill--ok");
  obPills(el("ob-optional"), report ? report.optionalPacks : [], null);
  var uri = el("ob-uri");
  if (uri) { uri.textContent = report && report.pairingURI ? String(report.pairingURI) : "—"; }
  var image = el("ob-qr");
  if (image && report && report.pairingURI) {
    if (image.getAttribute("data-uri") !== String(report.pairingURI)) {
      image.setAttribute("data-uri", String(report.pairingURI));
      image.setAttribute("alt", t("obPairing"));
      var params = new URLSearchParams();
      if (TOKEN) { params.set("t", TOKEN); }
      params.set("size", "384");
      params.set("v", String(report.nodeID || ""));
      image.src = ROUTE.onboardingQR + "?" + params.toString();
    }
  }
  var status = el("ob-status");
  if (status) {
    clear(status);
    if (S.obError) { status.appendChild(h("div", { cls: "empty", text: String(S.obError) })); }
    else if (!report) { status.appendChild(h("div", { cls: "empty", text: t("loading") })); }
    else {
      var lines = [];
      lines.push(t("obIdentitySource") + " · "
        + (report.identityInKeychain ? t("obIdentityKeychain") : t("obIdentityFile"))
        + " · " + String(report.identitySource || ""));
      lines.push(t("obPort") + " · " + String(report.consoleHost || "") + ":" + String(report.consolePort || 0));
      lines.push(t("obLocalOnly") + " · " + (report.localOnly ? "✓" : "—"));
      (report.warnings || []).forEach(function (warning) { lines.push(String(warning)); });
      status.appendChild(h("div", { cls: "pv-line", text: lines.join("  ·  ") }));
    }
  }
  var note = el("ob-note");
  if (note && report) {
    note.textContent = report.completed ? t("obNoteDone")
      : report.skipped ? t("obNoteSkipped") : t("obNotePending");
  }
}
function obLoad(force) {
  if (S.obLoading) { return; }
  if (!force && S.obReport) { renderOnboardingPanel(); return; }
  S.obLoading = true;
  renderOnboardingPanel();
  api(ROUTE.onboardingStatus).then(function (report) {
    S.obLoading = false;
    S.obReport = report || null;
    S.obError = null;
    renderOnboardingPanel();
  }).catch(function (error) {
    S.obLoading = false;
    S.obError = error && error.message ? String(error.message) : String(error);
    renderOnboardingPanel();
  });
}
function obStartPoll() {
  obLoad(true);
  if (!S.obPollTimer) {
    S.obPollTimer = window.setInterval(function () { obLoad(true); }, 10000);
  }
}
function obStopPoll() {
  if (S.obPollTimer) { window.clearInterval(S.obPollTimer); S.obPollTimer = null; }
}
function obRefresh(force) { obLoad(force !== false); }

function renderDiscoverPanel() {
  var disc = dcSnap();
  var tag = el("dc-feed-tag");
  if (tag) { tag.textContent = String(disc.itemCount || 0); }
  var badge = el("dc-badge");
  if (badge) {
    badge.textContent = disc.enabled ? t("dcBadgeOn") : t("dcBadgeOff");
    badge.className = "tag" + (disc.enabled ? " tag--ok" : " tag--off");
  }
  var stats = el("dc-stats");
  if (stats) {
    clear(stats);
    stats.appendChild(statCard("dcStatItems", String(disc.itemCount || 0), "", false));
    stats.appendChild(statCard("dcStatSources", String((disc.sources || []).length), "", true));
    stats.appendChild(statCard("dcStatLastRun", disc.lastRunAt ? pvWhen(disc.lastRunAt) : t("never"), "", true));
    stats.appendChild(statCard("dcStatDelivered", disc.lastDeliveredAt ? pvWhen(disc.lastDeliveredAt) : t("never"), "", true));
  }
  var host = el("dc-list");
  if (!host) { return; }
  clear(host);
  var items = disc.items || [];
  if (!items.length) {
    host.appendChild(h("div", { cls: "empty", text: disc.lastError ? String(disc.lastError) : t("dcEmpty") }));
    return;
  }
  items.forEach(function (item) {
    host.appendChild(h("div", { cls: "pv-card" }, [
      h("div", { cls: "pv-top" }, [
        h("span", { cls: "pv-title", text: String(item.title || "—").slice(0, 160) }),
        pvTag(String(item.sourceLabel || ""), "accent")
      ]),
      item.summary ? h("div", { cls: "pv-line", text: String(item.summary).slice(0, 240) }) : null,
      h("div", { cls: "pv-meta mono", text: String(item.timestamp || "") })
    ]));
  });
}
function dcKindLabel(kind) {
  if (kind === "folder") { return t("dcKindFolder"); }
  if (kind === "json") { return t("dcKindJSON"); }
  if (kind === "mcp") { return t("dcKindMCP"); }
  if (kind === "rss") { return t("dcKindRSS"); }
  return String(kind || "—");
}
function dcStateLabel(state) {
  if (state === "ok") { return t("dcStateOk"); }
  if (state === "refused") { return t("dcStateRefused"); }
  if (state === "failed") { return t("dcStateFailed"); }
  return t("dcStateOff");
}
function dcStateKind(state) {
  if (state === "ok") { return "ok"; }
  if (state === "refused" || state === "failed") { return "bad"; }
  return "off";
}
function renderDiscoverSources() {
  var host = el("dc-sources"), tag = el("dc-src-tag"), disc = dcSnap();
  var sources = disc.sources || [];
  if (tag) { tag.textContent = String(sources.length); }
  if (!host) { return; }
  clear(host);
  if (!sources.length) { host.appendChild(h("div", { cls: "empty", text: t("dcSourcesIdle") })); return; }
  sources.forEach(function (row) {
    var state = String(row.state || "off");
    host.appendChild(h("div", { cls: "list__row" }, [
      h("span", { cls: "dot dot--" + dcStateKind(state) }),
      h("span", { cls: "pv-line", text: String(row.label || row.id || "") }),
      pvTag(dcKindLabel(row.kind), "accent"),
      pvTag(dcStateLabel(state), state === "ok" ? "ok" : state === "off" ? "off" : "bad")
    ]));
    if (row.detail) { host.appendChild(h("div", { cls: "pv-meta", text: String(row.detail).slice(0, 240) })); }
    host.appendChild(h("div", { cls: "pv-meta", text: t("dcStatItems") + " " + String(row.itemCount || 0) }));
  });
}
function buildDiscoverControls() {
  var host = el("dc-switch"), fields = el("dc-fields"), cfg = dcConfig();
  if (!cfg) { return; }
  if (host) {
    clear(host);
    host.appendChild(checkField("dcEnabled", function () { return cfg.enabled; },
      function (value) { cfg.enabled = value; }));
  }
  if (fields) {
    clear(fields);
    fields.appendChild(numField("dcInterval", function () { return cfg.intervalMinutes || 60; },
      function (value) { cfg.intervalMinutes = value; }, 15, 1440, null));
    fields.appendChild(numField("dcMaxItems", function () { return cfg.maxItems || 20; },
      function (value) { cfg.maxItems = value; }, 1, 60, null));
  }
  renderDiscoverFolders();
  renderDiscoverFeeds();
  renderDiscoverMCP();
}
function renderDiscoverFolders() {
  var host = el("dc-folders"), cfg = dcConfig();
  if (!host || !cfg) { return; }
  clear(host);
  cfg.folders.forEach(function (item, index) {
    var input = h("input", { type: "text", spellcheck: "false", value: String(item), placeholder: "~/Documents/notes" });
    input.addEventListener("input", function () { cfg.folders[index] = input.value; markDirty(); });
    host.appendChild(h("div", { cls: "list__row" }, [
      input,
      h("button", { cls: "btn btn--tiny", text: t("hvRemove"), type: "button", onclick: "PPX.dcRemoveFolder(" + index + ")" })
    ]));
  });
  if (!cfg.folders.length) { host.appendChild(note(t("dcFolderEmpty"))); }
  var add = el("dc-folder-add");
  if (add) { add.classList.toggle("is-disabled", cfg.folders.length >= DC_FOLDER_LIMIT); }
}
function renderDiscoverFeeds() {
  var host = el("dc-feeds"), cfg = dcConfig();
  if (!host || !cfg) { return; }
  clear(host);
  cfg.feeds.forEach(function (item, index) {
    var label = h("input", { type: "text", spellcheck: "false", value: String(item.label || ""), placeholder: t("dcLabel") });
    label.addEventListener("input", function () { item.label = label.value; markDirty(); });
    var url = h("input", {
      type: "text", spellcheck: "false", value: String(item.url || ""),
      placeholder: "http://192.168.1.10:8080/feed.xml", inputmode: "url"
    });
    url.addEventListener("input", function () { item.url = url.value; markDirty(); });
    var kind = h("select");
    [["rss", t("dcKindRSS")], ["json", t("dcKindJSON")]].forEach(function (pair) {
      kind.appendChild(h("option", { value: pair[0], text: pair[1] }));
    });
    kind.value = item.kind === "json" ? "json" : "rss";
    kind.addEventListener("change", function () { item.kind = kind.value; markDirty(); });
    var enabled = h("input", { type: "checkbox" });
    enabled.checked = item.enabled !== false;
    enabled.addEventListener("change", function () { item.enabled = enabled.checked; markDirty(); });
    host.appendChild(h("div", { cls: "list__row" }, [
      label, url, kind,
      h("label", { cls: "check" }, [enabled, h("span", { text: t("dcFeedOn") })]),
      h("button", { cls: "btn btn--tiny", text: t("hvRemove"), type: "button", onclick: "PPX.dcRemoveFeed(" + index + ")" })
    ]));
  });
  if (!cfg.feeds.length) { host.appendChild(note(t("dcFeedEmpty"))); }
  var add = el("dc-feed-add");
  if (add) { add.classList.toggle("is-disabled", cfg.feeds.length >= DC_FEED_LIMIT); }
}
function renderDiscoverMCP() {
  var host = el("dc-mcp"), cfg = dcConfig();
  if (!host || !cfg) { return; }
  clear(host);
  cfg.mcpSources.forEach(function (item, index) {
    var label = h("input", { type: "text", spellcheck: "false", value: String(item.label || ""), placeholder: t("dcLabel") });
    label.addEventListener("input", function () { item.label = label.value; markDirty(); });
    var server = h("input", { type: "text", spellcheck: "false", value: String(item.serverID || ""), placeholder: "notes" });
    server.addEventListener("input", function () { item.serverID = server.value; markDirty(); });
    var tool = h("input", { type: "text", spellcheck: "false", value: String(item.toolName || ""), placeholder: "search" });
    tool.addEventListener("input", function () { item.toolName = tool.value; markDirty(); });
    var args = h("input", {
      type: "text", spellcheck: "false", placeholder: "{}",
      value: JSON.stringify(item.arguments || {})
    });
    args.addEventListener("input", function () {
      try {
        var parsed = JSON.parse(args.value || "{}");
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
          item.arguments = parsed;
          markDirty();
        }
      } catch (ignored) { /* an unfinished fragment keeps the last valid object */ }
    });
    host.appendChild(h("div", { cls: "list__row" }, [
      label, server, tool, args,
      h("button", { cls: "btn btn--tiny", text: t("hvRemove"), type: "button", onclick: "PPX.dcRemoveMcp(" + index + ")" })
    ]));
  });
  if (!cfg.mcpSources.length) { host.appendChild(note(t("dcMcpEmpty"))); }
  var add = el("dc-mcp-add");
  if (add) { add.classList.toggle("is-disabled", cfg.mcpSources.length >= DC_MCP_LIMIT); }
}
function dcAddFolder() {
  var cfg = dcConfig();
  if (!cfg) { return; }
  if (cfg.folders.length >= DC_FOLDER_LIMIT) { toast("warn", t("dcFolderLimit")); return; }
  cfg.folders.push("");
  markDirty();
  renderDiscoverFolders();
}
function dcRemoveFolder(index) {
  var cfg = dcConfig();
  if (!cfg) { return; }
  cfg.folders.splice(index, 1);
  markDirty();
  renderDiscoverFolders();
}
function dcAddFeed() {
  var cfg = dcConfig();
  if (!cfg) { return; }
  if (cfg.feeds.length >= DC_FEED_LIMIT) { toast("warn", t("dcFeedLimit")); return; }
  cfg.feeds.push({ id: "", label: "", url: "", kind: "rss", enabled: true });
  markDirty();
  renderDiscoverFeeds();
}
function dcRemoveFeed(index) {
  var cfg = dcConfig();
  if (!cfg) { return; }
  cfg.feeds.splice(index, 1);
  markDirty();
  renderDiscoverFeeds();
}
function dcAddMcp() {
  var cfg = dcConfig();
  if (!cfg) { return; }
  if (cfg.mcpSources.length >= DC_MCP_LIMIT) { toast("warn", t("dcMcpLimit")); return; }
  cfg.mcpSources.push({ id: "", label: "", serverID: "", toolName: "", arguments: {}, enabled: true });
  markDirty();
  renderDiscoverMCP();
}
function dcRemoveMcp(index) {
  var cfg = dcConfig();
  if (!cfg) { return; }
  cfg.mcpSources.splice(index, 1);
  markDirty();
  renderDiscoverMCP();
}
function upActionLabel(verb) { return verb === "approve" ? t("upApprove") : t("upSnooze"); }
function upDisarm(button, verb) {
  button.dataset.armed = "";
  button.classList.remove("is-arm");
  button.textContent = upActionLabel(verb);
}
function upDecide(button, verb) {
  if (button.dataset.armed === "1") {
    upDisarm(button, verb);
    postUpdateDecision(verb, button);
    return;
  }
  button.dataset.armed = "1";
  button.classList.add("is-arm");
  button.textContent = t("upConfirmAgain");
  window.setTimeout(function () {
    if (button.dataset.armed === "1" && button.isConnected) { upDisarm(button, verb); }
  }, 8000);
}
function postUpdateDecision(verb, button) {
  if (button) { button.classList.add("is-disabled"); }
  api(ROUTE.updateDecision, { method: "POST", json: { verb: verb } }).then(function (report) {
    if (report && report.update) { S.snap.update = report.update; }
    renderUpdatePanel();
    var ok = Boolean(report && report.ok);
    toast(ok ? "ok" : "err", String((report && report.detail) || t(ok ? "upDone" : "upRefused")));
    refreshSnapshot(true);
  }).catch(function (error) {
    if (button) { button.classList.remove("is-disabled"); }
    fail("upFailed", error);
  });
}
function upCheck() {
  var button = el("up-check");
  if (button) {
    button.dataset.busy = "1";
    button.classList.add("is-disabled");
    button.textContent = t("upChecking");
  }
  function done() {
    if (!button) { return; }
    button.dataset.busy = "";
    button.classList.remove("is-disabled");
    button.textContent = t("upCheck");
  }
  api(ROUTE.updateCheck, { method: "POST", json: {} }).then(function (report) {
    done();
    if (report && report.update) { S.snap.update = report.update; }
    renderUpdatePanel();
    var outcome = String((report && report.outcome) || "failed");
    if (outcome === "available") { toast("ok", t("upFound") + " · " + String(report.detail || "")); }
    else if (outcome === "failed") { toast("err", String((report && report.detail) || t("upCheckFailed"))); }
    else if (outcome === "ignored") { toast("warn", String((report && report.detail) || t("upIgnored"))); }
    else if (outcome === "disabled") { toast("warn", String((report && report.detail) || t("upBadgeOff"))); }
    else { toast("ok", t("upUpToDate")); }
    refreshSnapshot(true);
  }).catch(function (error) { done(); fail("upCheckFailed", error); });
}
function dcRefresh() {
  var button = el("dc-refresh");
  if (button) {
    button.classList.add("is-disabled");
    button.textContent = t("dcRefreshing");
  }
  function done() {
    if (!button) { return; }
    button.classList.remove("is-disabled");
    button.textContent = t("dcRefresh");
  }
  api(ROUTE.discoverRefresh, { method: "POST", json: {} }).then(function (report) {
    done();
    if (report && report.discover) { S.snap.discover = report.discover; }
    renderDiscoverPanel();
    renderDiscoverSources();
    var outcome = String((report && report.outcome) || "failed");
    var detail = String((report && report.detail) || outcome);
    toast(outcome === "failed" ? "err" : "ok",
      detail + (report && report.itemCount ? " · " + String(report.itemCount) : ""));
    refreshSnapshot(true);
  }).catch(function (error) { done(); fail("dcRefreshFailed", error); });
}

/* ---------------------------------------------------------------- decisions */
/* The confirmation gate is two clicks and one request. The first click only arms the
   button; the second posts. The node then mints the receipt for that exact id and verb,
   so a click cannot be replayed against another proposal, and a page that is merely open
   writes nothing by itself. */
function pvDecide(node) {
  if (node.dataset.armed === "1") {
    disarmPv(node);
    postDecision(node.dataset.domain, node.dataset.id, node.dataset.verb);
    return;
  }
  node.dataset.armed = "1";
  node.classList.add("is-arm");
  node.textContent = t("pvConfirmAgain");
  window.setTimeout(function () {
    if (node.dataset.armed === "1" && node.isConnected) { disarmPv(node); }
  }, 8000);
}
function disarmPv(node) {
  node.dataset.armed = "0";
  node.classList.remove("is-arm");
  node.textContent = node.dataset.label || t("pvApprove");
}
function postDecision(domain, id, verb) {
  api(ROUTE.privacyDecision, { method: "POST", json: { domain: domain, id: id, verb: verb } }).then(function (reply) {
    if (reply && reply.privacy) { S.snap.privacy = reply.privacy; }
    if (reply && reply.ok) { toast("ok", String(reply.detail || t("decisionDone"))); }
    else { toast("err", String((reply && reply.detail) || t("decisionFailed"))); }
    renderStep4();
    return refreshSnapshot(true);
  }).catch(function (error) {
    fail("decisionFailed", error);
    refreshSnapshot(true);
  });
}
function pvAuthorize() {
  api(ROUTE.privacyAuthorize, { method: "POST", json: {} }).then(function (reply) {
    if (reply && reply.privacy) { S.snap.privacy = reply.privacy; }
    toast(reply && reply.ok ? "ok" : "warn", t("pvAuthAsked") + " · " + String((reply && reply.detail) || "—"));
    renderStep4();
    return refreshSnapshot(true);
  }).catch(function (error) {
    fail("pvAuthAskFailed", error);
    refreshSnapshot(true);
  });
}
function pvAddDir() {
  var cfg = pvConfig(), privacy = pvSnap();
  if (!cfg) { return; }
  cfg.workspaceDirectories = cfg.workspaceDirectories || [];
  if (cfg.workspaceDirectories.length >= Number(privacy.directoryCeiling || 0)) {
    toast("warn", t("pvDirMax") + " · " + String(privacy.directoryCeiling || 0));
    return;
  }
  cfg.workspaceDirectories.push("");
  markDirty();
  renderPvDirRows();
}
function pvRemoveDir(index) {
  var cfg = pvConfig();
  if (!cfg || !cfg.workspaceDirectories) { return; }
  cfg.workspaceDirectories.splice(Number(index), 1);
  markDirty();
  renderPvDirRows();
}
/* The readout is repainted from the last result rather than left as whatever string the
   previous click wrote: a language flip re-renders the panel, and a Chinese console that
   kept an English self-check line was measured in the browser on 2026-11-26. */
function pvCheckText() {
  var last = S.pvCheck;
  if (!last) { return ""; }
  if (last.kind === "off") { return t("pvCheckOff"); }
  if (last.kind === "none") { return t("pvCheckNone"); }
  if (last.kind === "failed") { return t("pvCheckFailed") + " · " + String(last.reason || "").slice(0, 200); }
  var slots = last.slots || [];
  if (!slots.length) { return t("pvCheckNone"); }
  return t("pvCheckFree") + " " + String(slots.length) + " · " + pvWhen(slots[0].start) +
    (slots[0].end ? " → " + pvWhen(slots[0].end) : "");
}
/* The self-check asks the node the question an assistant would ask, over the same route:
   a green line here means the bridge works, not merely that a switch is on. */
function pvCheck() {
  var out = el("pv-check-out"), button = el("pv-check");
  if (!out) { return; }
  var cfg = pvConfig();
  if (!cfg || !cfg.allowCalendarAccess) { S.pvCheck = { kind: "off" }; out.textContent = pvCheckText(); return; }
  if (button) { button.classList.add("is-disabled"); }
  out.textContent = t("loadingShort");
  var start = new Date(nodeNow());
  var end = new Date(start.getTime() + 7 * 86400000);
  api(ROUTE.toolAvailability, { method: "POST", json: { startIso: start.toISOString(), endIso: end.toISOString() } })
    .then(function (reply) {
      S.pvCheck = { kind: "free", slots: (reply && reply.freeSlots) || [] };
      out.textContent = pvCheckText();
    })
    .catch(function (error) {
      // A tool refusal is `{"ok":false,"refusal":"…"}` on a non-200, and `api()` only
      // unwraps an `error` key, so the refusal is pulled out here rather than shown raw.
      var raw = String(error && error.message ? error.message : error);
      var reason = raw;
      try {
        var parsed = JSON.parse(raw);
        if (parsed && parsed.refusal) { reason = String(parsed.refusal); }
      } catch (ignored) { /* a plain-text body is as good an answer */ }
      S.pvCheck = { kind: "failed", reason: reason };
      out.textContent = pvCheckText();
    })
    .then(function () {
      if (button) { button.classList.remove("is-disabled"); }
      return refreshSnapshot(true);
    });
}
function pvAuditCopy() {
  var rows = pvSnap().auditLog || [];
  if (!rows.length) { toast("warn", t("pvNoAudit")); return; }
  copyText(rows.map(function (row) {
    return [row.at, row.domain, row.action, row.outcome, row.detail]
      .filter(function (piece) { return piece !== null && piece !== undefined && String(piece).length; })
      .join(" · ");
  }).join("\n"));
}

/* ------------------------------------------------------------- rendering IO */
function renderStep1() {
  renderStats();
  renderGauge();
  renderToolchain();
  renderLadder();
  renderChecklist();
  renderDeployControls();
  renderOnboardingPanel();
  // First paint after boot: fetch once; the 10 s poll only runs while this
  // step is visible (PPX.step starts and stops it).
  if (!S.obReport && !S.obError && !S.obLoading) { obLoad(true); }
  if (S.logStep !== 1) { rebuildLog(); S.logStep = 1; }
}
function renderStep2() {
  renderPairing();
  renderDevices();
  renderBridge();
}
function renderStep3() {
  ensureForm(S.snap);
  renderEngines();
  renderEngineHistory();
  renderWorkflows();
  renderSettingsViews();
  renderSaveBar();
}
function skeleton(id, rows, height) {
  var slot = el(id);
  if (!slot) { return; }
  clear(slot);
  var stack = h("div", { cls: "skel-stack" });
  for (var index = 0; index < rows; index += 1) {
    stack.appendChild(h("div", { cls: "skeleton", style: { height: (height || 16) + "px", width: (100 - index * 7) + "%" } }));
  }
  slot.appendChild(stack);
}
function renderPending() {
  skeleton("stats", 6, 60);
  skeleton("gauge", 1, 180);
  skeleton("toolchain", 1, 34);
  skeleton("ladder", 4, 22);
  skeleton("checklist", 3, 26);
  skeleton("pair-body", 3, 56);
  skeleton("devices", 2, 34);
  skeleton("bridge", 4, 60);
  skeleton("engines", 4, 74);
  skeleton("mesh", 4, 38);
  skeleton("sentinel", 3, 38);
  skeleton("ark", 3, 38);
  skeleton("drill", 1, 60);
  skeleton("pv-stats", 4, 56);
  skeleton("pv-proposals", 2, 86);
  skeleton("pv-bookings", 1, 66);
  skeleton("pv-audit", 3, 20);
  S.gauge = null;
  var body = el("log");
  if (body && !body.firstChild) { body.appendChild(h("div", { cls: "line" }, h("span", { cls: "line__m", text: t("loading") }))); }
  setText("install-badge", t("loadingShort"));
}
function renderAll() {
  if (!S.snap) { renderPending(); return; }
  renderTop();
  renderRail();
  if (S.step === 1) { renderStep1(); }
  else if (S.step === 2) { renderStep2(); }
  else if (S.step === 3) { renderStep3(); }
  else if (S.step === 4) { renderStep4(); }
  else { renderStep5(); }
  renderSaveBar();
}

/* ----------------------------------------------------------------- actions */
function copyText(text) {
  var value = String(text || "");
  if (!value) { toast("warn", t("copyFailed")); return; }
  function legacy() {
    var area = document.createElement("textarea");
    area.value = value;
    area.setAttribute("readonly", "readonly");
    area.style.position = "fixed";
    area.style.top = "-2000px";
    area.style.opacity = "0";
    document.body.appendChild(area);
    area.select();
    var ok = false;
    try { ok = document.execCommand("copy"); } catch (ignored) { ok = false; }
    document.body.removeChild(area);
    toast(ok ? "ok" : "err", t(ok ? "copyDone" : "copyFailed"));
  }
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(value).then(function () { toast("ok", t("copyDone")); }, legacy);
  } else {
    legacy();
  }
}
function resultLines(result) {
  var lines = [];
  lines.push((result.ok ? "✓ " : "✕ ") + String(result.headline || t("unknown")) +
    " · " + String(result.engine || "") + " · " + (result.deterministic ? "deterministic" : "model") +
    " · " + String(result.durationMs || 0) + " ms · " + stampOf(dateOf(result.at)));
  if (result.body) { lines.push(String(result.body)); }
  (result.artifacts || []).forEach(function (path) { lines.push("artifact  " + anon(String(path))); });
  var metrics = result.metrics || {};
  Object.keys(metrics).sort().forEach(function (key) {
    var value = metrics[key];
    lines.push("  " + key + " = " + (value && typeof value === "object" ? JSON.stringify(value) : String(value)));
  });
  return lines;
}
function appendResultLines(result) {
  var slot = el("cmdout");
  if (!slot) { return; }
  if (slot.firstChild && slot.textContent.charAt(0) === "—") { clear(slot); }
  resultLines(result).forEach(function (line) { slot.appendChild(h("div", { text: line })); });
  while (slot.children.length > 200) { slot.removeChild(slot.firstChild); }
  slot.scrollTop = slot.scrollHeight;
}

/* -------------------------------------------------------------- mutations */
function installAckText(ack) {
  /* The node answers with its own post-request installer state; the toast
     repeats that phase, so "requested" never masquerades as "deployed". */
  if (!ack || !ack.phase) { return ""; }
  return t(phaseKey(String(ack.phase)));
}
function doInstallStart() {
  var button = el("btn-deploy");
  button.classList.add("is-disabled");
  api(ROUTE.installStart, { method: "POST" }).then(function (ack) {
    button.classList.remove("is-disabled");
    var phaseText = installAckText(ack);
    toast(ack && ack.ok ? "ok" : "warn",
      t(ack && ack.ok ? "deployStarted" : "deployFailed") + (phaseText ? " · " + phaseText : ""));
    refreshSnapshot(true);
  }).catch(function (error) {
    button.classList.remove("is-disabled");
    fail("deployFailed", error);
  });
}
function doInstallCancel() {
  var button = el("btn-cancel");
  button.classList.add("is-disabled");
  api(ROUTE.installCancel, { method: "POST" }).then(function (ack) {
    button.classList.remove("is-disabled");
    var phaseText = installAckText(ack);
    toast(ack && ack.ok ? "ok" : "warn",
      t(ack && ack.ok ? "deployCancel" : "deployIdle") + (phaseText ? " · " + phaseText : ""));
    refreshSnapshot(true);
  }).catch(function (error) {
    button.classList.remove("is-disabled");
    fail("deployCancelFailed", error);
  });
}
function doGenerate() {
  var button = el("pair-generate");
  if (button) { button.classList.add("is-disabled"); }
  api(ROUTE.pairingGenerate, { method: "POST" }).then(function (generation) {
    if (button) { button.classList.remove("is-disabled"); }
    var offer = generation && generation.offer ? generation.offer : null;
    /* Keep the SVG only for the code it was rendered from; a later snapshot or
       a reloaded page falls back to the PNG route for anything else. */
    S.qrSVG = offer && generation.svg ? { code: String(offer.code || ""), svg: String(generation.svg) } : null;
    PAIR_VIEW.name = "qr";
    PAIR_VIEW.code = "";
    S.qrNonce = (S.qrNonce || 0) + 1;
    var mask = offer && offer.pairingMask ? String(offer.pairingMask) : "…";
    toast("ok", t("generateQR") + " · " + mask);
    return refreshSnapshot(true);
  }).catch(function (error) {
    if (button) { button.classList.remove("is-disabled"); }
    fail("generateFailed", error);
  });
}
function doCopyPairLink() { copyText(S.copyable.link || ""); }
/* Two-step revoke: the first click arms one row for five seconds, the second
   click on that same row revokes it. No dialog — a browser confirm() blocks the
   page loop, and the armed state is visible where the click landed. */
function doRevoke(button) {
  var publicKey = String(button.getAttribute("data-key") || "");
  if (!publicKey) { return; }
  if (S.pendingRevoke !== publicKey) {
    S.pendingRevoke = publicKey;
    renderDevices();
    window.setTimeout(function () {
      if (S.pendingRevoke === publicKey) {
        S.pendingRevoke = null;
        renderDevices();
      }
    }, 5000);
    return;
  }
  S.pendingRevoke = null;
  button.classList.add("is-disabled");
  api(ROUTE.pairingRevoke, { method: "POST", json: { publicKey: publicKey } }).then(function (ack) {
    toast(ack && ack.ok ? "ok" : "warn", t(ack && ack.ok ? "revokeDone" : "revokeMissing"));
    return refreshSnapshot(true);
  }).catch(function (error) {
    button.classList.remove("is-disabled");
    fail("revokeFailed", error);
  });
}
/* Backup: the export route is POST-only, so the page downloads through fetch
   (session cookie + synchronizer header already attached by api()) and saves
   the untouched bytes. The import route reads the body itself, so the picked
   file's text is posted verbatim; the node's own report decides what the card
   says — a refused document never toasts as imported. */
function doExportConfig() {
  var button = el("bk-export");
  if (button) { button.classList.add("is-disabled"); }
  api(ROUTE.configExport, { method: "POST", raw: true }).then(function (text) {
    if (button) { button.classList.remove("is-disabled"); }
    var blob = new Blob([text], { type: "application/json" });
    var url = URL.createObjectURL(blob);
    var anchor = document.createElement("a");
    anchor.href = url;
    anchor.download = "popopx-node-config.json";
    document.body.appendChild(anchor);
    anchor.click();
    document.body.removeChild(anchor);
    window.setTimeout(function () { URL.revokeObjectURL(url); }, 4000);
    toast("ok", t("bkExported"));
  }).catch(function (error) {
    if (button) { button.classList.remove("is-disabled"); }
    fail("bkExportFailed", error);
  });
}
function doImportConfig() {
  var input = el("bk-file");
  if (!input) { return; }
  input.value = "";
  input.click();
}
function doPickConfig(input) {
  var file = input.files && input.files[0];
  if (!file) { return; }
  if (file.size > 8 * 1024 * 1024) {
    fail("bkImportFailed", { message: t("bkTooLarge") });
    return;
  }
  var reader = new FileReader();
  reader.onerror = function () { fail("bkImportFailed", { message: t("bkReadFailed") }); };
  reader.onload = function () {
    api(ROUTE.configImport, { method: "POST", text: String(reader.result || "") }).then(function (report) {
      var badge = el("bk-badge");
      if (badge && report && report.ok) { setText(badge, "rev " + String(report.revision)); }
      var detail = [];
      if (report && report.revision) { detail.push("rev " + String(report.revision)); }
      if (report && report.preservedLocalSecrets && report.preservedLocalSecrets.length) {
        detail.push(t("bkKeptSecrets") + " " + String(report.preservedLocalSecrets.length));
      }
      toast(report && report.ok ? "ok" : "warn",
        t(report && report.ok ? "bkImported" : "bkImportRefused")
        + (detail.length ? " · " + detail.join(" · ") : ""));
      var warnings = report && report.warnings ? report.warnings.length : 0;
      var note = el("bk-note");
      if (note) {
        note.hidden = warnings === 0;
        setText(note, warnings ? t("bkWarnings") + " " + String(warnings) : "");
      }
      refreshSnapshot(true);
    }).catch(function (error) { fail("bkImportFailed", error); });
  };
  reader.readAsText(file);
}
function doToggle(button) {
  var kind = button.getAttribute("data-kind") || "";
  var next = button.getAttribute("aria-checked") !== "true";
  if (!kind) { return; }
  button.classList.add("is-pending");
  api(ROUTE.engineToggle, { method: "POST", json: { kind: kind, enabled: next } }).then(function (body) {
    button.classList.remove("is-pending");
    if (body && body.engines && body.hardware) { S.snap = body; S.clockOffset = new Date(body.serverTime).getTime() - Date.now(); }
    toast("ok", t(next ? "toggleOn" : "toggleOff") + " · " + kind);
    if (body && body.engines) { renderAll(); } else { refreshSnapshot(true); }
  }).catch(function (error) {
    button.classList.remove("is-pending");
    fail("toggleFailed", error);
    refreshSnapshot(true);
  });
}
function syncFormAfterSnapshot() {
  var settings = S.snap && S.snap.settings;
  if (!settings) { return; }
  if (!S.form || !S.dirty) {
    S.form = clone(settings);
    S.formBase = settings.revision;
    return;
  }
  /* Unsaved edits survive a background refresh, but the engine map and the
     revision baseline always track the node, because /api/engine/toggle writes
     the very same document and a stale copy could switch an engine back off. */
  S.form.enginesEnabled = clone(settings.enginesEnabled);
  S.formBase = settings.revision;
}
function doSave() {
  if (S.saving || !S.form) { return; }
  if (Number(S.formBase) !== nodeRevision()) {
    toast("warn", t("conflict"));
    S.form = null;
    S.formBuilt = false;
    S.dirty = false;
    refreshSnapshot(true);
    return;
  }
  var previousBase = Number(S.formBase);
  S.saving = true;
  renderSaveBar();
  api(ROUTE.settings, { method: "POST", json: S.form }).then(function (next) {
    S.saving = false;
    S.dirty = false;
    var applied = next && next.revision !== undefined ? Number(next.revision) : previousBase;
    if (applied > previousBase + 1) { toast("warn", t("conflict")); }
    S.form = clone(next || {});
    S.formBase = applied;
    S.formBuilt = false;
    return refreshSnapshot(true).then(function () {
      toast("ok", t("saveDone") + " · r" + String(applied));
    });
  }).catch(function (error) {
    S.saving = false;
    fail("saveFailed", error);
    refreshSnapshot(true);
  });
}
function doRevert() {
  if (!S.snap) { return; }
  S.form = clone(S.snap.settings || {});
  S.formBase = (S.snap.settings || {}).revision || 0;
  S.dirty = false;
  S.formBuilt = false;
  renderAll();
  toast("ok", t("reverted"));
}
function doDrill() {
  toast("ok", t("drillPending"));
  api(ROUTE.engineInvoke, { method: "POST", json: { kind: "phantom_sentinel", action: "drill", payload: {} } })
    .then(function (result) {
      S.drillResult = result || {};
      renderLockdowns();
      toast(result && result.ok ? "ok" : "err", t(result && result.ok ? "drillDone" : "drillFailed"));
      return refreshSnapshot(true);
    }).catch(function (error) { fail("drillFailed", error); });
}
function doReveal() {
  /* No path travels with the request: the node reveals the folder it seals
     into, so a page cannot point Finder at an arbitrary location. */
  api(ROUTE.engineInvoke, { method: "POST", json: { kind: "chrono_ark", action: "reveal", payload: {} } })
    .then(function (result) {
      appendResultLines(result || {});
      toast(result && result.ok ? "ok" : "warn", String((result && result.headline) || t("dirReveal")));
    }).catch(function (error) { fail("revealFailed", error); });
}
function doFetchRaw() {
  api(ROUTE.snapshot, { raw: true }).then(function (text) {
    var full = String(text || "");
    S.rawText = full;
    var slot = el("raw");
    var shown = full.length > 60000 ? full.slice(0, 60000) + " …" : full;
    slot.textContent = shown;
    if (shown !== full) { toast("warn", t("rawTruncated")); }
  }).catch(function (error) {
    el("raw").textContent = t("rawFailed") + " · " + (error && error.message ? String(error.message) : String(error));
    fail("rawFailed", error);
  });
}
function doCommand() {
  var box = el("cmd");
  var text = String(box.value || "").trim();
  if (!text) { toast("warn", t("cmdEmpty")); return; }
  api(ROUTE.command, { method: "POST", json: { text: text } }).then(function (result) {
    appendResultLines(result || {});
    toast(result && result.ok ? "ok" : "err", t(result && result.ok ? "cmdDone" : "cmdFailed"));
    return refreshSnapshot(true);
  }).catch(function (error) { fail("cmdFailed", error); });
}
function windowAdd() {
  var mesh = S.form.mesh;
  mesh.idleWindows = mesh.idleWindows || [];
  mesh.idleWindows.push({ startHour: 1, endHour: 7, weekdays: [2, 3, 4, 5, 6] });
  renderWindowList();
  markDirty();
}
function windowRemove(index) {
  var mesh = S.form.mesh;
  if (!mesh.idleWindows || index < 0 || index >= mesh.idleWindows.length) { return; }
  mesh.idleWindows.splice(index, 1);
  renderWindowList();
  markDirty();
}
function mountAdd() {
  var sentinel = S.form.sentinel;
  sentinel.unmountPaths = sentinel.unmountPaths || [];
  sentinel.unmountPaths.push("");
  renderMountList();
  markDirty();
}
function mountRemove(index) {
  var sentinel = S.form.sentinel;
  if (!sentinel.unmountPaths || index < 0 || index >= sentinel.unmountPaths.length) { return; }
  sentinel.unmountPaths.splice(index, 1);
  renderMountList();
  markDirty();
}

/* --------------------------------------------------------------- lifecycle */
function tick() {
  setText("clock", clockOf(new Date()));
  if (!S.snap) { return; }
  var node = S.snap.node || {};
  if (node.startedAt) {
    setText("foot-uptime", t("uptime") + " " + dur((nodeNow() - new Date(node.startedAt).getTime()) / 1000));
  }
  updatePairCountdown();
  updatePvCountdown();
  if (S.step === 1) { renderDeployControls(); }
  var alive = S.es && (S.es.readyState === 0 || S.es.readyState === 1);
  if (alive) { return; }
  if (!S.esTimer && Date.now() - CONN.lastOk > 8000) { openSSE(); }
  if (Date.now() - CONN.lastPoll > 20000) { refreshSnapshot(false); }
}
function watchSecurityAudit() {
  api(ROUTE.health, { method: "GET" }).then(function (health) {
    var audit = health && health.consoleSecurity;
    var failures = audit ? Number(audit.failures) || 0 : 0;
    if (failures > 0) {
      el("sec-alert-text").textContent = t("secAlert") + " · " + t("secAlertHint") + " (" + String(failures) + ")";
      show("sec-alert", true);
    }
  }).catch(function () {});
}
function boot() {
  if (S.booted) { return; }
  S.booted = true;
  hydratePpxStyles();
  wireChannelDrop();
  document.addEventListener("click", function (event) { ppxDelegated(event, "data-ppx-click"); });
  document.addEventListener("change", function (event) { ppxDelegated(event, "data-ppx-change"); });
  watchSecurityAudit();
  el("log").addEventListener("scroll", onLogScroll);
  el("cmd").value = "::popopx_sys::NODE_CMD::shadow_cos::briefing::{}";
  el("raw").textContent = t("rawEmpty");
  el("cmdout").textContent = "—";
  applyLang();
  refreshSnapshot(true);
  openSSE();
  window.setInterval(tick, 1000);
  document.addEventListener("visibilitychange", function () {
    if (document.hidden) { return; }
    refreshSnapshot(true);
    if (!S.es) { openSSE(); }
  });
}

var PPX = {
  /* The picker is the node's setting, not a browser preference: the same value
     decides which catalog the page paints, which language the report templates
     are written in, and what the local model is asked to answer in. So the
     click is posted through the ordinary settings route, and a failed POST
     pulls the stored value back — the UI never claims a language the node is
     not using. */
  setLang: function (lang) {
    if (!localeKnown(lang) || lang === S.lang) { return; }
    S.lang = lang;
    S.formBuilt = false;
    S.engineKeys = "";
    applyLang();
    if (lang !== "en" && catalogFor(lang) === "en") { toast("warn", t("langFallback") + " · " + lang); }
    if (!S.snap || !S.snap.settings) { return; }
    if (S.dirty) { toast("warn", t("langSaveHint")); return; }
    var nextDocument = clone(S.snap.settings);
    nextDocument.language = lang;
    S.langPending = true;
    api(ROUTE.settings, { method: "POST", json: nextDocument }).then(function (applied) {
      S.langPending = false;
      adoptLanguage(applied && applied.language ? applied.language : lang);
      return refreshSnapshot(true);
    }).catch(function (error) {
      S.langPending = false;
      fail("langSaveFailed", error);
      refreshSnapshot(true);
    });
  },
  step: function (number) {
    rtStopPoll();
    suStopPoll();
    S.step = number;
    S.logStep = 0;
    [1, 2, 3, 4, 5].forEach(function (index) {
      show("step-" + index, index === number);
      var button = el("rail-" + index);
      if (button) { button.classList.toggle("is-on", index === number); }
    });
    renderAll();
    if (number === 1) { obStartPoll(); } else { obStopPoll(); }
    if (number === 3) { fetchEngineHistory(true); fetchWorkflows(true); fetchKnowledge(true); fetchMetrics(true); }
    if (number === 5) { hvPoll(); fetchNotifications(true); fetchBackupSnapshots(true); fetchChannels(true); fetchTipping(true); rtStartPoll(); suStartPoll(); }
  },
  retry: function () {
    if (S.esTimer) { window.clearTimeout(S.esTimer); S.esTimer = null; }
    S.esBackoff = 1000;
    openSSE();
    refreshSnapshot(true);
  },
  installStart: doInstallStart,
  installCancel: doInstallCancel,
  engineHistory: function (force) { fetchEngineHistory(force === true); },
  workflowList: function (force) { fetchWorkflows(force === true); },
  knowledgeList: function (force) { fetchKnowledge(force === true); },
  knowledgeCreate: knowledgeCreate,
  knowledgeImportText: knowledgeImportText,
  knowledgePick: function () {
    var input = el("kn-file");
    if (input) { input.click(); }
  },
  knowledgeFile: function (input) {
    var file = input && input.files && input.files[0] ? input.files[0] : null;
    if (input) { input.value = ""; }
    knowledgeUploadFile(file);
  },
  knowledgeFolder: knowledgeFolder,
  knowledgeSearch: knowledgeSearch,
  knowledgeRemove: knowledgeRemove,
  knowledgeEraseCollection: knowledgeEraseCollection,
  knowledgeEraseAll: knowledgeEraseAll,
  metricsStatus: function (force) { fetchMetrics(force === true); },
  metricsCopy: metricsCopy,
  metricsReset: metricsReset,
  rtRefresh: rtRefresh,
  rtCancel: rtCancel,
  suCheck: suCheck,
  suPolicy: suPolicy,
  suForce: suForce,
  obRefresh: obRefresh,
  notificationsList: function (force) { fetchNotifications(force === true); },
  notificationsTest: notificationsTest,
  notificationsRetention: notificationsRetention,
  notificationsClear: notificationsClear,
  backupList: function (force) { fetchBackupSnapshots(force === true); },
  backupCreate: backupCreate,
  backupVerify: backupVerify,
  backupRestore: backupRestore,
  backupErase: backupErase,
  channelsList: function (force) { fetchChannels(force === true); },
  channelCreate: channelCreate,
  channelPublish: channelPublish,
  channelPublishInbox: channelPublishInbox,
  channelLink: channelLink,
  channelQR: channelQR,
  channelAccess: channelAccess,
  channelApprove: channelApprove,
  channelRevoke: channelRevoke,
  channelApproveByKey: channelApproveByKey,
  channelRevokeByKey: channelRevokeByKey,
  channelReceipt: channelReceipt,
  channelTrustMirror: channelTrustMirror,
  channelIngestPick: channelIngestPick,
  channelIngestFile: channelIngestFile,
  channelWatchSet: channelWatchSet,
  channelWatchScan: channelWatchScan,
  channelWatchClear: channelWatchClear,
  channelDirectSave: channelDirectSave,
  channelPayout: channelPayout,
  channelPayBind: channelPayBind,
  channelPayReplace: channelPayReplace,
  channelPayUnbind: channelPayUnbind,
  channelPayPreview: channelPayPreview,
  channelPayInvoices: channelPayInvoices,
  channelPayTest: channelPayTest,
  channelCompute: channelCompute,
  tipQuickStart: tipQuickStart,
  tipLifecycle: tipLifecycle,
  tipSaveWallets: tipSaveWallets,
  tipSelfCheck: tipSelfCheck,
  tipCollect: tipCollect,
  tipPoll: tipPoll,
  tippingRefresh: tippingRefresh,
  workflowRun: function (button) {
    workflowVerb("run", { workflowId: String((button && button.getAttribute("data-wf")) || "") }, "wfRun");
  },
  workflowResume: function (button) {
    workflowVerb("resume", { runId: String((button && button.getAttribute("data-run")) || "") }, "wfResume");
  },
  wfApprove: function (button) {
    wsFocusApproval(String((button && button.getAttribute("data-approval")) || ""));
  },
  workflowCancel: function (button) {
    workflowVerb("cancel", { runId: String((button && button.getAttribute("data-run")) || "") }, "wfCancel");
  },
  /* Pinning a model is a settings write, not a new route: the same document the
     save bar posts carries `llmModelOverride`, and the node answers with the
     snapshot it just applied, so the picker settles on what the engines will
     actually run rather than on what was clicked. */
  modelPick: function () {
    var select = el("model-select");
    if (!select || !S.snap || !S.snap.settings) { return; }
    if (S.dirty) { toast("warn", t("langSaveHint")); return; }
    var model = modelById(select.value);
    var next = clone(S.snap.settings);
    next.llmModelOverride = model ? String(model.ref) : "";
    api(ROUTE.settings, { method: "POST", json: next }).then(function () {
      toast("ok", next.llmModelOverride ? t("modelSwitched") + " · " + next.llmModelOverride : t("modelUnpinned"));
      return refreshSnapshot(true);
    }).catch(function (error) {
      fail("modelSwitchFailed", error);
      refreshSnapshot(true);
    });
  },
  modelCopy: function () { copyText(S.modelPull); },
  /* One click on the model card. The pull runs inside the node against the
     loopback Ollama daemon; the page never sees a URL, a token or a registry.
     With no explicit selection the node's own configured model is the target. */
  modelPull: function () {
    var card = (S.snap && S.snap.model) || {};
    var select = el("model-select");
    var chosen = modelById(select ? select.value : "");
    var target = (chosen && chosen.id) || String(card.modelRef || "");
    if (!target) {
      var list = (MODELS && MODELS.models) || [];
      target = list.length ? String(list[0].id) : "";
    }
    if (!target) { toast("warn", t("modelNone")); return; }
    api(ROUTE.modelControl, { method: "POST", json: { verb: "pull", model: target } }).then(function (report) {
      var pull = (report && report.pull) || {};
      if (S.snap && S.snap.model) { S.snap.model.pull = pull; }
      renderModelCard();
      toast(report && report.ok ? "ok" : "warn",
        t("modelPullStarted") + " · " + String(pull.modelRef || target) + (pull.detail ? " · " + String(pull.detail) : ""));
      return refreshSnapshot(true);
    }).catch(function (error) { fail("modelPullFailed", error); });
  },
  modelCancel: function () {
    api(ROUTE.modelControl, { method: "POST", json: { verb: "cancel" } }).then(function () {
      stopModelPoll();
      return refreshSnapshot(true);
    }).catch(function (error) { fail("modelPullFailed", error); });
  },
  modelLightweight: function () {
    var mode = (S.snap && S.snap.model && S.snap.model.mode) || {};
    var lite = mode.mode === "lightweight";
    api(ROUTE.modelControl, { method: "POST", json: { verb: lite ? "lightweightOff" : "lightweightOn" } }).then(function () {
      return refreshSnapshot(true);
    }).catch(function (error) { fail("modelPullFailed", error); });
  },
  logFilter: function () {
    S.logFilter = el("log-filter").value;
    rebuildLog();
  },
  logClear: function () {
    clear(el("log"));
    el("log").appendChild(emptyState("logEmpty"));
    toast("ok", t("logCleared"));
  },
  logCopy: function () {
    var lines = S.entries.filter(logPasses).map(function (entry) {
      return clockOf(dateOf(entry.time)) + " " + (LEVEL_GLYPH[entry.level] || "›") +
        " [" + entry.channel + "]" + (entry.phase ? ":" + entry.phase : "") + " " + entry.text;
    });
    if (!lines.length) { toast("warn", t("logEmpty")); return; }
    copyText(lines.join("\n"));
  },
  logUnlock: function () {
    S.autoScroll = true;
    show("lockbtn", false);
    var body = el("log");
    if (body) { body.scrollTop = body.scrollHeight; }
  },
  generatePairing: doGenerate,
  copyPairLink: doCopyPairLink,
  revokeDevice: doRevoke,
  exportConfig: doExportConfig,
  importConfig: doImportConfig,
  pickConfig: doPickConfig,
  qrRetry: function () {
    /* Stay in the QR view even when devices are bound: an explicit "reload the
       QR" click must not fall back to the tunnel pane. */
    PAIR_VIEW.name = "qr";
    PAIR_VIEW.code = "";
    S.qrNonce = (S.qrNonce || 0) + 1;
    if (S.snap) { renderPairing(); }
  },
  copyThis: function (name) { copyText(S.copyable[name]); },
  toggleEngine: doToggle,
  save: doSave,
  revert: doRevert,
  drill: doDrill,
  revealDir: doReveal,
  pvAuthorize: pvAuthorize,
  pvCheck: pvCheck,
  pvDecide: pvDecide,
  pvAddDir: pvAddDir,
  pvRemoveDir: pvRemoveDir,
  pvAuditCopy: pvAuditCopy,
  hvScan: hvScan,
  hvStatus: hvStatus,
  hvStoreHome: hvStoreHome,
  hvStoreCalDav: hvStoreCalDav,
  hvAddEntity: hvAddEntity,
  hvRemoveEntity: hvRemoveEntity,
  hvAddTarget: hvAddTarget,
  hvRemoveTarget: hvRemoveTarget,
  upCheck: upCheck,
  upDecide: upDecide,
  dcRefresh: dcRefresh,
  dcAddFolder: dcAddFolder,
  dcRemoveFolder: dcRemoveFolder,
  dcAddFeed: dcAddFeed,
  dcRemoveFeed: dcRemoveFeed,
  dcAddMcp: dcAddMcp,
  dcRemoveMcp: dcRemoveMcp,
  geStart: geStart,
  geStop: geStop,
  geHealth: geHealth,
  geControl: geInvoke,
  asRun: asRun,
  asDecide: asDecide,
  asAddRepair: asAddRepair,
  asRemoveRepair: asRemoveRepair,
  cmpControl: cmpControl,
  alIssue: alIssue,
  alControl: alControl,
  wsRefresh: wsRefresh,
  wsRegister: wsRegister,
  wsIssueGrant: wsIssueGrant,
  hbRun: hbRun,
  dlDetect: dlDetect,
  dlToggle: dlToggle,
  dlControl: dlControl,
  cvDetect: cvDetect,
  cvSave: cvSave,
  cvRevokeAll: cvRevokeAll,
  cvControl: cvControl,
  imSaveCredential: imSaveCredential,
  imSaveFields: imSaveFields,
  imToggle: imToggle,
  imTest: imTest,
  imRefresh: imRefresh,
  gvRefresh: gvRefresh,
  gvSavePolicy: gvSavePolicy,
  opDoctor: opDoctor,
  opHistory: opHistory,
  opIndex: opIndex,
  opWatch: opWatch,
  windowAdd: windowAdd,
  windowRemove: windowRemove,
  mountAdd: mountAdd,
  mountRemove: mountRemove,
  devToggle: function () {
    var drawer = el("drawer");
    S.devOpen = !S.devOpen;
    drawer.classList.toggle("is-open", S.devOpen);
    show("dev-body", S.devOpen);
    var title = drawer.querySelector("h3");
    if (title) { title.textContent = t("devTitle"); }
    if (S.devOpen && !S.rawText) { doFetchRaw(); }
  },
  fetchRaw: doFetchRaw,
  rawCopy: function () {
    if (!S.rawText) { doFetchRaw(); return; }
    copyText(S.rawText);
  },
  cmdSend: doCommand,
  cmdClear: function () { clear(el("cmdout")); el("cmdout").textContent = "—"; },
  dismiss: function (button) {
    var node = button.parentNode;
    if (node && node.parentNode) { node.parentNode.removeChild(node); }
  }
};

window.PPX = PPX;
boot();
</script>
</body>
</html>

"""#
}

// MARK: - Loopback console server

/// The whole local web console: an HTTP/1.1 + SSE listener on `Network.framework`
/// plus the single-page wizard it serves.
///
/// Concurrency shape, because it is the part that is easy to get wrong:
///
/// * One serial `DispatchQueue` receives every `NWConnection` callback. Nothing
///   in this file blocks it — no semaphore, no `Thread.sleep`, no `waitUntilExit`.
/// * Every piece of mutable state lives in an actor: this server (listener,
///   token, registries), `WEBConnection` (one socket's read pump), `WEBWriter`
///   (one socket's write queue) and `WEBSSEChannel` (one event subscription).
/// * Only `Sendable` values cross those boundaries. `NWConnection`, `NWListener`,
///   `NWEndpoint`, `NWPath` and both `State` enums are `Sendable` in the macOS 14
///   SDK, so no `@unchecked` box is needed anywhere in this file.
public actor LocalWebConsoleServer {

    // MARK: Wire limits

    /// Anything bigger gets `413` at the head, before a single body byte is
    /// buffered. The largest legitimate document here is a settings POST.
    public static let maxBodyBytes = 8 * 1_024 * 1_024
    static let maxHeadBytes = 64 * 1_024
    static let maxTargetBytes = 8 * 1_024
    static let maxHeaderCount = 100
    static let maxConnections = 64

    /// Every socket shares this one queue. One queue means no lock, and it keeps
    /// reads and writes on the same socket strictly ordered.
    static let workQueue = DispatchQueue(label: "chat.popopx.macnode.console", qos: .utility)

    // MARK: Response headers

    /// `default-src 'self'` plus a per-response CSP nonce (ROUND_P4_2).
    ///
    /// The document is still one static byte string (`WEBConsoleHTML.document`)
    /// that never receives a Swift, user or remote value at template time. What
    /// changed is how its own inline code earns the right to run: the single
    /// `<script>`/`<style>` pair carries `nonce="…"` minted for this exact
    /// response, and every former inline handler/style attribute in the markup
    /// was moved to `data-ppx-click`/`data-ppx-change`/`data-ppx-style` and is
    /// re-bound by delegated listeners inside the nonce'd script (CSSOM
    /// hydration for the styles). `script-src-attr`/`style-src-attr 'none'`
    /// keep it closed: a reintroduced inline attribute is a hard CSP violation
    /// in the browser, not a silent regression. No asset routes were added —
    /// the single-document constraint is intact.
    static func securityPolicy(nonce: String) -> String {
        [
            "default-src 'self'",
            "script-src 'self' 'nonce-\(nonce)'",
            "script-src-attr 'none'",
            "style-src 'self' 'nonce-\(nonce)'",
            "style-src-attr 'none'",
            "img-src 'self' data:",
            "connect-src 'self'",
            "font-src 'self'",
            "object-src 'none'",
            "base-uri 'none'",
            "form-action 'none'",
            "frame-ancestors 'none'"
        ].joined(separator: "; ")
    }

    /// 128 random bits as base64url without padding: inside CSP's base64-value
    /// grammar, and freshly minted for every response.
    static func makeNonce() -> String {
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Stamped on every response and every event stream. `response(...)` is the
    /// only way to build a body, so a route cannot forget one.
    static func securityHeaders(nonce: String) -> [(String, String)] {
        [
            ("X-Content-Type-Options", "nosniff"),
            ("X-Frame-Options", "DENY"),
            ("Referrer-Policy", "no-referrer"),
            ("Cross-Origin-Resource-Policy", "same-origin"),
            ("Content-Security-Policy", securityPolicy(nonce: nonce))
        ]
    }

    // MARK: State

    /// Everything the console may touch. Deliberately existential: the console
    /// cannot reach into an engine, only ask the node.
    private let facade: any NodeConsoleFacade
    private let host: String
    private let requestedPort: UInt16

    /// Random per launch, never persisted. A token that survives a reboot is a
    /// token that can leak out of an old bookmark.
    public let token: String

    private var listener: NWListener?
    private var boundPort: UInt16?
    private var listening = false
    private var stopped = false
    private var connections: [UUID: WEBConnection] = [:]
    private var channels: [UUID: WEBSSEChannel] = [:]
    private var readyWaiter: CheckedContinuation<UInt16, any Error>?
    private var listenerFailure: String?
    private let bootDate = Date()

    /// Everything this server hands to a browser is a displayed surface, so
    /// `PairingOffer` gains its opaque link here and nowhere in the node's own store.
    private let encoder = NodeJSON.encoder(displayingOpaqueLinks: true)
    private let decoder = NodeJSON.decoder()

    // MARK: Browser session

    /// The HttpOnly cookie a redeemed browser session rides on. The durable
    /// bearer never enters a URL: `browserURL()` mints a one-time exchange code
    /// (`?c=…`) that the browser redeems once for this cookie, so history,
    /// bookmarks and any header-echoing log see nothing reusable.
    public static let sessionCookieName = "ppx_console_session"
    /// The header a cookie-authenticated mutation must carry; its value is the
    /// session's synchronizer token, embedded in the served page.
    static let csrfHeaderName = "X-PPX-CSRF"
    /// The page slot the listener replaces with the session's synchronizer
    /// token at serve time. The static document keeps the empty literal.
    static let csrfPageMarker = "/*PPX_CSRF*/\"\""
    /// The `<script>`/`<style>` tags carry this marker in source and receive the
    /// per-response CSP nonce at serve time; the header and the attribute are
    /// minted together in the index route so they can never disagree.
    static let noncePageMarker = "__PPX_NONCE__"
    static let exchangeQueryName = "c"
    /// Five minutes to hand the code to the browser; single-use regardless.
    static let exchangeLifetime: TimeInterval = 300
    static let sessionLifetime: TimeInterval = 12 * 3_600

    /// sha256(code) → expiry. Codes are stored hashed so the map itself is not
    /// a bearer-token list.
    private var exchangeCodes: [String: Date] = [:]
    /// sha256(cookie secret) → session. Each session carries the synchronizer
    /// token that is embedded in the page served to that session; a
    /// cookie-authenticated mutation must echo it (see `requireCSRFIfCookieBound`).
    private struct WEBSession {
        let expiresAt: Date
        let csrf: String
    }
    private var sessions: [String: WEBSession] = [:]

    // MARK: - Authentication throttle

    /// The first few failures only cost a 401, so a mistyped exchange code or a
    /// stale browser tab never locks the owner out. From `authFailureFreeAttempts`
    /// on, each further failure opens a window during which the credential is
    /// not evaluated at all: 2^(n-5) seconds, capped. A success resets the count.
    static let authFailureFreeAttempts = 5
    static let authBlockBaseDelay: TimeInterval = 1
    static let authBlockMaxDelay: TimeInterval = 60

    private var authFailureCount = 0
    private var authBlockedUntil: Date?

    /// R4: every refused protocol upgrade lands here, on disk
    /// (`logs/console-security.jsonl`), with the offered protocol and whether
    /// the caller presented a valid credential — an authentication failure and
    /// a post-auth probing of the wrong channel are different signals.
    private let securityAudit: RequestAuditLog?

    /// Gates every console route. Throws 429 while the window is open; otherwise
    /// runs the credential check and prices each failure into the next window.
    private func admit(_ request: WEBHTTPRequest) throws {
        try refuseIfThrottled()
        guard authorized(request) else {
            noteAuthenticationFailure()
            throw WEBConsoleError.unauthorized
        }
        try requireCSRFIfCookieBound(request)
        noteAuthenticationSuccess()
    }

    /// The session cookie alone is ambient — a cross-site form can ride it — so
    /// a cookie-authenticated mutation must echo the synchronizer token that
    /// was embedded in the page served to that session (page injection, not a
    /// JS-readable cookie: nothing the attacker can set is trusted). An
    /// explicit bearer header or `?t=` credential is not ambient and is exempt.
    private func requireCSRFIfCookieBound(_ request: WEBHTTPRequest) throws {        guard WEBWireParser.methodMayCarryBody(request.method) else { return }
        if Digest.matches(request.header(NodeWire.consoleTokenHeader) ?? "", token) { return }
        if Digest.matches(request.queryValue(NodeWire.consoleTokenQuery) ?? "", token) { return }
        guard let session = liveSession(request) else { throw WEBConsoleError.unauthorized }
        guard Digest.matches(request.header(Self.csrfHeaderName) ?? "", session.csrf) else {
            throw WEBConsoleError.csrfRefused("missing or mismatched \(Self.csrfHeaderName) header")
        }
    }

    /// Also used by the `?c=` exchange road: a brute-forced code counts too.
    private func refuseIfThrottled(now: Date = Date()) throws {
        guard let until = authBlockedUntil else { return }
        guard now < until else {
            authBlockedUntil = nil
            return
        }
        throw WEBConsoleError.rateLimited(
            retryAfter: max(1, Int(until.timeIntervalSince(now).rounded(.up)))
        )
    }

    private func noteAuthenticationFailure(now: Date = Date()) {
        authFailureCount += 1
        guard authFailureCount >= Self.authFailureFreeAttempts else { return }
        let exponent = Double(authFailureCount - Self.authFailureFreeAttempts)
        let delay = min(Self.authBlockBaseDelay * pow(2, exponent), Self.authBlockMaxDelay)
        authBlockedUntil = now.addingTimeInterval(delay)
    }

    private func noteAuthenticationSuccess() {
        authFailureCount = 0
        authBlockedUntil = nil
    }

    /// Refuses every protocol-upgrade request before any route runs and records
    /// the attempt. Fail-closed by construction: there is no branch here that
    /// would ever admit an upgrade.
    private func refuseUpgrade(_ request: WEBHTTPRequest) async throws {
        let path = Self.normalisedPath(from: request.path)
        try refuseIfThrottled()
        guard authorized(request) else {
            noteAuthenticationFailure()
            await recordSecurityEvent(
                request, path: path, action: "wsUpgradeRefused-unauthorized", authenticated: false)
            throw WEBConsoleError.unauthorized
        }
        noteAuthenticationSuccess()
        await recordSecurityEvent(
            request, path: path, action: "wsUpgradeRefused-noEndpoint", authenticated: true)
        let offered = request.header("Upgrade") ?? "upgrade"
        throw WEBConsoleError.websocketUnsupported("offered protocol \(offered)")
    }

    /// Appends one row to the console security audit log. The row carries the
    /// method + path digest and the verdict — never a credential, never a
    /// header value other than the offered protocol nickname in `action`.
    private func recordSecurityEvent(
        _ request: WEBHTTPRequest,
        path: String,
        action: String,
        authenticated: Bool
    ) async {
        guard let securityAudit else { return }
        await securityAudit.append(RequestAuditLog.Row(
            commandId: "-",
            service: "console",
            action: action,
            authenticated: authenticated,
            payloadHash: ExecutionFingerprint.digest("\(request.method)|\(path)")
        ))
    }

    /// R-55: the audit sink's own health, as the health page and the doctor
    /// probe see it. Nil when this server was built without a sink — the
    /// caller says "not assembled" instead of inventing an OK.
    public func securityAuditStatus() async -> WEBConsoleSecurityAudit? {
        guard let securityAudit else { return nil }
        let failures = await securityAudit.failureCount
        let lastError = await securityAudit.lastError
        return WEBConsoleSecurityAudit(
            failures: failures,
            lastError: lastError,
            state: failures > 0 ? "degraded" : "ok"
        )
    }

    // MARK: Life and death

    public init(facade: any NodeConsoleFacade,
                host: String = NodeWire.consoleHost,
                port: UInt16 = NodeWire.consolePort,
                securityAudit: RequestAuditLog? = nil) {
        self.facade = facade
        self.host = host
        self.requestedPort = port
        self.securityAudit = securityAudit
        self.token = TextKit.randomToken()
    }

    /// Binds the loopback socket and waits until the port is actually ours. Does
    /// not touch the browser: call `openInBrowser()` when the UI is ready.
    public func start() async throws {
        guard !listening else { return }
        guard requestedPort > 0 else { throw WEBConsoleError.portOutOfRange }
        guard Self.isLoopbackLiteral(host) else {
            throw WEBConsoleError.addressNotLoopback(host)
        }
        stopped = false
        listenerFailure = nil

        let parameters = NWParameters.tcp
        // Loopback is not a preference, it is the security model: nothing on this
        // server is authenticated by anything but the bearer token, and the
        // console can start installers, rotate pairing offers and toggle engines.
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
        parameters.acceptLocalOnly = true
        guard let port = NWEndpoint.Port(rawValue: requestedPort) else {
            throw WEBConsoleError.portOutOfRange
        }
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)

        // The port rides in `requiredLocalEndpoint` alone. Handing the same port to
        // `NWListener(using:on:)` as well is rejected with POSIX `EINVAL` (22), and
        // the pinned endpoint is the one half of the loopback guarantee this type
        // actually enforces, so the argument goes rather than the pin.
        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            Task { await self.noteListener(state) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            Task { await self.accept(connection) }
        }
        self.listener = listener
        listener.start(queue: Self.workQueue)

        do {
            boundPort = try await waitUntilReady()
        } catch {
            listener.cancel()
            self.listener = nil
            throw WEBConsoleError.listenerFailed(listenerFailure ?? error.localizedDescription)
        }
        listening = true
        audit()
    }

    /// Closes the listener, every socket and every event subscription. Safe to
    /// call twice, and safe to call when it never started.
    public func stop() async {
        stopped = true
        listening = false
        let live = Array(channels.values)
        channels.removeAll(keepingCapacity: false)
        for channel in live { await channel.close() }
        let open = Array(connections.values)
        connections.removeAll(keepingCapacity: false)
        for connection in open { await connection.shutdown() }
        listener?.cancel()
        listener = nil
        boundPort = nil
        readyWaiter?.resume(throwing: WEBConsoleError.notListening)
        readyWaiter = nil
    }

    /// Hands the browser a one-time exchange URL. Kept out of `start()` so the
    /// console can be started head-first in tests and CI.
    public func openInBrowser() async {
        let target = browserURL()
        #if canImport(AppKit)
        await MainActor.run {
            // `open` answers with a Bool that means "the browser accepted the
            // request", not "the page loaded"; the page itself reports liveness.
            _ = NSWorkspace.shared.open(target)
        }
        #else
            _ = target
        #endif
    }

    /// Mints a single-use exchange URL: `/?c=<code>`. The code dies on first
    /// redemption (or after five minutes) and is traded for an HttpOnly
    /// `SameSite=Strict` session cookie, so neither the URL, the browser
    /// history nor a `Location` header ever carries something reusable.
    public func browserURL() -> URL {
        let now = Date()
        exchangeCodes = exchangeCodes.filter { $0.value > now }
        let code = TextKit.randomToken()
        exchangeCodes[Digest.sha256Hex(code)] = now.addingTimeInterval(Self.exchangeLifetime)
        return consoleURL(query: [URLQueryItem(name: Self.exchangeQueryName, value: code)])
    }

    /// The console URL a human may display or log: scheme, loopback host, port
    /// and path — nothing that authenticates.
    public var url: URL {
        consoleURL(query: [])
    }

    /// The bearer-carrying URL, kept only for explicit operator handoff (the
    /// menu's "copy console URL" action and the CLI integrations that expect
    /// `?t=<token>`). Never displayed, never logged, never sent to a browser by
    /// this server itself.
    public var tokenisedURL: URL {
        consoleURL(query: [URLQueryItem(name: NodeWire.consoleTokenQuery, value: token)])
    }

    private func consoleURL(query: [URLQueryItem]) -> URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = Int(boundPort ?? requestedPort)
        components.path = ConsoleRoute.index
        if !query.isEmpty {
            components.queryItems = query
        }
        return components.url ?? URL(string: "http://\(host):\(requestedPort)/")!
    }

    /// Redeems one exchange code and mints the session cookie that replaces it.
    /// Unknown, already-used and expired codes are all indistinguishable, so a
    /// caller cannot probe which codes exist.
    private func redeemExchangeCode(_ code: String) -> String? {
        let now = Date()
        exchangeCodes = exchangeCodes.filter { $0.value > now }
        let key = Digest.sha256Hex(code)
        guard let expiry = exchangeCodes.removeValue(forKey: key), expiry > now else { return nil }
        return issueSessionCookie(now: now).cookie
    }

    private func issueSessionCookie(now: Date) -> (cookie: String, csrf: String) {
        sessions = sessions.filter { $0.value.expiresAt > now }
        let secret = TextKit.randomToken()
        let csrf = TextKit.randomToken()
        sessions[Digest.sha256Hex(secret)] = WEBSession(
            expiresAt: now.addingTimeInterval(Self.sessionLifetime),
            csrf: csrf)
        return ("\(Self.sessionCookieName)=\(secret); Path=/; HttpOnly; SameSite=Strict; Max-Age=\(Int(Self.sessionLifetime))",
                csrf)
    }

    /// `Cookie: a=1; b=2` → the value of `name`, or `nil`.
    static func cookieValue(named name: String, in header: String) -> String? {
        for piece in header.split(separator: ";") {
            let trimmed = piece.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            if trimmed[..<eq] == name[...] {
                return String(trimmed[trimmed.index(after: eq)...])
            }
        }
        return nil
    }

    private func liveSession(_ request: WEBHTTPRequest) -> WEBSession? {
        guard let secret = Self.cookieValue(named: Self.sessionCookieName,
                                            in: request.header("Cookie") ?? ""),
              !secret.isEmpty else { return nil }
        let key = Digest.sha256Hex(secret)
        guard let session = sessions[key] else { return nil }
        if session.expiresAt <= Date() {
            sessions[key] = nil
            return nil
        }
        return session
    }

    private func hasLiveSession(_ request: WEBHTTPRequest) -> Bool {
        liveSession(request) != nil
    }

    /// `true` once `start()` has returned without throwing.
    public var isListening: Bool { listening }

    /// The port actually bound; equal to the requested port in the normal case.
    public var boundConsolePort: UInt16 { boundPort ?? requestedPort }

    /// Live event-stream viewers.
    public var streamCount: Int { channels.count }

    // MARK: - Startup audit

    private func waitUntilReady() async throws -> UInt16 {
        if let failure = listenerFailure { throw WEBConsoleError.listenerFailed(failure) }
        return try await withCheckedThrowingContinuation { continuation in
            if let port = listener?.port?.rawValue, listener?.state == .ready {
                continuation.resume(returning: port)
                return
            }
            readyWaiter = continuation
        }
    }

    private func noteListener(_ state: NWListener.State) {
        switch state {
        case .ready:
            let port = listener?.port?.rawValue ?? requestedPort
            boundPort = port
            if let waiter = readyWaiter {
                readyWaiter = nil
                waiter.resume(returning: port)
            }
        case .waiting(let error):
            listenerFailure = error.localizedDescription
        case .failed(let error):
            listening = false
            listenerFailure = error.localizedDescription
            if let waiter = readyWaiter {
                readyWaiter = nil
                waiter.resume(throwing: error)
            }
        case .cancelled:
            listening = false
        case .setup:
            break
        @unknown default:
            break
        }
    }

    /// One operator-visible line at startup. No path, no token, ever.
    private func audit() {
        let endpoint = listener?.parameters.requiredLocalEndpoint
        let pinned = endpoint.map { Self.isLoopback($0) } ?? true
        assert(endpoint == nil || pinned, "POPOPX console must only ever bind loopback")
        print("POPOPX console · http://\(host):\(boundConsolePort)/ · loopback=\(pinned ? "yes" : "NO — MISCONFIGURED") · body cap \(Self.maxBodyBytes / 1_048_576) MiB · bearer token lives until the app quits")
        if !pinned {
            print("POPOPX console · AUDIT: resolved endpoint \(String(describing: endpoint)) is not loopback; refusing to serve")
            Task { await self.stop() }
        }
    }

    // MARK: - Accept

    private func accept(_ connection: NWConnection) async {
        guard listening, !stopped else {
            connection.cancel()
            return
        }
        let viaLoopback = connection.currentPath.map { Self.pathIsLoopback($0) } ?? true
        guard Self.isLoopback(connection.endpoint), viaLoopback else {
            // Defence in depth: `requiredInterfaceType = .loopback` should make
            // this unreachable, but a refused socket is cheaper than an argument.
            print("POPOPX console · AUDIT: refused a peer that did not arrive on lo0")
            connection.cancel()
            return
        }
        // The cap is counted here, not by `NWListener.newConnectionLimit`: that
        // property stops handing out sockets once it has seen `maxConnections`
        // connections over the life of the listener rather than at one time, so a
        // console configured for 64 went permanently deaf at its 64th socket — the
        // browser's own reloads included. `connections` holds the handlers that are
        // live right now, and `connectionEnded` is what empties it.
        guard connections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let handler = WEBConnection(connection: connection, server: self)
        connections[handler.identifier] = handler
        await handler.begin()
    }

    func connectionEnded(_ identifier: UUID) {
        connections[identifier] = nil
    }

    func streamEnded(_ identifier: UUID) {
        channels[identifier] = nil
    }

    /// A channel that gave up on a slow reader. The viewer reconnects on its own;
    /// the node never stalls waiting for a browser that stopped reading.
    func streamDropped(_ identifier: UUID, reason: String) {
        channels[identifier] = nil
        print("POPOPX console · dropped one event stream (\(reason)); viewers left: \(channels.count)")
    }

    // MARK: - Loopback tests

    /// Literal form only. `0.0.0.0`, a LAN address and a hostname are all
    /// rejected before a socket exists, so a mistyped host cannot silently
    /// expose the console to a network.
    static func isLoopbackLiteral(_ host: String) -> Bool {
        let text = host.trimmingCharacters(in: .whitespaces).lowercased()
        if text == "localhost" || text == "::1" { return true }
        let parts = text.split(separator: ".")
        guard parts.count == 4, parts.first == "127" else { return false }
        return parts.allSatisfy { part in
            part.count <= 3 && (Int(part).map { (0...255).contains($0) } ?? false)
        }
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else {
            // A unix or opaque endpoint peer is local by construction, but this
            // server never binds one, so refuse rather than assume.
            return false
        }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback
        case .name(let name, _): return name == "localhost"
        @unknown default: return false
        }
    }

    /// `true` when the socket travelled on `lo0`. Absent path information is
    /// treated as loopback because the listener itself is pinned to `lo0`.
    static func pathIsLoopback(_ path: NWPath) -> Bool {
        guard let first = path.availableInterfaces.first else { return true }
        return first.type == .loopback
    }

    // MARK: - Routing

    /// One parsed request in, one dispatch outcome out. `.stream` means the
    /// socket became an event stream and must not receive another response.
    func serve(_ request: WEBHTTPRequest,
               on connection: WEBConnection,
               writer: WEBWriter) async -> WEBDispatch {
        guard listening, !stopped else {
            return .response(failure(.notListening, path: request.path, keepAlive: false))
        }
        let path = Self.normalisedPath(from: request.path)
        let keepAlive = request.keepAliveWanted
        do {
            guard let response = try await route(request, path: path, connection: connection, writer: writer) else {
                return .stream
            }
            let final = request.method == "HEAD" ? Self.withoutBody(response) : response
            return .response(Self.stampingConnection(final, keepAlive: keepAlive))
        } catch let error as WEBConsoleError {
            return .response(Self.stampingConnection(failure(error, path: path, keepAlive: keepAlive),
                                                     keepAlive: keepAlive && error.httpStatus < 500))
        } catch is CancellationError {
            return .nothing
        } catch {
            return .response(Self.stampingConnection(failure(.sendFailed(error.localizedDescription),
                                                             path: path,
                                                             keepAlive: false),
                                                     keepAlive: false))
        }
    }

    /// The route table. Paths are matched against `ConsoleRoute` literals and
    /// never against a percent-decoded form, so `/api/%65vents` is a 404 rather
    /// than a smuggled hit, and no route resolves to a file on disk.
    private func route(_ request: WEBHTTPRequest,
                       path: String,
                       connection: WEBConnection,
                       writer: WEBWriter) async throws -> WEBHTTPResponse? {
        try Self.assertLocalAuthority(request)
        // R4: this server has exactly one long-lived channel (the SSE stream at
        // `ConsoleRoute.events`) and no protocol-switch endpoint. An `Upgrade`
        // request is refused *before* any route runs — unauthenticated callers
        // meet the same 401 wall as every other route, authenticated callers
        // get a 400 naming the refusal — and both outcomes are written to the
        // console security audit log. There is no code path here that ever
        // answers 101.
        if request.isUpgradeRequest {
            try await refuseUpgrade(request)
        }
        if path == ConsoleRoute.index {
            guard Self.allows(request.method, for: path) else {
                throw WEBConsoleError.unsupportedMethod(request.method)
            }
            // One-time exchange: trade `?c=` for an HttpOnly cookie and redirect
            // to the clean path. The redirect's `Location` carries no credential,
            // which is the whole point — a token in `Location` lands in history.
            if let code = request.queryValue(Self.exchangeQueryName), !code.isEmpty {
                try refuseIfThrottled()
                guard let cookie = redeemExchangeCode(code) else {
                    noteAuthenticationFailure()
                    throw WEBConsoleError.unauthorized
                }
                noteAuthenticationSuccess()
                let banner = Data("console session established".utf8)
                // The concatenated literal array blew the CI toolchain's
                // type-check budget; statements keep the expression small.
                var headers = Self.securityHeaders(nonce: Self.makeNonce())
                headers.append(("Cache-Control", "no-store"))
                headers.append(("Content-Length", String(banner.count)))
                headers.append(("Location", ConsoleRoute.index))
                headers.append(("Set-Cookie", cookie))
                return WEBHTTPResponse(status: 302,
                                       reason: "Found",
                                       typeHeader: "text/plain; charset=utf-8",
                                       headers: headers,
                                       body: banner)
            }
            // No redirect to a tokenised URL and no banner naming one: a bare
            // navigation simply gets the wall (or 429 while throttled). The owner
            // opens the console from the menu bar, which mints an exchange code.
            try admit(request)
            // The page embeds the session's synchronizer token. A request that
            // already carried a live cookie keeps that session (a second tab
            // must not orphan the first tab's token); a bearer-opened page is
            // additionally given a session cookie so its subresources can drop
            // the query credential and it can leave the address bar.
            var extraHeaders: [(String, String)] = []
            let csrf: String
            if let live = liveSession(request) {
                csrf = live.csrf
            } else {
                let minted = issueSessionCookie(now: Date())
                csrf = minted.csrf
                extraHeaders.append(("Set-Cookie", minted.cookie))
            }
            let nonce = Self.makeNonce()
            var document = WEBConsoleHTML.document.replacingOccurrences(
                of: Self.noncePageMarker, with: nonce)
            document = document.replacingOccurrences(
                of: Self.csrfPageMarker, with: "\"\(csrf)\"")
            return response(Data(document.utf8),
                            type: "text/html; charset=utf-8",
                            status: 200,
                            extraHeaders: extraHeaders,
                            nonce: nonce)
        }

        guard path.hasPrefix("/api/") || path.hasPrefix(ConsoleRoute.toolPrefix)
            || path.hasPrefix(ConsoleRoute.discoveryPrefix) else {
            throw WEBConsoleError.notFound(path)
        }
        // Every API route, without exception, passes the same admission gate:
        // the bearer token or an HttpOnly session cookie, plus the failure
        // throttle. No "localhost is special".
        try admit(request)
        guard Self.allows(request.method, for: path) else {
            throw WEBConsoleError.unsupportedMethod(request.method)
        }

        // Tool paths are prefixed rather than literal — `/v1/tools/{domain}/{action}`,
        // with a proposal id appended for the three decision actions — so they are
        // shaped by `PrivacyToolRoute`, the same parser the phone entry point uses.
        // Anything it refuses has never reached the engine.
        if path.hasPrefix(ConsoleRoute.toolPrefix) {
            return try await routeTool(request: request, path: path)
        }

        switch path {
        case ConsoleRoute.snapshot:
            return try json(await facade.snapshot())

        case ConsoleRoute.health:
            let snapshot = await facade.snapshot()
            let listeningNow = listening && !stopped
            let loopbackNow = listener?.parameters.requiredLocalEndpoint.map { Self.isLoopback($0) } ?? false
            let uptimeNow = max(0, Int(Date().timeIntervalSince(bootDate)))
            let runtime = NodeHealthRuntime(
                listening: listeningNow,
                loopback: loopbackNow,
                consolePort: boundConsolePort,
                viewers: channels.count,
                uptimeSeconds: uptimeNow
            )
            // R-51: the health page carries the runtime's own mesh snapshot —
            // the same managed instance the control routes reach. A facade with
            // no mesh answers nil here instead of inventing one.
            let meshStatus: MeshRuntimeStatus?
            switch await facade.meshRuntimeStatus() {
            case let .success(snapshot): meshStatus = snapshot
            case .failure: meshStatus = nil
            }
            let health = WEBHealth(
                ok: listeningNow,
                service: AppPaths.appName,
                version: NodeVersion.current.semanticString,
                node: snapshot.node.displayName,
                consolePort: boundConsolePort,
                loopback: loopbackNow,
                viewers: channels.count,
                uptimeSeconds: uptimeNow,
                serverTime: Date(),
                diagnostics: NodeHealthMonitor.assess(
                    snapshot: snapshot,
                    runtime: runtime,
                    disk: ResourceMonitor.DiskSample.live(),
                    schedulers: await facade.schedulerDiagnostics()
                ),
                mesh: meshStatus,
                consoleSecurity: await securityAuditStatus()
            )
            return try json(health)

        case ConsoleRoute.events:
            // Long-lived. The read side of this socket stops being pumped, so a
            // viewer waiting for events costs one task and no pool thread.
            try await openEvents(connection: connection, writer: writer)
            return nil

        case ConsoleRoute.installStart:
            // P4-05: the ack is the installer's own post-request state, not a
            // fixed string. A start that leaves nothing running answers
            // ok=false; a duplicate trigger is visible as "still running".
            await facade.startInstall()
            let started = await facade.installStatus()
            return try json(WEBInstallStatusResponse(
                ok: started.running || started.phase == .ready,
                phase: started.phase.rawValue,
                running: started.running,
                progress: started.progress
            ))

        case ConsoleRoute.installCancel:
            // Cancellation is cooperative, so `ok` means "a running job was
            // asked to stop" — sampled before the call. The post-call state
            // tells the page whether the installer already settled.
            let beforeCancel = await facade.installStatus()
            await facade.cancelInstall()
            let cancelled = await facade.installStatus()
            return try json(WEBInstallStatusResponse(
                ok: beforeCancel.running,
                phase: cancelled.phase.rawValue,
                running: cancelled.running,
                progress: cancelled.progress
            ))

        case ConsoleRoute.pairingRotate:
            guard let offer = await facade.rotatePairing() else {
                throw WEBConsoleError.noPairingOffer
            }
            return try json(offer)

        case ConsoleRoute.pairingGenerate:
            // One click: rotate + render. The answer carries the offer and its SVG
            // together, so the page paints the fresh code without a second request
            // and can mint another phone's QR while devices are already bound.
            guard let generation = await facade.generatePairing() else {
                throw WEBConsoleError.noPairingOffer
            }
            return try json(generation)

        case ConsoleRoute.pairingQR:
            let size = Self.clampedPixelSize(request.queryValue("size"))
            guard let asset = await facade.pairingQR(pixelSize: size) else {
                throw WEBConsoleError.noPairingOffer
            }
            return response(asset.png, type: "image/png", status: 200, length: asset.png.count)

        case ConsoleRoute.pairingRevoke:
            let body: WEBRevokeRequest = try decode(WEBRevokeRequest.self, from: request)
            let key = body.publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { throw WEBConsoleError.badEngine("publicKey is required") }
            let revoked = await facade.revokePairing(publicKey: key)
            return try json(WEBPairingRevokeResponse(ok: revoked, detail: AppPaths.anonymise(key)))

        case ConsoleRoute.settings:
            let submitted: NodeSettings = try decode(NodeSettings.self, from: request)
            return try json(await facade.updateSettings(submitted))

        case ConsoleRoute.configExport:
            // Owner-initiated download. The document is produced by the facade and
            // already free of every `NodeConfiguration.sensitivePaths` value; the
            // reply is raw JSON so the browser saves exactly those bytes. A facade
            // that cannot produce one answers 400, never an empty file.
            let document: Data
            do {
                document = try await facade.exportConfiguration()
            } catch let error as NodeConfigurationError {
                throw WEBConsoleError.configurationRefused(error.description)
            }
            return response(
                document,
                type: "application/json; charset=utf-8",
                status: 200,
                extraHeaders: [("Content-Disposition", "attachment; filename=\"popopx-node-config.json\"")]
            )

        case ConsoleRoute.configImport:
            // The uploaded body *is* the document; there is no wrapper field a
            // caller could use to put a different schema behind the envelope.
            guard !request.body.isEmpty else { throw WEBConsoleError.emptyBody }
            do {
                let outcome = try await facade.importConfiguration(request.body)
                return try json(WEBConfigurationImportResponse(
                    ok: true,
                    revision: outcome.settings.revision,
                    preservedLocalSecrets: outcome.preservedLocalSecrets,
                    warnings: outcome.report.warnings.map { "\($0.key): \($0.message)" }
                ))
            } catch let error as NodeConfigurationError {
                throw WEBConsoleError.configurationRefused(error.description)
            }

        case ConsoleRoute.engineToggle:
            let body: WEBEngineToggleRequest = try decode(WEBEngineToggleRequest.self, from: request)
            guard let kind = EngineKind(rawValue: body.kind) else {
                throw WEBConsoleError.unknownEngine(body.kind)
            }
            await facade.setEngineEnabled(kind, enabled: body.enabled)
            // The fresh snapshot rides back on the same round trip, which is what
            // lets the switch settle without a second request.
            return try json(await facade.snapshot())

        case ConsoleRoute.engineInvoke:
            let body: WEBEngineInvokeRequest = try decode(WEBEngineInvokeRequest.self, from: request)
            guard let kind = EngineKind(rawValue: body.kind) else {
                throw WEBConsoleError.unknownEngine(body.kind)
            }
            let action = body.action.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !action.isEmpty else { throw WEBConsoleError.badEngine("action is required") }
            // A caller that wants the run to be cancellable supplies its own id;
            // without one the console still runs the call, it just has nothing
            // to hand `/api/engine/cancel` afterwards.
            let executionID: UUID
            if let rawID = body.executionId?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
                guard let parsed = UUID(uuidString: rawID) else {
                    throw WEBConsoleError.badEngine("executionId is not a UUID")
                }
                executionID = parsed
            } else {
                executionID = UUID()
            }
            // An external Agent Host scopes itself with a lease; presenting one
            // makes expiry, revocation and the engine allow-list hard gates. The
            // console itself carries the per-launch bearer and sends no lease.
            // The scoped call re-checks at the dispatch seam and registers the
            // running invocation, so a revoke that lands mid-flight cancels it.
            if let lease = body.lease?.trimmingCharacters(in: .whitespacesAndNewlines), !lease.isEmpty {
                guard lease.count <= 128 else {
                    throw WEBConsoleError.leaseRefused("租约长度超限 / the lease is too long")
                }
                switch await facade.invokeEngineScoped(
                    token: lease,
                    engine: kind,
                    action: action,
                    payload: body.payload ?? [:]
                ) {
                case let .success(result):
                    return try json(result)
                case let .failure(error):
                    throw WEBConsoleError.leaseRefused(error.message)
                }
            }
            return try json(await facade.invokeEngine(
                kind,
                action: action,
                payload: body.payload ?? [:],
                executionID: executionID
            ))

        case ConsoleRoute.engineCancel:
            // Cancelling is addressed by the caller's own execution id, so the
            // request carries no engine name: the registry is node-wide and the
            // id alone selects the run. An id that is not in flight is a valid
            // request with a `notInFlight` answer, not a 404 — a cancel racing
            // completion is ordinary.
            let body: WEBEngineCancelRequest = try decode(WEBEngineCancelRequest.self, from: request)
            let rawID = body.executionId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let executionID = UUID(uuidString: rawID) else {
                throw WEBConsoleError.badEngine("executionId is not a UUID")
            }
            let outcome = await facade.cancelEngineExecution(executionID)
            let detail: String
            switch outcome {
            case .cancelled: detail = "执行已取消 / execution cancelled"
            case .notInFlight: detail = "该执行不在运行 / no such execution is in flight"
            case .retired: detail = "句柄已退役 / the handle is retired"
            case .unsupported: detail = "该门面不支持取消 / this facade cannot cancel executions"
            }
            return try json(WEBEngineCancelResponse(
                ok: outcome == .cancelled,
                outcome: outcome.rawValue,
                detail: detail
            ))

        case ConsoleRoute.engineHistory:
            // P4-03: content-free receipts for direct engine calls. Read-only;
            // the engine id folds through the same alias table the wire uses,
            // and an unknown id is a 400 rather than an empty page that looks
            // like a clean history.
            let body: EngineHistoryRequest = try decode(EngineHistoryRequest.self, from: request)
            let rawEngine = (body.engine ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard rawEngine.count <= 64 else {
                throw WEBConsoleError.badEngine("engine 标识过长 / the engine id is too long")
            }
            var kind: EngineKind?
            if !rawEngine.isEmpty {
                guard let resolved = TenBusinessEngines.engine(for: rawEngine) else {
                    throw WEBConsoleError.badEngine("未知引擎 / unknown engine: \(rawEngine)")
                }
                kind = resolved
            }
            let limit = min(max(body.limit ?? 20, 1), EngineExecutionDocument.maximumRecords)
            return try json(await facade.engineHistory(engine: kind, limit: limit))

        case ConsoleRoute.meshStatus:
            switch await facade.meshRuntimeStatus() {
            case let .success(status):
                return try json(status)
            case let .failure(error):
                throw Self.meshError(error)
            }

        case ConsoleRoute.meshControl:
            let body: MeshControlRequest = try decode(MeshControlRequest.self, from: request)
            switch await facade.meshControl(body) {
            case let .success(report):
                return try json(report)
            case let .failure(error):
                throw Self.meshError(error)
            }

        case ConsoleRoute.meshDispatch:
            let body: MeshDispatchWireRequest = try decode(MeshDispatchWireRequest.self, from: request)
            switch await facade.meshDispatch(body) {
            case let .success(report):
                return try json(report)
            case let .failure(error):
                throw Self.meshError(error)
            }

        case ConsoleRoute.papCapabilities:
            // GET: answers from the worker's assembled capability set. The
            // registration envelope advertises exactly these rows.
            let snapshot = await facade.papSnapshot()
            return try json(snapshot.capabilityReport)

        case ConsoleRoute.papStatus:
            return try json(await facade.papSnapshot())

        case ConsoleRoute.papTasks:
            // The direct dispatch channel. The console bearer token already
            // gated the transport; the worker still runs the whole PAP
            // validation ladder, including the Ed25519 signature.
            let body: PAPTaskEnvelope = try decode(PAPTaskEnvelope.self, from: request)
            switch await facade.papReceiveTask(body, channel: .local) {
            case let .success(receipt):
                return try json(receipt)
            case let .failure(error):
                throw Self.papError(error)
            }

        case ConsoleRoute.papRegistryTasks:
            // The registry-relayed channel: the worker additionally requires
            // the sender key's fingerprint on `config/pap_senders.json`.
            let body: PAPTaskEnvelope = try decode(PAPTaskEnvelope.self, from: request)
            switch await facade.papReceiveTask(body, channel: .registered) {
            case let .success(receipt):
                return try json(receipt)
            case let .failure(error):
                throw Self.papError(error)
            }

        case ConsoleRoute.papRegistration:
            // The registry endpoint is operator-supplied; the route checks its
            // shape so a malformed URL dies before the facade is reached. The
            // worker re-validates (defence in depth) before dialing.
            let body: PAPRegistrationRequest = try decode(PAPRegistrationRequest.self, from: request)
            let registry = body.registryURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: registry),
                  let scheme = url.scheme?.lowercased(),
                  let host = url.host, !host.isEmpty else {
                throw WEBConsoleError.badEngine("registry_url 需为完整 URL / registry_url must be an absolute URL")
            }
            if scheme != "https" {
                let loopback = scheme == "http"
                    && ["127.0.0.1", "localhost", "::1"].contains(host.lowercased())
                guard loopback else {
                    throw WEBConsoleError.badEngine("registry_url 必须为 https（回环 http 除外）/ registry_url must be https (loopback http is allowed)")
                }
            }
            switch await facade.papRegisterCapabilities(registryURL: registry) {
            case let .success(report):
                return try json(report)
            case let .failure(error):
                throw Self.papError(error)
            }

        case ConsoleRoute.runtimeStatus:
            // GET: the unified runtime's own snapshot. A node without the
            // assembled runtime answers `assembled: false` — the card renders
            // 「未装配」 rather than an invented task list.
            return try json(await facade.executionRuntimeStatus())

        case ConsoleRoute.runtimeCancel:
            // Console-only, keyed by the runtime task id every funnelled entry
            // point reports. The answer carries the honest phase and whether
            // the engine may keep running.
            let body: WEBRuntimeCancelRequest = try decode(WEBRuntimeCancelRequest.self, from: request)
            return try json(await facade.executionRuntimeCancel(
                taskID: body.taskID,
                reason: body.reason ?? ""
            ))

        case ConsoleRoute.runtimeSolo:
            // Console-only: runs a real multi-step solo plan. A POST because it
            // reaches real engines and writes workspace files.
            let body: WEBRuntimeSoloRequest = try decode(WEBRuntimeSoloRequest.self, from: request)
            return try json(await facade.executionRuntimeSolo(plan: body.plan))

        case ConsoleRoute.sparkleStatus:
            // GET: cached card. A node without a Sparkle controller answers
            // `assembled: false`; nothing here starts an update cycle.
            return try json(await facade.sparkleUpdateStatus())

        case ConsoleRoute.sparkleCheck:
            // Console-only: starts one Sparkle cycle. Sparkle verifies the
            // appcast and archive with Ed25519 against the bundle key.
            return try json(await facade.sparkleUpdateCheck())

        case ConsoleRoute.sparklePolicy:
            // Console-only: persists one of the three policies. The raw value
            // is validated here so an unknown string dies before the facade.
            let body: WEBSparklePolicyRequest = try decode(WEBSparklePolicyRequest.self, from: request)
            let raw = body.policy.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let policy = UpdatePolicy(rawValue: raw) else {
                throw WEBConsoleError.badEngine("policy 必须为 manual、security_only 或 auto / policy must be manual, security_only or auto")
            }
            return try json(await facade.sparkleUpdateSetPolicy(policy))

        case ConsoleRoute.sparkleForce:
            // Console-only: the owner's explicit override of a drain deferral.
            // The facade audits the force before arming it.
            return try json(await facade.sparkleUpdateForceInstall())

        case ConsoleRoute.onboardingStatus:
            // GET: the first-run card and the native window share this payload.
            // An unassembled context answers `available: false`, never an
            // invented identity or tier.
            return try json(await facade.onboardingStatus())

        case ConsoleRoute.onboardingQR:
            // GET: the same strict pairing URI the native window shows, drawn
            // as a PNG. No credential rides the URI; it names the node.
            let size = Self.clampedPixelSize(request.queryValue("size"))
            guard let asset = await facade.onboardingQR(pixelSize: size) else {
                throw WEBConsoleError.onboardingUnavailable("配对二维码尚未就绪 / the pairing QR is not ready yet")
            }
            return response(asset.png, type: "image/png", status: 200, length: asset.png.count)

        case ConsoleRoute.channelsSnapshot:
            // GET: the owner panel's whole read model. A facade without the
            // channel service answers `available: false`; the card renders
            // 「未装配」 instead of an invented channel.
            return try json(await facade.channelsSnapshot())

        case ConsoleRoute.channelControl:
            // Owner verbs. The service validates then writes; the typed
            // `ChannelFailure` class carries the HTTP class (400/403/404/409/
            // 413/500/503).
            let body: ChannelControlRequest = try decode(ChannelControlRequest.self, from: request)
            switch await facade.channelControl(body) {
            case let .success(report):
                return try json(report)
            case let .failure(failure):
                throw WEBConsoleError.channels(failure)
            }

        case ConsoleRoute.channelFeed:
            // GET: signed update frames, oldest first.
            let channel = Self.channelQuery(request, "channel")
            switch await facade.channelFeed(channel: channel) {
            case let .success(frames):
                return try json(frames)
            case let .failure(failure):
                throw WEBConsoleError.channels(failure)
            }

        case ConsoleRoute.channelLinkQR:
            // GET: the subscription link drawn as a PNG. `link` is the exact
            // `popopx://channel…` string the control answer returned; a body
            // the Ed25519 signature does not cover answers 404, never a QR.
            let link = (request.queryValue("link") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !link.isEmpty, link.count <= 2_048 else {
                throw WEBConsoleError.channels(.invalid("the link parameter must be a channel link"))
            }
            let size = Self.clampedPixelSize(request.queryValue("size"))
            guard let asset = await facade.channelLinkQR(link: link, pixelSize: size) else {
                throw WEBConsoleError.channels(.notFound("the link does not verify as a channel link"))
            }
            return response(asset.png, type: "image/png", status: 200, length: asset.png.count)

        case ConsoleRoute.channelManifest:
            // GET: the signed manifest plus live mirror hints.
            let channel = Self.channelQuery(request, "channel")
            let video = Self.channelQuery(request, "video")
            switch await facade.channelCoordination(channel: channel, video: video) {
            case let .success(coordination):
                return try json(coordination)
            case let .failure(failure):
                throw WEBConsoleError.channels(failure)
            }

        case ConsoleRoute.channelSegment:
            // GET: ciphertext bytes. Playlists are public; init and media
            // segments need the subscriber token as `st`. `Range` answers 206
            // with `Content-Range`; an unsatisfiable range answers 416 with
            // `Content-Range: bytes */*` so a resumable mirror can retry.
            let channel = Self.channelQuery(request, "channel")
            let video = Self.channelQuery(request, "video")
            let name = Self.channelQuery(request, "name")
            let segment: ChannelSegmentAsset
            switch await facade.channelSegment(
                channel: channel, video: video, name: name,
                rangeHeader: request.header("Range"), token: request.queryValue("st")
            ) {
            case let .success(asset):
                segment = asset
            case let .failure(failure):
                if case let .range(detail) = failure {
                    let body = NodeJSON.encodeLine(WEBErrorBody(error: detail, status: 416))
                        ?? Data("{}".utf8)
                    return response(body, type: "application/json; charset=utf-8", status: 416,
                                    extraHeaders: [
                                        ("Accept-Ranges", "bytes"),
                                        ("Content-Range", "bytes */*")
                                    ])
                }
                throw WEBConsoleError.channels(failure)
            }
            if segment.isPartial, let lower = segment.rangeLower, let upper = segment.rangeUpper {
                return response(segment.data, type: segment.contentType, status: 206,
                                extraHeaders: [
                                    ("Accept-Ranges", "bytes"),
                                    ("Content-Range", "bytes \(lower)-\(upper)/\(segment.totalBytes)")
                                ])
            }
            return response(segment.data, type: segment.contentType, status: 200,
                            extraHeaders: [("Accept-Ranges", "bytes")])

        case ConsoleRoute.channelCover:
            // GET: the signed cover JPEG. The ledger hash is re-checked before
            // the bytes leave, so a swapped file answers 500, not an image.
            let channel = Self.channelQuery(request, "channel")
            let video = Self.channelQuery(request, "video")
            switch await facade.channelCover(channel: channel, video: video) {
            case let .success(asset):
                return response(asset.data, type: "image/jpeg", status: 200)
            case let .failure(failure):
                throw WEBConsoleError.channels(failure)
            }

        case ConsoleRoute.channelReceipt:
            // POST: redeems one BTCPay v2 channel receipt. The v2 canonical
            // bytes and P-256 verifier are the locked contract; the answer
            // carries the signed membership term and envelopes, never money.
            let body: WEBChannelReceiptRequest = try decode(WEBChannelReceiptRequest.self, from: request)
            let channel = body.channel.trimmingCharacters(in: .whitespacesAndNewlines)
            let subscriber = body.subscriber.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !channel.isEmpty, !subscriber.isEmpty, !body.receipt.isEmpty else {
                throw WEBConsoleError.channels(.invalid(
                    "channel, subscriber and receipt are required"))
            }
            switch await facade.channelReceipt(
                body.receipt, channel: channel, subscriberKey: subscriber
            ) {
            case let .success(outcome):
                return try json(outcome)
            case let .failure(failure):
                throw WEBConsoleError.channels(failure)
            }

        case ConsoleRoute.channelProof:
            // POST: one Proof-of-Compute submission. The task, worker and
            // output hash are verified inside the service against the open
            // task; a mismatch is a typed refusal.
            let body: ChannelProofRequest = try decode(ChannelProofRequest.self, from: request)
            switch await facade.channelProof(body) {
            case let .success(outcome):
                return try json(outcome)
            case let .failure(failure):
                throw WEBConsoleError.channels(failure)
            }

        case ConsoleRoute.channelBTCPay:
            // POST: the 收款设置 verbs (bind, replace_wallet, unbind, preview,
            // invoices, test_invoice). The store API key is written to the
            // Keychain inside the service and never appears in any answer; a
            // private-key-shaped wallet value is refused before any request.
            let body: ChannelBTCPayRequest = try decode(ChannelBTCPayRequest.self, from: request)
            let channel = body.channel.trimmingCharacters(in: .whitespacesAndNewlines)
            let action = body.action.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !channel.isEmpty, !action.isEmpty else {
                throw WEBConsoleError.channels(.invalid("channel and action are required"))
            }
            let request = ChannelBTCPayRequest(
                channel: channel, action: action,
                derivationScheme: body.derivationScheme, server: body.server,
                amountSats: body.amountSats
            )
            switch await facade.channelBTCPay(request) {
            case let .success(outcome):
                return try json(outcome)
            case let .failure(failure):
                throw WEBConsoleError.channels(failure)
            }

        case ConsoleRoute.directChannelControl:
            // POST: native direct video channel verbs. The request carries one
            // verb; all authentication, invite redemption and signing live in
            // DirectVideoChannelService / the facade, never in this transport.
            let body: DirectChannelControlRequest = try decode(DirectChannelControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !verb.isEmpty, verb.count <= 64 else {
                throw WEBConsoleError.channels(.invalid("verb is required"))
            }
            switch await facade.directChannelControl(body) {
            case let .success(report):
                return try json(report)
            case let .failure(failure):
                throw WEBConsoleError.channels(failure)
            }

        case ConsoleRoute.tippingSnapshot:
            // GET: the self-hosted tipping panel read model. An unassembled
            // facade answers `available: false`; no external page is ever opened.
            return try json(await facade.tippingSnapshot())

        case ConsoleRoute.tippingControl:
            // POST: tipping lifecycle, wallet sync, self-check and collection.
            // The service validates and sanitizes; failures map through the
            // typed ChannelFailure class with no raw engine body.
            let body: TipGatewayControlRequest = try decode(TipGatewayControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !verb.isEmpty, verb.count <= 64 else {
                throw WEBConsoleError.channels(.invalid("verb is required"))
            }
            switch await facade.tippingControl(body) {
            case let .success(report):
                return try json(report)
            case let .failure(failure):
                throw WEBConsoleError.channels(failure)
            }

        case ConsoleRoute.privacyAuthorize:
            // The one console-only privacy route: it raises the TCC dialog, which no
            // tool path may do. The reply is the state macOS settled on, plus the
            // fresh snapshot so the panel can settle without a second round trip.
            let state = await facade.requestCalendarAccess()
            let snapshot = await facade.snapshot()
            return try json(WEBPrivacyAuthorizeResponse(
                ok: state == PrivacyAuthorization.authorized || state == PrivacyAuthorization.fullAccess,
                detail: state,
                privacy: snapshot.privacy
            ))

        case ConsoleRoute.privacyDecision:
            // The console's approval click. `domain` and `verb` are checked here rather
            // than passed down: the route is the only place the console's intent is
            // turned into a ledger call, so it is where a malformed click must die.
            //
            // `domain` is read through the same resolver the tool path uses, because a hub
            // card carries the ledger's audit domain (`smartHome`) rather than the typed
            // namespace (`home`) — refusing it here would leave a proposal the phone can
            // approve and the console cannot.
            let body: WEBPrivacyDecisionRequest = try decode(WEBPrivacyDecisionRequest.self, from: request)
            let domain = body.domain.trimmingCharacters(in: .whitespacesAndNewlines)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = body.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard PrivacyToolRoute.namespace(accepting: domain) != nil,
                  verb == PrivacyToolAction.approve || verb == PrivacyToolAction.reject,
                  PrivacyToolRoute.isSafeId(id) else {
                throw WEBConsoleError.badEngine("domain、id 与 verb 需合法 / domain, id and verb must each be valid")
            }
            let outcome = await facade.privacyDecision(domain: domain, id: id, verb: verb)
            let snapshot = await facade.snapshot()
            let detail = outcome.fields["message"]?.stringValue
                ?? outcome.fields["refusal"]?.stringValue
                ?? (outcome.ok ? "已执行 / applied" : "已拒绝 / refused")
            return try json(WEBPrivacyDecisionResponse(
                ok: outcome.ok,
                detail: detail,
                status: outcome.status,
                privacy: snapshot.privacy
            ))

        case ConsoleRoute.updateCheck:
            // Detection only. The facade fetches and verifies the signed manifest; no
            // package is fetched here and the installer is not reachable from this path.
            return try json(await facade.updateCheck())

        case ConsoleRoute.updateDecision:
            // The owner's click, and the only console road to a download. The receipt
            // is minted inside the facade, so the page sends a verb and nothing else.
            let body: WEBUpdateDecisionRequest = try decode(WEBUpdateDecisionRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines)
            guard verb == "approve" || verb == "snooze" else {
                throw WEBConsoleError.badEngine("verb 必须为 approve 或 snooze / verb must be approve or snooze")
            }
            return try json(await facade.updateDecision(verb: verb))

        case ConsoleRoute.discoverRefresh:
            // The 「立即刷新」 button. The aggregator itself enforces the switch and a
            // 60-second gap, so a double click cannot become two LAN scans.
            return try json(await facade.discoverRefresh())

        case ConsoleRoute.discoveryCapabilities:
            // Read-only and never waiting: the snapshot call answers from the last
            // measurement and starts a background pass when it is stale.
            return try json(await facade.discoverySnapshot(force: false))

        case ConsoleRoute.discoveryScan:
            // The 「立即探测」 button: this is the one path that waits for the measurement,
            // because the owner clicked precisely because they wanted the answer now.
            return try json(await facade.discoverySnapshot(force: true))

        case ConsoleRoute.hubCredential:
            // Console-only, like the two privacy routes above it. The value is handed
            // straight to the store and is never echoed: the reply is the reference, and an
            // error carries the reason rather than the body that caused it.
            let body: WEBHubCredentialRequest = try decode(WEBHubCredentialRequest.self, from: request)
            let bridge = body.bridge.trimmingCharacters(in: .whitespacesAndNewlines)
            let server = body.serverId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bridge.isEmpty, server.count <= 64, !body.secret.isEmpty else {
                throw WEBConsoleError.badEngine("桥接类别与凭据均需填写 / bridge and credential must both be present")
            }
            let outcome = await facade.storeHubCredential(bridge: bridge, serverID: server, secret: body.secret)
            return try json(WEBHubCredentialResponse(
                ok: outcome.ok,
                detail: outcome.fields["detail"]?.stringValue
                    ?? outcome.fields["refusal"]?.stringValue
                    ?? (outcome.ok ? "已存入 / stored" : "未存入 / not stored"),
                reference: outcome.fields["reference"]?.stringValue,
                status: outcome.status
            ))

        case ConsoleRoute.commandInject:
            let body: WEBCommandRequest = try decode(WEBCommandRequest.self, from: request)
            let text = body.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw WEBConsoleError.emptyBody }
            // A human typing into the developer drawer usually leaves the prefix
            // off; wrapping keeps the wire grammar single-sourced in `NodeWire`.
            let line = text.hasPrefix(NodeWire.commandPrefix) ? text : NodeWire.commandPrefix + text
            return try json(await facade.submitWireCommand(line))

        case ConsoleRoute.godsEyeControl:
            // Console-only. The verb allow-list lives in the bridge, so the route and
            // the page cannot disagree about what a click may ask for.
            let body: WEBGodsEyeControlRequest = try decode(WEBGodsEyeControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines)
            guard GodsEyeViewBridge.supportedVerbs.contains(verb) else {
                throw WEBConsoleError.badEngine("未知控制指令 / unknown control verb: \(verb)")
            }
            return try json(await facade.godsEyeControl(verb: verb))

        case ConsoleRoute.godsEyeCredential:
            // Console-only, like `/api/hub/credential`: the value is handed straight to
            // the store and never echoed. The reply is the reference.
            let body: WEBGodsEyeCredentialRequest = try decode(WEBGodsEyeCredentialRequest.self, from: request)
            let source = body.source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard GodsEyeDataSource(rawValue: source) != nil, !body.secret.isEmpty else {
                throw WEBConsoleError.badEngine("数据源与凭据均需填写 / source and credential must both be present")
            }
            let outcome = await facade.storeGodsEyeCredential(sourceID: source, secret: body.secret)
            return try json(WEBGodsEyeCredentialResponse(
                ok: outcome.ok,
                detail: outcome.fields["detail"]?.stringValue
                    ?? outcome.fields["refusal"]?.stringValue
                    ?? (outcome.ok ? "已存入 / stored" : "未存入 / not stored"),
                reference: outcome.fields["reference"]?.stringValue,
                status: outcome.status
            ))

        case ConsoleRoute.assistantControl:
            // Console-only: a one-shot briefing/patrol/mail run or a queue cancel.
            // The verb list is fixed here so the page cannot invent an action.
            let body: WEBAssistantControlRequest = try decode(WEBAssistantControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ["briefingNow", "patrolNow", "refreshMail", "proposeDrafts", "cancelPending", "inklingProbe", "indexHistory"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知私人助手指令 / unknown assistant verb: \(verb)")
            }
            return try json(await facade.assistantControl(verb: verb))

        case ConsoleRoute.assistantDecision:
            // The console's approval click. Only an id and a verb travel: the receipt
            // is minted inside the node, so a leaked poll response is not a capability.
            let body: WEBAssistantDecisionRequest = try decode(WEBAssistantDecisionRequest.self, from: request)
            let id = body.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines)
            guard PrivacyToolRoute.isSafeId(id), verb == "approve" || verb == "reject" else {
                throw WEBConsoleError.badEngine("id 与 verb 需合法 / id and verb must both be valid")
            }
            return try json(await facade.assistantDecision(id: id, verb: verb))

        case ConsoleRoute.assistantMailCredential:
            // Console-only, like the hub credential route: the value goes straight to
            // the assistant's Keychain store and the reply carries only the reference.
            let body: WEBAssistantMailCredentialRequest = try decode(WEBAssistantMailCredentialRequest.self, from: request)
            let kind = body.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard kind == "imap" || kind == "smtp", !body.secret.isEmpty,
                  body.secret.utf8.count <= HubSecrets.maximumSecretLength else {
                throw WEBConsoleError.badEngine("凭据类别需为 imap 或 smtp / kind must be imap or smtp")
            }
            return try json(await facade.storeMailCredential(kind: kind, secret: body.secret))

        case ConsoleRoute.assistantDoctor:
            // Console-only, no body: the engine builds the probe list from the
            // subsystems actually assembled and scrubs every detail before serving.
            return try json(await facade.assistantDoctor())

        case ConsoleRoute.assistantHistory:
            let body: WEBAssistantHistoryRequest = try decode(WEBAssistantHistoryRequest.self, from: request)
            let query = body.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, query.count <= 240 else {
                throw WEBConsoleError.badEngine("问题为空或过长 / the question is empty or too long")
            }
            return try json(await facade.assistantHistory(query: query))

        case ConsoleRoute.watchdogControl:
            let body: WEBWatchdogControlRequest = try decode(WEBWatchdogControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["install", "uninstall", "check", "status"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知看门狗指令 / unknown watchdog verb: \(verb)")
            }
            return try json(await facade.watchdogControl(verb: verb))

        case ConsoleRoute.modelControl:
            // Console-only. The verb list is fixed here, so the page cannot invent
            // an action; a pull may only name a reference the node will resolve, and
            // the transport itself re-validates loopback before dialling.
            let body: WEBModelControlRequest = try decode(WEBModelControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["pull", "cancel", "status", "lightweighton", "lightweightoff", "wizarddone"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知模型指令 / unknown model verb: \(verb)")
            }
            let model = (body.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard model.count <= 120 else {
                throw WEBConsoleError.badEngine("模型引用过长 / the model reference is too long")
            }
            if verb == "pull" {
                guard !model.isEmpty else {
                    throw WEBConsoleError.badEngine("没有指定模型 / no model was named")
                }
            }
            return try json(await facade.modelControl(verb: verb, model: model))

        case ConsoleRoute.computeControl:
            // Console-only. The policy verbs persist; the job verbs never do. The
            // verb list and the field ranges are fixed here so the page cannot
            // invent an action or smuggle a path into a task id.
            let body: WEBComputeControlRequest = try decode(WEBComputeControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["configure", "terminate", "status", "probe", "purge"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知计算指令 / unknown compute verb: \(verb)")
            }
            let taskID = (body.taskID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard taskID.count <= 64 else {
                throw WEBConsoleError.badEngine("任务 ID 过长 / the task id is too long")
            }
            if verb == "terminate" {
                guard !taskID.isEmpty else {
                    throw WEBConsoleError.badEngine("没有指定任务 / no task was named")
                }
            }
            let profile = (body.profile ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard profile.isEmpty || ComputeProfile(rawValue: profile) != nil else {
                throw WEBConsoleError.badEngine("未知计算档位 / unknown compute profile: \(profile)")
            }
            let retention = (body.retention ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard retention.isEmpty || ComputeRetentionMode(rawValue: retention) != nil else {
                throw WEBConsoleError.badEngine("未知留存模式 / unknown retention mode: \(retention)")
            }
            let control = ComputeControlRequest(
                verb: verb,
                taskID: taskID.isEmpty ? nil : taskID,
                enabled: body.enabled,
                profile: profile.isEmpty ? nil : profile,
                retention: retention.isEmpty ? nil : retention
            )
            return try json(await facade.computeControl(control))

        case ConsoleRoute.agentLeaseControl:
            // Console-only. The verb list is fixed here; the label, TTL and engine
            // allow-list are re-validated inside the manager, which is also what
            // mints the one and only plaintext token.
            let body: AgentLeaseControlRequest = try decode(AgentLeaseControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["issue", "revoke", "revokeall", "revoke_all"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知租约指令 / unknown lease verb: \(verb)")
            }
            let label = (body.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let leaseID = (body.leaseID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let engines = body.engines ?? []
            guard label.count <= 60, leaseID.count <= 128, engines.count <= EngineKind.allCases.count else {
                throw WEBConsoleError.badEngine("租约字段过长 / a lease field is too long")
            }
            guard engines.allSatisfy({ $0.count <= 40 }) else {
                throw WEBConsoleError.badEngine("引擎标识过长 / an engine identifier is too long")
            }
            if let ttl = body.ttlSeconds {
                guard ttl >= AgentLeaseManager.minimumTTLSeconds,
                      ttl <= AgentLeaseManager.maximumTTLSeconds else {
                    throw WEBConsoleError.badEngine(
                        "TTL 需在 \(AgentLeaseManager.minimumTTLSeconds)–\(AgentLeaseManager.maximumTTLSeconds) 秒之间 / the TTL is out of range"
                    )
                }
            }
            let control = AgentLeaseControlRequest(
                verb: verb,
                label: label.isEmpty ? nil : label,
                ttlSeconds: body.ttlSeconds,
                engines: engines,
                leaseID: leaseID.isEmpty ? nil : leaseID
            )
            return try json(await facade.agentLeaseControl(control))

        case ConsoleRoute.agentInvoke:
            // The P2 pipeline's one entry point. The route only shapes and
            // bounds the body; every gate (lease, capability, tool, approval,
            // idempotency, scheduling, receipt) lives in the pipeline, so a
            // caller cannot route around one by calling this endpoint.
            let body: AgentPipelineInvokeRequest = try decode(AgentPipelineInvokeRequest.self, from: request)
            let requestId = body.requestId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !requestId.isEmpty, requestId.count <= 80 else {
                throw WEBConsoleError.badEngine("requestId 必填且不超过 80 字符 / requestId is required and capped at 80 chars")
            }
            let agentId = body.agentId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !agentId.isEmpty, agentId.count <= 120 else {
                throw WEBConsoleError.badEngine("agentId 必填且不超过 120 字符 / agentId is required and capped at 120 chars")
            }
            let fingerprint = body.deviceFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fingerprint.isEmpty, fingerprint.count <= 200 else {
                throw WEBConsoleError.badEngine("deviceFingerprint 必填且不超过 200 字符 / deviceFingerprint is required and capped at 200 chars")
            }
            let lease = body.lease.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !lease.isEmpty, lease.count <= 128 else {
                throw WEBConsoleError.badEngine("lease 必填且不超过 128 字符 / the lease is required and capped at 128 chars")
            }
            let toolId = body.toolId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !toolId.isEmpty, toolId.count <= 120 else {
                throw WEBConsoleError.badEngine("toolId 必填且不超过 120 字符 / toolId is required and capped at 120 chars")
            }
            let key = body.idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let key, key.count > 128 {
                throw WEBConsoleError.badEngine("幂等键过长 / the idempotency key is too long")
            }
            let invocation = AgentPipelineInvokeRequest(
                requestId: requestId,
                agentId: agentId,
                deviceFingerprint: fingerprint,
                lease: lease,
                toolId: toolId,
                arguments: body.arguments,
                idempotencyKey: (key?.isEmpty ?? true) ? nil : key
            )
            switch await facade.agentInvoke(invocation) {
            case let .success(report):
                return try json(report)
            case let .failure(error):
                throw Self.consoleError(for: error)
            }

        case ConsoleRoute.agentApproval:
            // Console-only owner surface. A decision must name one pending
            // request; the receipt stays inside the gate and is redeemed by the
            // requester on its next invoke, so the page never holds one.
            let body: AgentApprovalControlRequest = try decode(AgentApprovalControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["list", "approve", "approved", "deny", "denied"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知审批指令 / unknown approval verb: \(verb)")
            }
            let requestId = (body.requestId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if verb != "list" {
                guard !requestId.isEmpty, requestId.count <= 120 else {
                    throw WEBConsoleError.badEngine("requestId 必填且不超过 120 字符 / requestId is required and capped at 120 chars")
                }
            }
            return try json(await facade.agentApprovalControl(AgentApprovalControlRequest(
                verb: verb,
                requestId: requestId.isEmpty ? nil : requestId
            )))

        case ConsoleRoute.agentRegistry:
            // P4-01 operator surface: register / suspend / activate / revoke.
            // The route bounds every field; identity minting and the lifecycle
            // graph stay in the registry, which audits each mutation.
            let body: AgentRegistryRequest = try decode(AgentRegistryRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["list", "register", "suspend", "activate", "revoke"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知 Agent 指令 / unknown agent verb: \(verb)")
            }
            let agentId = (body.agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (body.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = (body.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard reason.count <= 240 else {
                throw WEBConsoleError.badEngine("原因过长 / the reason is too long")
            }
            if verb == "register" {
                guard !agentId.isEmpty, agentId.count <= 80, !name.isEmpty, name.count <= 80 else {
                    throw WEBConsoleError.badEngine("注册需要 1–80 字符的 id 与 name / register needs a 1–80 char id and name")
                }
            } else if verb != "list" {
                guard !agentId.isEmpty, agentId.count <= 80 else {
                    throw WEBConsoleError.badEngine("agentId 必填且不超过 80 字符 / agentId is required and capped at 80 chars")
                }
            }
            return try json(await facade.agentRegistryControl(AgentRegistryRequest(
                verb: verb,
                agentId: agentId.isEmpty ? nil : agentId,
                name: name.isEmpty ? nil : name,
                reason: reason.isEmpty ? nil : reason
            )))

        case ConsoleRoute.agentGrant:
            // P4-01: the owner issues capabilities. The route only bounds the
            // body; the facade validates engines against EngineKind and tools
            // against the live registry before the registry assigns a version.
            let body: AgentGrantRequest = try decode(AgentGrantRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["list", "issue", "revoke"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知授权指令 / unknown grant verb: \(verb)")
            }
            let grantId = (body.grantId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let agentId = (body.agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let fingerprint = (body.deviceFingerprint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lease = (body.leaseId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let engines = body.engines ?? []
            let tools = body.tools ?? []
            guard engines.count <= EngineKind.allCases.count,
                  engines.allSatisfy({ $0.count <= 40 }),
                  tools.count <= 200,
                  tools.allSatisfy({ $0.count <= 120 }) else {
                throw WEBConsoleError.badEngine("授权字段过长 / a grant field is too long")
            }
            if verb == "revoke" {
                guard !grantId.isEmpty, grantId.count <= 120 else {
                    throw WEBConsoleError.badEngine("grantId 必填且不超过 120 字符 / grantId is required and capped at 120 chars")
                }
            } else if verb == "issue" {
                guard !agentId.isEmpty, agentId.count <= 80,
                      !fingerprint.isEmpty, fingerprint.count <= 128,
                      !lease.isEmpty, lease.count <= 80 else {
                    throw WEBConsoleError.badEngine("签发需要 agentId/deviceFingerprint/leaseId / issue needs agentId, deviceFingerprint and leaseId")
                }
                guard !engines.isEmpty || !tools.isEmpty else {
                    throw WEBConsoleError.badEngine("至少声明一个引擎或工具 / declare at least one engine or tool")
                }
            }
            if let hours = body.expiresInHours {
                guard hours >= 1, hours <= 8_760 else {
                    throw WEBConsoleError.badEngine("有效期需在 1–8760 小时之间 / expiry must be 1–8760 hours")
                }
            }
            return try json(await facade.agentGrantControl(AgentGrantRequest(
                verb: verb,
                grantId: grantId.isEmpty ? nil : grantId,
                agentId: agentId.isEmpty ? nil : agentId,
                deviceFingerprint: fingerprint.isEmpty ? nil : fingerprint,
                leaseId: lease.isEmpty ? nil : lease,
                engines: engines,
                tools: tools,
                maxRunsPerHour: body.maxRunsPerHour,
                maxRuntimeSeconds: body.maxRuntimeSeconds,
                maxPayloadBytes: body.maxPayloadBytes,
                expiresInHours: body.expiresInHours
            )))

        case ConsoleRoute.agentTasks:
            // P4-01 Task Center: read-only. There is no mutation verb on this
            // route — task state is written by the pipeline's lifecycle alone.
            let body: AgentTaskCenterRequest = try decode(AgentTaskCenterRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard verb == "list" else {
                throw WEBConsoleError.badEngine("任务中心只读 / the task center is read-only: \(verb)")
            }
            let agentId = (body.agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard agentId.count <= 80 else {
                throw WEBConsoleError.badEngine("agentId 过长 / agentId is too long")
            }
            var limit = body.limit ?? 50
            limit = min(max(limit, 1), AgentTaskStore.taskLimit)
            return try json(await facade.agentTaskCenter(AgentTaskCenterRequest(
                verb: verb,
                limit: limit,
                agentId: agentId.isEmpty ? nil : agentId
            )))

        case ConsoleRoute.agentTemplates:
            // P4-01: the template catalog, filtered to tools that are actually
            // registered. A template is a form; execution still goes through
            // /api/agent/invoke and every gate.
            return try json(await facade.agentTemplateList())

        case ConsoleRoute.workflowControl:
            // P4-02 operator surface: list / save / delete / run / resume /
            // cancel. Definitions are validated against the live tool
            // registry in the coordinator; identity fields are all-or-nothing
            // and the lease token is never persisted by the store.
            let body: WorkflowControlRequest = try decode(WorkflowControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["list", "save", "delete", "run", "resume", "cancel"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知工作流指令 / unknown workflow verb: \(verb)")
            }
            let workflowId = (body.workflowId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let runId = (body.runId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard workflowId.count <= 80, runId.count <= 80 else {
                throw WEBConsoleError.badEngine("标识过长 / an identifier is too long")
            }
            if verb == "save" {
                guard body.definition != nil else {
                    throw WEBConsoleError.badEngine("缺少工作流定义 / definition is required")
                }
            } else if verb == "delete" || verb == "run" {
                guard !workflowId.isEmpty else {
                    throw WEBConsoleError.badEngine("workflowId 必填 / workflowId is required")
                }
            } else if verb == "resume" || verb == "cancel" {
                guard !runId.isEmpty else {
                    throw WEBConsoleError.badEngine("runId 必填 / runId is required")
                }
            }
            let agentId = (body.agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let fingerprint = (body.deviceFingerprint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lease = (body.leaseToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard agentId.count <= 80, fingerprint.count <= 128, lease.count <= 128 else {
                throw WEBConsoleError.badEngine("执行身份字段过长 / an execution identity field is too long")
            }
            let identityParts = [agentId, fingerprint, lease]
            let supplied = identityParts.filter { !$0.isEmpty }.count
            guard supplied == 0 || supplied == 3 else {
                throw WEBConsoleError.badEngine("执行身份需全部提供或全部留空 / the execution identity is all-or-nothing")
            }
            var limit = body.limit ?? 20
            limit = min(max(limit, 1), WorkflowCoordinator.reportRunLimit)
            return try json(await facade.workflowControl(WorkflowControlRequest(
                verb: verb,
                workflowId: workflowId.isEmpty ? nil : workflowId,
                runId: runId.isEmpty ? nil : runId,
                definition: body.definition,
                agentId: agentId.isEmpty ? nil : agentId,
                deviceFingerprint: fingerprint.isEmpty ? nil : fingerprint,
                leaseToken: lease.isEmpty ? nil : lease,
                limit: limit
            )))

        case ConsoleRoute.knowledgeControl:
            // P4-04 operator surface: list / createCollection / import /
            // importFolder / search / remove / erase. The store enforces every
            // cap again; this layer only normalises verbs and identifiers so a
            // malformed request dies before it reaches the ledger.
            let body: KnowledgeControlRequest = try decode(KnowledgeControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["list", "createcollection", "import", "importfolder",
                   "search", "remove", "erase"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知知识库指令 / unknown knowledge verb: \(verb)")
            }
            let collectionID = (body.collectionID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let documentID = (body.documentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard collectionID.count <= 64, documentID.count <= 64 else {
                throw WEBConsoleError.badEngine("标识过长 / an identifier is too long")
            }
            if ["createcollection", "import", "importfolder", "search"].contains(verb) {
                guard !collectionID.isEmpty else {
                    throw WEBConsoleError.badEngine("collectionID 必填 / collectionID is required")
                }
            }
            if verb == "remove" {
                guard !documentID.isEmpty else {
                    throw WEBConsoleError.badEngine("documentID 必填 / documentID is required")
                }
            }
            var limit = body.limit ?? KnowledgeLimits.defaultSearchLimit
            limit = min(max(limit, 1), KnowledgeLimits.maximumSearchLimit)
            return try json(await facade.knowledgeControl(KnowledgeControlRequest(
                verb: verb,
                collectionID: collectionID.isEmpty ? nil : collectionID,
                documentID: documentID.isEmpty ? nil : documentID,
                name: body.name,
                summary: body.summary,
                title: body.title,
                text: body.text,
                path: body.path,
                query: body.query,
                limit: limit
            )))

        case ConsoleRoute.knowledgeUpload:
            // Raw file bytes; the query names the target. The size gate is
            // repeated here so an oversized body is refused before the facade
            // ever touches the store or PDFKit.
            guard request.body.count <= KnowledgeLimits.maximumUploadBytes else {
                throw WEBConsoleError.badEngine(
                    "文件超过 \(KnowledgeLimits.maximumUploadBytes) 字节上限 / file exceeds the upload cap")
            }
            guard !request.body.isEmpty else { throw WEBConsoleError.emptyBody }
            let collectionID = (request.queryValue("collection") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let filename = (request.queryValue("filename") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !collectionID.isEmpty, !filename.isEmpty else {
                throw WEBConsoleError.badEngine("collection 与 filename 必填 / collection and filename are required")
            }
            guard collectionID.count <= 64, filename.count <= 255 else {
                throw WEBConsoleError.badEngine("标识过长 / an identifier is too long")
            }
            return try json(await facade.knowledgeUpload(
                collectionID: collectionID, filename: filename, data: request.body))

        case ConsoleRoute.notificationsControl:
            // P4-07: list / setenabled / mute / unmute / retention / clear /
            // test. The center enforces the caps again; this layer only
            // normalises the verb and the category so a malformed request dies
            // before the ledger. Delivery state is part of the answer — the
            // page must never infer "banner shown" from a 200.
            let body: NotificationControlRequest = try decode(NotificationControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["list", "setenabled", "mute", "unmute", "retention", "clear", "test"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知通知指令 / unknown notification verb: \(verb)")
            }
            let category = (body.category ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard category.count <= 40 else {
                throw WEBConsoleError.badEngine("类别过长 / the category is too long")
            }
            if verb == "setenabled" {
                guard body.enabled != nil else {
                    throw WEBConsoleError.badEngine("setenabled 需要 enabled / setenabled requires enabled")
                }
            }
            if verb == "mute" || verb == "unmute" {
                guard !category.isEmpty else {
                    throw WEBConsoleError.badEngine("类别必填 / category is required")
                }
            }
            if verb == "retention" {
                guard let days = body.days else {
                    throw WEBConsoleError.badEngine("retention 需要 days / retention requires days")
                }
                guard (NodeNotificationLimits.minimumRetentionDays...NodeNotificationLimits.maximumRetentionDays).contains(days) else {
                    throw WEBConsoleError.badEngine(
                        "保留天数需在 \(NodeNotificationLimits.minimumRetentionDays)–\(NodeNotificationLimits.maximumRetentionDays) 之间 / retention days out of range")
                }
            }
            var limit = body.limit ?? NodeNotificationLimits.defaultReportLimit
            limit = min(max(limit, 1), NodeNotificationLimits.maximumReportLimit)
            return try json(await facade.notificationsControl(NotificationControlRequest(
                verb: verb,
                enabled: body.enabled,
                category: category.isEmpty ? nil : category,
                days: body.days,
                limit: limit
            )))

        case ConsoleRoute.backupControl:
            // P4-08: list / verify / restore / erase. Restore and erase need an
            // explicit confirm — the service refuses without it, and the page
            // asks before sending. A snapshot name is length-capped here and
            // containment-checked in the service.
            let body: BackupControlRequest = try decode(BackupControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["list", "verify", "restore", "erase"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知备份指令 / unknown backup verb: \(verb)")
            }
            let snapshot = (body.snapshot ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard snapshot.count <= NodeBackupLimits.maximumNameLength else {
                throw WEBConsoleError.badEngine("快照名过长 / the snapshot name is too long")
            }
            if verb != "list" {
                guard !snapshot.isEmpty else {
                    throw WEBConsoleError.badEngine("快照名必填 / snapshot is required")
                }
            }
            if verb == "restore" || verb == "erase" {
                guard body.confirm == true else {
                    throw WEBConsoleError.badEngine("需显式确认 / confirm is required")
                }
            }
            return try json(await facade.backupControl(BackupControlRequest(
                verb: verb,
                snapshot: snapshot.isEmpty ? nil : snapshot,
                confirm: body.confirm
            )))

        case ConsoleRoute.backupCreate:
            // POST-only, no body: a snapshot is always written under a fresh
            // name, so there is nothing for the page to supply.
            return try json(await facade.backupCreate())

        case ConsoleRoute.metricsControl:
            // P4-09: status / reset. Reset zeroes persisted counters and says
            // so; nothing here can invent a number.
            let body: MetricsControlRequest = try decode(MetricsControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["status", "reset"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知指标指令 / unknown metrics verb: \(verb)")
            }
            return try json(await facade.metricsControl(MetricsControlRequest(verb: verb)))

        case ConsoleRoute.toolCatalog:
            // P4-10: developer metadata only. `list` reads the registered
            // catalog; `verify` replays the registration checks as a dry run.
            // Registration stays in-process and plugin execution stays blocked
            // (R-36) — there is deliberately no verb that enables either.
            let body: ToolCatalogRequest = try decode(ToolCatalogRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["list", "verify"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知开发者指令 / unknown developer verb: \(verb)")
            }
            if verb == "verify" {
                guard body.descriptor != nil else {
                    throw WEBConsoleError.badEngine("verify 需要 descriptor / verify requires a descriptor")
                }
            }
            return try json(await facade.toolCatalogControl(ToolCatalogRequest(
                verb: verb,
                descriptor: body.descriptor,
                limit: DeveloperToolCatalog.clampedLimit(body.limit))))

        case ConsoleRoute.hardwareBenchControl:
            // Console-only, loopback-only. The manager serialises runs, so two
            // clicks cannot pull two generation rounds out of the daemon at once.
            let body: HardwareBenchControlRequest = try decode(HardwareBenchControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["selfcheck", "check", "bench", "benchmark", "run"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知自检指令 / unknown benchmark verb: \(verb)")
            }
            let model = (body.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard model.count <= 120 else {
                throw WEBConsoleError.badEngine("模型引用过长 / the model reference is too long")
            }
            return try json(await facade.hardwareBenchControl(HardwareBenchControlRequest(
                verb: verb,
                model: model.isEmpty ? nil : model,
                includeBenchmark: body.includeBenchmark
            )))

        case ConsoleRoute.delistdControl:
            // Console-only. The verb list is fixed here so the page cannot invent
            // an action, and the path is length-capped before the connector sees
            // it. Nothing in this route can send anything: an outbound call is a
            // ledger proposal, approved only from the phone card.
            let body: WEBDelistdControlRequest = try decode(WEBDelistdControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["detect", "enable", "disable", "status"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知 Delistd 指令 / unknown Delistd verb: \(verb)")
            }
            let binaryPath = (body.binaryPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard binaryPath.count <= 512 else {
                throw WEBConsoleError.badEngine("路径过长 / the path is too long")
            }
            guard binaryPath.isEmpty || binaryPath.hasPrefix("/") else {
                throw WEBConsoleError.badEngine("路径必须是绝对路径 / the path must be absolute")
            }
            return try json(await facade.delistdControl(DelistdControlRequest(verb: verb, binaryPath: binaryPath)))

        case ConsoleRoute.cctvqlControl:
            // Console-only. The verb list is fixed here so the page cannot invent
            // an action, and every free-form value is length-capped before the
            // connector sees it. Captures, clips and PTZ never come through this
            // route: they are ledger proposals, approved only from the phone card.
            let body: WEBCctvqlControlRequest = try decode(WEBCctvqlControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["status", "detect", "configure", "enable", "disable", "revoke_cameras"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知视觉连接器指令 / unknown vision connector verb: \(verb)")
            }
            let binaryPath = (body.binaryPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let endpoint = (body.endpoint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let frigateURL = (body.frigateURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard binaryPath.count <= 512, endpoint.count <= 512, frigateURL.count <= 512 else {
                throw WEBConsoleError.badEngine("路径或地址过长 / a path or URL is too long")
            }
            guard binaryPath.isEmpty || binaryPath.hasPrefix("/") else {
                throw WEBConsoleError.badEngine("路径必须是绝对路径 / the path must be absolute")
            }
            if let cameras = body.cameras {
                guard cameras.count <= CctvQLConfig.maximumCameras,
                      cameras.allSatisfy({ CctvQLPolicy.normalisedCameraName($0) != nil }) else {
                    throw WEBConsoleError.badEngine("摄像头名称不合法或过多 / a camera name is malformed or there are too many")
                }
            }
            let camera = (body.camera ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard camera.isEmpty || CctvQLPolicy.normalisedCameraName(camera) != nil else {
                throw WEBConsoleError.badEngine("摄像头名称不合法 / the camera name is malformed")
            }
            return try json(await facade.cctvqlControl(CctvQLControlRequest(
                verb: verb,
                binaryPath: binaryPath.isEmpty ? nil : binaryPath,
                endpoint: endpoint.isEmpty ? nil : endpoint,
                frigateURL: frigateURL.isEmpty ? nil : frigateURL,
                cameras: body.cameras,
                allowPTZ: body.allowPTZ,
                camera: camera.isEmpty ? nil : camera
            )))

        case ConsoleRoute.externalIMControl:
            // Console-only. The verb list is fixed here so the page cannot invent
            // an action, and a credential is length-capped before the Keychain
            // sees it. There is no send verb: outbound bodies only become phone
            // approval cards, and the page never holds a receipt.
            let body: WEBExternalIMControlRequest = try decode(WEBExternalIMControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["status", "credential", "configure", "test", "enable", "disable", "revoke"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知外部 IM 指令 / unknown external IM verb: \(verb)")
            }
            let platformRaw = (body.platform ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard platformRaw.isEmpty || ExternalIMPlatform(rawValue: platformRaw) != nil else {
                throw WEBConsoleError.badEngine("未知平台 / unknown platform: \(platformRaw)")
            }
            if verb != "status" {
                guard !platformRaw.isEmpty else {
                    throw WEBConsoleError.badEngine("缺少平台 / platform is required")
                }
            }
            let kindRaw = (body.secretKind ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard kindRaw.isEmpty || ExternalIMSecretKind(rawValue: kindRaw) != nil else {
                throw WEBConsoleError.badEngine("未知凭据类型 / unknown secret kind: \(kindRaw)")
            }
            let secret = body.secret ?? ""
            if verb == "credential" {
                guard !secret.isEmpty, secret.utf8.count <= HubSecrets.maximumSecretLength,
                      !secret.contains("\n"), !secret.contains("\r"), !secret.contains("\0") else {
                    throw WEBConsoleError.badEngine("凭据为空、过长或含控制字符 / the credential is empty, too long or contains control characters")
                }
            }
            let accountID = (body.accountID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let agentID = (body.agentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let conversation = (body.defaultConversation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard accountID.count <= 64, agentID.count <= 20, conversation.count <= 128 else {
                throw WEBConsoleError.badEngine("账号、Agent 或会话标识过长 / an account, agent or conversation id is too long")
            }
            return try json(await facade.externalIMControl(ExternalIMControlRequest(
                verb: verb,
                platform: platformRaw.isEmpty ? nil : platformRaw,
                secretKind: kindRaw.isEmpty ? nil : kindRaw,
                secret: secret.isEmpty ? nil : secret,
                accountID: accountID.isEmpty ? nil : accountID,
                agentID: agentID.isEmpty ? nil : agentID,
                defaultConversation: conversation.isEmpty ? nil : conversation
            )))

        case ConsoleRoute.deviceRegistryControl:
            // Console-only. A permission change names one capability of one device;
            // a decision names one approval id and lets the node mint its own receipt.
            let body: WEBDeviceRegistryControlRequest = try decode(WEBDeviceRegistryControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["refresh", "permission", "revoke", "approve", "reject"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知设备目录指令 / unknown device registry verb: \(verb)")
            }
            let deviceID = (body.deviceID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let capability = (body.capability ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let permission = (body.permission ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let approvalID = (body.approvalID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard deviceID.count <= 80, capability.count <= 80 else {
                throw WEBConsoleError.badEngine("设备或能力标识过长 / device and capability ids are capped at 80 characters")
            }
            guard permission.isEmpty || DeviceCapabilityPermission(rawValue: permission) != nil else {
                throw WEBConsoleError.badEngine("未知权限值 / unknown permission: \(permission)")
            }
            if verb == "permission" {
                guard !deviceID.isEmpty, !capability.isEmpty, !permission.isEmpty else {
                    throw WEBConsoleError.badEngine("缺少设备、能力或权限 / device, capability and permission are required")
                }
            }
            if verb == "revoke" {
                guard !deviceID.isEmpty, !capability.isEmpty else {
                    throw WEBConsoleError.badEngine("缺少设备或能力 / device and capability are required")
                }
            }
            if verb == "approve" || verb == "reject" {
                guard PrivacyToolRoute.isSafeId(approvalID) else {
                    throw WEBConsoleError.badEngine("审批 ID 不合法 / the approval id is not valid")
                }
            }
            let registryControl = DeviceRegistryControlRequest(
                verb: verb,
                deviceID: deviceID.isEmpty ? nil : deviceID,
                capability: capability.isEmpty ? nil : capability,
                permission: permission.isEmpty ? nil : permission,
                approvalID: approvalID.isEmpty ? nil : approvalID
            )
            return try json(await facade.deviceRegistryControl(registryControl))

        case ConsoleRoute.resourcePolicyControl:
            // Console-only. The three lists are replaced as sent; every entry is
            // length- and shape-checked here so an owner typo cannot reach the
            // matcher as a truncated rule.
            let body: WEBResourcePolicyControlRequest = try decode(WEBResourcePolicyControlRequest.self, from: request)
            let verb = body.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["refresh", "update", "approve", "reject"].contains(verb) else {
                throw WEBConsoleError.badEngine("未知资源策略指令 / unknown resource policy verb: \(verb)")
            }
            let approvalID = (body.approvalID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if verb == "approve" || verb == "reject" {
                guard PrivacyToolRoute.isSafeId(approvalID) else {
                    throw WEBConsoleError.badEngine("审批 ID 不合法 / the approval id is not valid")
                }
            }
            let fileRoots = body.fileRoots.map { roots in
                roots.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            let prefixes = body.commandPrefixes.map { rows in
                rows.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            let domains = body.networkDomains.map { rows in
                rows.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            }
            guard (fileRoots?.count ?? 0) <= 16, (prefixes?.count ?? 0) <= 32, (domains?.count ?? 0) <= 64 else {
                throw WEBConsoleError.badEngine("白名单条目过多 / too many allowlist entries")
            }
            for root in fileRoots ?? [] {
                guard root.hasPrefix("/"), root.count <= 512, !root.contains("\0") else {
                    throw WEBConsoleError.badEngine("文件根目录必须是绝对路径 / each file root must be an absolute path")
                }
            }
            for prefix in prefixes ?? [] {
                guard !prefix.isEmpty, prefix.count <= 160, !prefix.contains("\n") else {
                    throw WEBConsoleError.badEngine("命令前缀为空或过长 / a command prefix is empty or too long")
                }
            }
            for domain in domains ?? [] {
                guard !domain.isEmpty, domain.count <= 253,
                      !domain.contains(where: { $0.isWhitespace }) else {
                    throw WEBConsoleError.badEngine("域名格式不合法 / a network domain is malformed")
                }
            }
            let policyControl = ResourcePolicyControlRequest(
                fileRoots: fileRoots,
                commandPrefixes: prefixes,
                networkDomains: domains,
                approvalID: approvalID.isEmpty ? nil : approvalID,
                verb: verb
            )
            return try json(await facade.resourcePolicyControl(policyControl))

        default:
            throw WEBConsoleError.notFound(path)
        }
    }

    /// One tool call: path shapes it, body argues it, the engine answers it.
    ///
    /// The body is read as a JSON object rather than into a DTO because the tool
    /// arguments are the assistant-facing contract (`startIso`, `durationMinutes`,
    /// `bookingRefId`…), and a missing key means "use the owner's saved preference"
    /// — a distinction a struct with defaults cannot express after decoding.
    private func routeTool(request: WEBHTTPRequest, path: String) async throws -> WEBHTTPResponse {
        guard var call = PrivacyToolRoute.parse(path: path, source: "bot-studio") else {
            throw WEBConsoleError.notFound(path)
        }
        if !request.body.isEmpty {
            guard let text = String(data: request.body, encoding: .utf8) else {
                throw WEBConsoleError.undecodableBody(typeName: "UTF-8 JSON object")
            }
            guard var fields = JSONValue.parse(text).objectValue else {
                throw WEBConsoleError.undecodableBody(typeName: "JSON object")
            }
            // A body may not re-point a decision at some other proposal: the id in
            // the path is the one the caller was handed, and this route is the only
            // place they can be told which one they are approving.
            if !call.id.isEmpty { fields["proposalId"] = .string(call.id) }
            call.payload = fields
        }
        let outcome = await facade.privacyTool(call)
        return response(Data(outcome.body.utf8), type: "application/json; charset=utf-8", status: outcome.status)
    }

    /// RFC 7230 §5.4 plus a rebinding guard. The listener is loopback-only, but
    /// a hostile page can still reach it by resolving its own name to 127.0.0.1;
    /// a browser then sends that name in `Host` (and its site in `Origin`).
    /// Both must be a loopback authority, and the check runs before the
    /// credential gate so a foreign authority never gets a 401 oracle.
    static func assertLocalAuthority(_ request: WEBHTTPRequest) throws {
        if let host = request.header("Host"), !host.isEmpty {
            guard isLoopbackAuthority(host) else {
                throw WEBConsoleError.foreignAuthority("Host: \(TextKit.truncate(host, to: 60))")
            }
        } else if request.version == "HTTP/1.1" {
            throw WEBConsoleError.malformedHeaders
        }
        if let origin = request.header("Origin"), !origin.isEmpty {
            guard isLoopbackOrigin(origin) else {
                throw WEBConsoleError.foreignAuthority("Origin: \(TextKit.truncate(origin, to: 60))")
            }
        }
    }

    /// `host[:port]` with a loopback name. IPv6 must be bracketed, as the Host
    /// grammar requires.
    static func isLoopbackAuthority(_ raw: String) -> Bool {
        var text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return false }
            let host = String(text[text.startIndex...close])
            let rest = text[text.index(after: close)...]
            guard rest.isEmpty || rest.hasPrefix(":") else { return false }
            if !rest.isEmpty {
                guard rest.dropFirst().allSatisfy(\.isNumber), !rest.dropFirst().isEmpty else { return false }
            }
            return host == "[::1]"
        }
        if let colon = text.lastIndex(of: ":") {
            let host = String(text[..<colon])
            let port = String(text[text.index(after: colon)...])
            guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return false }
            text = host
        }
        return text == "127.0.0.1" || text == "localhost"
    }

    static func isLoopbackOrigin(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        for scheme in ["http://", "https://"] where text.hasPrefix(scheme) {
            return isLoopbackAuthority(String(text.dropFirst(scheme.count)))
        }
        return false
    }

    /// Read routes answer `GET`/`HEAD`, mutation routes answer `POST`, nothing
    /// answers `OPTIONS`: the page is same-origin by construction, so a preflight
    /// can only come from somebody else's document, and the answer to that is no.
    /// Maps a pipeline refusal onto the console's status taxonomy. Security
    /// gates are 403, unsafe retries 409, engine faults 502 and a missing
    /// pipeline 503 — a caller can tell "you cannot" from "it broke".
    static func consoleError(for error: AgentPipelineError) -> WEBConsoleError {
        switch error {
        case let .unknownTool(detail), let .taskRefused(detail), let .toolRefused(detail),
             let .resultInvalid(detail), let .idempotencyConflict(detail):
            return .badEngine(detail)
        case let .leaseRefused(detail):
            return .leaseRefused(detail)
        case let .capabilityDenied(_, detail),
             let .approvalRefused(detail), let .approvalExpired(detail),
             let .approvalReplay(detail), let .ledgerReadOnly(detail):
            return .agentRefused(detail)
        case let .idempotencyRefused(detail), let .schedulingRefused(detail):
            return .agentConflict(detail)
        case let .engineUnavailable(detail):
            return .agentUnavailable(detail)
        case let .engineRefused(detail), let .executionTimedOut(detail), let .executionCancelled(detail):
            return .agentFailed(detail)
        }
    }

    /// Mesh refusals keep the typed error's class: security/permission gates
    /// answer 403, malformed or unknown requests 400, a missing runtime 503.
    static func meshError(_ failure: MeshSurfaceFailure) -> WEBConsoleError {
        switch failure {
        case let .unavailable(detail):
            return .meshUnavailable(detail)
        case let .refused(detail, category):
            switch category {
            case .permission, .securityViolation:
                return .meshRefused(detail)
            default:
                return .meshInvalid(detail)
            }
        }
    }

    /// The PAP surface follows the same taxonomy: a missing worker is 503, a
    /// refused envelope (signature, allow-list, callback policy) 403, and a
    /// malformed or unknown task 400.
    static func papError(_ failure: PAPSurfaceFailure) -> WEBConsoleError {
        switch failure {
        case let .unavailable(detail):
            return .papUnavailable(detail)
        case let .refused(detail, category):
            switch category {
            case .permission, .securityViolation:
                return .papRefused(detail)
            default:
                return .papInvalid(detail)
            }
        }
    }

    static func allows(_ method: String, for path: String) -> Bool {
        let readable: Set<String> = [
            ConsoleRoute.index, ConsoleRoute.snapshot, ConsoleRoute.events,
            ConsoleRoute.pairingQR, ConsoleRoute.health,
            // The mesh card is a cached-status poll; every mutating verb stays POST.
            ConsoleRoute.meshStatus,
            // The PAP capability and status cards are cached reads; task
            // reception and registration stay POST-only.
            ConsoleRoute.papCapabilities, ConsoleRoute.papStatus,
            // The unified runtime status card is a read; cancel and solo stay
            // POST-only because both spend runtime state.
            ConsoleRoute.runtimeStatus,
            // The signed-update card is a cached read; check, policy and force
            // stay POST-only because each changes updater state.
            ConsoleRoute.sparkleStatus,
            // The first-run card and its QR are cached reads; completing the
            // first run stays a POST-only owner action.
            ConsoleRoute.onboardingStatus, ConsoleRoute.onboardingQR,
            // POPOPX Channels: the owner snapshot, the signed feed, the link
            // QR and the media reads are GETs; control, receipts and proofs
            // stay POST-only because each writes channel state.
            ConsoleRoute.channelsSnapshot, ConsoleRoute.channelFeed,
            ConsoleRoute.channelLinkQR, ConsoleRoute.channelManifest,
            ConsoleRoute.channelSegment, ConsoleRoute.channelCover,
            // The self-hosted tipping panel snapshot is a read; every control
            // verb (including collection and order creation) stays POST-only.
            ConsoleRoute.tippingSnapshot,
            // The discovery card is the one capability read a navigation could legitimately
            // want, and it costs a cached answer. `/scan` stays POST-only: it waits.
            ConsoleRoute.discoveryCapabilities
        ]
        switch method {
        case "GET", "HEAD": return readable.contains(path)
        // Every tool is a POST: `availability` and `bookings` are reads, but they are
        // reads that cost an EventKit query, so they get the same method discipline
        // as the writes and no browser can trigger one with a navigation.
        case "POST": return path.hasPrefix(ConsoleRoute.toolPrefix)
            || (!readable.contains(path) && ConsoleRoute.all.contains(path))
        default: return false
        }
    }

    static func allowHeader(for path: String) -> String {
        let readable: Set<String> = [
            ConsoleRoute.index, ConsoleRoute.snapshot, ConsoleRoute.events,
            ConsoleRoute.pairingQR, ConsoleRoute.health, ConsoleRoute.meshStatus,
            ConsoleRoute.papCapabilities, ConsoleRoute.papStatus,
            ConsoleRoute.runtimeStatus,
            ConsoleRoute.sparkleStatus,
            ConsoleRoute.onboardingStatus, ConsoleRoute.onboardingQR,
            ConsoleRoute.channelsSnapshot, ConsoleRoute.channelFeed,
            ConsoleRoute.channelLinkQR, ConsoleRoute.channelManifest,
            ConsoleRoute.channelSegment, ConsoleRoute.channelCover,
            ConsoleRoute.tippingSnapshot,
            ConsoleRoute.discoveryCapabilities
        ]
        if path.hasPrefix(ConsoleRoute.toolPrefix) { return "POST" }
        return readable.contains(path) ? "GET, HEAD" : "POST"
    }

    // MARK: - Event stream

    private func openEvents(connection: WEBConnection, writer: WEBWriter) async throws {
        let headers: [(String, String)] = [
            ("Content-Type", "text/event-stream; charset=utf-8"),
            ("Cache-Control", "no-cache, no-transform"),
            ("Connection", "keep-alive"),
            ("X-Accel-Buffering", "no")
        ]
        // `retry:` before anything else so a dropped stream reconnects by itself;
        // the page layers exponential backoff on top for when the node is gone.
        try await writer.openStream(headers: headers, preamble: Data("retry: 3000\n\n".utf8))
        let channel = WEBSSEChannel(writer: writer, server: self, connection: connection)
        channels[channel.identifier] = channel
        await connection.track(channel)
        await channel.begin(facade: facade)
    }

    // MARK: - Token

    private func authorized(_ request: WEBHTTPRequest) -> Bool {
        guard !token.isEmpty else { return false }
        // `Digest.matches` is the model layer's constant-time comparison: a
        // loopback server is still a server, and a local process that can time
        // 32 bytes should not be able to read them one at a time.
        if Digest.matches(request.header(NodeWire.consoleTokenHeader) ?? "", token) { return true }
        if Digest.matches(request.queryValue(NodeWire.consoleTokenQuery) ?? "", token) { return true }
        // The browser's path: an HttpOnly session cookie minted by exchanging a
        // one-time code. Same single gate for page, API, SSE and images — the
        // comment below still holds, a cookie is not "localhost is special".
        return hasLiveSession(request)
    }

    // MARK: - Response builders

    private func json<T: Encodable>(_ value: T) throws -> WEBHTTPResponse {
        do {
            return response(try encoder.encode(value), type: "application/json; charset=utf-8", status: 200)
        } catch {
            throw WEBConsoleError.sendFailed("could not encode \(T.self)")
        }
    }

    /// The only way a body reaches the wire: security headers, `Content-Type`,
    /// `Content-Length` and `Cache-Control` are all stamped here.
    private func response(_ body: Data,
                          type: String,
                          status: Int,
                          length: Int? = nil,
                          extraHeaders: [(String, String)] = [],
                          nonce: String? = nil) -> WEBHTTPResponse {
        let payload = body
        var pairs = Self.securityHeaders(nonce: nonce ?? Self.makeNonce())
        pairs.append(("Cache-Control", "no-store"))
        pairs.append(("Content-Length", String(length ?? payload.count)))
        pairs.append(contentsOf: extraHeaders)
        return WEBHTTPResponse(status: status,
                               reason: Self.reason(for: status),
                               typeHeader: type,
                               headers: pairs,
                               body: payload)
    }

    func failure(_ error: WEBConsoleError, path: String, keepAlive: Bool) -> WEBHTTPResponse {
        let status = error.httpStatus
        let api = path.hasPrefix("/api/") || path.hasPrefix(ConsoleRoute.toolPrefix)
            || path.hasPrefix(ConsoleRoute.discoveryPrefix)
        var pairs = Self.securityHeaders(nonce: Self.makeNonce())
        pairs.append(("Cache-Control", "no-store"))
        if case .unsupportedMethod = error {
            pairs.append(("Allow", Self.allowHeader(for: path)))
        }
        if case let .rateLimited(retryAfter) = error {
            pairs.append(("Retry-After", String(retryAfter)))
        }
        // A malformed or oversized stream cannot be trusted to still be framed
        // correctly, and a 5xx means we are done with this socket anyway.
        pairs.append(("Connection", keepAlive && status < 500 ? "keep-alive" : "close"))
        let body: Data
        let type: String
        if api {
            body = NodeJSON.encodeLine(WEBErrorBody(error: error.clientMessage, status: status)) ?? Data("{}".utf8)
            type = "application/json; charset=utf-8"
        } else {
            body = Data(error.clientMessage.utf8)
            type = "text/plain; charset=utf-8"
        }
        pairs.append(("Content-Length", String(body.count)))
        return WEBHTTPResponse(status: status,
                               reason: Self.reason(for: status),
                               typeHeader: type,
                               headers: pairs,
                               body: body)
    }

    static func withoutBody(_ response: WEBHTTPResponse) -> WEBHTTPResponse {
        WEBHTTPResponse(status: response.status,
                        reason: response.reason,
                        typeHeader: response.typeHeader,
                        headers: response.headers,
                        body: nil)
    }

    /// Last word on `Connection`, so no route can accidentally promise keep-alive
    /// to a client that asked to hang up.
    static func stampingConnection(_ response: WEBHTTPResponse, keepAlive: Bool) -> WEBHTTPResponse {
        let pairs = response.headers.filter { $0.0.lowercased() != "connection" }
            + [("Connection", keepAlive ? "keep-alive" : "close")]
        return WEBHTTPResponse(status: response.status,
                               reason: response.reason,
                               typeHeader: response.typeHeader,
                               headers: pairs,
                               body: response.body)
    }

    private func decode<T: Decodable>(_ type: T.Type, from request: WEBHTTPRequest) throws -> T {
        guard !request.body.isEmpty else { throw WEBConsoleError.emptyBody }
        do {
            return try decoder.decode(type, from: request.body)
        } catch {
            throw WEBConsoleError.undecodableBody(typeName: String(describing: T.self))
        }
    }

    /// Keeps one QR request from asking CoreImage for an 8K bitmap.
    static func clampedPixelSize(_ raw: String?) -> Int {
        guard let text = raw, let value = Int(text) else { return 512 }
        return min(max(value, 128), 2048)
    }

    /// One required channel query parameter, whitespace-trimmed. The id
    /// grammar is the service's job (it refuses `[A-Za-z0-9_-]{1,64}` with a
    /// typed 400); this only refuses an absent or empty value.
    static func channelQuery(_ request: WEBHTTPRequest, _ name: String) -> String {
        let value = (request.queryValue(name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

    /// `/api/snapshot/` and `/api/snapshot` are the same route. Trailing slashes
    /// are the only rewrite: dot segments cannot match a literal, and there is no
    /// filesystem behind any of these strings.
    static func normalisedPath(from raw: String) -> String {
        var text = raw
        while text.count > 1, text.hasSuffix("/") {
            text.removeLast()
        }
        return text.isEmpty ? "/" : text
    }

    static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 302: return "Found"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 414: return "URI Too Long"
        case 416: return "Range Not Satisfiable"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    /// RFC 1123 `Date` header, built by hand. A shared `DateFormatter` would be a
    /// non-`Sendable` object living in a static, which is exactly the kind of
    /// thing this file refuses to do.
    static func dateHeader(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "GMT") ?? .gmt
        let parts = calendar.dateComponents([.weekday, .day, .month, .year, .hour, .minute, .second], from: date)
        let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let weekday = weekdays[min(6, max(0, (parts.weekday ?? 1) - 1))]
        let month = months[min(11, max(0, (parts.month ?? 1) - 1))]
        return String(format: "%@, %02d %@ %04d %02d:%02d:%02d GMT",
                      weekday, parts.day ?? 1, month, parts.year ?? 1970,
                      parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    // MARK: - Payload documents

    /// Local `GET /api/health` body: the console's own liveness. The snapshot is
    /// the document of record for anything about the node; `diagnostics` is the
    /// P1-07 redacted projection of it (see `NodeHealthMonitor`).
    /// R-55: the console security audit (`logs/console-security.jsonl`) write
    /// health. `failures` counts rows that never reached disk since launch;
    /// `state` is `degraded` from the first failure on, so the console banner
    /// and the doctor probe key off one field.
    public struct WEBConsoleSecurityAudit: Codable, Sendable {
        public let failures: Int
        public let lastError: String
        public let state: String
    }

    public struct WEBHealth: Codable, Sendable {
        public let ok: Bool
        public let service: String
        public let version: String
        public let node: String
        public let consolePort: UInt16
        public let loopback: Bool
        public let viewers: Int
        public let uptimeSeconds: Int
        public let serverTime: Date
        public let diagnostics: NodeHealthReport
        /// R-51: the assembled runtime's snapshot (lifecycle, mode, audit chain,
        /// revocation propagation); nil when this build has no mesh runtime.
        public let mesh: MeshRuntimeStatus?
        /// R-55: security-audit write health; nil when no sink is assembled.
        public let consoleSecurity: WEBConsoleSecurityAudit?
    }

    public struct WEBStatus: Codable, Sendable {
        public let ok: Bool
        public let detail: String
    }

    /// P4-05 install/cancel ack: the installer's post-request state. `ok` is
    /// derived per verb in the route (start: something is running; cancel: a
    /// running job was asked to stop), never a fixed true.
    struct WEBInstallStatusResponse: Codable, Sendable {
        let ok: Bool
        let phase: String
        let running: Bool
        let progress: Double
    }

    /// `POST /api/pairing/revoke` — `ok` repeats whether this call actually
    /// revoked a live, persisted device; the detail is the anonymised key.
    struct WEBPairingRevokeResponse: Codable, Sendable {
        let ok: Bool
        let detail: String
    }

    /// `POST /api/config/import` — enough for the card to settle without a
    /// second round trip. Deliberately does not echo the settings document: the
    /// local secret was preserved, not re-sent, and nothing here needs it back.
    struct WEBConfigurationImportResponse: Codable, Sendable {
        let ok: Bool
        let revision: Int
        let preservedLocalSecrets: [String]
        let warnings: [String]
    }

    struct WEBErrorBody: Codable {
        let error: String
        let status: Int
    }

    struct WEBRevokeRequest: Codable { let publicKey: String }
    struct WEBEngineToggleRequest: Codable { let kind: String; let enabled: Bool }
    struct WEBEngineInvokeRequest: Codable {
        let kind: String
        let action: String
        let payload: [String: JSONValue]?
        /// Present only when an external Agent Host calls. A presented lease is a
        /// hard gate (403 on expiry, revocation or an out-of-scope engine).
        let lease: String?
        /// The caller's own execution id; supplying it is what makes the run
        /// addressable by `/api/engine/cancel` later.
        let executionId: String?
    }

    struct WEBEngineCancelRequest: Codable { let executionId: String }
    struct WEBEngineCancelResponse: Encodable {
        let ok: Bool
        let outcome: String
        let detail: String
    }
    struct WEBCommandRequest: Codable { let text: String }
    struct WEBPrivacyAuthorizeResponse: Encodable {
        let ok: Bool
        let detail: String
        let privacy: PrivacyBridgeSnapshot
    }
    struct WEBPrivacyDecisionRequest: Codable {
        let domain: String
        let id: String
        let verb: String
    }
    struct WEBPrivacyDecisionResponse: Encodable {
        let ok: Bool
        let detail: String
        /// The engine's own HTTP-shaped verdict, kept so the panel can tell a stale
        /// proposal (409) apart from a refused one (403) without parsing prose.
        let status: Int
        let privacy: PrivacyBridgeSnapshot
    }
    /// The credential POST body. `secret` is intentionally the only field with no
    /// counterpart in any response or log line: this route's whole contract is that a
    /// value goes in and a *reference* comes out.
    struct WEBHubCredentialRequest: Codable {
        let bridge: String
        let serverId: String
        let secret: String
    }
    struct WEBHubCredentialResponse: Encodable {
        let ok: Bool
        let detail: String
        /// The Keychain reference, never the value. `nil` on a refusal.
        let reference: String?
        let status: Int
    }

    /// `POST /api/update/decision` — only the two owner verbs. `check` takes no
    /// body: there is nothing for the page to choose.
    struct WEBUpdateDecisionRequest: Codable { let verb: String }

    /// `POST /api/update/sparkle/policy` — the raw policy string. The route
    /// validates it against `UpdatePolicy` before the facade sees it.
    struct WEBSparklePolicyRequest: Codable { let policy: String }

    /// `POST /api/runtime/cancel` — the runtime task id plus an optional note
    /// that is kept as the cancellation reason.
    struct WEBRuntimeCancelRequest: Codable {
        let taskID: String
        let reason: String?
    }

    /// `POST /api/runtime/solo` — the natural-language plan. The planner and
    /// the pipeline validate it; the route only carries it.
    struct WEBRuntimeSoloRequest: Codable { let plan: String }

    /// `POST /api/channels/receipt` — the channel, the subscriber's Ed25519
    /// public key (as typed at follow time) and the v2 receipt token or JSON
    /// document. The receipt text is handed to the verifier verbatim and never
    /// echoed; the answer carries the term and envelopes only.
    struct WEBChannelReceiptRequest: Codable {
        let channel: String
        let subscriber: String
        let receipt: String
    }

    /// `POST /api/godseye/control` — one card action. The verb is checked against
    /// the bridge's own list here and again inside `control`, so an unknown action
    /// dies at the route boundary.
    struct WEBAssistantControlRequest: Codable { let verb: String }
    struct WEBAssistantDecisionRequest: Codable { let id: String; let verb: String }
    /// The secret is decoded only to be handed to the store; no response carries it.
    struct WEBAssistantMailCredentialRequest: Codable { let kind: String; let secret: String }
    struct WEBAssistantHistoryRequest: Codable { let query: String }
    struct WEBWatchdogControlRequest: Codable { let verb: String }
    struct WEBModelControlRequest: Codable {
        let verb: String
        /// Optional on purpose: `cancel`/`status`/the lightweight switch carry no model.
        let model: String?
    }
    /// The compute card's control body: a fixed verb plus only the fields that
    /// verb needs. Unknown fields are ignored by the decoder; unknown verbs are
    /// refused before the manager sees the request.
    struct WEBComputeControlRequest: Codable {
        let verb: String
        let taskID: String?
        let enabled: Bool?
        let profile: String?
        let retention: String?
    }
    /// The Delistd card's control body: one fixed verb and, for `enable`, an
    /// optional absolute path that the connector validates like any other.
    struct WEBDelistdControlRequest: Codable {
        let verb: String
        let binaryPath: String?
    }
    /// The vision card's control body. `configure`/`enable` may carry any subset
    /// of the policy fields; `revoke_cameras` names one camera or leaves it nil
    /// to remove the whole allowlist.
    struct WEBCctvqlControlRequest: Codable {
        let verb: String
        let binaryPath: String?
        let endpoint: String?
        let frigateURL: String?
        let cameras: [String]?
        let allowPTZ: Bool?
        let camera: String?
    }
    /// The external-IM card's control body. A credential names one platform and
    /// one secret kind; `configure`/`enable` may carry the non-secret fields.
    /// No field ever carries a receipt: sending is a phone-card flow.
    struct WEBExternalIMControlRequest: Codable {
        let verb: String
        let platform: String?
        let secretKind: String?
        let secret: String?
        let accountID: String?
        let agentID: String?
        let defaultConversation: String?
    }
    /// The governance card's two bodies. Registry clicks name one device and one
    /// capability; policy saves replace the three lists as sent (nil leaves a list
    /// untouched). Neither carries a receipt: the node mints its own.
    struct WEBDeviceRegistryControlRequest: Codable {
        let verb: String
        let deviceID: String?
        let capability: String?
        let permission: String?
        let approvalID: String?
    }
    struct WEBResourcePolicyControlRequest: Codable {
        let verb: String
        let fileRoots: [String]?
        let commandPrefixes: [String]?
        let networkDomains: [String]?
        let approvalID: String?
    }

    struct WEBGodsEyeControlRequest: Codable { let verb: String }

    /// `POST /api/godseye/credential` — the value goes in, a reference comes out.
    /// The source id is one of the fixed `GodsEyeDataSource` raw values.
    struct WEBGodsEyeCredentialRequest: Codable {
        let source: String
        let secret: String
    }
    struct WEBGodsEyeCredentialResponse: Encodable {
        let ok: Bool
        let detail: String
        let reference: String?
        let status: Int
    }

    // MARK: - Dispatch outcome

    enum WEBDispatch: Sendable {
        case response(WEBHTTPResponse)
        /// The socket is an event stream now; the read pump stands down.
        case stream
        /// Nothing to write (cancelled mid-route).
        case nothing
    }

    // MARK: - Incremental parser

    /// One event produced by `WEBWireParser`: a whole request, or the error that
    /// ended this connection.
    enum WEBWireEvent: Sendable {
        case request(WEBHTTPRequest)
        case failure(WEBConsoleError)
    }

    /// Incremental HTTP/1.1 request reader.
    ///
    /// `NWConnection.receive` hands back whatever the kernel happens to hold:
    /// half a request line, three pipelined requests in one read, or byte 4 096
    /// of a 6 MB settings document. This parser therefore owns a buffer plus an
    /// explicit phase and emits a request only once both the head terminator and
    /// `Content-Length` bytes have arrived — one read is never assumed to equal
    /// one request. Every bad input becomes a `WEBWireEvent.failure` value and a
    /// `close`, because a protocol violation desynchronises the stream: there is
    /// no `fatalError` and no precondition in this type, since the input is
    /// untrusted by definition.
    struct WEBWireParser {
        enum Phase {
            case head
            case body
            case dead
        }

        /// The parsed head, held across reads until the body lands.
        private struct Head {
            var method: String
            var target: String
            var path: String
            var query: [URLQueryItem]
            var version: String
            var headers: [String: String]
            var keepAlive: Bool
            var contentLength: Int
        }

        static let headEnd = Data([13, 10, 13, 10])

        private var buffer = Data()
        private var phase: Phase = .head
        private var pending: Head?
        private var expected = 0

        let bodyLimit: Int
        let headLimit: Int
        let targetLimit: Int
        let headerLimit: Int

        init(bodyLimit: Int = LocalWebConsoleServer.maxBodyBytes,
             headLimit: Int = LocalWebConsoleServer.maxHeadBytes,
             targetLimit: Int = LocalWebConsoleServer.maxTargetBytes,
             headerLimit: Int = LocalWebConsoleServer.maxHeaderCount) {
            self.bodyLimit = bodyLimit
            self.headLimit = headLimit
            self.targetLimit = targetLimit
            self.headerLimit = headerLimit
        }

        var isDead: Bool { phase == .dead }

        /// Feeds one TCP segment and returns every message it completed.
        mutating func feed(_ data: Data) -> [WEBWireEvent] {
            var events: [WEBWireEvent] = []
            guard phase != .dead else { return events }
            buffer.append(data)
            while phase != .dead {
                if phase == .head {
                    guard let end = buffer.firstRange(of: Self.headEnd) else {
                        if buffer.count > headLimit {
                            events.append(.failure(.oversizedHead(limitBytes: headLimit)))
                            phase = .dead
                        }
                        return events
                    }
                    let raw = buffer.subdata(in: buffer.startIndex..<end.lowerBound)
                    buffer.removeSubrange(buffer.startIndex..<end.upperBound)
                    rebalance()
                    do {
                        let parsed = try parseHead(raw)
                        if parsed.contentLength == 0 {
                            events.append(.request(Self.message(parsed, body: Data())))
                        } else {
                            pending = parsed
                            expected = parsed.contentLength
                            phase = .body
                        }
                    } catch let error as WEBConsoleError {
                        events.append(.failure(error))
                        phase = .dead
                        return events
                    } catch {
                        events.append(.failure(.malformedHeaders))
                        phase = .dead
                        return events
                    }
                } else {
                    guard let parsed = pending else {
                        phase = .dead
                        return events
                    }
                    guard buffer.count >= expected else { return events }
                    let start = buffer.startIndex
                    let body = buffer.subdata(in: start..<(start + expected))
                    buffer.removeSubrange(start..<(start + expected))
                    rebalance()
                    pending = nil
                    expected = 0
                    phase = .head
                    events.append(.request(Self.message(parsed, body: body)))
                }
            }
            return events
        }

        /// `Data` slices keep their original index space, so normalising after
        /// every removal keeps the `startIndex + count` arithmetic above honest.
        private mutating func rebalance() {
            if buffer.isEmpty {
                buffer.removeAll(keepingCapacity: true)
            } else if buffer.startIndex != 0 {
                buffer = Data(buffer)
            }
        }

        private func parseHead(_ data: Data) throws -> Head {
            guard let text = String(data: data, encoding: .utf8) else {
                throw WEBConsoleError.malformedHeaders
            }
            var lines = text.components(separatedBy: "\r\n")
            guard let requestLine = lines.first, !requestLine.isEmpty else {
                throw WEBConsoleError.malformedHeaders
            }
            lines.removeFirst()
            let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { throw WEBConsoleError.malformedHeaders }
            let method = String(parts[0]).uppercased()
            let target = String(parts[1])
            let version = String(parts[2]).uppercased()
            guard !method.isEmpty, method.allSatisfy({ $0.isLetter }) else {
                throw WEBConsoleError.malformedHeaders
            }
            guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
                throw WEBConsoleError.malformedHeaders
            }
            guard target.utf8.count <= targetLimit else {
                throw WEBConsoleError.targetTooLong(limitBytes: targetLimit)
            }
            guard target.hasPrefix("/"), !target.hasPrefix("//") else {
                // Origin-form only: no absolute-form proxy targets, no
                // authority-form, and `//host/` cannot become an open redirect.
                throw WEBConsoleError.malformedHeaders
            }

            var headers: [String: String] = [:]
            var count = 0
            for line in lines {
                if line.isEmpty { continue }
                guard let colon = line.firstIndex(of: ":") else {
                    throw WEBConsoleError.malformedHeaders
                }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !name.contains(" ") else {
                    throw WEBConsoleError.malformedHeaders
                }
                count += 1
                if count > headerLimit { throw WEBConsoleError.oversizedHead(limitBytes: headLimit) }
                // Duplicate headers fold into one comma list; `Content-Length`
                // consistency is checked after the fold.
                headers[name] = headers[name].map { $0 + ", " + value } ?? value
            }

            if let encoding = headers["transfer-encoding"], !encoding.isEmpty {
                // Chunked bodies would need a second state machine, and no client
                // of this console needs one. Say so instead of guessing.
                throw WEBConsoleError.unsupportedEncoding(encoding)
            }

            var length = 0
            if let declared = headers["content-length"] {
                let values = declared.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard let first = values.first, let parsed = Int(first), parsed >= 0 else {
                    throw WEBConsoleError.malformedHeaders
                }
                guard values.allSatisfy({ Int($0) == parsed }) else {
                    // Two different Content-Length values is request smuggling.
                    throw WEBConsoleError.malformedHeaders
                }
                guard parsed <= bodyLimit else {
                    // Refused at the head: the bytes are never buffered.
                    throw WEBConsoleError.payloadTooLarge(limitBytes: bodyLimit, neededBytes: parsed)
                }
                length = parsed
            } else if Self.methodMayCarryBody(method) {
                throw WEBConsoleError.missingContentLength
            }

            let connection = (headers["connection"] ?? "").lowercased()
            var keepAlive = version == "HTTP/1.1"
            if connection.contains("close") { keepAlive = false }
            if connection.contains("keep-alive") { keepAlive = true }

            let split = Self.split(target)
            return Head(method: method,
                        target: target,
                        path: split.path,
                        query: split.query,
                        version: version,
                        headers: headers,
                        keepAlive: keepAlive,
                        contentLength: length)
        }

        private static func message(_ head: Head, body: Data) -> WEBHTTPRequest {
            WEBHTTPRequest(method: head.method,
                           target: head.target,
                           path: head.path,
                           query: head.query,
                           version: head.version,
                           headers: head.headers,
                           body: body,
                           keepAliveWanted: head.keepAlive)
        }

        static func methodMayCarryBody(_ method: String) -> Bool {
            method == "POST" || method == "PUT" || method == "PATCH"
        }

        static func split(_ target: String) -> (path: String, query: [URLQueryItem]) {
            guard let mark = target.firstIndex(of: "?") else { return (target, []) }
            let path = String(target[..<mark])
            let remainder = String(target[target.index(after: mark)...])
            var items: [URLQueryItem] = []
            for pair in remainder.split(separator: "&", omittingEmptySubsequences: true) {
                let pieces = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let rawName = String(pieces[0])
                let rawValue = pieces.count > 1 ? String(pieces[1]) : ""
                items.append(URLQueryItem(name: rawName.removingPercentEncoding ?? rawName,
                                         value: rawValue.isEmpty ? "" : (rawValue.removingPercentEncoding ?? rawValue)))
            }
            return (path, items)
        }
    }

    // MARK: - Write side

    /// The write side of one connection.
    ///
    /// Exactly one `NWConnection.send` is in flight per socket and the un-acked
    /// backlog is capped, so a viewer that stops reading cannot grow the node's
    /// memory. `sendFrame` waits until the kernel has taken the bytes, which is
    /// what gives an event stream real back-pressure instead of an unbounded
    /// queue; a caller that hits the cap gets an error and uses it to drop that
    /// one client rather than stall the pool.
    actor WEBWriter {
        static let backlogLimit = 16 * 1_024 * 1_024

        private let connection: NWConnection
        private var queued: [Data] = []
        private var backlog = 0
        private var writing = false
        private var streaming = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var closed = false

        init(connection: NWConnection) {
            self.connection = connection
        }

        var isClosed: Bool { closed }
        var isStreaming: Bool { streaming }

        /// A complete response: status line, headers, body.
        ///
        /// A keep-alive socket carries several of these, one per request, and the
        /// actor queues a whole response in one step, so two replies can never
        /// interleave head over body. Only an event stream ends the conversation:
        /// once the socket is `text/event-stream` no further response head is legal.
        func send(_ response: WEBHTTPResponse) throws {
            guard !closed, !streaming else { throw WEBConsoleError.writerClosed }
            let chunks = Self.bytes(for: response)
            try enqueue(chunks, bytes: chunks.reduce(0) { $0 + $1.count })
        }

        /// Switches the socket to `text/event-stream`.
        func openStream(headers: [(String, String)], preamble: Data) throws {
            guard !closed, !streaming else { throw WEBConsoleError.writerClosed }
            streaming = true
            let provided = Set(headers.map { $0.0.lowercased() })
            var head = "HTTP/1.1 200 OK\r\n"
            for (name, value) in headers {
                head += "\(name): \(value)\r\n"
            }
            for (name, value) in LocalWebConsoleServer.securityHeaders(nonce: LocalWebConsoleServer.makeNonce()) where !provided.contains(name.lowercased()) {
                head += "\(name): \(value)\r\n"
            }
            // No `Content-Length`, no `Transfer-Encoding`: a stream that simply
            // stays open is exactly how Server-Sent Events is specified.
            head += "Date: \(LocalWebConsoleServer.dateHeader(Date()))\r\n"
            head += "Server: popopx-node-console/1\r\n"
            head += "\r\n"
            let prefix = Data(head.utf8)
            try enqueue([prefix, preamble], bytes: prefix.count + preamble.count)
        }

        /// Writes one SSE frame and waits for the kernel to take it.
        func sendFrame(_ frame: Data) async throws {
            guard streaming, !closed else { throw WEBConsoleError.writerClosed }
            try enqueue([frame], bytes: frame.count)
            if writing || backlog > 0 {
                await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                    waiters.append(waiter)
                }
            }
            guard !closed else { throw WEBConsoleError.writerClosed }
        }

        func close() {
            guard !closed else { return }
            closed = true
            queued.removeAll(keepingCapacity: false)
            backlog = 0
            releaseWaiters()
        }

        /// Drains what is already queued, then closes.
        ///
        /// The socket is cancelled by the connection actor right after this
        /// returns, and `NWConnection.cancel` discards bytes the kernel has not
        /// taken yet. Without this handoff a `Connection: close` response can be
        /// replaced by a reset, which is how a client ends up with a clean
        /// end-of-stream and no reply at all.
        func finish() async {
            guard !closed else { return }
            while writing || !queued.isEmpty {
                await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                    waiters.append(waiter)
                }
                if closed { return }
            }
            close()
        }

        // MARK: plumbing

        private func enqueue(_ chunks: [Data], bytes: Int) throws {
            guard !closed else { throw WEBConsoleError.writerClosed }
            guard backlog + bytes <= Self.backlogLimit else {
                throw WEBConsoleError.sendFailed("write backlog over \(Self.backlogLimit) bytes")
            }
            queued.append(contentsOf: chunks)
            backlog += bytes
            drain()
        }

        private func drain() {
            guard !writing, !closed, !queued.isEmpty else { return }
            let payload = queued.reduce(into: Data()) { $0.append($1) }
            queued.removeAll(keepingCapacity: true)
            let bytes = payload.count
            writing = true
            connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                // Only a `String` crosses the isolation boundary: `NWError` is a
                // struct from an external module and is not annotated `Sendable`.
                let failure = error.map { $0.localizedDescription }
                guard let self else { return }
                Task { await self.settled(failure, bytes: bytes) }
            })
        }

        private func settled(_ failure: String?, bytes: Int) {
            writing = false
            backlog = max(0, backlog - bytes)
            if failure != nil {
                // A failed write is a dead client. Record it, wake anyone waiting
                // on this socket and let the connection actor do the closing.
                closed = true
                queued.removeAll(keepingCapacity: false)
                backlog = 0
                releaseWaiters()
                connection.cancel()
                return
            }
            if queued.isEmpty {
                releaseWaiters()
            } else {
                drain()
            }
        }

        private func releaseWaiters() {
            let pending = waiters
            waiters.removeAll(keepingCapacity: false)
            for waiter in pending { waiter.resume() }
        }

        /// Serialises a response. `Content-Type` comes from the envelope so no
        /// route can contradict itself about what its body is.
        static func bytes(for response: WEBHTTPResponse) -> [Data] {
            var head = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
            for (name, value) in response.headers where name != "Transfer-Encoding" {
                head += "\(name): \(value)\r\n"
            }
            if let type = response.typeHeader {
                head += "Content-Type: \(type)\r\n"
            }
            head += "Date: \(LocalWebConsoleServer.dateHeader(Date()))\r\n"
            head += "Server: popopx-node-console/1\r\n"
            head += "\r\n"
            var chunks = [Data(head.utf8)]
            if let body = response.body, !response.suppressBody {
                chunks.append(body)
            }
            return chunks
        }
    }

    // MARK: - Connection

    /// One accepted socket: read pump, parser, dispatcher, teardown.
    actor WEBConnection {
        static let readLength = 64 * 1_024
        static let idleNanoseconds = UInt64(75 * 1_000_000_000)

        let identifier = UUID()
        private let connection: NWConnection
        private let server: LocalWebConsoleServer
        private let writer: WEBWriter
        private var parser = WEBWireParser()
        private var channels: [WEBSSEChannel] = []
        private var streamWaiters: [CheckedContinuation<Void, Never>] = []
        private var watchdog: Task<Void, Never>?
        private var open = true
        private var streaming = false
        private var tornDown = false

        init(connection: NWConnection, server: LocalWebConsoleServer) {
            self.connection = connection
            self.server = server
            self.writer = WEBWriter(connection: connection)
        }

        func begin() {
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                Task { await self.observe(state) }
            }
            connection.start(queue: LocalWebConsoleServer.workQueue)
            Task { await self.pump() }
        }

        /// Asks for this socket's teardown (`stop()` path).
        func shutdown() async {
            await teardown()
        }

        func track(_ channel: WEBSSEChannel) {
            channels.append(channel)
        }

        func streamEnded(_ identifier: UUID) {
            channels.removeAll { $0.identifier == identifier }
            if channels.isEmpty { releaseStreamWaiters() }
        }

        /// Wakes the parked read pump once this socket carries no event pipe.
        private func releaseStreamWaiters() {
            guard !streamWaiters.isEmpty else { return }
            let waiting = streamWaiters
            streamWaiters.removeAll(keepingCapacity: false)
            for waiter in waiting { waiter.resume() }
        }

        // MARK: read pump

        private func pump() async {
            while open, !streaming {
                let data: Data
                do {
                    data = try await receive()
                } catch {
                    break
                }
                cancelWatchdog()
                if data.isEmpty { break }
                for event in parser.feed(data) {
                    switch event {
                    case .request(let request):
                        let keepAlive = request.keepAliveWanted
                        let outcome = await server.serve(request, on: self, writer: writer)
                        switch outcome {
                        case .response(let response):
                            do {
                                try await writer.send(response)
                            } catch {
                                open = false
                            }
                            if !keepAlive { open = false }
                        case .stream:
                            // This socket is a one-way event pipe now; the page
                            // opens separate connections for its fetches.
                            streaming = true
                        case .nothing:
                            open = false
                        }
                    case .failure(let error):
                        let response = await server.failure(error, path: "/", keepAlive: false)
                        try? await writer.send(response)
                        open = false
                    }
                    if !open || streaming { break }
                }
            }
            if streaming {
                // An event pipe has no further reads, but the pump is the only task
                // that decides when the socket is let go. Falling into `teardown()`
                // the moment `streaming` was set cancelled the channel that
                // `openEvents` had just built, so the browser received the `retry:`
                // preamble and an immediate end of stream — which is what the page
                // reports as a broken live channel. Park until the last channel on
                // this socket says it is done.
                while !channels.isEmpty {
                    await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                        streamWaiters.append(waiter)
                    }
                }
            }
            await teardown()
        }

        /// One read. `minimumIncompleteLength: 1` means "whatever is there", so a
        /// request may arrive over dozens of calls and several requests may arrive
        /// in one — which is why the parser, not this method, decides what a
        /// request is.
        private func receive() async throws -> Data {
            guard open else { throw WEBConsoleError.connectionClosed }
            armWatchdog()
            let socket = connection
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
                    socket.receive(minimumIncompleteLength: 1, maximumLength: Self.readLength) { data, _, _, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume(returning: data ?? Data())
                        }
                    }
                }
            } onCancel: {
                socket.cancel()
            }
        }

        private func armWatchdog() {
            watchdog?.cancel()
            let socket = connection
            watchdog = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: Self.idleNanoseconds)
                } catch {
                    return
                }
                guard let self else { return }
                await self.timedOut(socket)
            }
        }

        private func timedOut(_ socket: NWConnection) {
            // A client that sent half a request and walked away is the cheapest
            // denial of service there is. The budget is 75 idle seconds.
            socket.cancel()
        }

        private func cancelWatchdog() {
            watchdog?.cancel()
            watchdog = nil
        }

        private func observe(_ state: NWConnection.State) async {
            switch state {
            case .ready, .setup, .preparing, .waiting:
                break
            case .failed, .cancelled:
                await teardown()
            @unknown default:
                break
            }
        }

        /// Single teardown path. Cancelling the socket releases the pending read,
        /// which ends the pump, which lands here; `tornDown` makes the re-entry
        /// harmless, and every owned subscription is closed exactly once.
        private func teardown() async {
            guard !tornDown else { return }
            tornDown = true
            open = false
            cancelWatchdog()
            let live = channels
            channels.removeAll(keepingCapacity: false)
            for channel in live { await channel.close() }
            await writer.finish()
            connection.cancel()
            await server.connectionEnded(identifier)
        }
    }

    // MARK: - Event stream

    /// Owns exactly one browser `EventSource` subscription.
    ///
    /// Teardown is the delicate part, so it is done twice on purpose.
    /// `ConsoleEventHub` frees a subscriber slot in the `onTermination` handler of
    /// *its* continuation, which runs when the consumer stops pulling. This type
    /// guarantees that happens: (1) the forwarder task below is the sole consumer
    /// of `facade.events()`, and cancelling it ends its `for await` loop and drops
    /// the hub's iterator, firing `onTermination`; and (2) `close()` also
    /// `finish`es the relay stream this channel owns, which releases the pump.
    /// `close()` is idempotent and runs on write failure, on back-pressure, on
    /// socket cancel, on `stop()` — so a continuation can never outlive the socket
    /// that created it. The relay is bounded, and a `.dropped` yield is treated as
    /// a dead viewer rather than an excuse to grow memory.
    actor WEBSSEChannel {
        static let pendingLimit = 64
        static let tickNanoseconds = UInt64(max(1, Int(NodeWire.heartbeatInterval)) * 1_000_000_000)
        static let pingFrame = Data(": ppx heartbeat\n\n".utf8)

        let identifier = UUID()
        private let writer: WEBWriter
        private let server: LocalWebConsoleServer
        private let connection: WEBConnection
        private var relay: AsyncStream<ConsoleEvent>.Continuation?
        private var tasks: [Task<Void, Never>] = []
        private var closed = false

        init(writer: WEBWriter, server: LocalWebConsoleServer, connection: WEBConnection) {
            self.writer = writer
            self.server = server
            self.connection = connection
        }

        func begin(facade: any NodeConsoleFacade) {
            guard !closed else { return }
            let pipe = AsyncStream<ConsoleEvent>.makeStream(
                bufferingPolicy: .bufferingNewest(Self.pendingLimit)
            )
            relay = pipe.continuation
            let continuation = pipe.continuation
            let stream = pipe.stream
            let writer = self.writer
            let server = self.server
            let connection = self.connection
            let identifier = self.identifier

            // facade stream → bounded relay, so a `finish()` is always in our hands.
            tasks.append(Task {
                for await event in facade.events() {
                    switch continuation.yield(event) {
                    case .enqueued:
                        continue
                    case .dropped:
                        await server.streamDropped(identifier, reason: "back-pressure")
                        continuation.finish()
                        return
                    case .terminated:
                        return
                    @unknown default:
                        continuation.finish()
                        return
                    }
                }
                continuation.finish()
            })

            // relay → socket. One task per viewer: a stalled browser costs this
            // task and nothing else, and the pool keeps serving fetches.
            tasks.append(Task {
                var iterator = stream.makeAsyncIterator()
                while !Task.isCancelled {
                    guard let event = await iterator.next() else { break }
                    do {
                        try await writer.sendFrame(Self.frame(for: event))
                    } catch {
                        break
                    }
                }
                await connection.streamEnded(identifier)
                await server.streamEnded(identifier)
            })

            // A comment frame on the heartbeat interval proves the pipe is alive
            // to the browser, to any proxy in front of it, and to us.
            tasks.append(Task {
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(nanoseconds: Self.tickNanoseconds)
                    } catch {
                        return
                    }
                    do {
                        try await writer.sendFrame(Self.pingFrame)
                    } catch {
                        return
                    }
                }
            })
        }

        func close() {
            guard !closed else { return }
            closed = true
            let live = tasks
            tasks.removeAll(keepingCapacity: false)
            for task in live { task.cancel() }
            relay?.finish()
            relay = nil
        }

        /// One `event:`/`data:` frame. The channel name is the SSE event type and
        /// the whole `ConsoleEvent` is the payload, so the page can subscribe per
        /// channel and still see level, message and timestamp.
        static func frame(for event: ConsoleEvent) -> Data {
            var text = "event: \(event.channel.rawValue)\n"
            if let data = NodeJSON.encodeLine(event) {
                // Compact JSON cannot contain a raw newline, but scrubbing keeps a
                // future encoder from being able to break frame boundaries.
                let line = String(decoding: data, as: UTF8.self)
                    .replacingOccurrences(of: "\r", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                text += "data: \(line)\n"
            }
            text += "\n"
            return Data(text.utf8)
        }
    }
}
