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
            #if !LEGACY_AUTH_DIAGNOSTICS
            try pageBootCorrelationAndSanitization()
            #endif
            #if !LEGACY_AUTH_DIAGNOSTICS
            try nativeSanitizationAndBoundedHistory()
            #endif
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
            case "/api/auth/native/start":
                let scenario = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
                switch scenario {
                case "html": return (403, ["Content-Type": "text/html"], Data("<!doctype html><title>\(secret)</title>".utf8))
                case "array": return (200, ["Content-Type": "application/json"], Data("[\"\(secret)\"]".utf8))
                case "missing": return (200, ["Content-Type": "application/json"], Data("{\"private\":\"\(secret)\"}".utf8))
                case "empty": return (200, ["Content-Type": "application/json"], Data("{\"csrf_token\":\"\"}".utf8))
                case "typed": return (200, ["Content-Type": "application/json"], Data("{\"csrf_token\":7,\"flow_state\":\"\(secret)\"}".utf8))
                case "large": return (200, ["Content-Type": "application/json"], Data(("{\"padding\":\"" + String(repeating: "x", count: 40_000) + "\"}").utf8))
                default: throw DiagnosticFailure(message: "Unexpected start fixture scenario")
                }
            case "/api/hatch/token":
                return (401, ["Content-Type": "application/json"], Data("{\"code\":\"hatch_vm_auth_no_match\",\"private\":\"\(secret)\"}".utf8))
            case "/api/auth/native/send-otp", "/api/auth/native/restart-extra":
                return (200, ["Content-Type": "application/json"], Data("{}".utf8))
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
        #if !LEGACY_AUTH_DIAGNOSTICS
        let first = try await browser.waitForEvent(stage: "restart", after: 0)
        try require(first["event"] as? String == "page_auth" && first["stage"] as? String == "restart" &&
                    first["status"] as? Int == 200 && first["format"] as? String == "object" &&
                    first["csrf"] as? String == "string" && first["flow"] as? String == "started",
                    "Restart metadata must classify the observed response without copying its values")
        let cases = [("html", "html", "absent"), ("array", "array", "absent"),
                     ("missing", "object", "absent"), ("empty", "object", "empty-string"),
                     ("typed", "object", "number"), ("large", "too-large", "absent")]
        for (scenario, format, csrf) in cases {
            let before = browser.events.count
            let result = try await browser.run("""
                const promise = fetch('/api/auth/native/start?case=' + scenario, {method:'POST', body:'{}'});
                const samePromise = promise === window.__fixtureOriginalPromise;
                const response = await promise;
                const text = await response.text();
                return {samePromise, status: response.status, length: text.length};
                """, arguments: ["scenario": scenario]) as? [String: Any]
            try require(result?["samePromise"] as? Bool == true, "Hook must return the exact original fetch Promise")
            try require(result?["status"] as? Int == (scenario == "html" ? 403 : 200), "Hook must preserve non-2xx responses")
            if scenario == "large" {
                try require(result?["length"] as? Int == 40_014, "Diagnostic size limit must not truncate the caller's response body")
            }
            let event = try await browser.waitForEvent(stage: "start", after: before)
            try require(event["format"] as? String == format, "Response format classification mismatch for \(scenario)")
            if scenario != "large" && scenario != "html" && scenario != "array" {
                try require(event["csrf"] as? String == csrf, "CSRF must expose only its type for \(scenario)")
            }
            if scenario == "typed" { try require(event["flow"] as? String == "other", "Unknown flow values must be redacted") }
        }
        let tokenBefore = browser.events.count
        let token = try await browser.run("return (await fetch('/api/hatch/token', {method:'POST', body:'{}'})).status;") as? Int
        try require(token == 401, "Token fixture must preserve unauthorized status")
        let tokenEvent = try await browser.waitForEvent(stage: "hatch-token", after: tokenBefore)
        try require(tokenEvent["status"] as? Int == 401 && tokenEvent["errorCode"] as? String == "hatch_vm_auth_no_match", "Token diagnostics must expose only the whitelisted error code")
        let beforeUnwatched = browser.events.count
        _ = try await browser.run("""
            await fetch('/api/auth/native/restart-extra', {method:'POST', body:'{}'});
            return true;
            """)
        try await Task.sleep(nanoseconds: 150_000_000)
        try require(browser.events.count == beforeUnwatched, "Only exact authentication paths may be observed")
        try await foreignOriginMustNotObserve(script: script)
        _ = try await browser.run("window.__shellErrors = [secret]; return true;", arguments: ["secret": secret])
        let pageSummary = try await browser.run("return " + AuthDiagnostics.pageSummaryScript) as? String
        let exportLog = AuthDiagnostics()
        browser.events.forEach { exportLog.record($0) }
        let privateURL = URL(string: "https://muse.ai/login?token=\(secret)#\(secret)")!
        let report = exportLog.export(pageSummary: pageSummary, url: privateURL, build: "148.1")
        let reportJSON = try JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any]
        try require(reportJSON?["legacyErrorCount"] as? Int == 1,
                    "Export must count legacy page errors without including their text")
        let exportedEvents = reportJSON?["authDiagnostics"] as? [[String: Any]]
        try require(exportedEvents?.contains { $0["stage"] as? String == "restart" && $0["format"] as? String == "object" } == true,
                    "Safe export must retain the observed authentication event")
        try require(!report.contains(secret) && !report.contains("token=") && !report.contains("__shellErrors"),
                    "Export must not leak legacy error text or URL query and fragment values")
        let maliciousSummary = "{\"ready\":\"\(secret)\",\"legacyErrorCount\":1,\"unknown\":\"\(secret)\",\"errors\":[\"\(secret)\"]}"
        let maliciousReport = exportLog.export(pageSummary: maliciousSummary, url: privateURL, build: "148.1")
        let maliciousJSON = try JSONSerialization.jsonObject(with: Data(maliciousReport.utf8)) as? [String: Any]
        try require(maliciousJSON?["ready"] as? String == "unknown" && maliciousJSON?["legacyErrorCount"] as? Int == 1 &&
                    maliciousJSON?["unknown"] == nil && maliciousJSON?["errors"] == nil && !maliciousReport.contains(secret),
                    "Untrusted summary fields and unknown ready values must not pass into the export")
        #endif
        let data = try JSONSerialization.data(withJSONObject: browser.events, options: [.sortedKeys])
        let rendered = String(decoding: data, as: UTF8.self)
        try require(!rendered.contains(secret) && !rendered.contains("secret="),
                    "Diagnostic output must exclude response values and URL query secrets")
    }

    #if !LEGACY_AUTH_DIAGNOSTICS
    @MainActor
    private static func pageBootCorrelationAndSanitization() throws {
        let secret = "CANARY_PAGE_BOOT_SECRET_012345"
        let diagnostics = AuthDiagnostics()
        diagnostics.record(["event":"page_state", "stage":"boot", "pageBootId":"0123456789abcdef0123456789abcdef", "sinceBootMs":0, "visibility":"visible"])
        diagnostics.record(["event":"auth_bridge", "stage":"vm-wake", "result":"started", "elapsedMs":18, "url":secret])
        diagnostics.record(["event":"page_runtime", "stage":"muse-error-ui", "result":"visible", "message":secret])
        diagnostics.record(["event":"page_runtime", "stage":"native-activation", "result":"completed", "becameFirstResponder":true, "resignedFirstResponder":false])
        diagnostics.record(["event":"page_runtime", "stage":"error", "pageBootId":secret, "error":"private error"])
        let events = diagnostics.events
        try require(events.count == 5 && events[1]["pageBootId"] as? String == "0123456789abcdef0123456789abcdef" &&
                    events[2]["pageBootId"] as? String == "0123456789abcdef0123456789abcdef" &&
                    events[2]["sinceBootMs"] is Int &&
                    events[3]["becameFirstResponder"] as? Bool == true && events[3]["resignedFirstResponder"] == nil &&
                    events[4]["pageBootId"] as? String == "0123456789abcdef0123456789abcdef",
                    "Native and page events must correlate only to a validated page-boot identifier")
        let report = diagnostics.export(pageSummary: nil, url: URL(string:"https://muse.ai/"), build:"143")
        let reportObject = try JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any]
        try require(reportObject?["diagnosticsVersion"] as? Int == 3 && !report.contains(secret),
                    "Version 3 export must identify the trace format and exclude attacker-controlled fields")
        diagnostics.resetPageBoot()
        diagnostics.record(["event":"navigation", "stage":"return", "result":"finished"])
        try require(diagnostics.events.last?["pageBootId"] == nil,
                    "A new document navigation must not inherit the prior page-boot correlation ID")
    }

    @MainActor
    private static func foreignOriginMustNotObserve(script: String) async throws {
        let foreign = try LoopbackHTTPServer { request in
            if request.url?.path == "/api/auth/native/restart" {
                return (200, ["Content-Type": "application/json"], Data("{\"csrf_token\":\"private\"}".utf8))
            }
            return (200, ["Content-Type": "text/html"], Data("<!doctype html><title>Other origin</title>".utf8))
        }
        defer { foreign.stop() }
        let browser = DiagnosticBrowser(script: script)
        try await browser.load(foreign.url)
        _ = try await browser.run("return (await fetch('/api/auth/native/restart', {method:'POST',body:'{}'})).status;")
        try await Task.sleep(nanoseconds: 150_000_000)
        try require(browser.events.isEmpty, "A different origin must not install the authentication observer")
    }

    @MainActor
    private static func nativeSanitizationAndBoundedHistory() throws {
        let secret = "CANARY_NATIVE_PRIVATE_0123456789"
        let url = URL(string: "https://user:password@muse.ai/api/auth/native/restart?token=\(secret)#\(secret)")!
        let response = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json; private=\(secret)", "Set-Cookie": "session=\(secret)"])!
        let data = Data("{\"csrf_token\":\"\(secret)\",\"flow_state\":\"\(secret)\",\"detail\":\"\(secret)\"}".utf8)
        let event = AuthDiagnostics.responseEvent(stage: "restart", response: response, data: data)
        try require(event["status"] as? Int == 403 && event["format"] as? String == "object" &&
                    event["csrf"] as? String == "string" && event["flow"] as? String == "other",
                    "Native metadata must classify HTTP status and JSON fields without secret values")
        let tokenURL = URL(string: "https://muse.ai/api/hatch/token")!
        let tokenResponse = HTTPURLResponse(url: tokenURL, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        let tokenData = Data("{\"code\":\"hatch_vm_auth_no_match\",\"private\":\"\(secret)\"}".utf8)
        let tokenEvent = AuthDiagnostics.responseEvent(stage: "hatch-token", response: tokenResponse, data: tokenData)
        let vmRequest = try JSONSerialization.data(withJSONObject: [
            "vmAddress": "wss://\(secret).metaaivm.com/", "vmName": secret, "force_refresh": true
        ])
        let vmFacts = AuthDiagnostics.requestFacts(stage: "hatch-token", body: vmRequest)
        try require(vmFacts["vmBinding"] as? String == "match" && vmFacts["forceRefreshEnabled"] as? Bool == true &&
                    !String(describing: vmFacts).contains(secret), "Token request facts must compare VM identity locally without exporting it")
        let mismatchRequest = try JSONSerialization.data(withJSONObject: [
            "vmAddress": "wss://different-\(secret).metaaivm.com/", "vmName": secret, "force_refresh": true
        ])
        try require(AuthDiagnostics.requestFacts(stage: "hatch-token", body: mismatchRequest)["vmBinding"] as? String == "mismatch",
                    "Token request facts must detect a mismatching VM address and name")
        let authCheckBody = try JSONSerialization.data(withJSONObject: ["ok": true, "outcome": "validated", "access_token": secret, "private": secret])
        let authCheckFacts = AuthDiagnostics.responseFacts(stage: "auth-check", status: 200, data: authCheckBody)
        try require(authCheckFacts["authCheckOK"] as? Bool == true && authCheckFacts["authCheckOutcome"] as? String == "validated" &&
                    authCheckFacts["accessTokenPresent"] as? Bool == true && !String(describing: authCheckFacts).contains(secret),
                    "Auth-check facts must disclose validation and token presence only")
        let rejectedAuthCheck = AuthDiagnostics.responseFacts(stage: "auth-check", status: 401, data: authCheckBody)
        try require(rejectedAuthCheck["authCheckOutcome"] as? String == "http-error" && rejectedAuthCheck["authCheckOK"] == nil &&
                    rejectedAuthCheck["accessTokenPresent"] == nil, "An HTTP auth-check failure must not be labeled validated from its response body")
        try require(tokenEvent["errorCode"] as? String == "hatch_vm_auth_no_match" && !String(describing: tokenEvent).contains(secret),
                    "Native token diagnostics must retain only a whitelisted error code")
        let unknownCodeData = Data("{\"code\":\"forbidden\",\"private\":\"\(secret)\"}".utf8)
        let unknownCodeEvent = AuthDiagnostics.responseEvent(stage: "hatch-token", response: tokenResponse, data: unknownCodeData)
        try require(unknownCodeEvent["errorCode"] == nil && !String(describing: unknownCodeEvent).contains(secret),
                    "Unverified native error codes must be omitted")
        let successURL = URL(string: "https://muse.ai/api/hatch/token")!
        let successResponse = HTTPURLResponse(url: successURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        let successEvent = AuthDiagnostics.responseEvent(stage: "hatch-token", response: successResponse, data: tokenData)
        try require(successEvent["errorCode"] == nil, "Error codes must only be recorded for failed HTTP responses")
        let route = AuthDiagnostics.safeRoute(url)
        try require(route == "native-restart", "Known route must be a fixed label without credentials, query, or fragment")
        let settingsURL = URL(string: "https://muse.ai/thread/123e4567-e89b-12d3-a456-426614174000")!
        try require(AuthDiagnostics.safeRoute(settingsURL) == "other", "Thread URLs must not expose conversation identifiers in diagnostics")
        let settingsLog = AuthDiagnostics()
        let settingsEvent = ["event": "auth_bridge", "stage": "usage-settings", "route": "usage-settings", "result": "finished", "status": 200, "mime": AuthDiagnostics.mime("text/x-component; charset=utf-8"), "bytes": 4096, "usageSettings": true, "body": secret] as [String: Any]
        settingsLog.record(settingsEvent)
        try require(settingsLog.events.last?["stage"] as? String == "usage-settings" && settingsLog.events.last?["route"] as? String == "usage-settings" && settingsLog.events.last?["mime"] as? String == "flight" && settingsLog.events.last?["bytes"] as? Int == 4096 && settingsLog.events.last?["usageSettings"] as? Bool == true, "Exact settings bridge metadata must be retained as bounded and sanitized facts")
        try require(!String(describing: settingsLog.events).contains(secret), "Settings bridge diagnostics must never retain response bytes")
        let log = AuthDiagnostics()
        log.record(event)
        try require(log.events.count == 1 && log.events[0]["status"] as? Int == 403,
                    "Native diagnostics must retain safe structured metadata")
        var poisoned = event
        poisoned["detail"] = secret
        poisoned["body"] = secret
        poisoned["unknown"] = secret
        poisoned["error"] = secret
        poisoned["reason"] = secret
        log.record(poisoned)
        try require(log.events.count == 2 && log.events[1]["status"] as? Int == 403,
                    "Unknown fields must not discard the valid fields of a bounded event")
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: log.events), as: UTF8.self)
        try require(!serialized.contains(secret) && !serialized.contains("password"), "Native record must discard unknown fields and enum values")
        let bounded = AuthDiagnostics()
        bounded.record(["event":"auth_bridge", "stage":"hatch-token", "reason":"timeout", "result":"failed", "elapsedMs":30_000, "code":-1001, "body":secret])
        bounded.record(["event":"websocket", "result":"closed", "code":1000, "reason":secret, "url":secret])
        try require(bounded.events[0]["reason"] as? String == "timeout" && bounded.events[0]["elapsedMs"] as? Int == 30_000 && bounded.events[0]["code"] as? Int == -1001, "Timeout diagnostics must retain only numeric duration/code and fixed reason")
        try require(bounded.events[1]["code"] as? Int == 1000 && bounded.events[1]["reason"] == nil && bounded.events[1]["url"] == nil, "Socket close reasons and URLs must be discarded")
        let safeFacts = AuthDiagnostics()
        safeFacts.record(["event":"auth_bridge", "stage":"hatch-token", "result":"started", "vmAddressType":"string", "vmNameType":"string", "forceRefreshType":"boolean", "vmBinding":"match", "forceRefreshEnabled":true, "vmAddress":secret])
        safeFacts.record(["event":"auth_bridge", "stage":"auth-check", "result":"finished", "authCheckOK":true, "authCheckOutcome":"validated", "accessTokenType":"string", "accessTokenPresent":true, "access_token":secret])
        safeFacts.record(["event":"websocket", "result":"closed", "target":"vm-gateway", "code":1006, "host":secret])
        let factsText = String(decoding: try JSONSerialization.data(withJSONObject: safeFacts.events), as: UTF8.self)
        try require(safeFacts.events[0]["vmBinding"] as? String == "match" && safeFacts.events[0]["forceRefreshEnabled"] as? Bool == true &&
                    safeFacts.events[1]["authCheckOutcome"] as? String == "validated" && safeFacts.events[1]["accessTokenPresent"] as? Bool == true &&
                    safeFacts.events[2]["target"] as? String == "vm-gateway" && !factsText.contains(secret),
                    "Exported gateway facts must be fixed classifications without VM, token, URL, or host values")
        let history = AuthDiagnostics()
        for status in 200..<270 { history.record(["event": "native_auth", "stage": "restart", "status": status]) }
        try require(history.events.count == 64 && history.events.first?["status"] as? Int == 206 &&
                    history.events.last?["status"] as? Int == 269, "Diagnostic history must retain only the newest 64 events")
        let previous = history.events.count
        history.record(["event": "native_auth", "stage": "restart", "unknown": String(repeating: "x", count: 3000)])
        try require(history.events.count == previous && history.events.last?["status"] as? Int == 269,
                    "Oversized bridge messages must be rejected before recording")
    }
    #endif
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
        configuration.userContentController.addUserScript(WKUserScript(source: """
            (function() {
                const original = window.fetch;
                window.fetch = function() {
                    const promise = original.apply(this, arguments);
                    window.__fixtureOriginalPromise = promise;
                    return promise;
                };
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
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

    func waitForEvent(stage: String, after index: Int) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if let event = events.dropFirst(index).first(where: {
                $0["stage"] as? String == stage && $0["format"] != nil
            }) { return event }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw DiagnosticFailure(message: "Missing structured authentication event for \(stage)")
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
