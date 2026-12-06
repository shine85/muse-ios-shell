import SwiftUI
import WebKit
import UIKit

@MainActor
final class WebViewModel: ObservableObject {
    @Published var isLoading: Bool = true
    @Published var progress: Double = 0
    @Published var errorMessage: String?
    @Published var debugText: String = "点「扫描脚本语法」开始"

    weak var webView: WKWebView?

    func reload() {
        errorMessage = nil
        webView?.reload()
    }

    /// Debug helper: fetch the page's JS chunks and look for syntax that
    /// older WebKit cannot parse (class static blocks, import attributes,
    /// regex v flag, using declarations, import.meta.resolve).
    /// Results come back through the "shellDebug" script message handler
    /// into `debugText` (callAsyncJavaScript returns nil for long fetches).
    func scanChunks() {
        guard let webView else { debugText = "网页还没加载"; return }
        debugText = "扫描中…"
        let js = """
        (async function() {
          function post(obj) {
            try { window.webkit.messageHandlers.shellDebug.postMessage(JSON.stringify(obj, null, 1)); } catch (e) {}
          }
          try {
            const urls = new Set();
            document.querySelectorAll('script[src]').forEach(s => urls.add(s.src));
            const patterns = {
              staticBlock: /static\\s*\\{/g,
              importWith: /\\bwith\\s*\\{\\s*type/g,
              importAssert: /\\bassert\\s*\\{\\s*type/g,
              usingDecl: /\\busing\\s+[A-Za-z_$][\\w$]*\\s*=/g,
              awaitUsing: /\\bawait\\s+using\\s/g,
              regexVFlag: /\\/(?:\\\\.|[^\\/\\\\\\n])+\\/[a-z]*v[a-z]*/g,
              importMetaResolve: /import\\.meta\\.resolve/g,
              duplicateNamedGroups: /\\(\\?<([A-Za-z_$][\\w$]*)>/g
            };
            const report = [];
            for (const u of urls) {
              try {
                const t = await (await fetch(u)).text();
                const hits = {};
                for (const [name, re] of Object.entries(patterns)) {
                  const found = t.match(re);
                  if (found) hits[name] = found.slice(0, 3);
                }
                if (Object.keys(hits).length) {
                  report.push({ url: u.split('/').pop(), size: t.length, hits: hits });
                }
              } catch (e) {}
            }
            post({ scripts: urls.size, report: report });
          } catch (e) {
            post({ error: String(e) });
          }
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] _, error in
            if let error {
                Task { @MainActor in self?.debugText = "启动扫描失败：\(error.localizedDescription)" }
            }
        }
    }

    /// Debug helper: read JS errors captured by the injected error hook.
    func pageErrors() async -> String {
        guard let webView else { return "网页还没加载" }
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("JSON.stringify({href: location.href, errors: window.__shellErrors || [], ready: document.readyState})") { result, error in
                if let text = result as? String {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(returning: "读取失败：\(error?.localizedDescription ?? "无结果")")
                }
            }
        }
    }

    /// Debug helper: scan the site's own JS bundles (same-origin, in-page)
    /// for native-auth endpoint paths and two_factor snippets, so the exact
    /// second-factor endpoint can be identified without a desktop capture.
    func extractAuthEndpoints() async -> String {
        guard let webView else { return "网页还没加载" }
        let js = """
        try {
          const urls = new Set();
          document.querySelectorAll('script[src]').forEach(s => urls.add(s.src));
          try {
            const html = await (await fetch('https://muse.ai/', { credentials: 'include' })).text();
            const re = /src="([^"]+\\.js[^"]*)"/g;
            let m;
            while ((m = re.exec(html))) { urls.add(new URL(m[1], location.href).href); }
          } catch (e) {}
          const found = new Set();
          const snippets = [];
          for (const u of urls) {
            try {
              const t = await (await fetch(u)).text();
              const re2 = /\\/api\\/auth\\/native\\/[a-z0-9-]+/g;
              let mm;
              while ((mm = re2.exec(t))) { found.add(mm[0]); }
              let idx = t.indexOf('two_factor');
              let c = 0;
              while (idx >= 0 && c < 3) {
                snippets.push(t.slice(Math.max(0, idx - 80), idx + 140));
                idx = t.indexOf('two_factor', idx + 1);
                c++;
              }
            } catch (e) {}
          }
          return JSON.stringify({ page: location.href, scripts: urls.size, endpoints: [...found].sort(), snippets: snippets });
        } catch (e) {
          return JSON.stringify({ error: String(e) });
        }
        """
        do {
            let result = try await webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page)
            return (result as? String) ?? "无结果"
        } catch {
            return "提取失败：\(error.localizedDescription)"
        }
    }

    /// Import cookies exported from a desktop browser session (same account, logged in there).
    /// Accepts either a JSON array from cookie-export tools
    /// ([{"name":...,"value":...,"domain":...,"path":...}]) or a raw
    /// "name=value; name2=value2" header string. Cookies stay only in this
    /// app's own cookie store on the device; nothing is uploaded anywhere.
    /// Returns the number of cookies stored.
    func importCookies(from text: String) -> Int {
        let store = WKWebsiteDataStore.default().httpCookieStore
        var cookies: [HTTPCookie] = []

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for item in array {
                guard let name = item["name"] as? String,
                      let value = item["value"] as? String else { continue }
                var props: [HTTPCookiePropertyKey: Any] = [
                    .name: name,
                    .value: value,
                    .domain: (item["domain"] as? String) ?? ".muse.ai",
                    .path: (item["path"] as? String) ?? "/"
                ]
                if (item["secure"] as? Bool) == true { props[.secure] = "TRUE" }
                if let exp = item["expirationDate"] as? Double {
                    props[.expires] = Date(timeIntervalSince1970: exp)
                }
                if let cookie = HTTPCookie(properties: props) { cookies.append(cookie) }
            }
        } else {
            for pair in trimmed.split(separator: ";") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let name = parts[0].trimmingCharacters(in: .whitespaces)
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { continue }
                let props: [HTTPCookiePropertyKey: Any] = [
                    .name: name,
                    .value: value,
                    .domain: ".muse.ai",
                    .path: "/",
                    .secure: "TRUE",
                    .expires: Date().addingTimeInterval(60 * 60 * 24 * 30)
                ]
                if let cookie = HTTPCookie(properties: props) { cookies.append(cookie) }
            }
        }

        let group = DispatchGroup()
        for cookie in cookies {
            group.enter()
            store.setCookie(cookie) { group.leave() }
        }
        group.notify(queue: .main) { [weak self] in
            self?.reload()
        }
        return cookies.count
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    @ObservedObject var model: WebViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        // iOS autofill/paste can set an input's value without firing the events
        // React-style forms listen to, leaving submit buttons disabled (grey).
        // Watch for silent value changes and re-dispatch them properly.
        let autofillSync = """
        (function() {
          function nativeSet(el, v) {
            var proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
            var desc = Object.getOwnPropertyDescriptor(proto, 'value');
            if (desc && desc.set) { desc.set.call(el, v); } else { el.value = v; }
          }
          function sync(el) {
            if (!el || (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA')) return;
            var v = el.value;
            if (el._museSynced === v) return;
            el._museSynced = v;
            nativeSet(el, v);
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          }
          document.addEventListener('input', function(e) {
            if (e.target) { e.target._museSynced = e.target.value; }
          }, true);
          document.addEventListener('animationstart', function(e) { sync(e.target); }, true);
          setInterval(function() {
            document.querySelectorAll('input,textarea').forEach(sync);
          }, 500);
        })();
        """
        let userScript = WKUserScript(source: autofillSync, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        config.userContentController.addUserScript(userScript)

        // Capture page JS errors so a blank/dead UI on old WebKit can be diagnosed.
        let errorHook = """
        (function() {
          window.__shellErrors = [];
          function push(kind, msg) {
            try {
              window.__shellErrors.push(kind + ': ' + String(msg).slice(0, 300));
              if (window.__shellErrors.length > 30) window.__shellErrors.shift();
            } catch (e) {}
          }
          window.addEventListener('error', function(e) {
            push('error', (e.message || '') + ' @ ' + (e.filename || '') + ':' + (e.lineno || ''));
          }, true);
          window.addEventListener('unhandledrejection', function(e) {
            push('rejection', e.reason && e.reason.message ? e.reason.message : e.reason);
          });
          var origError = console.error;
          console.error = function() {
            push('console', Array.prototype.map.call(arguments, String).join(' '));
            return origError.apply(console, arguments);
          };
        })();
        """
        let errorScript = WKUserScript(source: errorHook, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(errorScript)
        config.userContentController.add(context.coordinator, name: "shellDebug")

        let webView = WKWebView(frame: .zero, configuration: config)
        // Present as Mobile Safari so web login flows don't treat the shell as an unsupported webview.
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic

        let refresh = UIRefreshControl()
        refresh.addTarget(context.coordinator, action: #selector(Coordinator.handleRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        context.coordinator.refreshControl = refresh

        context.coordinator.observe(webView)
        model.webView = webView

        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.url == nil {
            uiView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "shellDebug", let text = message.body as? String else { return }
            Task { @MainActor in model.debugText = text }
        }
        private let model: WebViewModel
        private var progressObservation: NSKeyValueObservation?
        private var loadingObservation: NSKeyValueObservation?
        weak var refreshControl: UIRefreshControl?

        init(model: WebViewModel) {
            self.model = model
        }

        func observe(_ webView: WKWebView) {
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in
                    self?.model.progress = wv.estimatedProgress
                }
            }
            loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in
                    self?.model.isLoading = wv.isLoading
                    if !wv.isLoading {
                        self?.refreshControl?.endRefreshing()
                    }
                }
            }
        }

        @objc func handleRefresh(_ sender: UIRefreshControl) {
            Task { @MainActor in
                model.webView?.reload()
            }
        }

        // Keep every http(s) navigation inside the shell: login flows hop across
        // auth domains (Meta Accounts etc.), and kicking a tapped Continue link
        // out to Safari breaks the flow mid-login. Only tel/mailto/sms leave the app.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let target = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }

            if target.scheme == "tel" || target.scheme == "mailto" || target.scheme == "sms" {
                UIApplication.shared.open(target)
                decisionHandler(.cancel)
                return
            }

            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            showError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            showError(error)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                model.errorMessage = nil
                model.isLoading = false
                refreshControl?.endRefreshing()
            }
        }

        private func showError(_ error: Error) {
            let nsError = error as NSError
            // Ignore cancellations (e.g. link handed to Safari).
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            Task { @MainActor in
                model.isLoading = false
                model.errorMessage = error.localizedDescription
                refreshControl?.endRefreshing()
            }
        }

        private var popupWebView: WKWebView?
        private var popupViewController: UIViewController?

        // Support window.open / target=_blank with a real popup web view presented
        // modally: OAuth-style login flows expect a popup window and postMessage
        // back to the opener, which breaks if the popup is folded into the main view.
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard navigationAction.targetFrame == nil else { return nil }

            let popup = WKWebView(frame: .zero, configuration: configuration)
            popup.customUserAgent = webView.customUserAgent
            popup.navigationDelegate = self
            popup.uiDelegate = self
            popup.allowsBackForwardNavigationGestures = true

            let host = UIViewController()
            host.view.backgroundColor = .systemBackground
            popup.translatesAutoresizingMaskIntoConstraints = false
            host.view.addSubview(popup)
            NSLayoutConstraint.activate([
                popup.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
                popup.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
                popup.topAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.topAnchor),
                popup.bottomAnchor.constraint(equalTo: host.view.bottomAnchor)
            ])

            let close = UIButton(type: .system)
            close.setTitle("关闭", for: .normal)
            close.addTarget(self, action: #selector(closePopup), for: .touchUpInside)
            close.translatesAutoresizingMaskIntoConstraints = false
            host.view.addSubview(close)
            NSLayoutConstraint.activate([
                close.trailingAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
                close.topAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.topAnchor, constant: 8)
            ])

            popupWebView = popup
            popupViewController = host
            topViewController()?.present(host, animated: true)
            return popup
        }

        func webViewDidClose(_ webView: WKWebView) {
            if webView == popupWebView {
                closePopup()
            }
        }

        @objc private func closePopup() {
            popupViewController?.dismiss(animated: true)
            popupWebView = nil
            popupViewController = nil
        }

        // JS alert/confirm/prompt so web flows never silently hang.
        func webView(_ webView: WKWebView,
                     runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) {
            presentAlert(title: nil, message: message, actions: [UIAlertAction(title: "好", style: .default) { _ in completionHandler() }])
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (Bool) -> Void) {
            presentAlert(title: nil, message: message, actions: [
                UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) },
                UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) }
            ])
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                completionHandler(alert.textFields?.first?.text)
            })
            topViewController()?.present(alert, animated: true)
        }

        private func presentAlert(title: String?, message: String, actions: [UIAlertAction]) {
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            actions.forEach { alert.addAction($0) }
            topViewController()?.present(alert, animated: true)
        }

        private func topViewController() -> UIViewController? {
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            var top = scene?.keyWindow?.rootViewController
            while let presented = top?.presentedViewController {
                top = presented
            }
            return top
        }
    }
}
