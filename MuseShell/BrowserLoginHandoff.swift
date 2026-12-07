import Foundation
import WebKit

/// Completes the native flow in the existing browser tab. A submitted navigation
/// is a handoff, not evidence that the remote service has authenticated the user.
@MainActor
final class BrowserLoginHandoff {
    struct Request {
        let token: String?
        let returnTo: String
    }

    enum HandoffError: Error, LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }

    private weak var webView: WKWebView?
    private let origin: URL
    private let bootstrapURL: URL
    private var continuation: CheckedContinuation<Void, Error>?
    private var expectedURL: URL?
    private var expectedMethod: String?
    private var attemptID: UUID?
    private var timeoutTask: Task<Void, Never>?
    private var cancelledURL: URL?
    private var cancelledMethod: String?

    init(webView: WKWebView,
         origin: URL = URL(string: "https://muse.ai")!,
         bootstrapURL: URL = URL(string: "https://auth.meta.com/hatch/session/bootstrap/")!) {
        self.webView = webView
        self.origin = origin
        self.bootstrapURL = bootstrapURL
    }

    func submit(token: String?, returnTo: String) async throws {
        try Task.checkCancellation()
        guard attemptID == nil else { throw HandoffError.message("网页认证正在交接，请稍候") }
        guard let webView, !webView.isLoading,
              let current = webView.url, Self.sameOrigin(current, origin) else {
            throw HandoffError.message("请等待 Muse 网页加载完成，再使用原生登录")
        }
        guard token == nil || !token!.isEmpty else {
            throw HandoffError.message("登录接口返回了空的认证凭据，请重新登录")
        }
        guard let destination = Self.returnURL(returnTo, origin: origin) else {
            throw HandoffError.message("登录接口返回了无效的网页返回路径")
        }

        let id = UUID()
        attemptID = id
        expectedURL = Self.withoutFragment(token == nil ? destination : bootstrapURL)
        expectedMethod = token == nil ? "GET" : "POST"
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending in
                continuation = pending
                timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 10_000_000_000) }
                    catch { return }
                    self?.finish(id: id, error: HandoffError.message("网页未发起认证跳转，请重试"))
                }
                webView.callAsyncJavaScript(Self.submitScript,
                    arguments: ["token": token as Any? ?? NSNull(),
                                "returnTo": returnTo,
                                "origin": Self.originString(origin),
                                "bootstrapURL": bootstrapURL.absoluteString],
                    in: nil, in: .defaultClient) { [weak self] result in
                        Task { @MainActor in
                            guard let self, self.attemptID == id else { return }
                            switch result {
                            case .success(let value):
                                guard let state = value as? String, state == "submitted" else {
                                    self.finish(id: id, error: HandoffError.message("当前网页无法继续认证，请重新打开 Muse 后重试"))
                                    return
                                }
                            case .failure:
                                // Only the matching navigation callback can confirm
                                // a handoff if navigation invalidates the JS context.
                                self.finish(id: id, error: HandoffError.message("网页认证交接失败，请重新登录"))
                            }
                        }
                    }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id: id, error: CancellationError()) }
        }
    }

    func observeNavigation(in webView: WKWebView, request: URLRequest, isMainFrame: Bool) {
        guard webView === self.webView, isMainFrame,
              let id = attemptID, request.httpMethod == expectedMethod,
              request.url.map(Self.withoutFragment) == expectedURL else { return }
        finish(id: id, error: nil)
    }

    func shouldCancelNavigation(in webView: WKWebView, request: URLRequest, isMainFrame: Bool) -> Bool {
        webView === self.webView && isMainFrame && request.httpMethod == cancelledMethod &&
            request.url.map(Self.withoutFragment) == cancelledURL
    }

    private func finish(id: UUID, error: Error?) {
        guard attemptID == id else { return }
        let pending = continuation
        if error != nil {
            cancelledURL = expectedURL
            cancelledMethod = expectedMethod
        }
        continuation = nil
        attemptID = nil
        expectedURL = nil
        expectedMethod = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        if let error { pending?.resume(throwing: error) }
        else { pending?.resume() }
    }

    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme == rhs.scheme && lhs.host == rhs.host && lhs.port == rhs.port
    }

    private static func withoutFragment(_ url: URL) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.fragment = nil
        return parts.url!
    }

    private static func originString(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        return parts.string!
    }

    private static func returnURL(_ path: String, origin: URL) -> URL? {
        guard !path.isEmpty, path.count <= 4096, path.hasPrefix("/"),
              !path.hasPrefix("//"), !path.contains("\\"),
              let url = URL(string: path, relativeTo: origin)?.absoluteURL,
              sameOrigin(url, origin) else { return nil }
        return url
    }

    // Arguments stay outside script source, URLs and logs. Session storage is
    // deliberately written at the Muse origin, as in the official web flow.
    private static let submitScript = """
    if (location.origin !== origin || !document.body) return 'wrong_page';
    const target = new URL(returnTo, origin);
    if (target.origin !== origin) return 'invalid_return';
    if (token === null) {
      location.assign(target.href);
      return 'submitted';
    }
    // A fresh native verification is a new attempt, even after a prior failed
    // handoff. Swift serializes submissions; the page retains its own marker.
    sessionStorage.setItem('auth_meta_session_bootstrap_attempted', '1');
    if (returnTo === '/') sessionStorage.removeItem('auth_meta_post_login_return_to');
    else sessionStorage.setItem('auth_meta_post_login_return_to', target.pathname + target.search + target.hash);
    const form = document.createElement('form');
    form.method = 'POST';
    form.action = bootstrapURL;
    form.enctype = 'application/x-www-form-urlencoded';
    form.hidden = true;
    const input = document.createElement('input');
    input.type = 'hidden';
    input.name = 'frl_access_token';
    input.value = token;
    form.appendChild(input);
    document.body.appendChild(form);
    form.submit();
    form.remove();
    return 'submitted';
    """
}
