import Foundation
import WebKit

private struct Failure: Error { let message: String }
private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Failure(message: message) }
}

@main
struct LegacyWebKitAuthBridgeTests {
    @MainActor static func main() async {
        do {
            let server = try LoopbackHTTPServer { request in
                let path = request.url!.path
                if request.httpMethod == "GET" {
                    return (200, ["Content-Type": "text/html"], Data("<!doctype html><title>fixture</title>".utf8))
                }
                let headersOK = request.value(forHTTPHeaderField: "Sec-Fetch-Site") == "same-origin" && request.value(forHTTPHeaderField: "Sec-Fetch-Dest") == "empty" && request.value(forHTTPHeaderField: "Sec-Fetch-Mode") == "cors"
                if !headersOK { return (403, ["Content-Type": "application/json"], Data("{\"error\":\"Forbidden\"}".utf8)) }
                if path == "/api/auth/check" {
                    let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
                    let body = try JSONSerialization.data(withJSONObject: ["cookie": cookie, "body": String(data: request.httpBody ?? Data(), encoding: .utf8) ?? "", "origin": request.value(forHTTPHeaderField: "Origin") ?? ""])
                    return (200, ["Content-Type": "application/json"], body)
                }
                if path == "/api/hatch/token" {
                    return (403, ["Content-Type": "application/json", "Set-Cookie": "fixture_auth=; Max-Age=0; Path=/; HttpOnly"], Data("{\"error\":\"fixture-denied\"}".utf8))
                }
                if path == "/api/auth/native/start" { return (302, ["Location": "/redirect-target"], Data()) }
                return (201, ["Content-Type": "application/json", "Set-Cookie": "fixture_auth=rotated; Path=/; HttpOnly"], Data("{\"csrf_token\":\"fixture-only\"}".utf8))
            }
            defer { server.stop() }
            fixtureOrigin = URL(string: String(server.url.absoluteString.dropLast()))!
            let driver = Driver(origin: fixtureOrigin)
            try await driver.load()
            let result = try await driver.run("""
                const first = await fetch('/api/auth/native/restart', {method:'POST',body:'{\"unicode\":\"字节+/=\"}',headers:{'Content-Type':'application/json'}});
                if (first.status !== 201) return 'missing-metadata:' + first.status;
                if (first.url !== location.origin + '/api/auth/native/restart' || first.type !== 'basic') return 'response-properties';
                const duplicate = first.clone();
                if (!(await first.json()).csrf_token || !(await duplicate.json()).csrf_token) return 'clone-body';
                if (first.headers.get('set-cookie') !== null || document.cookie.includes('fixture_auth')) return 'httpOnly-leak';
                const next = await fetch('/api/auth/check',{method:'POST',body:'byte-fixture'});
                const read = await next.json();
                if (!read.cookie.includes('fixture_auth=rotated') || read.body !== 'byte-fixture' || read.origin !== location.origin) return 'cookie-or-byte-loss';
                const omit = await fetch('/api/auth/check',{method:'POST',body:'{}',credentials:'omit'});
                if ((await omit.json()).cookie !== '') return 'omit-sent-cookie';
                const denied = await fetch('/api/hatch/token',{method:'POST',body:'{}'});
                if (denied.status !== 403 || (await denied.json()).error !== 'fixture-denied') return 'failure-hidden';
                const deleted = await fetch('/api/auth/check',{method:'POST',body:'{}'});
                if ((await deleted.json()).cookie.includes('fixture_auth=')) return 'cookie-delete-loss';
                try { await fetch('/api/auth/native/start',{method:'POST',body:'{}'}); return 'redirect-followed'; } catch (_) {}
                try { await fetch('/api/auth/native/restart',{method:'POST',body:'{}',headers:{'Authorization':'must-not-send'}}); return 'unsafe-header-sent'; } catch (_) {}
                const abort = new AbortController(); abort.abort();
                try { await fetch('/api/auth/native/restart',{method:'POST',body:'{}',signal:abort.signal}); return 'pre-cancel-sent'; } catch (e) { if(e.name !== 'AbortError') return 'wrong-abort'; }
                return 'passed';
                """) as? String
            try check(result == "passed", "Actual WK/native bridge failed: \(result ?? "missing result")")
            try check(!server.received.contains { $0.url?.path == "/redirect-target" }, "Redirect must not reach the destination")
            let cookies = await driver.browser.configuration.websiteDataStore.httpCookieStore.allCookies()
            try check(!cookies.contains { $0.name == "fixture_auth" }, "Expired response cookie must be removed from the actual WK store")
            print("PASS: real WK/native loopback metadata, Cookie rotation/HttpOnly/deletion/omit, bytes, HTTP errors, redirect rejection, Response clone and pre-cancellation")
        } catch {
            let text = (error as? Failure)?.message ?? error.localizedDescription
            FileHandle.standardError.write(Data("FAIL: \(text)\n".utf8)); exit(1)
        }
    }
}

var fixtureOrigin = URL(string: "http://127.0.0.1")!

@MainActor
private final class Driver: NSObject, WKNavigationDelegate {
    let browser: WKWebView
    let bridge = LegacyWebKitAuthBridge(userAgent: "fixture-agent")
    let origin: URL
    init(origin: URL) {
        self.origin = origin
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(WKUserScript(source: LegacyWebKitAuthBridge.pageScript(origin: origin), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: LegacyWebKitAuthBridge.handlerName)
        browser = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        bridge.attach(to: browser)
        browser.navigationDelegate = self
    }
    private var loading: CheckedContinuation<Void, Error>?
    func load() async throws {
        try await withCheckedThrowingContinuation { continuation in
            loading = continuation
            browser.load(URLRequest(url: origin.appendingPathComponent("login")))
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loading?.resume(); loading = nil }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { loading?.resume(throwing:error); loading=nil }
    func run(_ script: String) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            browser.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) { result in continuation.resume(with: result) }
        }
    }
}
