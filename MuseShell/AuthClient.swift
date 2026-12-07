import Foundation
import WebKit

/// Native login client for muse.ai (email/phone + verification code),
/// replicating the web login HTTP flow:
///   GET / -> POST /api/auth/native/restart -> POST /api/auth/native/send-otp
///   -> POST /api/auth/native/confirm-otp -> browser form handoff.
/// Web authentication continues in the shell's existing WKWebView.
@MainActor
final class AuthClient {

    private let session: URLSession
    private let cookieStorage = HTTPCookieStorage.shared
    private var csrfToken: String?
    private var waterfallId = UUID().uuidString.lowercased()
    private var twoFactorMethodId: String?
    private var twoFactorMethodType: String?
    private var passwordKeyId: Int?
    private var passwordPublicKey: String?
    private var flowState: String?

    private let baseURL = URL(string: "https://muse.ai")!
    private let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    private let webCookieStore: WKHTTPCookieStore
    private let diagnostics: AuthDiagnostics?

    init(webCookieStore: WKHTTPCookieStore, diagnostics: AuthDiagnostics? = nil) {
        self.webCookieStore = webCookieStore
        self.diagnostics = diagnostics
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = cookieStorage
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        session = URLSession(configuration: config)
    }

    deinit { session.invalidateAndCancel() }

    enum AuthError: Error, LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }

    struct SendOTPResult {
        let flow: String?
        let passwordLoginAvailable: Bool
        let hasMuseAccount: Bool
    }

    enum VerifyOutcome {
        case browserHandoff(BrowserLoginHandoff.Request)
        case twoFactorRequired(methods: String, diagnostic: String)
    }

    // MARK: - Public flow

    /// Step 1: bootstrap cookies + CSRF, then ask the server to send a code.
    func requestCode(identifier: String) async throws -> SendOTPResult {
        // The web view has already loaded muse.ai and passed the aymh
        // anti-bot gateway; reuse its cookies so native calls look like
        // they come from the same browser session.
        try await syncCookiesFromWebView()
        try await get(baseURL.appendingPathComponent("/"))
        try await restart()
        let result = try await sendOTP(identifier: identifier)
        try await syncCookiesToWebView() // persist auth cookies in both stores
        return result
    }

    /// Keep the native flow's newest cookies until its final browser handoff.
    func verifyCode(identifier: String, code: String) async throws -> VerifyOutcome {
        try Task.checkCancellation()
        let json = try await confirmOTP(code: code)
        return try await handleAuthResponse(json, step: "confirm-otp")
    }

    /// Password login: restart (for the password encryption key) -> send-otp
    /// (establishes the flow) -> confirm-password with #PWD_BROWSER ciphertext.
    func loginWithPassword(identifier: String, password: String) async throws -> VerifyOutcome {
        try await syncCookiesFromWebView()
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
            return .twoFactorRequired(methods: methods, diagnostic: notes.joined(separator: "\n"))
        }
        return .browserHandoff(try finishLogin(from: json))
    }

    /// Step 3 (only when the account has 2FA): submit the second-factor code.
    /// Body shape from a working open-source implementation (Code-Hex/MuseKnock):
    /// {code, method_id, remember_device: false, security_key_related_origins: true}
    func verifyTwoFactor(code: String) async throws -> BrowserLoginHandoff.Request {
        try Task.checkCancellation()
        var notes: [String] = []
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
                return try finishLogin(from: json)
            } catch let error as AuthError {
                notes.append("[\(label)]: \(error.localizedDescription)")
                if case .message(let text) = error,
                   !text.contains("Enter your security code") {
                    throw AuthError.message(notes.joined(separator: "\n"))
                }
            }
        }
        throw AuthError.message(notes.joined(separator: "\n"))
    }

    private func finishLogin(from json: [String: Any]) throws -> BrowserLoginHandoff.Request {
        try Task.checkCancellation()
        if (json["registration_state"] as? String) == "completion_required" {
            throw AuthError.message("服务器返回注册补全流程，这个账号可能还没完成 Muse 注册")
        }
        let token = (json["auth_meta_session"] as? [String: Any])?["frl_access_token"] as? String
        let redirect = json["redirect_to"] as? String
        guard token?.isEmpty == false || redirect?.isEmpty == false else {
            diagnostics?.record(["event": "native_auth", "stage": "return", "result": "failed"])
            throw AuthError.message("登录接口未返回网页认证凭据或返回路径，请重新登录")
        }
        diagnostics?.record(["event": "native_auth", "stage": "return", "result": "finished"])
        return BrowserLoginHandoff.Request(token: token, returnTo: redirect ?? "/")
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

    /// Copy every cookie from the URLSession storage into the web view store.
    func syncCookiesToWebView() async throws {
        let store = webCookieStore
        for cookie in cookieStorage.cookies ?? [] {
            try Task.checkCancellation()
            await store.setCookie(cookie)
        }
        try Task.checkCancellation()
    }

    /// Copy the web view's cookies into the URLSession storage.
    func syncCookiesFromWebView() async throws {
        let store = webCookieStore
        let cookies = await store.allCookies()
        try Task.checkCancellation()
        for cookie in cookies {
            cookieStorage.setCookie(cookie)
        }
    }

    // MARK: - Endpoints

    private func restart() async throws {
        try Task.checkCancellation()
        twoFactorMethodId = nil
        twoFactorMethodType = nil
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
            if case .message(let text) = error, text.contains("csrfFailed") {
                try await restart()
                return try await postJSON(path: "/api/auth/native/confirm-otp",
                                          body: body,
                                          includeCSRF: true)
            }
            throw error
        }
    }

    // MARK: - HTTP helpers

    @discardableResult
    private func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue("1", forHTTPHeaderField: "Upgrade-Insecure-Requests")
        let (data, response) = try await observedData(for: request, stage: "start")
        guard let http = response as? HTTPURLResponse else {
            throw AuthError.message("响应异常")
        }
        return (data, http)
    }

    private func postJSON(path: String, body: [String: Any], includeCSRF: Bool) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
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

        let stage = path.split(separator: "/").last.map(String.init) ?? "unknown"
        let (data, response) = try await observedData(for: request, stage: stage)
        guard let http = response as? HTTPURLResponse else {
            throw AuthError.message("响应异常")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(http.statusCode) else {
            let step = path.split(separator: "/").last.map(String.init) ?? path
            let type = (json["type"] as? String) ?? "HTTP \(http.statusCode)"
            let detail = (json["detail"] as? String) ?? ""
            var excerpt = ""
            if detail.isEmpty, let text = String(data: data, encoding: .utf8) {
                let stripped = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                    .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                excerpt = String(stripped.prefix(120))
            }
            let tail = detail.isEmpty ? excerpt : detail
            throw AuthError.message(tail.isEmpty ? "[\(step)] \(type)" : "[\(step)] \(type)：\(tail)")
        }
        try Task.checkCancellation()
        return json
    }

    private func observedData(for request: URLRequest, stage: String) async throws -> (Data, URLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                diagnostics?.record(AuthDiagnostics.responseEvent(stage: stage, response: http, data: data))
            }
            return (data, response)
        } catch {
            diagnostics?.record(AuthDiagnostics.networkEvent(stage: stage, error: error))
            throw error
        }
    }
}
