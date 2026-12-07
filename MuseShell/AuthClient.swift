import Foundation
import WebKit

/// Native login client for muse.ai (email/phone + verification code),
/// replicating the web login HTTP flow:
///   GET / -> POST /api/auth/native/restart -> POST /api/auth/native/send-otp
///   -> POST /api/auth/native/confirm-otp -> POST auth.meta.com/hatch/session/bootstrap/
/// Session cookies collected along the way are copied into the WKWebView
/// cookie store so the shell opens already signed in.
@MainActor
final class AuthClient {
    static let shared = AuthClient(webCookieStore: WKWebsiteDataStore.default().httpCookieStore)

    /// Only supplies the configured browser identity. Authentication traffic
    /// uses URLSession so navigation and cross-origin policy cannot interrupt it.
    weak var webView: WKWebView?

    private let session: URLSession
    private let cookieStorage: HTTPCookieStorage
    private let webCookieStore: WKHTTPCookieStore
    private let userAgentProvider: (() async throws -> String)?
    private var cachedUserAgent: String?

    private var csrfToken: String?
    private var waterfallId = UUID().uuidString.lowercased()
    private var twoFactorMethodId: String?
    private var twoFactorMethodType: String?
    private var passwordKeyId: Int?
    private var passwordPublicKey: String?
    private var flowState: String?

    private let baseURL: URL
    private let bootstrapURL: URL

    init(configuration: URLSessionConfiguration = .default,
         cookieStorage: HTTPCookieStorage = .shared,
         webCookieStore: WKHTTPCookieStore,
         userAgentProvider: (() async throws -> String)? = nil,
         baseURL: URL = URL(string: "https://muse.ai")!,
         bootstrapURL: URL = URL(string: "https://auth.meta.com/hatch/session/bootstrap/")!) {
        self.cookieStorage = cookieStorage
        self.webCookieStore = webCookieStore
        self.userAgentProvider = userAgentProvider
        self.baseURL = baseURL
        self.bootstrapURL = bootstrapURL
        let config = configuration.copy() as! URLSessionConfiguration
        config.httpCookieStorage = cookieStorage
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        session = URLSession(configuration: config)
    }

    enum AuthError: Error, LocalizedError {
        case message(String)
        case httpFailure(message: String, diagnostic: String?)
        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            case .httpFailure(let message, _): return message
            }
        }
        var diagnostic: String? {
            switch self {
            case .message: return nil
            case .httpFailure(_, let diagnostic): return diagnostic
            }
        }
    }

    struct SendOTPResult {
        let flow: String?
        let passwordLoginAvailable: Bool
        let hasMuseAccount: Bool
    }

    enum VerifyOutcome {
        case loggedIn(diagnostic: String)
        case twoFactorRequired(methods: String, diagnostic: String)
    }

    // MARK: - Public flow

    /// Step 1: bootstrap cookies + CSRF, then ask the server to send a code.
    func requestCode(identifier: String) async throws -> SendOTPResult {
        // Reuse the shell's cookies, then bootstrap the native auth session.
        await syncCookiesFromWebView()
        try await get(baseURL.appendingPathComponent("/"))
        try await restart()
        let result = try await sendOTP(identifier: identifier)
        await syncCookiesToWebView() // persist auth cookies in both stores
        return result
    }

    /// Step 2: submit the code; on success exchange the Meta session and
    /// sync cookies into the web view. Returns a diagnostic summary
    /// (response keys and cookie names only, never values).
    func verifyCode(identifier: String, code: String) async throws -> VerifyOutcome {
        let json = try await confirmOTP(code: code)
        return try await handleAuthResponse(json, step: "confirm-otp")
    }

    /// Password login: restart (for the password encryption key) -> send-otp
    /// (establishes the flow) -> confirm-password with #PWD_BROWSER ciphertext.
    func loginWithPassword(identifier: String, password: String) async throws -> VerifyOutcome {
        await syncCookiesFromWebView()
        try await get(baseURL.appendingPathComponent("/"))
        try await restart()
        if flowState == "new" {
            _ = try await postJSON(path: "/api/auth/native/start", body: [:], includeCSRF: true)
        }
        _ = try await sendOTP(identifier: identifier)
        guard let keyId = passwordKeyId, let publicKey = passwordPublicKey else {
            throw AuthError.message("服务器没给密码加密密钥")
        }
        let encrypted = try PwdBrowser.encrypt(password: password, keyId: keyId, publicKey: publicKey)
        let json = try await postJSON(path: "/api/auth/native/confirm-password",
                                      body: ["password": encrypted,
                                             "remember_device": false,
                                             "supports_muse_link_transparency": true,
                                             "security_key_related_origins": true],
                                      includeCSRF: true)
        return try await handleAuthResponse(json, step: "confirm-password")
    }

    private func handleAuthResponse(_ json: [String: Any], step: String) async throws -> VerifyOutcome {
        var notes: [String] = []
        notes.append("\(step) 字段: \(json.keys.sorted().joined(separator: ","))")
        if let state = json["registration_state"] as? String {
            notes.append("registration_state=\(state)")
        }
        if (json["registration_state"] as? String) == "two_factor_required" {
            if let list = json["two_factor_methods"] as? [[String: Any]] {
                let totp = list.first { ($0["method_type"] as? String) == "TOTP" } ?? list.first
                twoFactorMethodId = totp?["method_id"] as? String
                twoFactorMethodType = totp?["method_type"] as? String
            }
            let methods = Self.describe(json["two_factor_methods"])
            notes.append("two_factor_methods=\(methods)")
            notes.append("two_factor_required=\(Self.describe(json["two_factor_required"]))")
            await syncCookiesToWebView()
            return .twoFactorRequired(methods: methods, diagnostic: notes.joined(separator: "\n"))
        }
        let diagnostic = try await finishLogin(from: json, notes: &notes)
        return .loggedIn(diagnostic: diagnostic)
    }

    /// Step 3 (only when the account has 2FA): submit the second-factor code.
    /// Body shape from a working open-source implementation (Code-Hex/MuseKnock):
    /// {code, method_id, remember_device: false, security_key_related_origins: true}
    func verifyTwoFactor(code: String) async throws -> String {
        var notes: [String] = []
        var lastFailureDiagnostic: String?
        let path = "/api/auth/native/two-factor"
        let methodId = twoFactorMethodId ?? ""
        let bodies: [[String: Any]] = [
            ["code": code, "method_id": methodId, "remember_device": false,
             "security_key_related_origins": true],
            ["code": code, "method_id": methodId, "remember_device": true,
             "security_key_related_origins": true],
        ]
        for body in bodies {
            let label = body.keys.sorted().joined(separator: ",")
            do {
                let json = try await postJSON(path: path, body: body, includeCSRF: true)
                notes.append("two-factor [\(label)] 命中，响应字段: \(json.keys.sorted().joined(separator: ","))")
                if let state = json["registration_state"] as? String {
                    notes.append("registration_state=\(state)")
                }
                return try await finishLogin(from: json, notes: &notes)
            } catch let error as AuthError {
                lastFailureDiagnostic = error.diagnostic
                notes.append("[\(label)]: \(error.localizedDescription)")
                if !error.localizedDescription.contains("Enter your security code") {
                    throw AuthError.httpFailure(message: notes.joined(separator: "\n"), diagnostic: error.diagnostic)
                }
            }
        }
        throw AuthError.httpFailure(message: notes.joined(separator: "\n"), diagnostic: lastFailureDiagnostic)
    }

    private func finishLogin(from json: [String: Any], notes: inout [String]) async throws -> String {
        if let session = json["auth_meta_session"] as? [String: Any],
           let token = session["frl_access_token"] as? String {
            let status = try await bootstrap(frlAccessToken: token)
            notes.append("bootstrap HTTP \(status)")
        } else if let redirect = json["redirect_to"] as? String {
            let (_, http) = try await get(baseURL.appendingPathComponent(redirect))
            notes.append("redirect_to \(redirect) HTTP \(http.statusCode)")
        } else if (json["registration_state"] as? String) == "completion_required" {
            throw AuthError.message("服务器返回注册补全流程，这个账号可能还没完成 Muse 注册")
        }
        let (sessionData, sessionHTTP) = try await get(baseURL.appendingPathComponent("/api/session"))
        guard sessionHTTP.statusCode == 200 else {
            throw Self.httpError(step: "session", response: sessionHTTP, data: sessionData,
                                 requestedURL: baseURL.appendingPathComponent("/api/session"))
        }
        await syncCookiesToWebView()
        let cookies = await webCookieStore.allCookies()
        let names = cookies.map { $0.name }.sorted()
        notes.append("Cookie: \(names.joined(separator: ","))")
        notes.append("/api/session HTTP \(sessionHTTP.statusCode)")
        return notes.joined(separator: "\n")
    }

    private static func describe(_ value: Any?) -> String {
        guard let value else { return "无" }
        // JSONSerialization throws an ObjC exception (uncatchable crash) on
        // top-level fragments like Bool/String, so only serialize containers.
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let text = String(data: data, encoding: .utf8) {
            return String(text.prefix(300))
        }
        return String(describing: value)
    }

    func syncCookiesToWebView() async {
        for cookie in cookieStorage.cookies ?? [] {
            await webCookieStore.setCookie(cookie)
        }
    }

    func syncCookiesFromWebView() async {
        // Import only when starting a new login flow. During authentication,
        // URLSession owns server-rotated cookies; stale page cookies must not
        // overwrite them before OTP or two-factor confirmation.
        for cookie in await webCookieStore.allCookies() {
            cookieStorage.setCookie(cookie)
        }
    }

    // MARK: - Endpoints

    private func restart() async throws {
        waterfallId = UUID().uuidString.lowercased()
        let json = try await postJSON(path: "/api/auth/native/restart",
                                      body: ["resume": false],
                                      includeCSRF: false)
        guard let token = json["csrf_token"] as? String else {
            throw AuthError.message("restart 未返回 csrf_token")
        }
        csrfToken = token
        flowState = json["flow_state"] as? String
        if let encryption = json["password_encryption"] as? [String: Any] {
            passwordKeyId = encryption["key_id"] as? Int
            passwordPublicKey = encryption["public_key"] as? String
        }
    }

    private func sendOTP(identifier: String) async throws -> SendOTPResult {
        let region = Locale.current.regionCode ?? "US"
        let json = try await postJSON(path: "/api/auth/native/send-otp",
                                      body: ["contact_point": identifier, "region": region],
                                      includeCSRF: true)
        return SendOTPResult(
            flow: json["flow"] as? String,
            passwordLoginAvailable: (json["password_login_available"] as? Bool) ?? false,
            hasMuseAccount: (json["has_muse_account"] as? Bool) ?? false
        )
    }

    private func confirmOTP(code: String) async throws -> [String: Any] {
        let body: [String: Any] = ["otp_code": code,
                                   "remember_device": true,
                                   "return_to": "/",
                                   "security_key_related_origins": false,
                                   "supports_muse_link_transparency": true]
        do {
            return try await postJSON(path: "/api/auth/native/confirm-otp",
                                      body: body,
                                      includeCSRF: true)
        } catch let error as AuthError {
            // CSRF self-heal: restart once and retry (documented behavior).
            if error.localizedDescription.contains("csrfFailed") {
                try await restart()
                return try await postJSON(path: "/api/auth/native/confirm-otp",
                                          body: body,
                                          includeCSRF: true)
            }
            throw error
        }
    }

    private func bootstrap(frlAccessToken: String) async throws -> Int {
        let url = bootstrapURL
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let encoded = frlAccessToken.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? frlAccessToken
        request.httpBody = "frl_access_token=\(encoded)".data(using: .utf8)
        let (data, response) = try await perform(request)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(step: "bootstrap", response: response, data: data, requestedURL: url)
        }
        return response.statusCode
    }

    // MARK: - Native HTTP transport

    private func userAgent() async throws -> String {
        if let cachedUserAgent { return cachedUserAgent }
        let value: String
        if let userAgentProvider {
            value = try await userAgentProvider()
        } else {
            guard let webView else { throw AuthError.message("网页还没加载，无法读取浏览器标识") }
            guard let identity = try await webView.evaluateJavaScript("navigator.userAgent") as? String else {
                throw AuthError.message("无法读取浏览器标识，请刷新页面后重试")
            }
            value = identity
        }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AuthError.message("浏览器标识为空，请刷新页面后重试")
        }
        cachedUserAgent = value
        return value
    }

    private func perform(_ originalRequest: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = originalRequest
        request.setValue(try await userAgent(), forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AuthError.message("响应异常")
        }
        return (data, http)
    }

    @discardableResult
    private func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue("1", forHTTPHeaderField: "Upgrade-Insecure-Requests")
        let (data, response) = try await perform(request)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(step: url.path == "/api/session" ? "session" : "initialization",
                                 response: response, data: data, requestedURL: url)
        }
        return (data, response)
    }

    private static func httpError(step: String, response: HTTPURLResponse, data: Data, requestedURL: URL) -> AuthError {
        .httpFailure(message: "[\(step)] HTTP \(response.statusCode)",
                     diagnostic: responseDiagnostic(response, data: data, requestedURL: requestedURL))
    }

    private static func responseDiagnostic(_ response: HTTPURLResponse, data: Data, requestedURL: URL) -> String {
        let url = response.url
        let allowedPaths = ["/", "/login", "/aymh/", "/aymh/redirect-cycle", "/hatch/session/bootstrap/",
                            "/api/auth/native/restart", "/api/auth/native/start", "/api/auth/native/send-otp",
                            "/api/auth/native/confirm-otp", "/api/auth/native/confirm-password", "/api/auth/native/two-factor"]
        var safeURL = "<unavailable>"
        if let url, let scheme = url.scheme, ["http", "https"].contains(scheme), let host = url.host {
            let port = url.port.map { ":\($0)" } ?? ""
            safeURL = "\(scheme)://\(host)\(port)" + (allowedPaths.contains(url.path) ? url.path : "/<redacted>")
        }
        var lines = ["transport=URLSession", "responseURL=\(safeURL)", "status=\(response.statusCode)",
                     "redirected=\(url != nil && url != requestedURL)"]
        let rawContentType = response.value(forHTTPHeaderField: "Content-Type") ?? ""
        let contentType = rawContentType.components(separatedBy: ";")[0]
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let knownMediaTypes = ["application/json", "application/problem+json", "text/html", "text/plain"]
        lines.append("contentType=" + (knownMediaTypes.contains(contentType) ? contentType : contentType.isEmpty ? "missing" : "other"))
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        var format = text.isEmpty ? "empty" : text.hasPrefix("<") ? "html" : "text"
        if let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            format = "json"
            if let problem = parsed as? [String: Any], let type = problem["type"] as? String {
                let types = ["checkpointRequired", "csrfFailed", "authFlowExpired", "session_invalid",
                             "regionNotSupported", "tooManyAttempts", "invalidRequest", "authenticationFailed", "registrationBlocked"]
                lines.append("problemType=" + (types.contains(type) ? type : "unrecognized"))
            }
        }
        lines.append("responseFormat=\(format)")
        if response.value(forHTTPHeaderField: "cf-mitigated") == "challenge" {
            lines.append("cfMitigated=challenge")
        }
        let traceHeaders = [
            ("x-request-id", "(?i)^(?:[0-9a-f]{16,64}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$"),
            ("x-correlation-id", "(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"),
            ("traceparent", "(?i)^[0-9a-f]{2}-[0-9a-f]{32}-[0-9a-f]{16}-[0-9a-f]{2}$"),
            ("cf-ray", "^[0-9a-f]{16,32}-[A-Z]{3}$")
        ]
        for (name, pattern) in traceHeaders {
            if let value = response.value(forHTTPHeaderField: name),
               let match = value.range(of: pattern, options: .regularExpression),
               match.lowerBound == value.startIndex, match.upperBound == value.endIndex {
                lines.append("\(name)=\(value)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func postJSON(path: String, body: [String: Any], includeCSRF: Bool) async throws -> [String: Any] {
        let url = baseURL.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue("https://muse.ai", forHTTPHeaderField: "Origin")
        request.setValue("https://muse.ai/", forHTTPHeaderField: "Referer")
        request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        request.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue(waterfallId, forHTTPHeaderField: "X-Hatch-Waterfall-Id")
        request.setValue("login_home", forHTTPHeaderField: "X-Hatch-Caa-Reg-Entry-Point")
        if includeCSRF, let csrfToken {
            request.setValue(csrfToken, forHTTPHeaderField: "X-Hatch-CSRF-Token")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await perform(request)
        let status = response.statusCode
        let text = String(decoding: data, as: UTF8.self)
        let diagnostic = (200..<300).contains(status) ? nil : Self.responseDiagnostic(response, data: data, requestedURL: url)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            let step = path.split(separator: "/").last.map(String.init) ?? path
            if path == "/api/auth/native/restart", status == 403 {
                throw AuthError.httpFailure(message: "[restart] HTTP 403：身份验证初始化被拒绝", diagnostic: diagnostic)
            }
            let type = (json["type"] as? String) ?? "HTTP \(status)"
            let detail = (json["detail"] as? String) ?? ""
            var excerpt = ""
            if detail.isEmpty {
                let stripped = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                    .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                excerpt = String(stripped.prefix(120))
            }
            let tail = detail.isEmpty ? excerpt : detail
            throw AuthError.httpFailure(message: tail.isEmpty ? "[\(step)] \(type)" : "[\(step)] \(type)：\(tail)", diagnostic: diagnostic)
        }
        return json
    }
}
