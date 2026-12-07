import Foundation
import WebKit

/// Native login client for muse.ai (email/phone + verification code),
/// replicating the web login HTTP flow:
///   GET / -> POST /api/auth/native/restart -> POST /api/auth/native/send-otp
///   -> POST /api/auth/native/confirm-otp -> POST auth.meta.com/hatch/session/bootstrap/
/// Session cookies collected along the way are copied into the WKWebView
/// cookie store so the shell opens already signed in.
final class AuthClient {
    static let shared = AuthClient()

    /// Auth requests use this WKWebView's fetch, network stack, and cookie
    /// session. Set by the web view representable at creation.
    weak var webView: WKWebView?

    private var csrfToken: String?
    private var waterfallId = UUID().uuidString.lowercased()
    private var twoFactorMethodId: String?
    private var twoFactorMethodType: String?
    private var passwordKeyId: Int?
    private var passwordPublicKey: String?
    private var flowState: String?

    private let baseURL = URL(string: "https://muse.ai")!

    private init() {}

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
        // The web view has already loaded muse.ai and passed the aymh
        // anti-bot gateway; reuse its cookies so native calls look like
        // they come from the same browser session.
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
        await syncCookiesFromWebView()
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
            return .twoFactorRequired(methods: methods, diagnostic: notes.joined(separator: "\n"))
        }
        let diagnostic = try await finishLogin(from: json, notes: &notes)
        return .loggedIn(diagnostic: diagnostic)
    }

    /// Step 3 (only when the account has 2FA): submit the second-factor code.
    /// Body shape from a working open-source implementation (Code-Hex/MuseKnock):
    /// {code, method_id, remember_device: false, security_key_related_origins: true}
    func verifyTwoFactor(code: String) async throws -> String {
        await syncCookiesFromWebView()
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
        await syncCookiesToWebView()
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        let names = cookies.map { $0.name }.sorted()
        notes.append("Cookie: \(names.joined(separator: ","))")
        let (_, sessionHTTP) = try await get(baseURL.appendingPathComponent("/api/session"))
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

    /// Cookies live in the web view store natively now; kept as no-ops
    /// for existing call sites.
    func syncCookiesToWebView() async {}
    func syncCookiesFromWebView() async {}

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
        let encoded = frlAccessToken.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? frlAccessToken
        let response = try await webFetch(
            url: "https://auth.meta.com/hatch/session/bootstrap/",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: "frl_access_token=\(encoded)")
        return response.status
    }

    // MARK: - HTTP helpers (all through the web view's own fetch)

    /// HTTP failures retain a separate, allowlisted diagnostic for the device UI.
    private func webFetch(url: String, method: String, headers: [String: String], body: String?) async throws -> (status: Int, text: String, diagnostic: String?) {
        guard let webView else { throw AuthError.message("网页还没加载") }
        let headersJSON = (try? JSONSerialization.data(withJSONObject: headers))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let js = """
        const opts = { method: method, credentials: 'include', headers: JSON.parse(headersJSON) };
        if (body !== null && body !== undefined) opts.body = body;
        function safeOrigin(value) {
          try {
            const parsed = new URL(value);
            return parsed.protocol === 'https:' || parsed.protocol === 'http:' ? parsed.origin : '<unavailable>';
          } catch (_) { return '<unavailable>'; }
        }
        function safeResponseURL(value) {
          try {
            const parsed = new URL(value);
            const paths = ['/', '/login', '/aymh/', '/aymh/redirect-cycle', '/hatch/session/bootstrap/',
              '/api/auth/native/restart', '/api/auth/native/start', '/api/auth/native/send-otp',
              '/api/auth/native/confirm-otp', '/api/auth/native/confirm-password', '/api/auth/native/two-factor'];
            return safeOrigin(value) + (paths.indexOf(parsed.pathname) >= 0 ? parsed.pathname : '/<redacted>');
          } catch (_) { return '<unavailable>'; }
        }
        const pageOrigin = safeOrigin(location.href);
        const r = await fetch(url, opts);
        const t = await r.text();
        let diagnostic = null;
        if (!r.ok) {
          const lines = ['pageOrigin=' + pageOrigin, 'responseURL=' + safeResponseURL(r.url),
            'status=' + r.status, 'redirected=' + r.redirected, 'responseType=' + r.type];
          const mediaType = (r.headers.get('content-type') || '').split(';')[0].trim().toLowerCase();
          const knownMediaTypes = ['application/json', 'application/problem+json', 'text/html', 'text/plain'];
          lines.push('contentType=' + (knownMediaTypes.indexOf(mediaType) >= 0 ? mediaType : mediaType ? 'other' : 'missing'));
          const trimmed = t.trim();
          let responseFormat = trimmed.length === 0 ? 'empty' : trimmed.charAt(0) === '<' ? 'html' : 'text';
          let problem = null;
          if (trimmed.length > 0) {
            try {
              problem = JSON.parse(trimmed);
              responseFormat = 'json';
            } catch (_) { /* Keep the actual non-JSON format; never copy body text. */ }
          }
          lines.push('responseFormat=' + responseFormat);
          if (problem && typeof problem === 'object' && !Array.isArray(problem) && typeof problem.type === 'string') {
            const knownProblemTypes = ['checkpointRequired', 'csrfFailed', 'authFlowExpired', 'session_invalid',
              'regionNotSupported', 'tooManyAttempts', 'invalidRequest', 'authenticationFailed', 'registrationBlocked'];
            lines.push('problemType=' + (knownProblemTypes.indexOf(problem.type) >= 0 ? problem.type : 'unrecognized'));
          }
          if (r.headers.get('cf-mitigated') === 'challenge') lines.push('cfMitigated=challenge');
          const traceHeaders = [
            ['x-request-id', /^(?:[0-9a-f]{16,64}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/i],
            ['x-correlation-id', /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i],
            ['traceparent', /^[0-9a-f]{2}-[0-9a-f]{32}-[0-9a-f]{16}-[0-9a-f]{2}$/i],
            ['cf-ray', /^[0-9a-f]{16,32}-[A-Z]{3}$/]
          ];
          traceHeaders.forEach(function(entry) {
            const value = r.headers.get(entry[0]);
            if (value && entry[1].test(value)) lines.push(entry[0] + '=' + value);
          });
          diagnostic = lines.join(String.fromCharCode(10));
        }
        return { status: r.status, text: t, diagnostic: diagnostic };
        """
        var args: [String: Any] = ["url": url, "method": method, "headersJSON": headersJSON, "body": NSNull()]
        if let body { args["body"] = body }
        let result = try await webView.callAsyncJavaScript(js, arguments: args, in: nil, contentWorld: .page)
        guard let dict = result as? [String: Any],
              let status = dict["status"] as? Int,
              let text = dict["text"] as? String else {
            throw AuthError.message("响应异常")
        }
        return (status, text, dict["diagnostic"] as? String)
    }

    @discardableResult
    private func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        let fetched = try await webFetch(url: url.absoluteString, method: "GET", headers: [:], body: nil)
        let response = HTTPURLResponse(url: url, statusCode: fetched.status, httpVersion: nil, headerFields: nil)!
        return (Data(fetched.text.utf8), response)
    }

    private func postJSON(path: String, body: [String: Any], includeCSRF: Bool) async throws -> [String: Any] {
        var headers: [String: String] = [
            "Content-Type": "application/json",
            "X-Hatch-Waterfall-Id": waterfallId,
            "X-Hatch-Caa-Reg-Entry-Point": "login_home",
        ]
        if includeCSRF, let csrfToken {
            headers["X-Hatch-CSRF-Token"] = csrfToken
        }
        let bodyJSON = (try? JSONSerialization.data(withJSONObject: body))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let fetched = try await webFetch(
            url: baseURL.appendingPathComponent(path).absoluteString,
            method: "POST", headers: headers, body: bodyJSON)
        let (status, text, diagnostic) = fetched
        let data = Data(text.utf8)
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
