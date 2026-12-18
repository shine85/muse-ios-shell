import Foundation
import WebKit
import CryptoKit

private struct Failure: Error { let message: String }
private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Failure(message: message) }
}

@main
struct LegacyWebKitAuthBridgeTests {
    @MainActor static func main() async {
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            FileHandle.standardError.write(Data("FAIL: legacy bridge test exceeded 60 seconds\n".utf8)); exit(1)
        }
        do {
            let server = try LoopbackHTTPServer { request in
                let path = request.url!.path
                if path == "/fixture-websocket", let key = request.value(forHTTPHeaderField: "Sec-WebSocket-Key") {
                    let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                    return (101, ["Upgrade":"websocket", "Sec-WebSocket-Accept":accept], Data([0x88, 0x02, 0x03, 0xe8]))
                }
                if request.httpMethod == "GET" {
                    return (200, ["Content-Type": "text/html"], Data("<!doctype html><title>fixture</title><script>window.earlyRequest=fetch('/api/auth/check',{method:'POST',body:'{}'}).then(r=>r.status);</script>".utf8))
                }
                let headersOK = request.value(forHTTPHeaderField: "Sec-Fetch-Site") == "same-origin" && request.value(forHTTPHeaderField: "Sec-Fetch-Dest") == "empty" && request.value(forHTTPHeaderField: "Sec-Fetch-Mode") == "cors"
                if !headersOK { return (403, ["Content-Type": "application/json"], Data("{\"error\":\"Forbidden\"}".utf8)) }
                if path == "/" && String(data: request.httpBody ?? Data(), encoding: .utf8) == "[\"settings\"]" {
                    return (201, ["Content-Type": "text/x-component"], Data("0:\"fixture-flight\"\n".utf8))
                }
                if path == "/api/auth/save-account" { return (200, ["Set-Cookie": "fixture_parallel=kept; Path=/; HttpOnly"], Data("{}".utf8)) }
                if path == "/api/hatch/stateful-sharing" {
                    if String(data: request.httpBody ?? Data(), encoding: .utf8) == "slow" { Thread.sleep(forTimeInterval: 0.25) }
                    return (200, ["Set-Cookie": "fixture_cancel=must-not-write; Path=/; HttpOnly"], Data("{}".utf8))
                }
                if path == "/api/auth/check" {
                    if String(data: request.httpBody ?? Data(), encoding: .utf8) == "auth-facts" {
                        return (200, ["Content-Type":"application/json"], Data("{\"ok\":true,\"outcome\":\"validated\",\"access_token\":\"PRIVATE_CANARY_TOKEN\"}".utf8))
                    }
                    let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
                    let body = try JSONSerialization.data(withJSONObject: ["cookie": cookie, "body": String(data: request.httpBody ?? Data(), encoding: .utf8) ?? "", "origin": request.value(forHTTPHeaderField: "Origin") ?? ""])
                    return (200, ["Content-Type": "application/json"], body)
                }
                if path == "/api/hatch/token" {
                    let requestBody = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                    if requestBody == "vm-mismatch" || requestBody.contains("fixture-vm") {
                        return (401, ["Content-Type":"application/json"], Data("{\"code\":\"hatch_vm_auth_no_match\"}".utf8))
                    }
                    return (403, ["Content-Type": "application/json", "Set-Cookie": "fixture_auth=; Max-Age=0; Path=/; HttpOnly"], Data("{\"error\":\"fixture-denied\"}".utf8))
                }
                if path == "/api/hatch/vm/wake" {
                    return (200, ["Content-Type":"application/json"], try JSONSerialization.data(withJSONObject: ["accepted":true, "body":String(data:request.httpBody ?? Data(), encoding:.utf8) ?? ""]))
                }
                if path == "/api/auth/native/start" { return (302, ["Location": "/redirect-target"], Data()) }
                // Distinct casing writes real repeated HTTP fields on the wire.
                // This includes an Expires comma; do not substitute an Any-array mock.
                return (201, ["Content-Type": "application/json",
                    "Set-Cookie": "fixture_auth=rotated; Path=/; HttpOnly",
                    "set-cookie": "fixture_aux=preserved; Expires=Wed, 09 Jun 2038 10:18:14 GMT; Path=/; HttpOnly",
                    "SET-COOKIE": "fixture_third=retained; Path=/; HttpOnly"], Data("{\"csrf_token\":\"fixture-only\"}".utf8))
            }
            defer { server.stop() }
            fixtureOrigin = URL(string: String(server.url.absoluteString.dropLast()))!
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            var duplicateRequest = URLRequest(url: fixtureOrigin.appendingPathComponent("api/auth/native/restart"))
            duplicateRequest.httpMethod = "POST"
            duplicateRequest.httpBody = Data("{}".utf8)
            duplicateRequest.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
            duplicateRequest.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
            duplicateRequest.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
            let (_, duplicateResponse) = try await session.data(for: duplicateRequest)
            let duplicateHTTP = duplicateResponse as! HTTPURLResponse
            let fieldTypes = duplicateHTTP.allHeaderFields.compactMap { name, value -> String? in
                guard (name as? String)?.lowercased() == "set-cookie" else { return nil }
                return String(describing: type(of: value))
            }
            print("OBSERVED: Darwin real duplicate Set-Cookie field types: \(fieldTypes.joined(separator: ","))")
            let browserStart = server.received.count
            let driver = Driver(origin: fixtureOrigin)
            try await driver.load()
            let pageUserAgent = try await driver.run("return navigator.userAgent;") as? String
            try check(pageUserAgent?.isEmpty == false, "Default WKWebView must expose its generated page user agent")
            let earlyStatus = try await driver.run("return await window.earlyRequest;") as? Int
            try check(earlyStatus == 200, "A real inline document request must survive the actual WK navigation lifecycle")
            #if !LEGACY_VM_WAKE_ROUTES
            let initialRequests = server.received.dropFirst(browserStart)
            let navigation = initialRequests.first { $0.url?.path == "/login" }
            let earlyRequests = initialRequests.filter { $0.httpMethod == "POST" && $0.url?.path == "/api/auth/check" }
            try check(navigation?.value(forHTTPHeaderField: "User-Agent") == pageUserAgent, "Navigation and page UA must agree")
            try check(earlyRequests.count == 1 && earlyRequests[0].value(forHTTPHeaderField: "User-Agent") == pageUserAgent,
                      "The first inline POST must already use the runtime UA")
            // The page world cannot select the native request UA, even if it changes its navigator.
            _ = try await driver.run("Object.defineProperty(navigator, 'userAgent', {value:'fixture-page-only', configurable:true}); return true;")
            #endif
            let wake = try await driver.run("""
                const body = '{"fixture":"字节+/=","attempt":1}';
                const response = await fetch('/api/hatch/vm/wake',{method:'POST',headers:{'Content-Type':'application/json'},body});
                const result = await response.json();
                return {status:response.status,preserved:result.accepted === true && result.body === body};
                """) as? [String: Any]
            let wakeRequests = server.received.filter { $0.httpMethod == "POST" && $0.url?.path == "/api/hatch/vm/wake" }
            try check(wakeRequests.count == 1, "The page must send exactly one wake request")
            let usedNativeWakeTransport = driver.diagnostics.events.contains {
                $0["event"] as? String == "auth_bridge" && $0["stage"] as? String == "vm-wake" && $0["result"] as? String == "finished"
            }
            #if LEGACY_VM_WAKE_ROUTES
            // Modern WebKit supplies metadata itself, so HTTP 403 cannot identify the old route gap.
            // Observe the actual transport instead; the separate JS fixture covers missing headers.
            if !usedNativeWakeTransport {
                FileHandle.standardError.write(Data("FAIL[EXPECTED_VM_WAKE_BRIDGE_GAP]: previous exact route set leaves the real WK wake POST outside native transport (exit 42)\n".utf8)); exit(42)
            }
            #endif
            try check(wakeRequests[0].value(forHTTPHeaderField: "User-Agent") == pageUserAgent,
                      "A page-world navigator change must not replace WebKit's isolated UA")
            try check(usedNativeWakeTransport, "Actual WK wake request must use the native compatibility transport")
            try check(wake?["status"] as? Int == 200 && wake?["preserved"] as? Bool == true, "Actual WK wake request must receive metadata and preserve its bytes")
            _ = try await driver.run("return (await fetch('/api/auth/check',{method:'POST',body:'auth-facts'})).status;")
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(driver.diagnostics.events.contains { $0["event"] as? String == "auth_bridge" && $0["stage"] as? String == "auth-check" && $0["result"] as? String == "finished" && $0["authCheckOK"] as? Bool == true && $0["authCheckOutcome"] as? String == "validated" && $0["accessTokenPresent"] as? Bool == true }, "Real WK auth-check response must export fixed business facts only")
            try check(!String(describing: driver.diagnostics.events).contains("PRIVATE_CANARY_TOKEN"), "Auth-check response token must never enter native diagnostics")
            let tokenShape = try await driver.run("""
                const vmName = 'fixture-vm';
                const response = await fetch('/api/hatch/token',{method:'POST',body:JSON.stringify({vmAddress:'wss://'+vmName+'.metaaivm.com/',vmName,force_refresh:true})});
                return response.status;
                """) as? Int
            try check(tokenShape == 401, "Token mismatch fixture must preserve Muse's actual HTTP failure")
            try await Task.sleep(nanoseconds: 50_000_000)
            let tokenRequests = server.received.filter { $0.httpMethod == "POST" && $0.url?.path == "/api/hatch/token" }
            try check(tokenRequests.count == 1 && tokenRequests[0].value(forHTTPHeaderField: "User-Agent") == pageUserAgent,
                      "VM token POST must be sent once by WebKit with its runtime User-Agent")
            try check(!driver.diagnostics.events.contains { $0["event"] as? String == "auth_bridge" && $0["stage"] as? String == "hatch-token" },
                      "VM token POST must bypass the native URLSession bridge")
            try check(driver.diagnostics.events.contains { $0["event"] as? String == "page_auth" && $0["stage"] as? String == "hatch-token" && $0["status"] as? Int == 401 && $0["errorCode"] as? String == "hatch_vm_auth_no_match" },
                      "WebKit token response must retain safe status and server-error diagnostics")
            let usageSettings = try await driver.run("""
                const response = await fetch('/', {method:'POST', headers:{
                    'Accept':'text/x-component',
                    'Content-Type':'text/plain;charset=UTF-8',
                    'next-action':'fixture-settings-action',
                    'next-router-state-tree':'fixture-settings-router',
                    'x-deployment-id':'fixture-settings-deployment'
                }, body:'["settings"]'});
                return response.status;
                """) as? Int
            try check(usageSettings == 201, "Exact settings Server Action must preserve its HTTP response")
            let usageRequests = server.received.filter { $0.httpMethod == "POST" && $0.url?.path == "/" && $0.httpBody == Data("[\"settings\"]".utf8) }
            try check(usageRequests.count == 1, "Exact settings Server Action must be sent exactly once")
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(driver.diagnostics.events.contains { $0["event"] as? String == "auth_bridge" && $0["stage"] as? String == "usage-settings" && $0["result"] as? String == "finished" && $0["status"] as? Int == 201 && $0["mime"] as? String == "flight" && $0["bytes"] as? Int == 19 }, "Native settings Server Action transport must report status, Flight type, and byte count")
            let tokenFailure = try await driver.run("""
                const response = await fetch('/api/hatch/token',{method:'POST',body:'vm-mismatch'});
                return {status:response.status,code:(await response.json()).code};
                """) as? [String: Any]
            try check(tokenFailure?["status"] as? Int == 401 && tokenFailure?["code"] as? String == "hatch_vm_auth_no_match", "Wake compatibility must not hide the following token401 or change VM selection")
            try check(server.received.filter { $0.httpMethod == "POST" && $0.url?.path == "/api/hatch/vm/wake" }.count == 1, "A token failure must not cause the shell to replay wake")
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(driver.diagnostics.events.contains { $0["event"] as? String == "auth_bridge" && $0["stage"] as? String == "vm-wake" && $0["result"] as? String == "finished" && $0["status"] as? Int == 200 }, "Native wake completion must carry only the fixed diagnostic route")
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
                if (!read.cookie.includes('fixture_aux=preserved') || !read.cookie.includes('fixture_third=retained')) return 'duplicate-cookie-loss';
                const omit = await fetch('/api/auth/check',{method:'POST',body:'{}',credentials:'omit'});
                if ((await omit.json()).cookie !== '') return 'omit-sent-cookie';
                const denied = await fetch('/api/hatch/token',{method:'POST',body:'{}'});
                if (denied.status !== 403 || (await denied.json()).error !== 'fixture-denied') return 'failure-hidden';
                const deleted = await fetch('/api/auth/check',{method:'POST',body:'{}'});
                if ((await deleted.json()).cookie.includes('fixture_auth=')) return 'cookie-delete-loss';
                await Promise.all([fetch('/api/auth/save-account',{method:'POST',body:'{}'}),fetch('/api/auth/native/restart',{method:'POST',body:'{}'})]);
                const parallel = await (await fetch('/api/auth/check',{method:'POST',body:'{}'})).json();
                if (!parallel.cookie.includes('fixture_parallel=kept') || !parallel.cookie.includes('fixture_auth=rotated')) return 'parallel-cookie-loss';
                try { await fetch('/api/auth/native/start',{method:'POST',body:'{}'}); return 'redirect-followed'; } catch (_) {}
                try { await fetch('/api/auth/native/restart',{method:'POST',body:'{}',headers:{'Authorization':'must-not-send'}}); return 'unsafe-header-sent'; } catch (_) {}
                const abort = new AbortController(); abort.abort();
                try { await fetch('/api/auth/native/restart',{method:'POST',body:'{}',signal:abort.signal}); return 'pre-cancel-sent'; } catch (e) { if(e.name !== 'AbortError') return 'wrong-abort'; }
                return 'passed';
                """) as? String
            try check(result == "passed", "Actual WK/native bridge failed: \(result ?? "missing result")")
            let restartRequests = server.received.dropFirst(browserStart).filter { $0.httpMethod == "POST" && $0.url?.path == "/api/auth/native/restart" }
            try check(restartRequests.count == 2 && restartRequests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == pageUserAgent },
                      "Both bridged restart POSTs must use WebKit's runtime UA")
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(driver.diagnostics.events.contains { $0["event"] as? String == "page_auth" && $0["stage"] as? String == "restart" && $0["status"] as? Int == 201 }, "Actual production script order must retain bridged restart page diagnostics")
            try check(driver.diagnostics.events.contains { $0["event"] as? String == "page_auth" && $0["stage"] as? String == "hatch-token" && $0["status"] as? Int == 403 && $0["elapsedMs"] != nil }, "WebKit token HTTP failure and completion duration must be observed")
            try check(driver.diagnostics.events.contains { $0["reason"] as? String == "headers" && $0["result"] as? String == "rejected" }, "Local forbidden-header rejection must be distinct from network failure")
            try check(driver.diagnostics.events.contains { $0["reason"] as? String == "redirect" && $0["status"] as? Int == 302 }, "Redirect rejection must preserve the observed HTTP status")
            let ws = try await driver.run("""
                return await new Promise(resolve => {
                  const socket = new WebSocket(location.origin.replace('http:', 'ws:') + '/fixture-websocket?token=PRIVATE_CANARY_WEBSOCKET');
                  const contract = socket instanceof WebSocket && Object.getPrototypeOf(socket) === WebSocket.prototype && WebSocket.CONNECTING === 0 && WebSocket.OPEN === 1 && socket.readyState === WebSocket.CONNECTING;
                  let opened = false;
                  socket.onopen = () => { opened = true; };
                  socket.onclose = event => resolve(contract && opened && event.code === 1000);
                  socket.onerror = () => resolve(false);
                });
                """) as? Bool
            try check(ws == true, "Actual WK WebSocket constructor, constants, prototype and event handlers must retain their behavior")
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(driver.diagnostics.events.contains { $0["event"] as? String == "websocket" && $0["result"] as? String == "opened" }, "Real WK WebSocket open must be recorded")
            try check(driver.diagnostics.events.contains { $0["event"] as? String == "websocket" && $0["result"] as? String == "closed" && $0["code"] as? Int == 1000 }, "Real WK WebSocket close code must be recorded")
            try check(!server.received.contains { $0.url?.path == "/redirect-target" }, "Redirect must not reach the destination")
            let before = server.received.count
            let blocked = try await driver.run("""
                try { await window.webkit.messageHandlers.shellAuthFetch.postMessage({action:'fetch',id:'581f1c21-776c-4dd4-8b2f-55765ac6356f',url:location.origin+'/not-an-auth-route',method:'POST',credentials:'include',headers:{},body:'e30='}); return false; } catch (_) { return true; }
                """) as? Bool
            try check(blocked == true && server.received.count == before, "Raw handler must independently reject non-authentication routes")
            let childBlocked = try await driver.run("""
                return await new Promise(resolve => {
                  window.addEventListener('message',e=>resolve(e.data==='blocked'),{once:true});
                  const child=document.createElement('iframe');
                  child.srcdoc="<script>window.webkit.messageHandlers.shellAuthFetch.postMessage({action:'fetch',id:'581f1c21-776c-4dd4-8b2f-55765ac63560',url:parent.location.origin+'/api/auth/native/restart',method:'POST',credentials:'include',headers:{},body:'e30='}).then(()=>parent.postMessage('accepted','*'),()=>parent.postMessage('blocked','*'));</script>";
                  document.body.appendChild(child);
                });
                """) as? Bool
            try check(childBlocked == true && server.received.count == before, "Same-origin child frame must not use the native handler")
            _ = try await driver.run("window.pendingCompatibility = fetch('/api/hatch/stateful-sharing',{method:'POST',body:'slow'}).then(()=> 'unexpected-success',()=> 'rejected'); return true;")
            try await Task.sleep(nanoseconds: 50_000_000)
            driver.bridge.cancelForNavigation()
            let cancelled = try await driver.run("return await window.pendingCompatibility;") as? String
            try check(cancelled == "rejected", "A navigation generation change must reject the previous document's request")
            let pendingBlocked = try await driver.run("try { await fetch('/api/auth/check',{method:'POST',body:'{}'}); return false; } catch (_) { return true; }") as? Bool
            try check(pendingBlocked == true, "Old document must not submit new requests while navigation is pending")
            try check(driver.diagnostics.events.contains { $0["reason"] as? String == "document-changed" }, "Navigation cancellation must have a bounded diagnostic reason")
            try check(driver.diagnostics.events.contains { $0["reason"] as? String == "navigation-pending" }, "Pending-navigation local rejection must have a distinct reason")
            driver.bridge.navigationDidFail()
            let recovered = try await driver.run("return (await fetch('/api/auth/check',{method:'POST',body:'{}'})).status;") as? Int
            try check(recovered == 200, "Failed provisional navigation must not permanently disable the surviving document")
            let cookies = await driver.browser.configuration.websiteDataStore.httpCookieStore.allCookies()
            try check(!cookies.contains { $0.name == "fixture_cancel" }, "Cancelled previous-document response must not write cookies")
            #if !LEGACY_VM_WAKE_ROUTES
            let beforeFailure = server.received.count
            _ = try await driver.browser.callAsyncJavaScript(
                "Object.defineProperty(navigator, 'userAgent', {value:'', configurable:true}); return true;",
                arguments: [:], in: nil, contentWorld: .defaultClient)
            let unavailable = try await driver.run("try { await fetch('/api/auth/check',{method:'POST',body:'{}'}); return false; } catch (_) { return true; }") as? Bool
            try check(unavailable == true && server.received.count == beforeFailure,
                      "Missing isolated UA must fail before sending, without fallback or retry")
            try check(driver.diagnostics.events.contains { $0["reason"] as? String == "user-agent" },
                      "UA lookup failure must have a bounded diagnostic reason")
            #endif
            let summary = try await driver.run("return " + AuthDiagnostics.pageSummaryScript) as? String
            let export = driver.diagnostics.export(pageSummary: summary, url: fixtureOrigin, build: "1")
            try check(!export.contains("PRIVATE_CANARY") && !export.contains("fixture_auth") && !export.contains("fixture-only"), "Real WK/native diagnostic export must not include request, Cookie, body or socket URL secrets")
            print("PASS: real WK/native loopback metadata, Cookie rotation/HttpOnly/deletion/omit, bytes, HTTP errors, redirect rejection, Response clone and pre-cancellation")
        } catch {
            let text = (error as? Failure)?.message ?? error.localizedDescription
            FileHandle.standardError.write(Data("FAIL: \(text)\n".utf8)); exit(1)
        }
    }
}

var fixtureOrigin = URL(string: "http://127.0.0.1")!

@MainActor
private final class Driver: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let browser: WKWebView
    let diagnostics = AuthDiagnostics()
    let bridge: LegacyWebKitAuthBridge
    let origin: URL
    init(origin: URL) {
        self.origin = origin
        #if LEGACY_VM_WAKE_ROUTES
        bridge = LegacyWebKitAuthBridge(userAgent: "fixture-agent", diagnostics: diagnostics)
        #else
        bridge = LegacyWebKitAuthBridge(diagnostics: diagnostics)
        #endif
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(WKUserScript(source: LegacyWebKitAuthBridge.pageScript(origin: origin), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: LegacyWebKitAuthBridge.handlerName)
        configuration.userContentController.addUserScript(WKUserScript(source: AuthDiagnostics.pageScript(origin: origin), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        browser = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(self, name: "shellAuthDiagnostic")
        bridge.attach(to: browser)
        browser.navigationDelegate = self
    }
    private var loading: CheckedContinuation<Void, Error>?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let event = message.body as? [String: Any] { diagnostics.record(event) }
    }
    func load() async throws {
        try await withCheckedThrowingContinuation { continuation in
            loading = continuation
            browser.load(URLRequest(url: origin.appendingPathComponent("login")))
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loading?.resume(); loading = nil }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { bridge.cancelForNavigation() }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { bridge.documentDidCommit() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { loading?.resume(throwing:error); loading=nil }
    func run(_ script: String) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            browser.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page, completionHandler: { result in continuation.resume(with: result) })
        }
    }
}
