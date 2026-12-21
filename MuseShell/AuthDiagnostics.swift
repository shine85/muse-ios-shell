import Foundation
import CoreFoundation

/// A bounded, in-memory trace. Page messages are untrusted and are validated
/// again here; only fixed labels and numeric statuses can enter an export.
@MainActor
final class AuthDiagnostics {
    private(set) var events: [[String: Any]] = []
    private static let limit = 64
    private static let byteLimit = 16_384
    private static let types: Set<String> = ["absent", "null", "string", "empty-string", "array", "object", "number", "boolean"]
    private var currentPageBootID: String?
    private var pageBootReceivedAt: TimeInterval?
    private static let labels: [String: Set<String>] = [
        "event": ["page_auth", "native_auth", "auth_bridge", "websocket", "navigation", "gateway", "handoff", "page_state", "page_runtime", "page_interaction"],
        "stage": ["usage-settings", "restart", "start", "send-otp", "confirm-otp", "confirm-password", "two-factor", "hatch-token", "auth-check", "save-account", "stateful-sharing", "vm-wake", "bootstrap", "return", "boot", "visibility", "app-state", "error", "unhandled-rejection", "muse-error-ui", "prewarm", "native-activation", "unknown"],
        "method": ["GET", "POST", "other"],
        "route": ["muse-root", "muse-login", "usage-settings", "native-restart", "native-start", "native-send-otp", "native-confirm-otp", "native-confirm-password", "native-two-factor", "hatch-token", "auth-check", "save-account", "stateful-sharing", "vm-wake", "meta-bootstrap", "other", "none"],
        "mime": ["json", "html", "text", "flight", "other", "missing"],
        "format": ["object", "array", "null", "string", "number", "boolean", "invalid-json", "html", "empty", "too-large", "unavailable"],
        "csrf": types,
        "errorCode": ["hatch_vm_auth_no_match"],
        "flow": ["new", "started", "existing", "other", "absent"],
        "result": ["response", "headers", "network-error", "submitted", "failed", "timeout", "started", "finished", "rejected", "connecting", "opened", "closed", "visible", "completed", "deferred", "already-started", "exhausted", "stale"],
        "reason": ["context", "visibility", "navigation-pending", "invalid-request", "queue-limit", "duplicate-id", "route", "method", "options", "headers", "body", "user-agent", "redirect", "response-limit", "document-changed", "cancelled", "timeout", "network", "blank-page", "content-process-terminated"],
        "error": ["TypeError", "AbortError", "NetworkError", "SecurityError", "SyntaxError", "other"],
        "statusType": types, "typeType": types, "messageType": types,
        "vmAddressType": types, "vmNameType": types, "forceRefreshType": types,
        "accessTokenType": types,
        "vmBinding": ["match", "mismatch", "unknown"],
        "authCheckOutcome": ["validated", "retryable", "unavailable", "http-error", "other", "absent"],
        "target": ["muse", "vm-gateway", "other"],
        "category": ["network", "unauthorized", "forbidden", "timeout", "other"],
        "visibility": ["visible", "hidden"], "appState": ["active", "inactive", "background"],
        "input": ["pointerdown", "click"]
    ]

    func record(_ event: [String: Any]) {
        guard event.count <= 20, JSONSerialization.isValidJSONObject(event),
              let data = try? JSONSerialization.data(withJSONObject: event), data.count <= 2048,
              let kind = event["event"] as? String, Self.labels["event"]!.contains(kind) else { return }
        var safe: [String: Any] = [:]
        for (key, values) in Self.labels {
            if let value = event[key] as? String, values.contains(value) { safe[key] = value }
        }
        if kind == "page_state", event["stage"] as? String == "boot" {
            if let pageBootID = event["pageBootId"] as? String, Self.isPageBootID(pageBootID) {
                safe["pageBootId"] = pageBootID
                currentPageBootID = pageBootID
                pageBootReceivedAt = ProcessInfo.processInfo.systemUptime
            } else {
                currentPageBootID = nil
                pageBootReceivedAt = nil
            }
        } else if let currentPageBootID {
            safe["pageBootId"] = currentPageBootID
        }
        for key in ["usageSettings", "authCheckOK", "accessTokenPresent", "forceRefreshEnabled", "trustedInteraction", "becameFirstResponder"] {
            if let value = event[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() {
                safe[key] = value.boolValue
            }
        }
        for key in ["status", "code", "elapsedMs", "sinceBootMs", "bytes"] {
            if let value = event[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
               value.doubleValue == Double(value.intValue),
                (key == "status" ? (0...599).contains(value.intValue) : key == "elapsedMs" || key == "sinceBootMs" ? (0...120_000).contains(value.intValue) : key == "bytes" ? (0...1_048_576).contains(value.intValue) : (-100_000...100_000).contains(value.intValue)) {
                safe[key] = value.intValue
            }
        }
        if let value = event["redirected"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() {
            safe["redirected"] = value.boolValue
        }
        if safe["sinceBootMs"] == nil, kind != "page_state", let pageBootReceivedAt {
            safe["sinceBootMs"] = min(120_000, max(0, Int((ProcessInfo.processInfo.systemUptime - pageBootReceivedAt) * 1000)))
        }
        events.append(safe)
        if events.count > Self.limit { events.removeFirst(events.count - Self.limit) }
    }

    func resetPageBoot() {
        currentPageBootID = nil
        pageBootReceivedAt = nil
    }

    static let pageSummaryScript = """
    JSON.stringify({ready: ['loading','interactive','complete'].includes(document.readyState) ? document.readyState : 'unknown', legacyErrorCount: Array.isArray(window.__shellErrors) ? Math.min(window.__shellErrors.length, 999) : 0, fetchObserverActive: window.fetch === window.__shellDiagnosticFetch, compatibilityBridgeInstalled: typeof window.__shellCompatibilityFetch === 'function', websocketObserverActive: window.WebSocket === window.__shellDiagnosticWebSocket})
    """

    static let museRetryScript = #"""
    if (window.__museShellPageBootId !== expectedPageBootId) return false;
      function normalize(value) {
        return String(value || '').replace(/[\s\uFF0C,\u3002.!\uFF01!\uFF1F?:：、]+/g, '').toLowerCase();
      }
      const buttons = Array.from(document.querySelectorAll('button,[role="button"]'));
      for (const button of buttons) {
        const label = normalize(button.textContent);
        if (label !== '\u91cd\u8bd5' && label !== 'tryagain') continue;
        let current = button;
        for (let depth = 0; current && depth < 4; depth++, current = current.parentElement) {
          const text = normalize(current.textContent);
          if (text.length <= 2048 && (text.includes('\u51fa\u9519\u4e86') || text.includes('somethingwentwrong'))) {
            button.click();
            return true;
          }
        }
      }
      return false;
    """#

    static let prewarmScript = #"""
    if (window.__museShellPageBootId !== expectedPageBootId) return 'stale';
    if (typeof window.__museShellPrewarm !== 'function') return 'failed';
    return await window.__museShellPrewarm();
    """#

    func export(pageSummary: String?, url: URL?, build: String) -> String {
        let page = pageSummary?.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let ready = page?["ready"] as? String ?? "unknown"
        let count = page?["legacyErrorCount"] as? Int ?? 0
        var report: [String: Any] = [
            "ready": ["loading", "interactive", "complete"].contains(ready) ? ready : "unknown",
            "legacyErrorCount": min(max(count, 0), 999), "route": Self.safeRoute(url),
            "build": build.count <= 30 && build.allSatisfy { $0.isNumber || $0 == "." } ? build : "unknown",
            "diagnosticsVersion": 3, "authDiagnostics": events
        ]
        for key in ["fetchObserverActive", "compatibilityBridgeInstalled", "websocketObserverActive"] {
            if let value = page?[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() { report[key] = value.boolValue }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else {
            return "诊断序列化失败"
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func safeRoute(_ url: URL?) -> String {
        guard let url else { return "none" }
        guard url.scheme == "https" else { return "other" }
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? ""
        if url.host == "auth.meta.com", path == "/hatch/session/bootstrap/" { return "meta-bootstrap" }
        guard url.host == "muse.ai" else { return "other" }
        switch path {
        case "", "/": return "muse-root"
        case "/login": return "muse-login"
        case "/api/auth/native/restart": return "native-restart"
        case "/api/auth/native/start": return "native-start"
        case "/api/auth/native/send-otp": return "native-send-otp"
        case "/api/auth/native/confirm-otp": return "native-confirm-otp"
        case "/api/auth/native/confirm-password": return "native-confirm-password"
        case "/api/auth/native/two-factor": return "native-two-factor"
        case "/api/hatch/token": return "hatch-token"
        case "/api/auth/check": return "auth-check"
        case "/api/auth/save-account": return "save-account"
        case "/api/hatch/stateful-sharing": return "stateful-sharing"
        case "/api/hatch/vm/wake": return "vm-wake"
        default: return "other"
        }
    }

    private static func isPageBootID(_ value: String) -> Bool {
        guard value.utf8.count == 32 else { return false }
        return value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func requestStage(_ url: URL?) -> String {
        let route = safeRoute(url)
        let stage = route.hasPrefix("native-") ? String(route.dropFirst(7)) : route
        return labels["stage"]!.contains(stage) ? stage : "unknown"
    }

    static func requestFacts(stage: String, body: Data) -> [String: Any] {
        guard stage == "hatch-token",
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return [:] }
        var facts: [String: Any] = [
            "vmAddressType": valueType(object["vmAddress"]),
            "vmNameType": valueType(object["vmName"]),
            "forceRefreshType": valueType(object["force_refresh"])
        ]
        if let refresh = object["force_refresh"] as? NSNumber, CFGetTypeID(refresh) == CFBooleanGetTypeID() {
            facts["forceRefreshEnabled"] = refresh.boolValue
        }
        guard let address = object["vmAddress"] as? String,
              let name = object["vmName"] as? String, !name.isEmpty,
              let components = URLComponents(string: address), components.scheme?.lowercased() == "wss",
              let host = components.host?.lowercased(), let firstLabel = host.split(separator: ".").first else {
            facts["vmBinding"] = "unknown"
            return facts
        }
        facts["vmBinding"] = firstLabel.caseInsensitiveCompare(name) == .orderedSame ? "match" : "mismatch"
        return facts
    }

    static func responseFacts(stage: String, status: Int, data: Data) -> [String: Any] {
        guard stage == "auth-check" || (stage == "hatch-token" && status >= 400) else { return [:] }
        guard data.count <= byteLimit,
              let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return stage == "auth-check" ? ["authCheckOutcome": status >= 400 ? "http-error" : "other"] : [:]
        }
        guard let object = value as? [String: Any] else {
            return stage == "auth-check" ? ["authCheckOutcome": status >= 400 ? "http-error" : "other"] : [:]
        }
        if stage == "hatch-token", status >= 400,
           let code = object["code"] as? String, labels["errorCode"]!.contains(code) {
            return ["errorCode": code]
        }
        guard stage == "auth-check" else { return [:] }
        guard status < 400 else { return ["authCheckOutcome": "http-error"] }
        var facts: [String: Any] = [
            "accessTokenType": valueType(object["access_token"]),
            "accessTokenPresent": (object["access_token"] as? String)?.isEmpty == false
        ]
        if let ok = object["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID() {
            facts["authCheckOK"] = ok.boolValue
        }
        if let outcome = object["outcome"] as? String {
            facts["authCheckOutcome"] = ["validated", "retryable", "unavailable"].contains(outcome) ? outcome : "other"
        } else {
            facts["authCheckOutcome"] = object["outcome"] == nil ? "absent" : "other"
        }
        return facts
    }

    static func responseEvent(stage: String, response: HTTPURLResponse, data: Data? = nil) -> [String: Any] {
        var event: [String: Any] = ["event": "native_auth", "stage": labels["stage"]!.contains(stage) ? stage : "unknown",
                                  "status": response.statusCode, "route": safeRoute(response.url),
                                  "mime": mime(response.mimeType), "result": "response"]
        guard let data else { return event }
        if data.count > byteLimit { event["format"] = "too-large"; return event }
        if data.isEmpty { event["format"] = "empty"; return event }
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            event["format"] = mime(response.mimeType) == "html" ? "html" : "invalid-json"
            return event
        }
        event["format"] = valueType(value) == "empty-string" ? "string" : valueType(value)
        for (key, fact) in responseFacts(stage: stage, status: response.statusCode, data: data) { event[key] = fact }
        if let object = value as? [String: Any] {
            event["csrf"] = valueType(object["csrf_token"])
            if response.statusCode >= 400,
               let code = object["code"] as? String,
               labels["errorCode"]!.contains(code) { event["errorCode"] = code }
            if let flow = object["flow_state"] as? String {
                event["flow"] = ["new", "started", "existing"].contains(flow) ? flow : "other"
            } else { event["flow"] = object["flow_state"] == nil ? "absent" : "other" }
        }
        return event
    }

    static func networkEvent(stage: String, error: Error) -> [String: Any] {
        var event: [String: Any] = ["event": "native_auth", "stage": stage, "result": "network-error", "error": "other"]
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain { event["code"] = failure.code }
        return event
    }

    static func mime(_ value: String?) -> String {
        guard let value else { return "missing" }
        let mediaType = value.lowercased().split(separator: ";").first.map(String.init) ?? ""
        if mediaType == "application/json" || mediaType == "application/problem+json" { return "json" }
        if mediaType == "text/html" || mediaType == "application/xhtml+xml" { return "html" }
        if mediaType == "text/x-component" || mediaType == "application/x-component" { return "flight" }
        return mediaType == "text/plain" ? "text" : "other"
    }

    private static func valueType(_ value: Any?) -> String {
        guard let value else { return "absent" }
        if value is NSNull { return "null" }
        if let string = value as? String { return string.isEmpty ? "empty-string" : "string" }
        if value is [Any] { return "array" }
        if value is [String: Any] { return "object" }
        if let number = value as? NSNumber { return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number" }
        return "object"
    }

    static func pageScript(origin: URL) -> String {
        let encoded = String(data: try! JSONSerialization.data(withJSONObject: [origin.absoluteString]), encoding: .utf8)!
        return "(function(origin) {\n" + pageObserver + "\n})(" + encoded + "[0]);"
    }

    private static let pageObserver = #"""
    if (location.origin !== origin) return;
    const pageBootStartedAt = performance.now();
    const pageBootIdBytes = new Uint8Array(16);
    crypto.getRandomValues(pageBootIdBytes);
    const pageBootId = Array.prototype.map.call(pageBootIdBytes, function(value) { return value.toString(16).padStart(2, '0'); }).join('');
    Object.defineProperty(window, '__museShellPageBootId', {value:pageBootId, configurable:false});
    const send = function(event) {
      try {
        const safeEvent = Object.assign({}, event, {
          pageBootId: pageBootId,
          sinceBootMs: Math.min(120000, Math.max(0, Math.round(performance.now() - pageBootStartedAt)))
        });
        window.webkit.messageHandlers.shellAuthDiagnostic.postMessage(safeEvent);
      } catch (_) {}
    };
    let prewarmPass = 0;
    let prewarmInFlight = false;
    let prewarmPromise = null;
    const prewarmLimit = 3;
    let prewarmDeferred = false;
    const deferPrewarm = function() {
       prewarmDeferred = true;
       send({event:'page_runtime',stage:'prewarm',result:'deferred',reason:'visibility'});
     };
     window.__museShellPrewarm = function() {
      if (prewarmInFlight) return prewarmPromise;
       if (document.visibilityState === 'hidden') {
         if (!prewarmDeferred) deferPrewarm();
         return Promise.resolve('deferred');
       }
      if (prewarmPass >= prewarmLimit) return Promise.resolve('exhausted');
      prewarmPass += 1;
      prewarmInFlight = true;
       prewarmDeferred = false;
      prewarmPromise = new Promise(function(resolve) {
        const finish = function(result) {
          prewarmInFlight = false;
          resolve(result);
        };
         const frame = typeof requestAnimationFrame === 'function' ? requestAnimationFrame : function(callback) { return setTimeout(callback, 0); };
         frame(function() {
           if (document.visibilityState === 'hidden') {
            prewarmPass -= 1;
             deferPrewarm();
            finish('deferred');
             return;
           }
           frame(function() {
             if (document.visibilityState === 'hidden') {
              prewarmPass -= 1;
               deferPrewarm();
              finish('deferred');
               return;
             }
             try {
               const root = document.documentElement;
               if (root) {
                 root.getBoundingClientRect();
                 root.scrollHeight;
               }
               if (document.body) document.body.scrollHeight;
               window.dispatchEvent(new Event('resize'));
               send({event:'page_runtime',stage:'prewarm',result:'completed'});
                finish('completed');
             } catch (_) {
               send({event:'page_runtime',stage:'prewarm',result:'failed',reason:'context'});
                finish('failed');
             }
           });
         });
       });
      return prewarmPromise;
     };
     document.addEventListener('visibilitychange', function() {
       if (document.visibilityState === 'visible' && prewarmDeferred) window.__museShellPrewarm();
     });
    const type = function(value) {
      if (value === undefined) return 'absent';
      if (value === null) return 'null';
      if (Array.isArray(value)) return 'array';
      if (typeof value === 'string') return value ? 'string' : 'empty-string';
      return ['number','boolean','object'].includes(typeof value) ? typeof value : 'object';
    };
    const fixedErrorClass = function(value) {
      const name = value && typeof value.name === 'string' ? value.name : '';
      return ['TypeError','AbortError','NetworkError','SecurityError','SyntaxError'].includes(name) ? name : 'other';
    };
    const trustedInputSeen = Object.create(null);
    ['pointerdown','click'].forEach(function(input) {
      document.addEventListener(input, function(event) {
        if (!event.isTrusted || trustedInputSeen[input]) return;
        trustedInputSeen[input] = true;
        send({event:'page_interaction',input:input,trustedInteraction:true});
      }, true);
    });
    send({event:'page_state',stage:'boot',visibility:document.visibilityState === 'hidden' ? 'hidden' : 'visible'});
    document.addEventListener('visibilitychange',function() {
      send({event:'page_state',stage:'visibility',visibility:document.visibilityState === 'hidden' ? 'hidden' : 'visible'});
    });
    window.addEventListener('error',function(event) {
      send({event:'page_runtime',stage:'error',error:fixedErrorClass(event.error)});
    });
    window.addEventListener('unhandledrejection',function(event) {
      send({event:'page_runtime',stage:'unhandled-rejection',error:fixedErrorClass(event.reason)});
    });
    let retryMarkerFound = false;
    let retryObserver = null;
    const reportRetryMarker = function() {
      if (retryMarkerFound) return;
      retryMarkerFound = true;
      if (retryObserver) retryObserver.disconnect();
      send({event:'page_runtime',stage:'muse-error-ui',result:'visible'});
    };
    const checkRetryMarker = function(node) {
      let current = node && (node.nodeType === 3 ? node.parentElement : node);
      for (let depth = 0; current && depth < 4; depth++, current = current.parentElement) {
        const text = current.textContent;
        if (typeof text !== 'string' || text.length > 2048) continue;
        const normalized = text.replace(/[\s\uFF0C,\u3002.!\uFF01!\uFF1F?:：、]+/g, '').toLowerCase();
        const hasRetryButton = Array.from(current.querySelectorAll ? current.querySelectorAll('button,[role="button"]') : []).some(function(button) {
          const label = button.textContent;
          return typeof label === 'string' && (label.replace(/[\s\uFF0C,\u3002.!\uFF01!\uFF1F?:：、]+/g, '').toLowerCase() === '\u91cd\u8bd5' || label.trim().toLowerCase() === 'try again');
        });
        if (hasRetryButton && (normalized.includes('\u51fa\u9519\u4e86') || normalized.includes('somethingwentwrong'))) return true;
      }
      return false;
    };
    const startRetryObserver = function() {
      if (retryMarkerFound || !document.documentElement || typeof MutationObserver !== 'function') return;
      if (retryObserver) return;
      if (checkRetryMarker(document.body)) { reportRetryMarker(); return; }
      retryObserver = new MutationObserver(function(mutations) {
        for (const mutation of mutations) {
          if (checkRetryMarker(mutation.target)) {
            reportRetryMarker();
            return;
          }
          for (const node of mutation.addedNodes || []) {
            if (checkRetryMarker(node)) {
              reportRetryMarker();
              return;
            }
          }
        }
      });
      retryObserver.observe(document.documentElement, {childList:true,characterData:true,subtree:true});
    };
    if (document.documentElement) startRetryObserver();
    else {
      const rootObserver = new MutationObserver(function() {
        if (!document.documentElement) return;
        rootObserver.disconnect();
        startRetryObserver();
      });
      rootObserver.observe(document, {childList:true});
    }
    const route = function(value) {
      try {
        const url = new URL(value, origin);
        if (url.origin !== origin) return 'other';
        if (url.pathname === '/api/auth/native/restart') return 'native-restart';
        if (url.pathname === '/api/auth/native/start') return 'native-start';
        const routes = {'/api/auth/native/send-otp':'native-send-otp','/api/auth/native/confirm-otp':'native-confirm-otp','/api/auth/native/confirm-password':'native-confirm-password','/api/auth/native/two-factor':'native-two-factor','/api/hatch/token':'hatch-token','/api/auth/check':'auth-check','/api/auth/save-account':'save-account','/api/hatch/stateful-sharing':'stateful-sharing','/api/hatch/vm/wake':'vm-wake'};
        return routes[url.pathname] || 'other';
      } catch (_) {}
      return 'other';
    };
    const mime = function(value) {
      if (!value) return 'missing';
      value = value.split(';')[0].toLowerCase();
      if (value === 'application/json' || value === 'application/problem+json') return 'json';
      if (value === 'text/html' || value === 'application/xhtml+xml') return 'html';
      if (value === 'text/x-component' || value === 'application/x-component') return 'flight';
      return value === 'text/plain' ? 'text' : 'other';
    };
    const safeErrorCode = function(value) {
      return value === 'hatch_vm_auth_no_match' ? value : null;
    };
    const socketTarget = function(value) {
      try {
        const host = new URL(String(value), origin).hostname.toLowerCase();
        if (host === 'muse.ai') return 'muse';
        if (host === 'metaaivm.com' || host.endsWith('.metaaivm.com')) return 'vm-gateway';
      } catch (_) {}
      return 'other';
    };
    const inspect = async function(response, event) {
      event.status = response.status;
      event.redirected = response.redirected;
      event.route = event.stage === 'usage-settings' ? 'usage-settings' : route(response.url);
      event.mime = mime(response.headers.get('Content-Type'));
      event.result = 'response';
      send(Object.assign({}, event));
      const inspectBody = event.stage !== 'usage-settings' && (event.stage === 'restart' || event.stage === 'start' || event.stage === 'auth-check' || response.status >= 400);
      if (!inspectBody) return;
      let reader;
      try {
        reader = response.clone().body.getReader();
        const chunks = [];
        let size = 0;
        while (true) {
          const part = await reader.read();
          if (part.done) break;
          size += part.value.byteLength;
          if (size > 16384) { event.format = 'too-large'; break; }
          chunks.push(part.value);
        }
        if (!event.format) {
          const bytes = new Uint8Array(size);
          let offset = 0;
          for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
          if (size === 0) event.format = 'empty';
          else {
            try {
              const data = JSON.parse(new TextDecoder().decode(bytes));
              event.format = type(data) === 'empty-string' ? 'string' : type(data);
              if (data && typeof data === 'object' && !Array.isArray(data)) {
                if (event.stage === 'auth-check') {
                  if (response.status >= 400) event.authCheckOutcome = 'http-error';
                  else {
                    if (typeof data.ok === 'boolean') event.authCheckOK = data.ok;
                    event.authCheckOutcome = ['validated','retryable','unavailable'].includes(data.outcome) ? data.outcome : data.outcome === undefined ? 'absent' : 'other';
                    event.accessTokenType = type(data.access_token);
                    event.accessTokenPresent = typeof data.access_token === 'string' && data.access_token.length > 0;
                  }
                }
                event.csrf = type(data.csrf_token);
                if (response.status >= 400) { const code = safeErrorCode(data.code); if (code) event.errorCode = code; }
                event.flow = data.flow_state === undefined ? 'absent' : ['new','started','existing'].includes(data.flow_state) ? data.flow_state : 'other';
              }
            } catch (_) { event.format = event.mime === 'html' ? 'html' : 'invalid-json'; }
          }
        }
      } catch (_) { event.format = 'unavailable'; }
      finally {
        if (reader) { reader.cancel().catch(function() {}); reader.releaseLock(); }
      }
      send(event);
    };
    let pageFetch = window.fetch;
    let diagnosticFetch = null;
    const compatibilityFetch = window.__shellCompatibilityFetch;
    const waitForCompatibilityWakes = window.__shellWaitForActiveWakes;
    const makeFetchObserver = function(pageFetch) {
      const canUseSettingsBridge = typeof compatibilityFetch === 'function' && pageFetch !== compatibilityFetch;
      return function() {
        const receiver = this, args = arguments;
        const input = args[0], options = args[1];
        const method = String(options && options.method || input && input.method || 'GET').toUpperCase();
        const started = performance.now();
        const dispatch = function(usageSettings) {
            const requestRoute = route(input instanceof Request ? input.url : input instanceof URL ? input.href : String(input));
            const isVMToken = requestRoute === 'hatch-token' && method === 'POST';
            // Keep VM token acquisition on WKWebView's original transport.
            // Only the exact usage action is sent through URLSession.
            const promise = canUseSettingsBridge && usageSettings && !isVMToken
              ? compatibilityFetch.apply(receiver, args)
              : canUseSettingsBridge && isVMToken && typeof waitForCompatibilityWakes === 'function'
                ? waitForCompatibilityWakes(options && Object.prototype.hasOwnProperty.call(options, 'signal')
                    ? options.signal : input instanceof Request ? input.signal : undefined)
                    .then(function() { return pageFetch.apply(receiver, args); })
              : pageFetch.apply(receiver, args);
          try {
            const label = requestRoute;
            if (label === 'other' && !usageSettings) return promise;
            const observedLabel = usageSettings ? 'usage-settings' : label;
            const base = {event:'page_auth',stage:observedLabel.replace(/^native-/,''),route:observedLabel,method:['GET','POST'].includes(method) ? method : 'other',result:'started'};
            if (usageSettings) base.usageSettings = true;
            send(Object.assign({},base));
            promise.then(function(response) { base.elapsedMs = Math.min(120000,Math.max(0,Math.round(performance.now()-started))); return inspect(response, base); }, function(error) {
              base.elapsedMs = Math.min(120000,Math.max(0,Math.round(performance.now()-started)));
              base.result = 'network-error';
              base.error = error && ['TypeError','AbortError','NetworkError','SecurityError','SyntaxError'].includes(error.name) ? error.name : 'other';
              send(base);
            }).catch(function() {});
          } catch (_) {}
          return promise;
        };
        const candidate = isUsageSettingsAction(input, options, method);
        if (candidate && typeof candidate.then === 'function') {
          return candidate.then(dispatch, function() { return dispatch(false); });
        }
        return dispatch(candidate);
      };
    };
    const installFetchObserver = function() {
      const currentFetch = window.fetch;
      if (currentFetch === diagnosticFetch) return;
      diagnosticFetch = makeFetchObserver(currentFetch);
      Object.defineProperty(window, 'fetch', {configurable:true, enumerable:true,
        get:function() { return diagnosticFetch; },
        set:function(value) {
          if (typeof value !== 'function' || value === diagnosticFetch) return;
          diagnosticFetch = makeFetchObserver(value);
          window.__shellDiagnosticFetch = diagnosticFetch;
        }
      });
      window.__shellDiagnosticFetch = diagnosticFetch;
    };
    installFetchObserver();
    const isUsageSettingsAction = function(input, options, method) {
      if (method !== 'POST') return false;
      try {
        const isRequest = input instanceof Request;
        if ((!options && !isRequest) || (options && Object.prototype.hasOwnProperty.call(options, 'body') && options.body !== '["settings"]') || (isRequest && options && options.body !== undefined)) return false;
        const inputURL = isRequest ? input.url : input instanceof URL ? input.href : String(input);
        const url = new URL(inputURL, location.href);
        if (url.origin !== origin || !(url.pathname === '/' || /^\/thread\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(url.pathname)) || url.search || url.hash) return false;
        const headers = new Headers(options && options.headers || (isRequest ? input.headers : undefined));
        if (!(headers.has('next-action') && headers.has('next-router-state-tree') && headers.has('x-deployment-id') &&
          (headers.get('accept') || '').toLowerCase().includes('text/x-component') &&
          (headers.get('content-type') || '').toLowerCase() === 'text/plain;charset=utf-8')) return false;
        if (!isRequest) return options && options.body === '["settings"]';
        if (input.bodyUsed) return false;
        return input.clone().text().then(function(body) { return body === '["settings"]'; });
      } catch (_) { return false; }
    };
    installFetchObserver();
    // Do not replace window.WebSocket. Older WKWebView versions can alter the
    // timing and compatibility of a proxied native WebSocket constructor.
    // Gateway diagnostics continue through the fixed console.error observer.
    window.__shellDiagnosticWebSocket = window.WebSocket;
    const originalError = console.error;
    console.error = function() {
      try {
        const split = arguments[0] === '[GatewayWS]' && arguments[1] === 'Failed to get auth token';
        if (arguments[0] === '[GatewayWS] Failed to get auth token' || split) {
          const detail = arguments[split ? 2 : 1];
          const object = detail && typeof detail === 'object' ? detail : {};
          const event = {event:'gateway',statusType:type(object.status),typeType:type(object.type),messageType:type(object.message)};
          if (Number.isInteger(object.status) && object.status >= 0 && object.status <= 599) event.status = object.status;
          event.category = ['network','unauthorized','forbidden','timeout'].includes(object.type) ? object.type : 'other';
          send(event);
        }
      } catch (_) {}
      return originalError.apply(this, arguments);
    };
    """#
}
