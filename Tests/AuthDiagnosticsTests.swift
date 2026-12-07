import Foundation
import WebKit
import Darwin

private struct DiagnosticFailure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw DiagnosticFailure(message: message) }
}

@main
struct AuthDiagnosticsTests {
    @MainActor
    static func main() async {
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            FileHandle.standardError.write(Data("FAIL: authentication diagnostics exceeded 60 seconds\n".utf8))
            exit(1)
        }
        do {
            try await pageRequestObservation()
            print("PASS: authentication request metadata observed without changing the response")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func pageRequestObservation() async throws {
        let secret = "CANARY_PRIVATE_TOKEN_0123456789"
        let payload = "{\"csrf_token\":\"\(secret)\",\"flow_state\":\"started\",\"private_detail\":\"\(secret)\"}"
        let server = try LoopbackHTTPServer { request in
            switch request.url?.path {
            case "/":
                return (200, ["Content-Type": "text/html"], Data("<!doctype html><title>Auth fixture</title>".utf8))
            case "/api/auth/native/restart":
                try require(request.httpMethod == "POST", "Fixture must observe the actual authentication POST")
                return (200, ["Content-Type": "application/json", "X-Private": secret], Data(payload.utf8))
            default:
                throw DiagnosticFailure(message: "Unexpected diagnostic fixture request")
            }
        }
        defer { server.stop() }
        let origin = URL(string: String(server.url.absoluteString.dropLast()))!
        #if LEGACY_AUTH_DIAGNOSTICS
        let script = legacyDiagnosticsPageScript
        #else
        let script = AuthDiagnostics.pageScript(origin: origin)
        #endif
        let browser = DiagnosticBrowser(script: script)
        try await browser.load(server.url)
        let response = try await browser.run("""
            const response = await fetch('/api/auth/native/restart?secret=' + encodeURIComponent(secret), {
                method: 'POST', headers: {'Content-Type': 'application/json'}, body: '{}'
            });
            return {status: response.status, body: await response.text()};
            """, arguments: ["secret": secret]) as? [String: Any]
        try require(response?["status"] as? Int == 200 && response?["body"] as? String == payload,
                    "Observation must preserve the caller's status and complete original body")
        try require(server.received.contains { $0.url?.path == "/api/auth/native/restart" },
                    "A real loopback authentication request must happen before checking diagnostics")
        let deadline = Date().addingTimeInterval(2)
        while browser.events.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #if LEGACY_AUTH_DIAGNOSTICS
        if browser.events.isEmpty {
            FileHandle.standardError.write(Data("FAIL[EXPECTED_AUTH_DIAGNOSTIC_GAP]: legacy page hook allowed the real authentication response but produced no structured network diagnostic\n".utf8))
            exit(42)
        }
        #endif
        try require(!browser.events.isEmpty, "Authentication request must produce structured diagnostics")
        let data = try JSONSerialization.data(withJSONObject: browser.events, options: [.sortedKeys])
        let rendered = String(decoding: data, as: UTF8.self)
        try require(!rendered.contains(secret) && !rendered.contains("secret="),
                    "Diagnostic output must exclude response values and URL query secrets")
    }
}

@MainActor
private final class DiagnosticBrowser: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    var events: [[String: Any]] = []
    private var loaded = false
    private var failure: Error?

    init(script: String) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(
            WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(self, name: "shellAuthDiagnostic")
        webView.navigationDelegate = self
    }

    func load(_ url: URL) async throws {
        webView.load(URLRequest(url: url))
        let deadline = Date().addingTimeInterval(10)
        while !loaded && Date() < deadline {
            if let failure { throw failure }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try require(loaded, "Diagnostic fixture page did not finish loading")
    }

    func run(_ body: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Any?, Error>) in
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                switch result {
                case .success(let value): pending.resume(returning: value)
                case .failure(let error): pending.resume(throwing: error)
                }
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let event = message.body as? [String: Any] { events.append(event) }
        else if let text = message.body as? String, let data = text.data(using: .utf8),
                let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { events.append(event) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failure = error }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failure = error }
}
