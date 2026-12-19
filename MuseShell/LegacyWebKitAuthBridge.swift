import Foundation
import WebKit

/// iOS 16.0–16.3 compatibility for the fixed same-origin authentication routes.
/// Disable by adding LEGACY_AUTH_FETCH_DISABLED to Swift compilation conditions.
/// No Cookie/body/token or remote error text is sent to diagnostics or disk.
@MainActor
final class LegacyWebKitAuthBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "shellAuthFetch"
    static let origin = URL(string: "https://muse.ai")!
    static let routes: Set<String> = [
        "/api/auth/native/restart", "/api/auth/native/start",
        "/api/auth/native/send-otp", "/api/auth/native/confirm-otp",
        "/api/auth/native/confirm-password", "/api/auth/native/two-factor",
        "/api/auth/check", "/api/auth/save-account",
        "/api/hatch/stateful-sharing", "/api/hatch/vm/wake"
    ]
    private static let settingsBody = Data("[\"settings\"]".utf8)
    static var isNeeded: Bool {
        #if os(iOS) && !LEGACY_AUTH_FETCH_DISABLED
        if #available(iOS 16.4, *) { return false }
        return true
        #else
        return false
        #endif
    }
    private weak var webView: WKWebView?
    private weak var diagnostics: AuthDiagnostics?
    private var generation = UUID()
    private var navigationPending = false
    private var jobs: [String: Task<Void, Never>] = [:]
    private let timeout: TimeInterval = 30
    private static let requestLimit = 256 * 1024
    private static let responseLimit = 1024 * 1024
    private static let headerNames: Set<String> = [
        "accept", "accept-language", "content-type", "cache-control", "pragma",
        "x-hatch-csrf-token", "x-hatch-waterfall-id", "x-hatch-caa-reg-entry-point",
        "x-hatch-activation-source", "x-hatch-auth-check-id", "x-hatch-session-refreshed",
        "next-action", "next-router-state-tree", "x-deployment-id"
    ]

    init(diagnostics: AuthDiagnostics? = nil) {
        self.diagnostics = diagnostics
    }

    private func trace(_ url: URL?, result: String, reason: String? = nil, started: TimeInterval? = nil,
                       status: Int? = nil, code: Int? = nil, usageSettings: Bool = false,
                       mime: String? = nil, bytes: Int? = nil, requestBody: Data? = nil, responseBody: Data? = nil) {
        let route = usageSettings ? "usage-settings" : AuthDiagnostics.safeRoute(url)
        let stage = usageSettings ? "usage-settings" : AuthDiagnostics.requestStage(url)
        var event: [String: Any] = ["event": "auth_bridge", "route": route, "stage": stage, "result": result]
        if usageSettings { event["usageSettings"] = true }
        if let reason { event["reason"] = reason }
        if let status { event["status"] = status }
        if let code { event["code"] = code }
        if let mime { event["mime"] = AuthDiagnostics.mime(mime) }
        if let bytes { event["bytes"] = bytes }
        if let started { event["elapsedMs"] = min(120_000, max(0, Int((ProcessInfo.processInfo.systemUptime - started) * 1000))) }
        if let requestBody {
            for (key, value) in AuthDiagnostics.requestFacts(stage: stage, body: requestBody) { event[key] = value }
        }
        if let responseBody, let status {
            for (key, value) in AuthDiagnostics.responseFacts(stage: stage, status: status, data: responseBody) { event[key] = value }
        }
        diagnostics?.record(event)
    }

    private static func responseContentType(_ response: URLResponse) -> String? {
        (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
    }

    func attach(to webView: WKWebView) { self.webView = webView }

    func cancelForNavigation() {
        navigationPending = true
        generation = UUID()
        for task in jobs.values { task.cancel() }
        jobs.removeAll()
    }

    func documentDidCommit() {
        cancelForNavigation()
        navigationPending = false
    }

    func navigationDidFail() {
        documentDidCommit()
    }

    static func pageScript(origin: URL) -> String {
        let encodedOrigin = String(data: try! JSONSerialization.data(withJSONObject: origin.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")), options: .fragmentsAllowed), encoding: .utf8)!
        // The VM access-token request must stay on WebKit's own fetch transport.
        // The observed legacy-device 401 is server-generated and has no safe
        // client-side recovery; bridging it through URLSession changes transport
        // semantics without proving the request is equivalent to Safari's.
        let pageRoutes = routes.subtracting(["/api/hatch/token"]).sorted()
        let encodedRoutes = String(data: try! JSONSerialization.data(withJSONObject: pageRoutes), encoding: .utf8)!
        return fetchScript.replacingOccurrences(of: "__LEGACY_AUTH_ORIGIN__", with: encodedOrigin)
            .replacingOccurrences(of: "__LEGACY_AUTH_ROUTES__", with: encodedRoutes)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let securityOrigin = message.frameInfo.securityOrigin
        guard let webView, message.webView === webView, message.frameInfo.isMainFrame,
              Self.sameOrigin(webView.url), securityOrigin.protocol == "https",
              securityOrigin.host == "muse.ai", [0, 443].contains(securityOrigin.port),
              let body = message.body as? [String: Any], let id = body["id"] as? String,
              UUID(uuidString: id) != nil else {
            trace(nil, result: "rejected", reason: "context")
            replyHandler(nil, "Authentication compatibility request rejected"); return
        }
        if body["action"] as? String == "cancel" {
            jobs[id]?.cancel(); replyHandler(NSNull(), nil); return
        }
        let diagnosticURL = (body["url"] as? String).flatMap(URL.init(string:))
        func reject(_ reason: String) { trace(diagnosticURL, result: "rejected", reason: reason); replyHandler(nil, "Unsupported authentication compatibility request") }
        guard !navigationPending else { reject("navigation-pending"); return }
        guard body["action"] as? String == "fetch" else { reject("invalid-request"); return }
        guard jobs[id] == nil else { reject("duplicate-id"); return }
        guard jobs.count < 16 else { reject("queue-limit"); return }
        guard let urlText = body["url"] as? String, let url = URL(string: urlText),
              Self.sameOrigin(url), url.user == nil, url.password == nil,
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath == url.path,
              url.query == nil, url.fragment == nil,
              Self.routes.contains(url.path) || Self.isSettingsPath(url) else { reject("route"); return }
        guard body["method"] as? String == "POST" else { reject("method"); return }
        guard let credentials = body["credentials"] as? String, ["same-origin", "include", "omit"].contains(credentials) else { reject("options"); return }
        guard let headers = body["headers"] as? [String: String], headers.count <= 24,
              headers.allSatisfy({ Self.headerNames.contains($0.key.lowercased()) && $0.value.utf8.count <= 8192 && !$0.value.contains("\r") && !$0.value.contains("\n") }) else { reject("headers"); return }
        if Self.isSettingsPath(url) {
            var normalized: [String: String] = [:]
            for (name, value) in headers {
                let key = name.lowercased()
                guard normalized[key] == nil else { reject("headers"); return }
                normalized[key] = value
            }
            guard normalized["next-action"] != nil, normalized["next-router-state-tree"] != nil,
                  normalized["x-deployment-id"] != nil,
                  normalized["accept"]?.lowercased().contains("text/x-component") == true,
                  normalized["content-type"]?.lowercased() == "text/plain;charset=utf-8" else { reject("headers"); return }
        }
        guard let encoded = body["body"] as? String, encoded.utf8.count <= Self.requestLimit * 4 / 3 + 4,
              let bytes = Data(base64Encoded: encoded), bytes.count <= Self.requestLimit else { reject("body"); return }
        if Self.isSettingsPath(url), bytes != Self.settingsBody { reject("body"); return }
        let usageSettings = Self.isSettingsPath(url) && bytes == Self.settingsBody
        let currentGeneration = generation
        let started = ProcessInfo.processInfo.systemUptime
        trace(url, result: "started", usageSettings: usageSettings, requestBody: bytes)
        jobs[id] = Task { [weak self, weak webView] in
            guard let self, let webView else { replyHandler(nil, "Authentication page closed"); return }
            defer { if self.generation == currentGeneration { self.jobs[id] = nil } }
            var observedStatus: Int?
            do {
                let userAgent = try await Self.runtimeUserAgent(in: webView)
                try Task.checkCancellation()
                guard self.generation == currentGeneration, Self.sameOrigin(webView.url) else { throw CancellationError() }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: self.timeout)
                request.httpMethod = "POST"; request.httpBody = bytes
                request.allHTTPHeaderFields = headers
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                request.setValue(Self.origin.absoluteString, forHTTPHeaderField: "Origin")
                request.setValue(Self.isSettingsPath(url) ? url.absoluteString : Self.origin.absoluteString + "/", forHTTPHeaderField: "Referer")
                request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
                request.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
                request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
                let store = webView.configuration.websiteDataStore.httpCookieStore
                if credentials != "omit" {
                    let cookies = await store.allCookies()
                    try Task.checkCancellation()
                    let matching = cookies.filter { Self.cookie($0, matches: url) }
                    if !matching.isEmpty { request.setValue(HTTPCookie.requestHeaderFields(with: matching)["Cookie"], forHTTPHeaderField: "Cookie") }
                }
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpCookieStorage = nil
                configuration.httpShouldSetCookies = false
                configuration.urlCache = nil
                let delegate = RejectRedirects()
                let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                let (stream, response) = try await session.bytes(for: request)
                observedStatus = (response as? HTTPURLResponse)?.statusCode
                self.trace(url, result: "headers", started: started, status: observedStatus,
                           usageSettings: usageSettings, mime: Self.responseContentType(response))
                guard let http = response as? HTTPURLResponse, http.url == url, !(300..<400).contains(http.statusCode) else { throw URLError(.badServerResponse) }
                var data = Data()
                for try await byte in stream {
                    guard data.count < Self.responseLimit else { throw URLError(.dataLengthExceedsMaximum) }
                    data.append(byte)
                }
                try Task.checkCancellation()
                guard self.generation == currentGeneration, Self.sameOrigin(webView.url) else { throw CancellationError() }
                var responseHeaders: [String: String] = [:]
                for (name, value) in http.allHeaderFields {
                    guard let name = name as? String, let value = value as? String else { continue }
                    responseHeaders[name] = value
                }
                if credentials != "omit" {
                    let cookies = HTTPCookie.cookies(withResponseHeaderFields: responseHeaders, for: url)
                    for cookie in cookies {
                        try Task.checkCancellation()
                        guard self.generation == currentGeneration else { throw CancellationError() }
                        if let expires = cookie.expiresDate, expires <= Date() { await store.deleteCookie(cookie) }
                        else { await store.setCookie(cookie) }
                    }
                }
                try Task.checkCancellation()
                guard self.generation == currentGeneration else { throw CancellationError() }
                let hidden: Set<String> = ["set-cookie", "set-cookie2", "content-encoding", "content-length", "connection", "transfer-encoding", "keep-alive", "proxy-authenticate", "proxy-authorization", "trailer", "upgrade"]
                let exposed = responseHeaders.filter { !hidden.contains($0.key.lowercased()) }.map { [$0.key, $0.value] }
                self.trace(url, result: "finished", started: started, status: http.statusCode,
                           usageSettings: usageSettings, mime: http.value(forHTTPHeaderField: "Content-Type"), bytes: data.count,
                           responseBody: data)
                replyHandler(["status": http.statusCode, "statusText": "", "url": url.absoluteString, "headers": exposed, "body": data.base64EncodedString()], nil)
            } catch {
                let failure = error as NSError
                let code = failure.domain == NSURLErrorDomain ? failure.code : nil
                let reason: String
                if self.generation != currentGeneration { reason = "document-changed" }
                else if Task.isCancelled || error is CancellationError || code == NSURLErrorCancelled { reason = "cancelled" }
                else if error is InvalidUserAgent { reason = "user-agent" }
                else if let status = observedStatus, (300..<400).contains(status) { reason = "redirect" }
                else if code == NSURLErrorTimedOut { reason = "timeout" }
                else if code == NSURLErrorDataLengthExceedsMaximum { reason = "response-limit" }
                else { reason = "network" }
                self.trace(url, result: "failed", reason: reason, started: started, status: observedStatus,
                           code: code, usageSettings: usageSettings)
                replyHandler(nil, Task.isCancelled ? "Authentication request cancelled" : "Authentication compatibility transport failed")
            }
        }
    }

    private static func isSettingsPath(_ url: URL) -> Bool {
        guard url.path == "/" || url.path.range(of: #"^/thread/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#, options: .regularExpression) != nil else { return false }
        return url.query == nil && url.fragment == nil
    }

    private static func sameOrigin(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == origin.scheme && url.host == origin.host && (url.port ?? 443) == (origin.port ?? 443)
    }

    private static func cookie(_ cookie: HTTPCookie, matches url: URL) -> Bool {
        guard let host = url.host, cookie.expiresDate.map({ $0 > Date() }) ?? true, !cookie.isSecure || url.scheme == "https" else { return false }
        let domain = cookie.domain.lowercased()
        let hostMatches = domain.hasPrefix(".") ? (host == String(domain.dropFirst()) || host.hasSuffix(domain)) : host == domain
        let path = url.path.isEmpty ? "/" : url.path
        let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
        return hostMatches && (path == cookiePath || (path.hasPrefix(cookiePath) && (cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).first == "/")))
    }

    private struct InvalidUserAgent: Error {}

    // WebKit owns the UA. Never accept a page message or page-world override as its source.
    private static func runtimeUserAgent(in webView: WKWebView) async throws -> String {
        let value: Any?
        do {
            value = try await webView.callAsyncJavaScript("return navigator.userAgent;", arguments: [:], in: nil, contentWorld: .defaultClient)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw InvalidUserAgent()
        }
        guard let ua = value as? String, ua.utf8.count <= 1024,
              !ua.trimmingCharacters(in: .whitespaces).isEmpty,
              ua.utf8.allSatisfy({ (32...126).contains($0) }) else { throw InvalidUserAgent() }
        return ua
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    static let fetchScript = #"""
    (function() {
      var origin = __LEGACY_AUTH_ORIGIN__;
      var routes = new Set(__LEGACY_AUTH_ROUTES__);
      var settingsEnabled = true;
      if (window !== window.top || location.origin !== origin) return;
      var originalFetch = window.fetch;
      var handler = window.webkit.messageHandlers.shellAuthFetch;
      // Old WebKit can start token acquisition before the native VM wake POST
      // has received its response. Wait only for active wake requests and
      // release every lease on completion, failure, cancellation, or timeout.
      var activeWakes = new Set();
      var wakeWaitTimeout = 8000;
      function uuid() {
        return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function(c) { var r = Math.random() * 16 | 0; return (c === 'x' ? r : (r & 3 | 8)).toString(16); });
      }
      function abortError() { return new DOMException('The operation was aborted.', 'AbortError'); }
      function waitForActiveWakes(signal) {
        if (signal && signal.aborted) return Promise.reject(abortError());
        var waits = Array.from(activeWakes, function(lease) { return lease.promise; });
        if (!waits.length) return Promise.resolve();
        return new Promise(function(resolve, reject) {
          var settled = false;
          var timer = setTimeout(done, wakeWaitTimeout);
          function cleanup() {
            clearTimeout(timer);
            if (signal) signal.removeEventListener('abort', aborted);
          }
          function done() {
            if (settled) return; settled = true; cleanup(); resolve();
          }
          function aborted() {
            if (settled) return; settled = true; cleanup(); reject(abortError());
          }
          if (signal) signal.addEventListener('abort', aborted, {once:true});
          Promise.all(waits).then(done, done);
        });
      }
      // Page code can replace fetch after this bridge is installed. Expose only
      // the bounded wake barrier so the diagnostics wrapper can keep a later
      // page-owned token fetch behind the same in-flight wake without changing
      // that fetch's transport, request, or response.
      window.__shellWaitForActiveWakes = waitForActiveWakes;
      function decorate(response, url, signal) {
        Object.defineProperties(response, {url:{value:url},type:{value:'basic'},redirected:{value:false}});
        var clone = response.clone.bind(response);
        Object.defineProperty(response, 'clone', { value:function() { return decorate(clone(), url, signal); } });
        ['arrayBuffer','blob','formData','json','text'].forEach(function(name) {
          var consume = response[name].bind(response);
          Object.defineProperty(response,name,{value:function() {
            if (signal.aborted) return Promise.reject(abortError());
            return new Promise(function(resolve,reject) {
              function aborted() { reject(abortError()); }
              signal.addEventListener('abort',aborted,{once:true});
              consume().then(function(value) { signal.removeEventListener('abort',aborted); signal.aborted ? reject(abortError()) : resolve(value); },function(error) {signal.removeEventListener('abort',aborted);reject(error);});
            });
          }});
        });
        return response;
      }
      window.fetch = function(input, init) {
        var fetchThis = this, fetchArguments = arguments;
        var url, method;
        try {
          url = new URL(input instanceof Request ? input.url : String(input), location.href);
          method = String(init && init.method || (input instanceof Request ? input.method : 'GET')).toUpperCase();
        } catch (error) { return originalFetch.apply(this, arguments); }
        if (url.origin === origin && url.pathname === '/api/hatch/token' && method === 'POST') {
          var tokenSignal = input instanceof Request ? input.signal : init && init.signal;
          return waitForActiveWakes(tokenSignal).then(function() {
            return originalFetch.apply(fetchThis, fetchArguments);
          });
        }
        var settingsCandidate = settingsEnabled && method === 'POST' && url.origin === origin &&
          (url.pathname === '/' || /^\/thread\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(url.pathname)) &&
          !url.search && !url.hash && !(init && typeof init.body === 'string' && init.body !== '["settings"]');
        if (url.origin !== origin || ((!routes.has(url.pathname)) && !settingsCandidate) || method !== 'POST') return originalFetch.apply(this, arguments);
        var request;
        try {
          if (url.username || url.password || url.search || url.hash || url.pathname.indexOf('%') !== -1) throw new TypeError('Unsupported authentication URL');
          if (init && init.body && typeof init.body.getReader === 'function') throw new TypeError('Streaming authentication requests are unsupported');
          request = new Request(input, init);
          if (!['cors','same-origin'].includes(request.mode) || request.redirect !== 'follow' || request.integrity || request.keepalive) throw new TypeError('Unsupported authentication fetch options');
        } catch (error) { return Promise.reject(error); }
        if (settingsCandidate && !(request.headers.has('next-action') && request.headers.has('next-router-state-tree') && request.headers.has('x-deployment-id') &&
          (request.headers.get('accept') || '').toLowerCase().indexOf('text/x-component') !== -1 &&
          (request.headers.get('content-type') || '').toLowerCase() === 'text/plain;charset=utf-8')) settingsCandidate = false;
        if (!routes.has(url.pathname) && !settingsCandidate) return originalFetch.apply(this, arguments);
        if (request.signal.aborted) return Promise.reject(abortError());
        var id = uuid();
        var wakeGate = url.pathname === '/api/hatch/vm/wake';
        var wakeLease = null;
        if (wakeGate) {
          wakeLease = {promise: null, release: null};
          wakeLease.promise = new Promise(function(resolve) { wakeLease.release = resolve; });
          activeWakes.add(wakeLease);
        }
        return new Promise(function(resolve, reject) {
          var settled = false, sent = false, reader = null;
          function finish(error, response) {
            if (settled) return; settled = true;
            if (wakeLease) {
              activeWakes.delete(wakeLease);
              wakeLease.release();
              wakeLease = null;
            }
            request.signal.removeEventListener('abort', cancel);
            if (error) reject(error); else resolve(response);
          }
          function cancel() {
            if (reader) reader.cancel().catch(function() {});
            if (sent) handler.postMessage({action:'cancel',id:id}).catch(function() {});
            finish(abortError());
          }
          request.signal.addEventListener('abort', cancel, {once:true});
          async function readBody() {
            if (settingsCandidate && !(init && typeof init.body === 'string')) {
              var probe = request.clone();
              var probeBytes = new Uint8Array(await probe.arrayBuffer()), probeText = '';
              for (var probeAt = 0; probeAt < probeBytes.length; probeAt += 8192) probeText += String.fromCharCode.apply(null, probeBytes.subarray(probeAt, probeAt + 8192));
              if (probeText !== '["settings"]') return null;
            }
            if (!request.body || typeof request.body.getReader !== 'function') return request.arrayBuffer();
            reader = request.body.getReader();
            var chunks = [], length = 0;
            try {
              while (!settled) {
                var part = await reader.read();
                if (part.done) break;
                length += part.value.byteLength;
                if (length > 262144) { await reader.cancel(); throw new TypeError('Authentication request is too large'); }
                chunks.push(part.value);
              }
              if (settled) throw abortError();
              var bytes = new Uint8Array(length), offset = 0;
              chunks.forEach(function(chunk) { bytes.set(chunk,offset); offset += chunk.byteLength; });
              return bytes.buffer;
            } finally { reader = null; }
          }
          readBody().then(function(buffer) {
            if (settled) return;
            if (buffer === null) return originalFetch.apply(fetchThis, fetchArguments).then(function(response) { finish(null, response); return null; });
            if (buffer.byteLength > 262144) throw new TypeError('Authentication request is too large');
            var bytes = new Uint8Array(buffer), text = '';
            for (var at = 0; at < bytes.length; at += 8192) text += String.fromCharCode.apply(null, bytes.subarray(at, at + 8192));
            var headers = {}; request.headers.forEach(function(value,name) { headers[name] = value; });
            if (settingsCandidate && text !== '["settings"]') return originalFetch.apply(fetchThis, fetchArguments).then(function(response) { finish(null, response); return null; });
            sent = true;
            return handler.postMessage({action:'fetch',id:id,url:url.href,method:'POST',credentials:request.credentials,headers:headers,body:btoa(text)});
          }).then(function(result) {
            if (settled || !result) return;
            var decoded = atob(result.body), data = new Uint8Array(decoded.length);
            for (var i = 0; i < decoded.length; i++) data[i] = decoded.charCodeAt(i);
            var empty = [204,205,304].includes(result.status);
            finish(null, decorate(new Response(empty ? null : data, {status:result.status,statusText:result.statusText,headers:result.headers}), result.url, request.signal));
          }).catch(function() { finish(request.signal.aborted ? abortError() : new TypeError('Authentication compatibility request failed')); });
        });
      };
      window.__shellCompatibilityFetch = window.fetch;
    })();
    """#
}
