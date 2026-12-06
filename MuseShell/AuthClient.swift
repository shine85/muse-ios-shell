import Foundation
import WebKit

/// Native login client for auth.muse.ai (email/phone + verification code).
/// Endpoint details are filled in from a HAR capture of the real web login
/// flow; see the TODO markers. Cookies obtained here are copied into the
/// web view's cookie store so the shell opens already signed in.
final class AuthClient {
    static let shared = AuthClient()

    private let session: URLSession
    private let cookieStorage = HTTPCookieStorage.shared

    private init() {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = cookieStorage
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        session = URLSession(configuration: config)
    }

    enum AuthError: Error, LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }

    /// Step 1: ask the server to send a verification code to the email/phone.
    func requestCode(identifier: String) async throws {
        // TODO(from HAR): real endpoint, method, headers and body fields.
        // Expected shape: GET the auth page first to collect anti-bot tokens
        // (lsd / jazoest / csrf) and initial cookies, then POST the identifier.
        throw AuthError.message("接口待抓包确认")
    }

    /// Step 2: submit the verification code; on success the session cookies
    /// are copied into the WKWebView cookie store.
    func verifyCode(identifier: String, code: String) async throws {
        // TODO(from HAR): real endpoint, method, headers and body fields.
        throw AuthError.message("接口待抓包确认")
    }

    /// Copy every cookie from the URLSession storage into the web view store.
    func syncCookiesToWebView() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in cookieStorage.cookies ?? [] {
            await store.setCookie(cookie)
        }
    }

    // MARK: - Helpers ready for the HAR-driven implementation

    func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AuthError.message("响应异常")
        }
        return (data, http)
    }

    /// Extract a token value from HTML by regex capture group 1.
    func extractToken(from html: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(html.startIndex..., in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              match.numberOfRanges > 1,
              let tokenRange = Range(match.range(at: 1), in: html) else { return nil }
        return String(html[tokenRange])
    }
}
