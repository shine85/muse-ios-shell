import Foundation
import WebKit

// Compile this file with the production AuthClient.swift and PwdBrowser.swift.
// Only the external HTTP boundary is replaced; every AuthClient flow is real.
private struct CheckFailure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw CheckFailure(message: message) }
}

private struct ReceivedRequest {
    let request: URLRequest
    let body: Data

    // URL.path strips a directory's trailing slash on Darwin. HTTP routing
    // needs the actual URL component, including bootstrap's required slash.
    var path: String {
        request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path } ?? ""
    }
    var host: String { request.url?.host ?? "" }
    var method: String { request.httpMethod ?? "GET" }

    func hasCookie(_ name: String, value: String) -> Bool {
        let pairs = request.value(forHTTPHeaderField: "Cookie")?.split(separator: ";") ?? []
        return pairs.contains { $0.trimmingCharacters(in: .whitespaces) == "\(name)=\(value)" }
    }

    func json() throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw CheckFailure(message: "Request body must be a JSON object")
        }
        return object
    }

    static func capture(_ request: URLRequest) throws -> ReceivedRequest {
        if let body = request.httpBody { return ReceivedRequest(request: request, body: body) }
        guard let stream = request.httpBodyStream else { return ReceivedRequest(request: request, body: Data()) }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeContentData) }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return ReceivedRequest(request: request, body: result)
    }
}

private struct FixtureResponse {
    let status: Int
    let headers: [String: String]
    let body: Data
    let url: URL?

    init(_ status: Int, json: String, headers: [String: String] = [:], url: URL? = nil) {
        self.status = status
        self.headers = ["Content-Type": "application/json"].merging(headers) { _, added in added }
        self.body = Data(json.utf8)
        self.url = url
    }
}

private final class FixtureURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((ReceivedRequest) throws -> FixtureResponse)?
    private static var requests: [ReceivedRequest] = []
    static var allowedLoopbackPorts = Set<Int>()

    static func install(_ next: @escaping (ReceivedRequest) throws -> FixtureResponse) {
        lock.lock()
        defer { lock.unlock() }
        requests = []
        handler = next
    }

    static func received() -> [ReceivedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    override class func canInit(with request: URLRequest) -> Bool {
        !(request.url?.host == "127.0.0.1" && allowedLoopbackPorts.contains(request.url?.port ?? 0))
    }
    static func reply(to request: URLRequest) throws -> FixtureResponse {
        let entry = try ReceivedRequest.capture(request)
        lock.lock()
        requests.append(entry)
        let next = handler
        lock.unlock()
        guard let next else { throw CheckFailure(message: "No HTTP fixture installed; network is blocked") }
        return try next(entry)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let reply = try Self.reply(to: request)
            guard let url = reply.url ?? request.url,
                  let response = HTTPURLResponse(url: url, statusCode: reply.status,
                                                 httpVersion: "HTTP/1.1", headerFields: reply.headers) else {
                throw CheckFailure(message: "Invalid fixture response")
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
private struct Harness {
    let client: AuthClient
    let cookies: HTTPCookieStorage
    let webData: WKWebsiteDataStore
    let loopbackServers: [LoopbackHTTPServer]
    let cookieDomain: String

    init(loopback: Bool = false) throws {
        var servers: [LoopbackHTTPServer] = []
        if loopback {
            for _ in 0..<2 {
                servers.append(try LoopbackHTTPServer { request in
                    let response = try FixtureURLProtocol.reply(to: request)
                    return (response.status, response.headers, response.body)
                })
            }
        }
        loopbackServers = servers
        FixtureURLProtocol.allowedLoopbackPorts = Set(servers.compactMap { $0.url.port })
        cookieDomain = loopback ? "127.0.0.1" : "muse.ai"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        configuration.urlCache = nil
        guard let cookies = configuration.httpCookieStorage else {
            throw CheckFailure(message: "Ephemeral URLSession must provide isolated cookie storage")
        }
        self.cookies = cookies
        webData = WKWebsiteDataStore.nonPersistent()
        client = AuthClient(configuration: configuration, cookieStorage: cookies,
                            webCookieStore: webData.httpCookieStore,
                            userAgentProvider: { "MuseShellTransportFixture/1.0" },
                            baseURL: servers.first.flatMap { URL(string: String($0.url.absoluteString.dropLast())) } ?? URL(string: "https://muse.ai")!,
                            bootstrapURL: servers.last.flatMap { URL(string: $0.url.absoluteString + "hatch/session/bootstrap/") } ?? URL(string: "https://auth.meta.com/hatch/session/bootstrap/")!)
    }

    func cookie(_ name: String, value: String) throws -> HTTPCookie {
        if cookieDomain == "127.0.0.1", name == "fixture_flow",
           let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": "\(name)=\(value); Path=/; HttpOnly"],
                                          for: loopbackServers[0].url).first {
            return cookie
        }
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: cookieDomain, .path: "/"]
        if cookieDomain != "127.0.0.1" { properties[.secure] = "TRUE" }
        guard let cookie = HTTPCookie(properties: properties) else { throw CheckFailure(message: "Invalid local cookie fixture") }
        return cookie
    }
}

@main
struct AuthClientTransportTests {
    @MainActor
    static func main() async {
        // A hard timeout keeps CI failures finite even if a WebKit callback never arrives.
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            FileHandle.standardError.write(Data("FAIL: native auth suite exceeded 60 seconds\n".utf8))
            exit(1)
        }
        let checks: [(String, () async throws -> Void)] = [
            ("OTP flow and real HTTP cookie rotation", otpFlow),
            ("WebKit and native cookie bridge", cookiesRoundTrip),
            ("restart failure metadata", restartFailure),
            ("problem type privacy", problemClassification),
            ("response format privacy", responseFormats),
            ("response URL privacy", responseURLPrivacy),
            ("trace header privacy", tracePrivacy),
            ("HTTP failure boundaries", transportFailures),
            ("two-factor cookie rotation", twoFactorFlow)
        ]
        let selection = CommandLine.arguments.dropFirst().first.flatMap(Int.init)
        var failures = 0
        for (index, item) in checks.enumerated() where selection == nil || selection == index {
            let (name, run) = item
            do {
                try await run()
                print("PASS: \(name)")
            } catch {
                failures += 1
                FileHandle.standardError.write(Data("FAIL: \(name): \(error.localizedDescription)\n".utf8))
            }
        }
        if failures > 0 { exit(1) }
        exit(0)
    }

    // A return to page.fetch, dropped CSRF/body/header, or skipped bootstrap fails this test.
    @MainActor
    private static func otpFlow() async throws {
        FixtureURLProtocol.install { request in
            switch (request.path, request.method) {
            case ("/", "GET"):
                return FixtureResponse(200, json: "{}")
            case ("/api/auth/native/restart", "POST"):
                return FixtureResponse(201, json: #"{"csrf_token":"fixture-csrf","flow_state":"existing"}"#,
                                       headers: ["Set-Cookie": "fixture_flow=restart-cookie; Path=/; HttpOnly"])
            case ("/api/auth/native/send-otp", "POST"):
                return FixtureResponse(200, json: #"{"flow":"login","password_login_available":true,"has_muse_account":true}"#)
            case ("/api/auth/native/confirm-otp", "POST"):
                return FixtureResponse(200, json: #"{"auth_meta_session":{"frl_access_token":"fixture+/="}}"#)
            case ("/hatch/session/bootstrap/", "POST"):
                // No Access-Control-Allow-Origin / credentials headers: native transport must succeed.
                return FixtureResponse(200, json: "{}",
                                       headers: ["Set-Cookie": "fixture_meta=bootstrap-cookie; Path=/; HttpOnly"])
            case ("/api/session", "GET"):
                return FixtureResponse(200, json: "{}")
            default:
                throw CheckFailure(message: "Unexpected HTTP request in OTP flow: \(request.method) \(request.path); no network fallback")
            }
        }
        let harness = try Harness(loopback: true)
        let browserCookie = try harness.cookie("fixture_browser", value: "browser-cookie")
        await harness.webData.httpCookieStore.setCookie(browserCookie)
        let sent = try await harness.client.requestCode(identifier: "fixture@example.invalid")
        try check(sent.flow == "login" && sent.passwordLoginAvailable && sent.hasMuseAccount,
                  "requestCode must expose the server flow flags")
        let afterSend = await harness.webData.httpCookieStore.allCookies()
        try check(afterSend.contains { $0.name == "fixture_flow" && $0.value == "restart-cookie" },
                  "Restart Set-Cookie must be stored by URLSession and synced into WebKit before requestCode returns")
        // A background page can still hold or set an older value while the native flow is active.
        await harness.webData.httpCookieStore.setCookie(try harness.cookie("fixture_flow", value: "stale-browser-cookie"))
        let result = try await harness.client.verifyCode(identifier: "fixture@example.invalid", code: "123456")
        guard case .loggedIn(let diagnostic) = result else {
            throw CheckFailure(message: "OTP completion must return loggedIn")
        }
        try check(diagnostic.contains("bootstrap HTTP 200") && diagnostic.contains("/api/session HTTP 200"),
                  "OTP completion must bootstrap and verify the session")

        let requests = FixtureURLProtocol.received()
        try check(requests.map(\.path) == ["/", "/api/auth/native/restart", "/api/auth/native/send-otp",
                  "/api/auth/native/confirm-otp", "/hatch/session/bootstrap/", "/api/session"],
                  "OTP request sequence changed or an extra request was sent")
        let restart = requests[1], send = requests[2], confirm = requests[3], bootstrap = requests[4]
        try check(requests[0].hasCookie("fixture_browser", value: "browser-cookie") && restart.hasCookie("fixture_browser", value: "browser-cookie"),
                  "Browser cookies must reach the actual initial GET and restart requests")
        try check(send.hasCookie("fixture_flow", value: "restart-cookie"),
                  "URLSession must send the restart response cookie on send-otp")
        try check(confirm.hasCookie("fixture_flow", value: "restart-cookie") && !confirm.hasCookie("fixture_flow", value: "stale-browser-cookie"),
                  "verifyCode must preserve the native flow cookie instead of importing a stale browser value")
        let afterLogin = await harness.webData.httpCookieStore.allCookies()
        try check(afterLogin.contains { $0.name == "fixture_meta" && $0.value == "bootstrap-cookie" },
                  "Cross-origin bootstrap Set-Cookie must reach the browser store after login")
        try check((try restart.json())["resume"] as? Bool == false, "restart must request a new flow")
        try check(restart.request.value(forHTTPHeaderField: "X-Hatch-CSRF-Token") == nil,
                  "restart must initialize without an existing CSRF token")
        try check((try send.json())["contact_point"] as? String == "fixture@example.invalid",
                  "send-otp must receive the submitted contact point")
        try check((try confirm.json())["otp_code"] as? String == "123456", "confirm-otp must receive the submitted code")
        for request in [send, confirm] {
            try check(request.request.value(forHTTPHeaderField: "X-Hatch-CSRF-Token") == "fixture-csrf",
                      "Restart CSRF token must be forwarded to later auth requests")
        }
        let waterfall = restart.request.value(forHTTPHeaderField: "X-Hatch-Waterfall-Id")
        try check(waterfall.flatMap(UUID.init(uuidString:)) != nil, "Auth waterfall ID must be a UUID")
        for request in [restart, send, confirm] {
            try check(request.request.value(forHTTPHeaderField: "Origin") == "https://muse.ai", "Auth Origin changed")
            try check(request.request.value(forHTTPHeaderField: "Referer") == "https://muse.ai/", "Auth Referer changed")
            try check(request.request.value(forHTTPHeaderField: "X-Hatch-Waterfall-Id") == waterfall,
                      "One login flow must retain one waterfall ID")
            try check(request.request.value(forHTTPHeaderField: "Content-Type") == "application/json", "Auth content type changed")
            try check(request.request.value(forHTTPHeaderField: "Accept") == "application/json, text/plain, */*", "Auth Accept changed")
        }
        for request in requests {
            try check(request.request.value(forHTTPHeaderField: "User-Agent") == "MuseShellTransportFixture/1.0",
                      "Native requests must use the provided browser identity")
        }
        try check(bootstrap.request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
                  "Bootstrap must retain form encoding")
        try check(String(data: bootstrap.body, encoding: .utf8) == "frl_access_token=fixture%2B%2F%3D",
                  "Bootstrap token must be percent encoded")
        // A deliberately new login flow must start from the current browser cookies again.
        let priorRequestCount = requests.count
        await harness.webData.httpCookieStore.setCookie(try harness.cookie("fixture_flow", value: "next-browser-flow"))
        let nextFlowCookies = await harness.webData.httpCookieStore.allCookies()
        try check(nextFlowCookies.contains { $0.name == "fixture_flow" && $0.value == "next-browser-flow" },
                  "WebKit fixture must replace the previous HttpOnly flow cookie before starting a new flow")
        _ = try await harness.client.requestCode(identifier: "fixture@example.invalid")
        let nextRequests = Array(FixtureURLProtocol.received().dropFirst(priorRequestCount))
        try check(nextRequests.map(\.path) == ["/", "/api/auth/native/restart", "/api/auth/native/send-otp"],
                  "A new login attempt must start a fresh native authentication flow")
        try check(nextRequests[0].hasCookie("fixture_flow", value: "next-browser-flow") &&
                  nextRequests[1].hasCookie("fixture_flow", value: "next-browser-flow"),
                  "A new flow must import current WebKit cookie; initial=\(nextRequests[0].request.value(forHTTPHeaderField: "Cookie") ?? "none"), restart=\(nextRequests[1].request.value(forHTTPHeaderField: "Cookie") ?? "none")")
        try check(nextRequests[2].hasCookie("fixture_flow", value: "restart-cookie"),
                  "A new restart response must become authoritative for the new flow")
    }

    // Empty sync methods or writes to a different cookie store fail this test.
    @MainActor
    private static func cookiesRoundTrip() async throws {
        let harness = try Harness()
        let browserCookie = try harness.cookie("fixture_browser", value: "browser-cookie")
        await harness.webData.httpCookieStore.setCookie(browserCookie)
        await harness.client.syncCookiesFromWebView()
        try check(harness.cookies.cookies(for: URL(string: "https://muse.ai/")!)?.contains {
            $0.name == "fixture_browser" && $0.value == "browser-cookie"
        } == true, "Browser cookies must enter the configured native session cookie store")
        let nativeCookie = try harness.cookie("fixture_native", value: "native-cookie")
        harness.cookies.setCookie(nativeCookie)
        await harness.client.syncCookiesToWebView()
        let webCookies = await harness.webData.httpCookieStore.allCookies()
        try check(webCookies.contains { $0.name == "fixture_native" && $0.value == "native-cookie" },
                  "Native session cookies must enter the configured browser cookie store")
    }

    // Leaking a body/query/header or continuing to send an OTP after 403 fails this test.
    @MainActor
    private static func restartFailure() async throws {
        FixtureURLProtocol.install { request in
            if request.host == "muse.ai", request.path == "/", request.method == "GET" {
                return FixtureResponse(200, json: "{}")
            }
            if request.host == "muse.ai", request.path == "/api/auth/native/restart", request.method == "POST" {
                return FixtureResponse(403,
                    json: #"{"type":"checkpointRequired","detail":"body-secret private@example.invalid","checkpoint_url":"https://example.invalid/?token=body-secret"}"#,
                    headers: ["Cf-Ray": "0123456789abcdef-SIN", "X-Request-Id": "header-secret",
                              "Set-Cookie": "private=cookie-secret; Path=/; Secure"],
                    url: URL(string: "https://muse.ai/api/auth/native/restart?token=query-secret#fragment-secret"))
            }
            throw CheckFailure(message: "Request continued after restart rejection")
        }
        let harness = try Harness()
        do {
            _ = try await harness.client.requestCode(identifier: "fixture@example.invalid")
            throw CheckFailure(message: "restart 403 must throw")
        } catch let error as AuthClient.AuthError {
            guard case .httpFailure = error else { throw CheckFailure(message: "HTTP failure must retain its diagnostic") }
            let diagnostic = error.diagnostic ?? ""
            try check(error.localizedDescription.contains("[restart]") && error.localizedDescription.contains("403"),
                      "Failure must identify the rejected restart and HTTP status")
            for expected in ["status=403", "responseFormat=json", "problemType=checkpointRequired", "cf-ray=0123456789abcdef-SIN"] {
                try check(diagnostic.contains(expected), "Failure diagnostic omitted a safe classification")
            }
            let allText = error.localizedDescription + diagnostic
            for forbidden in ["body-secret", "header-secret", "cookie-secret", "query-secret", "fragment-secret", "private@example.invalid"] {
                try check(!allText.contains(forbidden), "Failure diagnostic exposed a fixture private marker")
            }
        }
        try check(FixtureURLProtocol.received().map(\.path) == ["/", "/api/auth/native/restart"],
                  "restart rejection must stop before OTP or password submission")
    }

    @MainActor
    private static func rejectedRestart(_ reply: FixtureResponse, harness: Harness) async throws -> String {
        FixtureURLProtocol.install { request in
            if request.host == "muse.ai", request.path == "/", request.method == "GET" {
                return FixtureResponse(200, json: "{}")
            }
            if request.host == "muse.ai", request.path == "/api/auth/native/restart", request.method == "POST" {
                return reply
            }
            throw CheckFailure(message: "Authentication continued after a rejected restart")
        }
        do {
            _ = try await harness.client.requestCode(identifier: "fixture@example.invalid")
            throw CheckFailure(message: "HTTP 403 restart must reject the public requestCode flow")
        } catch let error as AuthClient.AuthError {
            guard case .httpFailure = error, let diagnostic = error.diagnostic else {
                throw CheckFailure(message: "HTTP 403 must preserve structured diagnostic")
            }
            try check(error.localizedDescription.contains("[restart]") && error.localizedDescription.contains("403"),
                      "Restart failure must retain its step and status")
            let exposed = error.localizedDescription + diagnostic
            for secret in ["body-secret", "header-secret", "cookie-secret", "query-secret", "fragment-secret", "credential-secret", "private@example.invalid"] {
                try check(!exposed.contains(secret), "Restart diagnostic leaked a private fixture marker")
            }
            try check(diagnostic.contains("status=403"), "Restart diagnostic must retain HTTP status")
            try check(FixtureURLProtocol.received().map(\.path) == ["/", "/api/auth/native/restart"],
                      "Restart failure must stop subsequent auth requests")
            return diagnostic
        }
    }

    // Copying server-controlled type/detail or accepting an arbitrary problem class fails this test.
    @MainActor
    private static func problemClassification() async throws {
        let harness = try Harness()
        let known = ["checkpointRequired", "csrfFailed", "authFlowExpired", "session_invalid",
                     "regionNotSupported", "tooManyAttempts", "invalidRequest", "authenticationFailed", "registrationBlocked"]
        for type in known {
            let reply = FixtureResponse(403, json: "{\"type\":\"\(type)\",\"detail\":\"body-secret private@example.invalid\"}")
            let diagnostic = try await rejectedRestart(reply, harness: harness)
            try check(diagnostic.contains("responseFormat=json") && diagnostic.contains("contentType=application/json"),
                      "Problem JSON must retain its actual format and content type")
            try check(diagnostic.contains("problemType=\(type)"), "Known problem type must be classified")
        }
        for type in ["private_token_123", "private@example.invalid", String(repeating: "x", count: 200)] {
            let reply = FixtureResponse(403, json: "{\"type\":\"\(type)\",\"detail\":\"body-secret\"}")
            let diagnostic = try await rejectedRestart(reply, harness: harness)
            try check(diagnostic.contains("problemType=unrecognized"), "Unknown problem type must be redacted")
            try check(!diagnostic.contains(type), "Unknown type must not be copied into diagnostic")
        }
        for json in [#"{"type":7}"#, #"{"type":null}"#, #"{"type":["body-secret"]}"#, #"{"detail":"body-secret"}"#] {
            let diagnostic = try await rejectedRestart(FixtureResponse(403, json: json), harness: harness)
            try check(!diagnostic.contains("problemType="), "A non-string or absent type must not create a problem classification")
        }
    }

    // Trusting the Content-Type over the body or copying HTML/text fragments fails this test.
    @MainActor
    private static func responseFormats() async throws {
        let harness = try Harness()
        let cases: [(String, String, String)] = [
            ("", "empty", "application/json"),
            (" \n\t", "empty", "text/plain"),
            ("private@example.invalid body-secret", "text", "application/json"),
            ("<!doctype html><title>body-secret</title>", "html", "text/html; private=header-secret"),
            ("null", "json", "text/plain"),
            ("true", "json", "application/problem+json"),
            ("[]", "json", "application/json"),
            ("\"body-secret\"", "json", "application/json"),
        ]
        for (body, format, mediaType) in cases {
            let diagnostic = try await rejectedRestart(FixtureResponse(403, json: body,
                headers: ["Content-Type": mediaType]), harness: harness)
            try check(diagnostic.contains("responseFormat=\(format)"), "Response format must reflect actual payload")
            try check(!diagnostic.contains("problemType=") && !diagnostic.contains("cfMitigated="),
                      "Non-problem payload must not invent classifications")
        }
        let challenge = try await rejectedRestart(FixtureResponse(403,
            json: "<!doctype html><title>body-secret</title>private@example.invalid",
            headers: ["Content-Type": "text/html; private=header-secret", "Cf-Mitigated": "challenge"]), harness: harness)
        for value in ["contentType=text/html", "responseFormat=html", "cfMitigated=challenge"] {
            try check(challenge.contains(value), "HTML challenge classification was lost")
        }
        for value in ["header-secret", "Challenge", "challenge header-secret", "challenge\n"] {
            let diagnostic = try await rejectedRestart(FixtureResponse(403, json: "{}",
                headers: ["Cf-Mitigated": value]), harness: harness)
            try check(!diagnostic.contains("cfMitigated="), "Only the exact challenge header is safe to classify")
        }
        for (value, expected) in [("", "missing"), ("application/octet-stream; marker=header-secret", "other"),
                                  ("APPLICATION/PROBLEM+JSON; charset=utf-8", "application/problem+json")] {
            let diagnostic = try await rejectedRestart(FixtureResponse(403, json: "{}",
                headers: ["Content-Type": value]), harness: harness)
            try check(diagnostic.contains("contentType=\(expected)"), "Content type classification changed")
        }
    }

    // Full response URL logging or treating arbitrary paths as public fails this test.
    @MainActor
    private static func responseURLPrivacy() async throws {
        let harness = try Harness()
        let unchanged = try await rejectedRestart(FixtureResponse(403, json: "{}"), harness: harness)
        try check(unchanged.contains("responseURL=https://muse.ai/api/auth/native/restart") && unchanged.contains("redirected=false"),
                  "Direct restart response must retain its safe URL and nonredirected state")
        let knownURL = URL(string: "https://muse.ai/login?token=query-secret#fragment-secret")!
        let known = try await rejectedRestart(FixtureResponse(403, json: "{}", url: knownURL), harness: harness)
        try check(known.contains("responseURL=https://muse.ai/login") && known.contains("redirected=true"),
                  "Known redirected path must remain visible without its query")
        let unknownURL = URL(string: "https://user:credential-secret@muse.ai:8443/account/private@example.invalid/body-secret?token=query-secret#fragment-secret")!
        let unknown = try await rejectedRestart(FixtureResponse(403, json: "{}", url: unknownURL), harness: harness)
        try check(unknown.contains("responseURL=https://muse.ai:8443/<redacted>") && unknown.contains("redirected=true"),
                  "Unknown response path must be redacted while the origin is preserved")
    }

    // Partial regex acceptance or blindly copying tracing headers fails this test.
    @MainActor
    private static func tracePrivacy() async throws {
        let harness = try Harness()
        let valid = [
            "x-request-id": "01234567-89ab-cdef-0123-456789abcdef",
            "x-correlation-id": "01234567-89ab-cdef-0123-456789abcdef",
            "traceparent": "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01",
            "cf-ray": "0123456789abcdef-SIN",
        ]
        let allowed = try await rejectedRestart(FixtureResponse(403, json: "{}", headers: valid), harness: harness)
        for (name, value) in valid {
            try check(allowed.contains("\(name)=\(value)"), "Valid trace header was dropped")
        }
        for suffix in ["\n", "\r\n", "\nheader-secret", " header-secret"] {
            let headers = valid.mapValues { $0 + suffix }
            let diagnostic = try await rejectedRestart(FixtureResponse(403, json: "{}", headers: headers), harness: harness)
            for name in valid.keys {
                try check(!diagnostic.contains("\(name)="), "Trace header must match the entire value, including its end")
            }
        }
        let invalid = ["x-request-id": "private@example.invalid", "x-correlation-id": "header-secret",
                       "traceparent": "header-secret", "cf-ray": "header-secret", "x-private-debug": "header-secret"]
        let dropped = try await rejectedRestart(FixtureResponse(403, json: "{}", headers: invalid), harness: harness)
        for name in invalid.keys {
            try check(!dropped.contains("\(name)="), "Arbitrary tracing/debug header must be omitted")
        }
    }

    // Ignoring initial/bootstrap/session HTTP status or accepting a missing session fails this test.
    @MainActor
    private static func transportFailures() async throws {
        for failingStage in ["initial", "bootstrap", "session"] {
            FixtureURLProtocol.install { request in
                switch (request.host, request.path) {
                case ("muse.ai", "/"):
                    return FixtureResponse(failingStage == "initial" ? 403 : 200, json: "{}")
                case ("muse.ai", "/api/auth/native/restart"):
                    return FixtureResponse(201, json: #"{"csrf_token":"fixture-csrf","flow_state":"existing"}"#)
                case ("muse.ai", "/api/auth/native/send-otp"):
                    return FixtureResponse(200, json: #"{"flow":"login","has_muse_account":true}"#)
                case ("muse.ai", "/api/auth/native/confirm-otp"):
                    // A response without a token is not proof of an authenticated session.
                    return FixtureResponse(200, json: failingStage == "session" ? "{}" : #"{"auth_meta_session":{"frl_access_token":"fixture-token"}}"#)
                case ("auth.meta.com", "/hatch/session/bootstrap/"):
                    return FixtureResponse(403, json: "{}")
                case ("muse.ai", "/api/session"):
                    return FixtureResponse(401, json: "{}")
                default:
                    throw CheckFailure(message: "Unexpected request while testing transport HTTP rejection")
                }
            }
            let harness = try Harness()
            do {
                _ = try await harness.client.requestCode(identifier: "fixture@example.invalid")
                if failingStage == "initial" {
                    throw CheckFailure(message: "Initial page 403 must reject before restart")
                }
                _ = try await harness.client.verifyCode(identifier: "fixture@example.invalid", code: "123456")
                throw CheckFailure(message: "Failed \(failingStage) must never return loggedIn")
            } catch let error as AuthClient.AuthError {
                try check(!error.localizedDescription.isEmpty, "HTTP rejection must provide a visible failure")
            }
            let expected: [String]
            switch failingStage {
            case "initial": expected = ["/"]
            case "bootstrap": expected = ["/", "/api/auth/native/restart", "/api/auth/native/send-otp",
                                            "/api/auth/native/confirm-otp", "/hatch/session/bootstrap/"]
            default: expected = ["/", "/api/auth/native/restart", "/api/auth/native/send-otp",
                                  "/api/auth/native/confirm-otp", "/api/session"]
            }
            try check(FixtureURLProtocol.received().map(\.path) == expected,
                      "HTTP failure must stop the flow at the failed \(failingStage) boundary")
        }
    }

    // Losing method_id or taking the normal completion path before 2FA fails this test.
    @MainActor
    private static func twoFactorFlow() async throws {
        FixtureURLProtocol.install { request in
            switch request.path {
            case "/":
                return FixtureResponse(200, json: "{}")
            case "/api/auth/native/restart":
                return FixtureResponse(201, json: #"{"csrf_token":"fixture-2fa-csrf","flow_state":"existing"}"#,
                                       headers: ["Set-Cookie": "fixture_flow=before-2fa; Path=/; HttpOnly"])
            case "/api/auth/native/send-otp":
                return FixtureResponse(200, json: #"{"flow":"login","has_muse_account":true}"#)
            case "/api/auth/native/confirm-otp":
                return FixtureResponse(200, json: #"{"registration_state":"two_factor_required","two_factor_methods":[{"method_type":"TOTP","method_id":"fixture-method"}]}"#,
                                       headers: ["Set-Cookie": "fixture_flow=after-2fa-challenge; Path=/; HttpOnly"])
            case "/api/auth/native/two-factor":
                return FixtureResponse(200, json: #"{"auth_meta_session":{"frl_access_token":"fixture-2fa-token"}}"#)
            case "/hatch/session/bootstrap/", "/api/session":
                return FixtureResponse(200, json: "{}")
            default:
                throw CheckFailure(message: "Unexpected request in 2FA flow")
            }
        }
        let harness = try Harness(loopback: true)
        _ = try await harness.client.requestCode(identifier: "fixture@example.invalid")
        let outcome = try await harness.client.verifyCode(identifier: "fixture@example.invalid", code: "123456")
        guard case .twoFactorRequired = outcome else { throw CheckFailure(message: "2FA must be requested before completion") }
        try check(!FixtureURLProtocol.received().contains { $0.path == "/hatch/session/bootstrap/" }, "2FA must complete before bootstrap")
        let afterChallenge = await harness.webData.httpCookieStore.allCookies()
        try check(afterChallenge.contains { $0.name == "fixture_flow" && $0.value == "after-2fa-challenge" },
                  "The two-factor-required response must sync its rotated cookie into WebKit")
        await harness.webData.httpCookieStore.setCookie(try harness.cookie("fixture_flow", value: "before-2fa"))
        let diagnostic = try await harness.client.verifyTwoFactor(code: "654321")
        try check(diagnostic.contains("/api/session HTTP 200"), "2FA must complete the authenticated session")
        let requests = FixtureURLProtocol.received().filter { $0.path == "/api/auth/native/two-factor" }
        try check(requests.count == 1, "Successful 2FA must not be retried")
        try check(requests[0].hasCookie("fixture_flow", value: "after-2fa-challenge") && !requests[0].hasCookie("fixture_flow", value: "before-2fa"),
                  "verifyTwoFactor must use the rotated native cookie even if WebKit still has the prior value")
        let json = try requests[0].json()
        try check(json["method_id"] as? String == "fixture-method" && json["code"] as? String == "654321",
                  "2FA must use the selected method and supplied code")
    }
}
