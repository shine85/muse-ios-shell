import SwiftUI
import WebKit
import UIKit

@MainActor
final class WebViewModel: ObservableObject {
    @Published var isLoading: Bool = true
    @Published var progress: Double = 0
    @Published var errorMessage: String?
    @Published private(set) var shareURL: URL?
    private var pendingShares: [URL] = []
    @Published var fileError: String?
    let pdfPreview = PDFPreviewStore()
    let documentPreview = DocumentPreviewStore()
    @Published var debugText: String = "点「扫描脚本语法」开始"

    weak var webView: WKWebView?
    fileprivate var loginHandoff: BrowserLoginHandoff?
    let authDiagnostics = AuthDiagnostics()
    let fileDiagnostics = FilePreviewDiagnostics()

    func enqueueShare(_ url: URL) {
        if shareURL == nil { shareURL = url }
        else { pendingShares.append(url) }
    }

    func finishShare(_ url: URL) {
        guard shareURL == url else { return }
        shareURL = pendingShares.isEmpty ? nil : pendingShares.removeFirst()
        documentPreview.finishShare(url)
    }

    func shareDocument(_ id: UUID) {
        guard let url = documentPreview.retainForShare(id) else { fileError = "附件尚未获取完成，暂时无法分享。"; return }
        enqueueShare(url)
    }

    func completeNativeLogin(_ request: BrowserLoginHandoff.Request, client: AuthClient) async throws {
        guard loginHandoff == nil else { throw AuthClient.AuthError.message("网页认证正在交接，请稍候") }
        guard let webView else { throw AuthClient.AuthError.message("网页还没加载，请稍后重试") }
        let handoff = BrowserLoginHandoff(webView: webView)
        loginHandoff = handoff
        defer { loginHandoff = nil }
        try Task.checkCancellation()
        try await client.syncCookiesToWebView()
        try Task.checkCancellation()
        guard webView === self.webView else { throw CancellationError() }
        authDiagnostics.record(["event": "handoff", "stage": "bootstrap", "result": "started"])
        do {
            try await handoff.submit(token: request.token, returnTo: request.returnTo)
            authDiagnostics.record(["event": "handoff", "stage": "bootstrap", "result": "submitted"])
        } catch {
            authDiagnostics.record(["event": "handoff", "stage": "bootstrap", "result": "failed"])
            throw error
        }
    }

    func reload() {
        errorMessage = nil
        webView?.reload()
    }

    func recordDiagnosticAppState(_ state: String) {
        guard ["active", "inactive", "background"].contains(state) else { return }
        authDiagnostics.record(["event":"page_state", "stage":"app-state", "appState":state])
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
        (function() { (async function() {
          function post(obj) {
            try { window.webkit.messageHandlers.shellDebug.postMessage(JSON.stringify(obj, null, 1)); } catch (e) {}
          }
          try {
            const urls = new Set();
            document.querySelectorAll('script[src]').forEach(s => urls.add(s.src));
            const tokens = ['import ', 'import(', 'export ', 'static{', 'static {', 'with{', 'with {', 'assert{', 'assert {', 'using ', 'await using', 'import.meta', '#', '?.', '??'];
            const report = [];
            for (const u of urls) {
              try {
                const t = await (await fetch(u)).text();
                let parseError = null;
                try { new Function(t); } catch (e) { parseError = String(e); }
                if (!parseError) continue;
                const hits = {};
                for (const tok of tokens) {
                  const idx = t.indexOf(tok);
                  if (idx >= 0) hits[tok] = t.slice(Math.max(0, idx - 60), idx + 80);
                }
                report.push({
                  url: u.split('/').pop(),
                  size: t.length,
                  parseError: parseError,
                  head: t.slice(0, 300),
                  hits: hits
                });
              } catch (e) {}
            }
            post({ scripts: urls.size, failing: report });
          } catch (e) {
            post({ error: String(e) });
          }
        })(); return 'started'; })();
        """
        webView.evaluateJavaScript(js) { [weak self] _, error in
            if let error {
                Task { @MainActor in self?.debugText = "启动扫描失败：\(error.localizedDescription)" }
            }
        }
    }

    /// Export safe authentication metadata and attachment geometry from the same document.
    func pageErrors() async -> String {
        guard let webView else { return "网页还没加载" }
        let script = "({auth: " + AuthDiagnostics.pageSummaryScript + ", files: " + FilePreviewDiagnostics.summaryScript + ", settings: " + SettingsPanel.summaryScript + "})"
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                let snapshot = result as? [String: Any]
                let auth = self.authDiagnostics.export(pageSummary: snapshot?["auth"] as? String, url: webView.url,
                    build: AppVersion.build)
                guard let bytes = auth.data(using: .utf8),
                      var report = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
                    continuation.resume(returning: "诊断序列化失败"); return
                }
                report["version"] = AppVersion.version
                report["filePreviewDiagnostics"] = self.fileDiagnostics.export(snapshot: snapshot?["files"] as? String)
                report["fileSnapshotAvailable"] = snapshot?["files"] is String && error == nil
                report["settingsLayout"] = snapshot?["settings"] as? [String: Any] ?? ["available": false]
                guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else {
                    continuation.resume(returning: "诊断序列化失败"); return
                }
                continuation.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
    }

    /// Debug helper: report page runtime state (Turbopack queue, script
    /// counts, React hydration markers, newer-API availability, failed
    /// chunk loads) through the "shellDebug" handler into `debugText`.
    func probePage() {
        guard let webView else { debugText = "网页还没加载"; return }
        debugText = "探测中…"
        let js = """
        (function() {
          function post(obj) {
            try { window.webkit.messageHandlers.shellDebug.postMessage(JSON.stringify(obj, null, 1)); } catch (e) {}
          }
          try {
            var scripts = Array.prototype.slice.call(document.scripts);
            var failed = performance.getEntriesByType('resource')
              .filter(function(r) { return r.name.indexOf('.js') >= 0 && r.transferSize === 0 && r.decodedBodySize === 0; })
              .map(function(r) { return r.name.split('/').pop(); }).slice(0, 10);
            var rootEl = document.querySelector('main') || document.body;
            var reactRoot = null;
            function findReact(el, depth) {
              if (!el || depth > 4 || reactRoot) return;
              var keys = Object.keys(el);
              for (var i = 0; i < keys.length; i++) {
                if (keys[i].indexOf('__reactContainer') === 0 || keys[i].indexOf('__reactFiber') === 0) {
                  reactRoot = el.tagName + ':' + keys[i].slice(0, 18);
                  return;
                }
              }
              var ch = el.children;
              for (var j = 0; j < ch.length; j++) findReact(ch[j], depth + 1);
            }
            findReact(document.body, 0);
            var allEls = document.querySelectorAll('*');
            var reactProps = 0;
            for (var k = 0; k < allEls.length && k < 3000; k++) {
              var ks = Object.keys(allEls[k]);
              for (var m = 0; m < ks.length; m++) if (ks[m].indexOf('__reactProps') === 0) { reactProps++; break; }
            }
            // Top-left menu button inspection + synthetic click test.
            var btnInfo = null;
            var btns = document.querySelectorAll('button');
            var target = null;
            for (var b = 0; b < btns.length; b++) {
              var bt = (btns[b].textContent || '') + '|' + (btns[b].getAttribute('aria-label') || '');
              if (bt.indexOf('聊天') >= 0 || bt.indexOf('菜单') >= 0 || bt.indexOf('menu') >= 0) { target = btns[b]; break; }
            }
            if (target) {
              var r = target.getBoundingClientRect();
              var cs = getComputedStyle(target);
              var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
              var hit = document.elementFromPoint(cx, cy);
              btnInfo = {
                text: (target.textContent || '').slice(0, 30),
                rect: [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)],
                pointerEvents: cs.pointerEvents,
                visibility: cs.visibility,
                opacity: cs.opacity,
                display: cs.display,
                hitTag: hit ? hit.tagName + '.' + String(hit.className).slice(0, 40) : null,
                hitIsTarget: hit === target || target.contains(hit),
                hitChain: document.elementsFromPoint(cx, cy).slice(0, 8).map(function(el) {
                  var s = getComputedStyle(el);
                  return el.tagName + '.' + String(el.className).slice(0, 30) + ' z=' + s.zIndex + ' pos=' + s.position + ' pe=' + s.pointerEvents;
                })
              };
            }
            var report = {
              errors: window.__shellErrors || [],
              ready: document.readyState,
              turbopack: typeof globalThis.TURBOPACK + '/' + (Array.isArray(globalThis.TURBOPACK) ? globalThis.TURBOPACK.length : '-'),
              turbopackKeys: globalThis.TURBOPACK ? Object.keys(globalThis.TURBOPACK).slice(0, 10) : null,
              nextF: Array.isArray(self.__next_f) ? self.__next_f.length : typeof self.__next_f,
              reactRoot: reactRoot,
              reactPropsEls: reactProps,
              shellLog: (window.__shellLog || []).slice(-40),
              scripts: scripts.length,
              scriptsNoSrc: scripts.filter(function(s) { return !s.getAttribute('src'); }).length,
              blobScripts: scripts.filter(function(s) { return s.src.indexOf('blob:') === 0; }).length,
              rootHTMLLen: rootEl ? rootEl.innerHTML.length : -1,
              reactKeysBody: Object.keys(document.body).filter(function(k) { return k.indexOf('__react') === 0; }).length,
              apis: {
                segmenter: typeof Intl.Segmenter,
                toSorted: typeof [].toSorted,
                hasOwn: typeof Object.hasOwn,
                randomUUID: typeof crypto.randomUUID,
                abortAny: typeof AbortSignal.any,
                structuredClone: typeof structuredClone
              },
              failedJs: failed,
              menuBtn: btnInfo
            };
            report.tapOverlay = !!document.getElementById('shellMenuTap');
            if (target) {
              var beforeLen = document.body.innerHTML.length;
              var beforeAside = document.querySelectorAll('aside').length;
              var beforeEls = Array.prototype.slice.call(document.querySelectorAll('*'));
              try { target.click(); } catch (e) {}
              setTimeout(function() {
                var afterEls = document.querySelectorAll('*');
                var newEls = [];
                for (var i = 0; i < afterEls.length && newEls.length < 12; i++) {
                  if (beforeEls.indexOf(afterEls[i]) < 0) {
                    var el = afterEls[i];
                    var r2 = el.getBoundingClientRect();
                    var s2 = getComputedStyle(el);
                    newEls.push(el.tagName + '.' + String(el.className).slice(0, 40) +
                      ' rect=[' + Math.round(r2.left) + ',' + Math.round(r2.top) + ',' + Math.round(r2.width) + 'x' + Math.round(r2.height) + ']' +
                      ' pos=' + s2.position + ' z=' + s2.zIndex + ' vis=' + s2.visibility + ' op=' + s2.opacity);
                  }
                }
                report.clickTest = {
                  htmlLenBefore: beforeLen,
                  htmlLenAfter: document.body.innerHTML.length,
                  asideBefore: beforeAside,
                  asideAfter: document.querySelectorAll('aside').length,
                  newEls: newEls,
                  hitAtDrawer: document.elementsFromPoint(60, 300).slice(0, 4).map(function(el) {
                    return el.tagName + '.' + String(el.className).slice(0, 30);
                  }),
                  errorsAfter: window.__shellErrors || []
                };
                post(report);
              }, 900);
            } else {
              post(report);
            }
          } catch (e) {
            post({ error: String(e) });
          }
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] _, error in
            if let error {
                Task { @MainActor in self?.debugText = "启动探测失败：\(error.localizedDescription)" }
            }
        }
    }

    /// One-shot panel diagnostic: dump storage keys, the nav ancestor
    /// chain with computed styles and data attributes, panel-ish
    /// elements, and the menu button state — before and after a click.
    func panelDiag() {
        guard let webView else { debugText = "网页还没加载"; return }
        debugText = "面板诊断中…"
        let js = """
        (function() {
          function post(obj) {
            try { window.webkit.messageHandlers.shellDebug.postMessage(JSON.stringify(obj, null, 1)); } catch (e) {}
          }
          function describe(el) {
            var r = el.getBoundingClientRect();
            var cs = getComputedStyle(el);
            var attrs = {};
            for (var i = 0; i < el.attributes.length; i++) {
              var a = el.attributes[i];
              if (a.name.indexOf('data-') === 0 || a.name === 'aria-expanded' || a.name === 'role' || a.name === 'id') {
                attrs[a.name] = String(a.value).slice(0, 60);
              }
            }
            return {
              el: el.tagName + '.' + String(el.className).slice(0, 70),
              rect: [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)],
              display: cs.display, position: cs.position,
              w: cs.width, h: cs.height, flex: cs.flex,
              transform: cs.transform, translate: cs.translate,
              vis: cs.visibility, op: cs.opacity, overflow: cs.overflow,
              z: cs.zIndex, pe: cs.pointerEvents,
              inline: el.style.cssText.slice(0, 160),
              attrs: attrs
            };
          }
          function chain(el) {
            var out = [];
            var p = el;
            while (p && p !== document.body && out.length < 10) { out.push(describe(p)); p = p.parentElement; }
            return out;
          }
          function snapshot(label) {
            var navs = document.querySelectorAll('nav');
            var panels = document.querySelectorAll('[data-panel], [data-panel-id], [class*="panel"]');
            var btns = document.querySelectorAll('button');
            var btn = null;
            for (var i = 0; i < btns.length; i++) {
              var t = (btns[i].textContent || '') + '|' + (btns[i].getAttribute('aria-label') || '');
              if (t.indexOf('聊天') >= 0 || t.indexOf('菜单') >= 0) { btn = btns[i]; break; }
            }
            var headerChain = [];
            if (btn) {
              var a = btn.parentElement, n = 0;
              while (a && a !== document.body && n < 8) { headerChain.push(describe(a)); a = a.parentElement; n++; }
            }
            var dock = document.querySelector('[data-hatch-dock]');
            var dockInfo = dock ? describe(dock) : null;
            if (dock) {
              var dr = dock.getBoundingClientRect();
              var hit = (dr.width > 0 && dr.height > 0) ? document.elementFromPoint(dr.left + dr.width / 2, dr.top + dr.height / 2) : null;
              dockInfo.hitCenter = hit ? (hit.tagName + '.' + String(hit.className || '').slice(0, 60)) : null;
              dockInfo.hitInsideDock = hit ? dock.contains(hit) : false;
            }
            var composer = document.querySelector('textarea, [contenteditable="true"], [data-testid*="composer"]');
            var composerChain = [];
            if (composer) {
              var ca = composer, cn = 0;
              while (ca && ca !== document.body && cn < 14) {
                var cd = describe(ca);
                var ccs = getComputedStyle(ca);
                cd.padL = ccs.paddingLeft; cd.marL = ccs.marginLeft;
                cd.gridCols = ccs.gridTemplateColumns;
                cd.navInset = ccs.getPropertyValue('--hatch-shell-nav-inset');
                composerChain.push(cd);
                ca = ca.parentElement; cn++;
              }
            }
            var dlgEls = document.querySelectorAll('[role="dialog"], [data-slot="dialog-content"], [data-slot="sheet-content"], [data-slot="drawer-content"]');
            var dlgInfo = Array.prototype.slice.call(dlgEls, 0, 4).map(function(d) {
              var dd = describe(d);
              dd.scrollW = d.scrollWidth;
              dd.zoom = d.style.zoom || '';
              var fc2 = d.firstElementChild;
              if (fc2) { dd.childScrollW = fc2.scrollWidth; dd.childOffsetW = fc2.offsetWidth; dd.childEl = fc2.tagName + '.' + String(fc2.className || '').slice(0, 60); }
              dd.kids = Array.prototype.slice.call(d.querySelectorAll(':scope > *, :scope > * > *'), 0, 10).map(function(k) {
                var kd = describe(k);
                kd.flexDir = getComputedStyle(k).flexDirection;
                return kd;
              });
              return dd;
            });
            var popEls = document.querySelectorAll('[popover]');
            var openEls = document.querySelectorAll('[data-state="open"], [role="dialog"], [data-radix-popper-content-wrapper]');
            var popMenus = Array.prototype.slice.call(document.querySelectorAll('[role="menu"], [role="listbox"], [data-radix-popper-content-wrapper], [data-state="open"]'), 0, 6).map(function(pm) {
              var pd = describe(pm);
              pd.innerText = (pm.innerText || '').slice(0, 200);
              pd.kids = Array.prototype.slice.call(pm.querySelectorAll(':scope > *, :scope > * > *'), 0, 8).map(function(k) {
                return k.tagName + '.' + String(k.className || '').slice(0, 50) + ' role=' + (k.getAttribute('role') || '') + ' text=' + (k.textContent || '').trim().slice(0, 40);
              });
              return pd;
            });
            var bodyKids = document.body ? Array.prototype.slice.call(document.body.children, -6) : [];
            var plusMenu = [];
            var allEls = document.querySelectorAll('div, span, button, li, a');
            for (var ai = 0; ai < allEls.length && plusMenu.length < 4; ai++) {
              var ael = allEls[ai];
              if (ael.children.length === 0 && (ael.textContent || '').indexOf('Add from') >= 0) {
                var chainEls = [];
                var cp = ael, cn2 = 0;
                while (cp && cp !== document.body && cn2 < 5) { chainEls.push(describe(cp)); cp = cp.parentElement; cn2++; }
                plusMenu.push(chainEls);
              }
            }
            var meta = document.querySelector('meta[name="viewport"]');
            return {
              label: label,
              href: location.href,
              innerW: window.innerWidth, innerH: window.innerHeight,
              vv: window.visualViewport ? { w: Math.round(window.visualViewport.width), h: Math.round(window.visualViewport.height), ot: Math.round(window.visualViewport.offsetTop), ol: Math.round(window.visualViewport.offsetLeft), scale: window.visualViewport.scale } : null,
              scrollY: Math.round(window.scrollY || 0),
              dpr: window.devicePixelRatio,
              viewportMeta: meta ? meta.getAttribute('content') : null,
              hasShowPopover: 'showPopover' in HTMLElement.prototype,
              hasShowModal: 'showModal' in HTMLDialogElement.prototype,
              popoverAttrCount: popEls.length,
              popMenus: popMenus,
              plusMenu: plusMenu,
              popoverEls: Array.prototype.slice.call(popEls, 0, 4).map(describe),
              openEls: Array.prototype.slice.call(openEls, 0, 6).map(describe),
              htmlLen: document.documentElement.innerHTML.length,
              dock: dockInfo,
              headerChain: headerChain,
              composerChain: composerChain,
              dialogs: dlgInfo,
              editors: Array.from(document.querySelectorAll('[class*="editor"], [class*="Editor"], [class*="code"], [class*="Code"], pre')).slice(0, 12).map(function(e) {
                var r = e.getBoundingClientRect();
                var cs = getComputedStyle(e);
                return { el: e.tagName + '.' + String(e.className || '').slice(0, 60), rect: [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)], scrollW: e.scrollWidth, clientW: e.clientWidth, whiteSpace: cs.whiteSpace, overflowX: cs.overflowX, fontSize: cs.fontSize };
              }),
              frames: Array.from(document.querySelectorAll('iframe')).map(function(f) {
                var r = f.getBoundingClientRect();
                var cs = getComputedStyle(f);
                return { src: (f.getAttribute('src') || '').slice(0, 70), sandbox: f.getAttribute('sandbox'), rect: [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)], clientW: f.clientWidth, clientH: f.clientHeight, zoom: f.style.zoom, transform: f.style.transform, scaled: f.dataset.shellScaled || null, csZoom: cs.zoom, csTransform: cs.transform, parent: f.parentElement ? (f.parentElement.tagName + '.' + String(f.parentElement.className || '').slice(0, 50)) : null };
              }),
              bodyTail: bodyKids.map(describe),
              btn: btn ? describe(btn) : null,
              navCount: navs.length,
              navChains: Array.prototype.slice.call(navs, 0, 3).map(chain),
              panels: Array.prototype.slice.call(panels, 0, 8).map(describe)
            };
          }
          function storageDump() {
            var out = { local: {}, session: {} };
            try {
              for (var i = 0; i < localStorage.length; i++) {
                var k = localStorage.key(i);
                out.local[k] = String(localStorage.getItem(k)).slice(0, 200);
              }
            } catch (e) {}
            try {
              for (var j = 0; j < sessionStorage.length; j++) {
                var k2 = sessionStorage.key(j);
                out.session[k2] = String(sessionStorage.getItem(k2)).slice(0, 200);
              }
            } catch (e) {}
            return out;
          }
          try {
            var before = snapshot('before');
            var btns2 = document.querySelectorAll('button');
            var target = null;
            for (var i = 0; i < btns2.length; i++) {
              var t2 = (btns2[i].textContent || '') + '|' + (btns2[i].getAttribute('aria-label') || '');
              if (t2.indexOf('聊天') >= 0 || t2.indexOf('菜单') >= 0) { target = btns2[i]; break; }
            }
            if (target) { try { target.click(); } catch (e) {} }
            setTimeout(function() {
              post({ storage: storageDump(), before: before, after: snapshot('after') });
            }, 1000);
          } catch (e) {
            post({ error: String(e) });
          }
          return 'started';
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] _, error in
            if let error {
                Task { @MainActor in self?.debugText = "启动面板诊断失败：\(error.localizedDescription)" }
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
    var isAppActive: Bool = true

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

        // The top-left chat-switcher button renders with
        // pointer-events:none on iOS 16.2 WebKit (its handler works
        // via synthetic click, real touches fall through). Force it
        // back on, and forward taps from a transparent overlay in
        // case the header sits under the chat layer. The button is
        // a popover trigger (data-slot="popover-anchor"); the
        // desktop dock sidebar is display:none below the md
        // breakpoint by design, so do NOT try to force it visible.
        let menuPointerFix = """
        (function() {
          (window.__shellErrors = window.__shellErrors || []).push('shell: menufix v35 loaded');
          function findMenuBtn() {
            var exact = document.querySelector('button[data-testid="hatch-chat-switcher-trigger"]');
            if (exact) return exact;
            var dock = document.querySelector('[data-hatch-dock]');
            var bs = document.querySelectorAll('button');
            for (var i = 0; i < bs.length; i++) {
              if (dock && dock.contains(bs[i])) continue;
              var t = (bs[i].textContent || '') + '|' + (bs[i].getAttribute('aria-label') || '');
              if (t.indexOf('聊天') >= 0 || t.indexOf('菜单') >= 0 || t.indexOf('menu') >= 0) return bs[i];
            }
            return null;
          }
          function tapBtn(btn) {
            try { btn.click(); } catch (e) {}
          }
          function dockOpen() {
            var dock = document.querySelector('[data-hatch-dock]');
            return !!(dock && dock.querySelector('nav'));
          }
          function closeDock() {
            var b = findMenuBtn();
            if (b && dockOpen()) {
              tapBtn(b);
              setTimeout(function() {
                if (dockOpen()) { var b2 = findMenuBtn(); if (b2) tapBtn(b2); }
              }, 600);
            }
          }
          function fix() {
            try {
              if (window.top !== window) return;
              if (!document.getElementById('shellDockCss')) {
                var st = document.createElement('style');
                st.id = 'shellDockCss';
                st.textContent = '[data-hatch-dock]:has(nav){display:flex !important;}*{--hatch-shell-nav-inset:0px !important;}textarea,input,[contenteditable]{font-size:16px !important;}[data-hatch-shell-composer-layer]{left:0 !important;}iframe,img,video,pre,table,canvas,embed,object{max-width:100% !important;}pre,code{white-space:pre-wrap !important;word-break:break-word !important;}[class*="editor"] [class*="line"],[class*="code"] [class*="line"],[class*="Editor"] [class*="line"]{white-space:pre-wrap !important;word-break:break-all !important;}table{display:block !important;overflow-x:auto !important;}';
                document.documentElement.appendChild(st);
              }
              var btn = findMenuBtn();
              if (btn) {
                var cs = getComputedStyle(btn);
                if (cs.pointerEvents === 'none') btn.style.pointerEvents = 'auto';
                if (cs.position === 'static') btn.style.position = 'relative';
                btn.style.zIndex = '2147483647';
                var anc = btn.parentElement;
                while (anc && anc !== document.body) {
                  var acs = getComputedStyle(anc);
                  if (acs.position === 'absolute' || acs.position === 'fixed') {
                    anc.style.zIndex = '2147483645';
                    break;
                  }
                  anc = anc.parentElement;
                }
              }
              var tap = document.getElementById('shellMenuTap');
              if (!tap) {
                tap = document.createElement('div');
                tap.id = 'shellMenuTap';
                tap.style.cssText = 'position:fixed;left:0;top:0;width:110px;height:60px;z-index:2147483647;background:transparent;';
                tap.addEventListener('click', function() {
                  var now = Date.now();
                  if (window.__shellLastTap && now - window.__shellLastTap < 600) return;
                  window.__shellLastTap = now;
                  var b2 = findMenuBtn();
                  if (b2) tapBtn(b2);
                });
                document.documentElement.appendChild(tap);
              }
              tap.style.display = dockOpen() ? 'none' : 'block';
              var i18nMap = {
                'Add from library': '从相册添加',
                'Take a photo': '拍照',
                'Attach a file': '附加文件',
                'Add from Files': '从文件添加'
              };
              var iWalker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
              var iNode, iCount = 0;
              while ((iNode = iWalker.nextNode()) && iCount < 8) {
                var iTv = (iNode.nodeValue || '').trim();
                if (!window.__shellPlusRawLogged && iTv.indexOf('Add from') >= 0) {
                  window.__shellPlusRawLogged = true;
                  (window.__shellErrors = window.__shellErrors || []).push('shell: plusmenu raw node: ' + JSON.stringify(iNode.nodeValue) + ' parent=' + (iNode.parentElement ? iNode.parentElement.tagName + '.' + String(iNode.parentElement.className || '').slice(0, 60) : 'none'));
                }
                if (i18nMap[iTv]) {
                  if (!window.__shellPlusLogged) {
                    window.__shellPlusLogged = true;
                    var chainStr = [];
                    var cp2 = iNode.parentElement, cn3 = 0;
                    while (cp2 && cp2 !== document.body && cn3 < 5) {
                      chainStr.push(cp2.tagName + '.' + String(cp2.className || '').slice(0, 50) + ' role=' + (cp2.getAttribute('role') || '') + ' slot=' + (cp2.getAttribute('data-slot') || ''));
                      cp2 = cp2.parentElement; cn3++;
                    }
                    (window.__shellErrors = window.__shellErrors || []).push('shell: plusmenu chain: ' + chainStr.join(' <- '));
                  }
                  iNode.nodeValue = iNode.nodeValue.replace(iTv, i18nMap[iTv]);
                  iCount++;
                }
              }
              var dOpen = dockOpen();
              if (window.__shellDockState === undefined) window.__shellDockState = dOpen;
              if (dOpen !== window.__shellDockState) {
                window.__shellDockState = dOpen;
                (window.__shellErrors = window.__shellErrors || []).push('shell: dock ' + (dOpen ? 'open' : 'closed') + ' @' + new Date().toISOString());
              }
              window.__shellHref = location.href;
            } catch (e) {}
          }
          document.addEventListener('click', function(e) {
            try {
              var dock = document.querySelector('[data-hatch-dock]');
              if (!dock || !dock.contains(e.target)) return;
              var hrefBefore = location.href;
              setTimeout(function() {
                if (location.href !== hrefBefore && dockOpen()) closeDock();
              }, 400);
            } catch (err) {}
          }, true);
          function pinHeader() {
            try {
              var b = findMenuBtn();
              if (!b) return;
              var ha = b.parentElement;
              while (ha && ha !== document.body) {
                var cs = getComputedStyle(ha);
                var r = ha.getBoundingClientRect();
                if ((cs.position === 'absolute' || cs.position === 'fixed') && r.width >= window.innerWidth - 2) {
                  var y = window.scrollY || 0;
                  ha.style.transform = y > 0 ? 'translateY(' + Math.round(y) + 'px)' : '';
                  break;
                }
                ha = ha.parentElement;
              }
            } catch (e) {}
          }
          window.addEventListener('scroll', pinHeader, { passive: true });
          if (window.visualViewport) window.visualViewport.addEventListener('scroll', pinHeader);
          fix();
          pinHeader();
          setInterval(function() { fix(); pinHeader(); }, 800);
        })();
        """
        let menuFixScript = WKUserScript(source: menuPointerFix, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        config.userContentController.addUserScript(menuFixScript)
        config.userContentController.addUserScript(WKUserScript(source: SettingsPanel.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))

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
            if (arguments[0] === '[GatewayWS] Failed to get auth token') push('console', '[GatewayWS] Failed to get auth token');
            else push('console', Array.prototype.map.call(arguments, String).join(' '));
            return origError.apply(console, arguments);
          };
        })();
        """
        let errorScript = WKUserScript(source: errorHook, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(errorScript)

        config.userContentController.add(context.coordinator, name: "shellDebug")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "shellFilePreview")
        config.userContentController.addUserScript(WKUserScript(source: PreviewLayout.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        config.userContentController.addUserScript(WKUserScript(source: FilePreviewBridge.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        config.userContentController.add(context.coordinator, name: "shellAuthDiagnostic")
        config.userContentController.add(context.coordinator, name: "shellFileDiagnostic")

        // iOS 16.2 WebKit cannot parse class static blocks (`static{...}`,
        // Safari 16.4+), which two muse.ai chunks use, killing the main UI.
        // Intercept chunk loads, rewrite static blocks into static field
        // initializers (same timing, `this` = the class), and execute the
        // rewritten code from a blob URL (allowed by the page CSP).
        let staticBlockShim = """
        (function() {
          window.__shellLog = window.__shellLog || [];
          function slog(kind, url) {
            try {
              window.__shellLog.push(kind + ' ' + String(url).split('/').pop());
              if (window.__shellLog.length > 300) window.__shellLog.shift();
            } catch (e) {}
          }
          function isSpace(ch) { return ch === ' ' || ch === '\\t' || ch === '\\n' || ch === '\\r' || ch === '\\f' || ch === '\\v'; }
          function isIdentChar(ch) {
            var c = ch.charCodeAt(0);
            return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || ch === '_' || ch === '$';
          }
          function matchBrace(src, openIdx) {
            var n = src.length, depth = 0, state = 'code', lastSig = '{';
            var tplStack = [];
            for (var i = openIdx; i < n; i++) {
              var c = src[i], c2 = i + 1 < n ? src[i + 1] : '';
              if (state === 'code') {
                if (c === '/' && c2 === '/') { state = 'lineComment'; i++; continue; }
                if (c === '/' && c2 === '*') { state = 'blockComment'; i++; continue; }
                if (c === "'") { state = 'sq'; continue; }
                if (c === '"') { state = 'dq'; continue; }
                if (c === '`') { state = 'tpl'; continue; }
                if (c === '/') {
                  if (lastSig === '' || '(,=:[!&|?{};+-*%<>^~'.indexOf(lastSig) >= 0) { state = 'regex'; continue; }
                  lastSig = '/'; continue;
                }
                if (c === '{') { depth++; lastSig = '{'; continue; }
                if (c === '}') {
                  if (tplStack.length && depth === tplStack[tplStack.length - 1] + 1) {
                    tplStack.pop(); depth--; state = 'tpl'; continue;
                  }
                  depth--;
                  if (depth === 0) return i;
                  lastSig = '}'; continue;
                }
                if (!isSpace(c)) lastSig = c;
              } else if (state === 'sq' || state === 'dq') {
                var q = state === 'sq' ? "'" : '"';
                if (c === '\\\\') { i++; continue; }
                if (c === q) { state = 'code'; lastSig = q; }
              } else if (state === 'tpl') {
                if (c === '\\\\') { i++; continue; }
                if (c === '`') { state = 'code'; lastSig = '`'; continue; }
                if (c === '$' && c2 === '{') { tplStack.push(depth); depth++; state = 'code'; lastSig = '{'; i++; continue; }
              } else if (state === 'lineComment') {
                if (c === '\\n') state = 'code';
              } else if (state === 'blockComment') {
                if (c === '*' && c2 === '/') { i++; state = 'code'; }
              } else if (state === 'regex') {
                if (c === '\\\\') { i++; continue; }
                if (c === '[') { state = 'regexClass'; continue; }
                if (c === '/') { state = 'code'; lastSig = '/'; continue; }
                if (c === '\\n') { state = 'code'; }
              } else if (state === 'regexClass') {
                if (c === '\\\\') { i++; continue; }
                if (c === ']') { state = 'regex'; }
              }
            }
            return -1;
          }
          // iOS 16.2 WebKit has no lookbehind (Safari 16.4+). Rewrite the
          // common single-char lookbehind after a quantified character
          // class, e.g. [A-Za-z0-9-]{1,63}(?<!-) -> [A-Za-z0-9-]{0,62}[A-Za-z0-9].
          function parseClassItems(inner) {
            var negated = false, start = 0;
            if (inner[0] === '^') { negated = true; start = 1; }
            var items = [], i = start;
            function readAtom() {
              if (inner[i] === '\\\\') { var code = inner[i + 1]; var raw = inner.slice(i, i + 2); i += 2; return { esc: code, raw: raw }; }
              var ch = inner[i]; i++; return { ch: ch, raw: ch };
            }
            while (i < inner.length) {
              var a = readAtom();
              if (i < inner.length && inner[i] === '-' && i + 1 < inner.length) {
                i++;
                var b = readAtom();
                items.push({ type: 'range', a: a, b: b, raw: a.raw + '-' + b.raw });
              } else if (a.esc !== undefined && 'dwsDWS'.indexOf(a.esc) >= 0) {
                items.push({ type: 'escClass', code: a.esc, raw: a.raw });
              } else {
                items.push({ type: 'char', ch: a.esc !== undefined ? a.esc : a.ch, raw: a.raw });
              }
            }
            return { negated: negated, items: items };
          }
          function charListed(items, c) {
            for (var k = 0; k < items.length; k++) {
              var it = items[k];
              if (it.type === 'char' && it.ch === c) return 'char';
              if (it.type === 'range') {
                var lo = it.a.esc !== undefined ? it.a.esc : it.a.ch;
                var hi = it.b.esc !== undefined ? it.b.esc : it.b.ch;
                if (c >= lo && c <= hi) return 'range';
              }
              if (it.type === 'escClass') {
                var code = c.charCodeAt(0);
                var isDigit = code >= 48 && code <= 57;
                var isWord = isDigit || (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || c === '_';
                var isSpace = ' \\t\\n\\r\\f\\v'.indexOf(c) >= 0;
                var m = (it.code === 'd' && isDigit) || (it.code === 'D' && !isDigit) || (it.code === 'w' && isWord) || (it.code === 'W' && !isWord) || (it.code === 's' && isSpace) || (it.code === 'S' && !isSpace);
                if (m) return 'escClass';
              }
            }
            return null;
          }
          function classWithoutChar(parsed, c) {
            if (parsed.negated) {
              var add = (c === ']' || c === '\\\\') ? '\\\\' + c : c;
              var raws = parsed.items.map(function(it) { return it.raw; }).join('');
              return '[^' + raws + add + ']';
            }
            var kept = [];
            for (var k = 0; k < parsed.items.length; k++) {
              var it = parsed.items[k];
              if (it.type === 'char' && it.ch === c) continue;
              kept.push(it.raw);
            }
            return '[' + kept.join('') + ']';
          }
          function quantifierStr(min, max) {
            if (min === 1 && max === 1) return '';
            if (min === 0 && max === Infinity) return '*';
            if (min === 1 && max === Infinity) return '+';
            if (min === 0 && max === 1) return '?';
            if (max === Infinity) return '{' + min + ',}';
            if (min === max) return '{' + min + '}';
            return '{' + min + ',' + max + '}';
          }
          function rewriteAtomLookbehind(before, c, isNegative) {
            var min, max, atomEnd = before.length;
            var m = before.match(/\\{(\\d+)(,(\\d*))?\\}$/);
            if (m) {
              min = parseInt(m[1], 10);
              max = m[2] === undefined ? min : (m[3] === '' ? Infinity : parseInt(m[3], 10));
              atomEnd -= m[0].length;
            } else if (before.endsWith('+')) { min = 1; max = Infinity; atomEnd--; }
            else if (before.endsWith('*')) { min = 0; max = Infinity; atomEnd--; }
            else if (before.endsWith('?')) { min = 0; max = 1; atomEnd--; }
            else { min = 1; max = 1; }
            if (atomEnd < 2 || before[atomEnd - 1] !== ']') return null;
            var classStart = -1;
            for (var k = atomEnd - 2; k >= 0; k--) {
              if (before[k] === ']' ) {
                var bs = 0, q = k - 1;
                while (q >= 0 && before[q] === '\\\\') { bs++; q--; }
                if (bs % 2 === 0) return null;
              }
              if (before[k] === '[') {
                var bs2 = 0, q2 = k - 1;
                while (q2 >= 0 && before[q2] === '\\\\') { bs2++; q2--; }
                if (bs2 % 2 === 0) { classStart = k; break; }
              }
            }
            if (classStart < 0) return null;
            var inner = before.slice(classStart + 1, atomEnd - 1);
            var parsed = parseClassItems(inner);
            var listed = charListed(parsed.items, c);
            var cInClass = parsed.negated ? !listed : !!listed;
            var prefix = before.slice(0, classStart);
            var classStr = before.slice(classStart, atomEnd);
            if (isNegative) {
              if (!cInClass) return min >= 1 ? before : null;
              if (min === 0) return null;
              if (listed === 'range' || listed === 'escClass') return null;
              var newClass = classWithoutChar(parsed, c);
              if (max - 1 === 0) return prefix + newClass;
              return prefix + classStr + quantifierStr(min - 1, max - 1) + newClass;
            } else {
              if (!cInClass || min === 0) return null;
              var lit = '.+*?()|[]{}^$\\\\/'.indexOf(c) >= 0 ? '\\\\' + c : c;
              if (max - 1 === 0) return prefix + lit;
              return prefix + classStr + quantifierStr(min - 1, max - 1) + lit;
            }
          }
          function rewriteLookbehinds(body) {
            var result = body, searchFrom = 0, guard = 0;
            while (guard++ < 20) {
              var idx = result.indexOf('(?<', searchFrom);
              if (idx < 0) break;
              var kind = result[idx + 3];
              if (kind !== '!' && kind !== '=') { searchFrom = idx + 3; continue; }
              var end = -1;
              for (var i = idx + 4; i < result.length; i++) {
                if (result[i] === '\\\\') { i++; continue; }
                if (result[i] === '(') { end = -2; break; }
                if (result[i] === ')') { end = i; break; }
              }
              if (end < 0) { searchFrom = idx + 3; continue; }
              var content = result.slice(idx + 4, end);
              var c = null;
              if (content.length === 1) c = content;
              else if (content.length === 2 && content[0] === '\\\\' && 'dwsDWSbB'.indexOf(content[1]) < 0) c = content[1];
              if (c === null) { searchFrom = idx + 3; continue; }
              var before = result.slice(0, idx);
              var after = result.slice(end + 1);
              var rewritten = rewriteAtomLookbehind(before, c, kind === '!');
              if (rewritten === null) { searchFrom = idx + 3; continue; }
              result = rewritten + after;
              searchFrom = rewritten.length;
            }
            return result;
          }
          function transform(src) {
            var out = [], i = 0, n = src.length, counter = 0;
            var state = 'code', braceDepth = 0, tplStack = [], lastSig = '', litBuf = null;
            while (i < n) {
              var c = src[i], c2 = i + 1 < n ? src[i + 1] : '';
              if (state === 'code') {
                if (c === '/' && c2 === '/') { state = 'lineComment'; out.push(c, c2); i += 2; continue; }
                if (c === '/' && c2 === '*') { state = 'blockComment'; out.push(c, c2); i += 2; continue; }
                if (c === "'") { state = 'sq'; out.push(c); i++; continue; }
                if (c === '"') { state = 'dq'; out.push(c); i++; continue; }
                if (c === '`') { state = 'tpl'; out.push(c); i++; continue; }
                if (c === '/') {
                  if (lastSig === '' || '(,=:[!&|?{};+-*%<>^~'.indexOf(lastSig) >= 0) { state = 'regex'; litBuf = []; i++; continue; }
                  out.push(c); lastSig = '/'; i++; continue;
                }
                if (c === '{') { braceDepth++; out.push(c); lastSig = '{'; i++; continue; }
                if (c === '}') {
                  if (tplStack.length && braceDepth === tplStack[tplStack.length - 1] + 1) {
                    tplStack.pop(); braceDepth--; state = 'tpl';
                  } else { braceDepth--; }
                  out.push(c); lastSig = '}'; i++; continue;
                }
                if (c === 's' && src.substr(i, 6) === 'static') {
                  var before = i > 0 ? src[i - 1] : ' ';
                  var j = i + 6;
                  while (j < n && isSpace(src[j])) j++;
                  if (!isIdentChar(before) && src[j] === '{') {
                    var end = matchBrace(src, j);
                    if (end > 0) {
                      var body = src.slice(j + 1, end);
                      out.push('static __shellInit' + (counter++) + ' = (() => {' + body + '})();');
                      i = end + 1; lastSig = ';'; continue;
                    }
                  }
                }
                out.push(c);
                if (!isSpace(c)) lastSig = c;
                i++;
              } else if (state === 'sq' || state === 'dq') {
                var q = state === 'sq' ? "'" : '"';
                out.push(c);
                if (c === '\\\\' && i + 1 < n) { out.push(src[i + 1]); i += 2; continue; }
                if (c === q) { state = 'code'; lastSig = q; }
                i++;
              } else if (state === 'tpl') {
                out.push(c);
                if (c === '\\\\' && i + 1 < n) { out.push(src[i + 1]); i += 2; continue; }
                if (c === '`') { state = 'code'; lastSig = '`'; i++; continue; }
                if (c === '$' && c2 === '{') { out.push(c2); tplStack.push(braceDepth); braceDepth++; state = 'code'; lastSig = '{'; i += 2; continue; }
                i++;
              } else if (state === 'lineComment') {
                out.push(c); if (c === '\\n') state = 'code'; i++;
              } else if (state === 'blockComment') {
                out.push(c);
                if (c === '*' && c2 === '/') { out.push(c2); i += 2; state = 'code'; continue; }
                i++;
              } else if (state === 'regex') {
                if (c === '\\\\' && i + 1 < n) { litBuf.push(c, src[i + 1]); i += 2; continue; }
                if (c === '[') { litBuf.push(c); state = 'regexClass'; i++; continue; }
                if (c === '/') {
                  var flags = '', fj = i + 1;
                  while (fj < n && src[fj] >= 'a' && src[fj] <= 'z') { flags += src[fj]; fj++; }
                  var litBody = litBuf.join('');
                  var newBody = litBody;
                  try { newBody = rewriteLookbehinds(litBody); } catch (e) {}
                  out.push('/' + newBody + '/' + flags);
                  litBuf = null; state = 'code'; lastSig = '/'; i = fj; continue;
                }
                if (c === '\\n') { out.push('/' + litBuf.join('')); litBuf = null; state = 'code'; out.push(c); i++; continue; }
                litBuf.push(c); i++;
              } else if (state === 'regexClass') {
                if (c === '\\\\' && i + 1 < n) { litBuf.push(c, src[i + 1]); i += 2; continue; }
                litBuf.push(c);
                if (c === ']') { state = 'regex'; }
                i++;
              }
            }
            return out.join('');
          }
          function isChunk(u) {
            return typeof u === 'string' && u.indexOf('/_next/static/') >= 0 && u.indexOf('.js') >= 0;
          }
          function loadTransformed(origSrc, origEl, useOrigEl) {
            // Turbopack keys its chunk resolvers by the exact src string it
            // set (relative URL) and resolves them from
            // currentScript.getAttribute('src') at registration time. The
            // original string must be preserved verbatim; only the fetch
            // uses the resolved absolute URL.
            var url = origSrc;
            var fetchUrl = new URL(origSrc, location.href).href;
            slog('intercept', url);
            fetch(fetchUrl, { credentials: 'include' }).then(function(r) { return r.text(); }).then(function(t) {
              var needsTransform = t.indexOf('static{') >= 0 || t.indexOf('static {') >= 0 || t.indexOf('(?<!') >= 0 || t.indexOf('(?<=') >= 0;
              slog(needsTransform ? 'fetch-transform' : 'fetch-native', url);
              // When Turbopack created the element (setter/setAttribute
              // paths), execute on THAT element so its load bookkeeping
              // (element identity, currentScript, onload) stays intact.
              // Parser-inserted scripts (observer path) get a fresh element.
              var s = (useOrigEl && origEl) ? origEl : document.createElement('script');
              s.__shellHandled = true;
              if (!needsTransform) {
                // No static blocks: load natively with the original src
                // string so Turbopack bookkeeping stays intact.
                try { desc.set.call(s, origSrc); } catch (e) { s.src = origSrc; }
              } else {
                var code = t;
                try { code = transform(t); } catch (e) {}
                var blob = new Blob([code], { type: 'text/javascript' });
                try { desc.set.call(s, URL.createObjectURL(blob)); } catch (e) { s.src = URL.createObjectURL(blob); }
                // Turbopack identifies chunks via currentScript's src; make
                // the blob script report the original chunk src string.
                try {
                  Object.defineProperty(s, 'src', { configurable: true, get: function() { return origSrc; } });
                  var origGA = s.getAttribute.bind(s);
                  s.getAttribute = function(n) { return n === 'src' ? origSrc : origGA(n); };
                } catch (e) {}
              }
              if (s !== origEl) {
                s.onload = function() { slog('loaded', url); if (origEl) { try { origEl.dispatchEvent(new Event('load')); } catch (e) {} } };
                s.onerror = function() { slog('load-error', url); if (origEl) { try { origEl.dispatchEvent(new Event('error')); } catch (e) {} } };
                (document.head || document.documentElement).appendChild(s);
              } else {
                slog('exec-on-orig', url);
                s.addEventListener('load', function() { slog('loaded', url); });
                s.addEventListener('error', function() { slog('load-error', url); });
              }
            }).catch(function() {
              if (origEl) { try { origEl.dispatchEvent(new Event('error')); } catch (e) {} }
            });
          }
          try {
            var proto = HTMLScriptElement.prototype;
            var desc = Object.getOwnPropertyDescriptor(proto, 'src');
            Object.defineProperty(proto, 'src', {
              configurable: true,
              enumerable: desc.enumerable,
              get: function() { return desc.get.call(this); },
              set: function(v) {
                if (isChunk(v) && !this.__shellHandled) {
                  this.__shellHandled = true;
                  loadTransformed(v, this, true);
                  return;
                }
                desc.set.call(this, v);
              }
            });
          } catch (e) {}
          try {
            var origSetAttr = Element.prototype.setAttribute;
            Element.prototype.setAttribute = function(name, value) {
              if (this.tagName === 'SCRIPT' && name === 'src' && isChunk(value) && !this.__shellHandled) {
                this.__shellHandled = true;
                loadTransformed(value, this, true);
                return;
              }
              return origSetAttr.call(this, name, value);
            };
          } catch (e) {}
          try {
            var mo = new MutationObserver(function(muts) {
              muts.forEach(function(m) {
                m.addedNodes.forEach(function(node) {
                  if (node.tagName === 'SCRIPT' && node.src && isChunk(node.src) && !node.__shellHandled) {
                    node.__shellHandled = true;
                    var origSrc = node.getAttribute('src') || node.src;
                    node.remove();
                    loadTransformed(origSrc, null, false);
                  }
                });
              });
            });
            mo.observe(document.documentElement, { childList: true, subtree: true });
          } catch (e) {}
        })();
        """
        let shimScript = WKUserScript(source: staticBlockShim, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(shimScript)

        let webView = WKWebView(frame: .zero, configuration: config)
        // Keep WebKit's generated User-Agent; do not claim a different Safari or iOS version.
        if LegacyWebKitAuthBridge.isNeeded {
            let bridge = LegacyWebKitAuthBridge(diagnostics: model.authDiagnostics)
            bridge.attach(to: webView)
            config.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: LegacyWebKitAuthBridge.handlerName)
            config.userContentController.addUserScript(WKUserScript(source: LegacyWebKitAuthBridge.pageScript(origin: LegacyWebKitAuthBridge.origin), injectionTime: .atDocumentStart, forMainFrameOnly: true))
            context.coordinator.authCompatibility = bridge
        }
        config.userContentController.addUserScript(WKUserScript(source: FilePreviewDiagnostics.script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let authScript = WKUserScript(source: AuthDiagnostics.pageScript(origin: URL(string: "https://muse.ai")!),
                                      injectionTime: .atDocumentStart, forMainFrameOnly: true)
        config.userContentController.addUserScript(authScript)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic

        let refresh = UIRefreshControl()
        refresh.addTarget(context.coordinator, action: #selector(Coordinator.handleRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        context.coordinator.refreshControl = refresh

        context.coordinator.observe(webView)
        model.webView = webView
        context.coordinator.setAppActive(isAppActive, for: webView)

        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.setAppActive(isAppActive, for: uiView)
        if uiView.url == nil {
            uiView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
        private enum PagePrewarmResult: Equatable {
            case completed, deferred, exhausted, stale, failed, timeout

            init(value: Any?) {
                switch value as? String {
                case "completed": self = .completed
                case "deferred": self = .deferred
                case "exhausted": self = .exhausted
                case "stale": self = .stale
                default: self = .failed
                }
            }

            var label: String {
                switch self {
                case .completed: "completed"
                case .deferred: "deferred"
                case .exhausted: "exhausted"
                case .stale: "stale"
                case .failed: "failed"
                case .timeout: "timeout"
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "shellFileDiagnostic" {
                if let event = message.body as? [String: Any] { model.fileDiagnostics.record(event) }
                return
            }
            if message.name == "shellAuthDiagnostic" {
                guard message.frameInfo.isMainFrame, let event = message.body as? [String: Any] else { return }
                model.authDiagnostics.record(event)
                if event["event"] as? String == "page_state", event["stage"] as? String == "boot" {
                    gatewayRetryPageBootID = event["pageBootId"] as? String
                    gatewayRetryUsed = false
                    guard let webView = message.webView else { return }
                    schedulePagePrewarm(webView)
                } else if event["event"] as? String == "page_runtime",
                          event["stage"] as? String == "muse-error-ui",
                          event["result"] as? String == "visible" {
                    let pageBootID = event["pageBootId"] as? String
                    retryMuseErrorOnce(for: message.webView, pageBootID: pageBootID)
                }
                return
            }
            guard message.name == "shellDebug", let text = message.body as? String else { return }
            Task { @MainActor in model.debugText = text }
        }
        private let model: WebViewModel
        private let fileDownloads: FileDownloads
        private let inlineDocuments: InlineDocumentPreview
        private struct LocalPreview {
            let frame: WKFrameInfo
            let webView: WKWebView
            let previewID: UUID?
            let documentID: UUID?
            var writer: LocalAttachmentWriter? = nil
        }
        private var localPreviews: [String: LocalPreview] = [:]
        var authCompatibility: LegacyWebKitAuthBridge?
        private var progressObservation: NSKeyValueObservation?
        private var loadingObservation: NSKeyValueObservation?
        private weak var observedWebView: WKWebView?
        private var keyboardObservers: [NSObjectProtocol] = []
        weak var refreshControl: UIRefreshControl?
        private var blankRecoveryAttempts = 0
        private var blankRecoveryTask: Task<Void, Never>?
        private var pagePrewarmTask: Task<Void, Never>?
        private var appIsActive = false
        private var gatewayRetryPageBootID: String?
        private var gatewayRetryUsed = false
        private var nativeActivationPageBootID: String?

        init(model: WebViewModel) {
            self.model = model
            fileDownloads = FileDownloads(model: model)
            inlineDocuments = InlineDocumentPreview(store: model.documentPreview)
            super.init()
            model.pdfPreview.onEnd = { [weak self] id in self?.cancelPreview(id) }
            fileDownloads.didPromoteToPDF = { [weak self] documentID, previewID in
                guard let self else { return }
                for (key, entry) in self.localPreviews where entry.documentID == documentID {
                    self.localPreviews[key] = LocalPreview(frame: entry.frame, webView: entry.webView, previewID: previewID, documentID: nil)
                }
                // 保留网页来源身份，PDF 关闭或来源失效时仍可取消。
                self.inlineDocuments.remove(documentID, preserveSource: true)
            }
            model.documentPreview.onEnd = { [weak self] id in
                self?.inlineDocuments.remove(id)
                self?.cancelPreview(id)
            }
        }

        private func cancelPreview(_ id: UUID) {
            fileDownloads.cancel(previewID: id)
            let matches = localPreviews.filter { $0.value.previewID == id || $0.value.documentID == id }
            for (key, entry) in matches {
                localPreviews.removeValue(forKey: key)
                entry.webView.callAsyncJavaScript("if(window.__museRemoveDocument)window.__museRemoveDocument(id);else if(window.__museCancelFilePreview)window.__museCancelFilePreview(id);",
                    arguments: ["id": key], in: entry.frame, in: .page, completionHandler: nil)
            }
        }

        private func invalidateFileSource(_ id: String, webView: WKWebView) {
            guard let entry = localPreviews[id], entry.webView === webView else { return }
            localPreviews.removeValue(forKey: id)
            if let previewID = entry.previewID, model.pdfPreview.item?.id == previewID { model.pdfPreview.dismiss() }
            if let documentID = entry.documentID { model.documentPreview.dismiss(documentID) }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            var accepted = false
            defer { replyHandler(accepted, nil) }
            guard let fields = message.body as? [String: Any], let kind = fields["kind"] as? String,
                  let webView = message.webView else { return }
            if kind == "remote" {
                guard let value = fields["url"] as? String, let url = URL(string: value),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
                let id = model.pdfPreview.begin(title: fields["name"] as? String ?? "PDF 附件")
                webView.startDownload(using: URLRequest(url: url)) { [weak self] download in
                    guard let self else { download.cancel { _ in }; return }
                    guard self.model.pdfPreview.item?.id == id else { download.cancel { _ in }; return }
                    self.fileDownloads.attach(download, previewID: id)
                }
                return
            }
            guard let id = fields["id"] as? String, !id.isEmpty, id.count < 128 else { return }
            if kind == "layout" {
                guard message.frameInfo.isMainFrame else { return }
                if fields["removed"] as? Bool == true {
                    invalidateFileSource(id, webView: webView)
                    return
                }
                guard
                      let rect = Self.rectangle(fields["rect"]), let clip = Self.rectangle(fields["clip"]),
                      let width = fields["viewportWidth"] as? Double, width.isFinite, width > 0 else { return }
                let scale = webView.bounds.width / CGFloat(width)
                let transform = CGAffineTransform(scaleX: scale, y: scale)
                inlineDocuments.layout(key: id, webView: webView, rect: rect.applying(transform), clip: clip.applying(transform))
                return
            }
            if kind == "begin" {
                guard localPreviews[id] == nil else { return }
                model.fileDiagnostics.record(["source": "bridge", "result": "started"])
                let name = fields["name"] as? String ?? "附件"
                let mimeType = fields["mimeType"] as? String ?? ""
                let isPDF = fields["pdf"] as? Bool == true || FileDownloads.isPDF(mimeType: mimeType, filename: name)
                let previewID = isPDF ? model.pdfPreview.begin(title: name) : nil
                let inline = fields["inline"] as? Bool == true
                let documentID = isPDF ? nil : model.documentPreview.begin(title: name, inline: inline)
                let writer = LocalAttachmentWriter(name: name)
                localPreviews[id] = LocalPreview(frame: message.frameInfo, webView: webView, previewID: previewID, documentID: documentID, writer: writer)
                watchAttachment(id, writer: writer)
                if let documentID, inline { inlineDocuments.register(documentID, key: id, frame: message.frameInfo, webView: webView) }
                webView.callAsyncJavaScript("window.dispatchEvent(new Event('resize'));", arguments: [:], in: message.frameInfo, in: .page, completionHandler: nil)
                return
            }
            guard let entry = localPreviews[id], entry.webView === webView,
                  entry.frame.securityOrigin.protocol == message.frameInfo.securityOrigin.protocol,
                  entry.frame.securityOrigin.host == message.frameInfo.securityOrigin.host,
                  entry.frame.securityOrigin.port == message.frameInfo.securityOrigin.port else { return }
            if kind == "cancel" {
                invalidateFileSource(id, webView: webView)
                return
            }
            if kind == "share" {
                if let documentID = entry.documentID { model.shareDocument(documentID) }
                return
            }
            guard let writer = entry.writer else { return }
            if kind == "error" {
                failAttachment(id, state: "read", message: "附件读取中断，请重新下载。")
                return
            }
            guard kind == "data" else { return }
            do {
                let file = try writer.append(fields)
                accepted = true
                guard let file else { watchAttachment(id, writer: writer); return }
                localPreviews[id]?.writer = nil
                model.fileDiagnostics.record(["source": "bridge", "result": "finished", "state": "save"])
                fileDownloads.deliver(file, mimeType: writer.mimeType, previewID: entry.previewID, documentID: entry.documentID)
            } catch {
                let state = error is LocalAttachmentWriter.Failure ? "decode" : "save"
                failAttachment(id, state: state, message: "附件保存失败：\(error.localizedDescription)")
            }
        }

        private func watchAttachment(_ id: String, writer: LocalAttachmentWriter) {
            writer.timeout = Task { @MainActor [weak self, weak writer] in
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
                guard let self, let writer, self.localPreviews[id]?.writer === writer else { return }
                self.failAttachment(id, state: "read", message: "附件读取超时，请重新下载。")
                self.localPreviews[id]?.webView.callAsyncJavaScript("window.__museCancelFilePreview?.(id);",
                    arguments: ["id": id], in: self.localPreviews[id]?.frame, in: .page, completionHandler: nil)
            }
        }

        private func failAttachment(_ id: String, state: String, message: String) {
            guard let entry = localPreviews[id], entry.writer != nil else { return }
            localPreviews[id]?.writer = nil
            model.fileDiagnostics.record(["source": "bridge", "result": "failed", "state": state])
            if let previewID = entry.previewID { model.pdfPreview.fail(id: previewID, message: message) }
            if let documentID = entry.documentID { model.documentPreview.fail(id: documentID, message: message) }
        }

        private static func rectangle(_ value: Any?) -> CGRect? {
            guard let value = value as? [String: NSNumber], let x = value["x"]?.doubleValue,
                  let y = value["y"]?.doubleValue, let width = value["width"]?.doubleValue, let height = value["height"]?.doubleValue,
                  [x, y, width, height].allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }), width >= 0, height >= 0 else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }

        private func adopt(_ download: WKDownload, webView: WKWebView, source: DownloadSource?) {
            guard let source else { fileDownloads.attach(download); return }
            let frame = source.frame
            fileDownloads.attach(download, source: { [weak self, weak webView] title, reply in
                guard let self, let webView else { reply(nil); return }
                let id = UUID(), key = id.uuidString
                // 先登记身份，确保 claim 期间的 pagehide/关闭也能取消，迟到回调不能复活。
                self.model.documentPreview.begin(title: title, inline: true, id: id)
                self.localPreviews[key] = LocalPreview(frame: frame, webView: webView, previewID: nil, documentID: id)
                self.inlineDocuments.register(id, key: key, frame: frame, webView: webView)
                webView.callAsyncJavaScript("return !!(window.__museClaimFileDownload && window.__museClaimFileDownload(id,url,method));", arguments: ["id": key, "url": source.url.absoluteString, "method": source.method], in: frame, in: .page) { result in
                    guard self.model.documentPreview.items[id] != nil else { reply(id); return }
                    guard case .success(let value) = result, value as? Bool == true else { self.model.documentPreview.dismiss(id); reply(nil); return }
                    webView.callAsyncJavaScript("window.dispatchEvent(new Event('resize'));", arguments: [:], in: frame, in: .page, completionHandler: nil)
                    reply(id)
                }
            })
        }

        private struct DownloadSource {
            let webView: WKWebView
            let frame: WKFrameInfo
            let url: URL
            let method: String
            let time: Date
        }
        private var downloadSources: [DownloadSource] = []
        private var pendingMainFrameSources: [ObjectIdentifier: DownloadSource] = [:]
        private var provisionalMainFrameSources: [ObjectIdentifier: DownloadSource] = [:]

        private func takeDownloadSource(_ download: WKDownload, webView: WKWebView, isMainFrame: Bool) -> DownloadSource? {
            if isMainFrame {
                let key = ObjectIdentifier(webView)
                pendingMainFrameSources.removeValue(forKey: key)
                guard let source = provisionalMainFrameSources.removeValue(forKey: key), Date().timeIntervalSince(source.time) <= 30 else { return nil }
                return source
            }
            downloadSources.removeAll { Date().timeIntervalSince($0.time) > 30 }
            guard let request = download.originalRequest, let url = request.url else { return nil }
            let matches = downloadSources.filter { $0.webView === webView && $0.url == url && $0.method == (request.httpMethod ?? "GET") }
            downloadSources.removeAll { $0.webView === webView && $0.url == url && $0.method == (request.httpMethod ?? "GET") }
            // 同请求并发时无法证明来源，明确使用补充阅读页。
            return matches.count == 1 ? matches[0] : nil
        }

        func observe(_ webView: WKWebView) {
            observedWebView = webView
            let nc = NotificationCenter.default
            keyboardObservers.append(nc.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let wv = self.observedWebView,
                      let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                wv.scrollView.contentInset.bottom = frame.height
                wv.scrollView.verticalScrollIndicatorInsets.bottom = frame.height
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    wv.evaluateJavaScript("if(document.activeElement){document.activeElement.scrollIntoView({block:'center'});}", completionHandler: nil)
                }
            })
            keyboardObservers.append(nc.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, let wv = self.observedWebView else { return }
                wv.scrollView.contentInset.bottom = 0
                wv.scrollView.verticalScrollIndicatorInsets.bottom = 0
            })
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

        func setAppActive(_ isActive: Bool, for webView: WKWebView) {
            let becameActive = isActive && !appIsActive
            appIsActive = isActive
            if becameActive { schedulePagePrewarm(webView) }
        }

        @objc func handleRefresh(_ sender: UIRefreshControl) {
            Task { @MainActor in
                blankRecoveryAttempts = 0
                blankRecoveryTask?.cancel()
                model.webView?.reload()
            }
        }

        // Keep every http(s) navigation inside the shell: login flows hop across
        // auth domains (Meta Accounts etc.), and kicking a tapped Continue link
        // out to Safari breaks the flow mid-login. Only tel/mailto/sms leave the app.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            model.loginHandoff?.observeNavigation(in: webView, request: navigationAction.request,
                                                   isMainFrame: navigationAction.targetFrame?.isMainFrame == true)
            guard let target = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }

            if target.scheme == "tel" || target.scheme == "mailto" || target.scheme == "sms" {
                UIApplication.shared.open(target)
                decisionHandler(.cancel)
                return
            }

            if navigationAction.shouldPerformDownload {
                decisionHandler(.download)
                return
            }

            if navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .formSubmitted {
                downloadSources.removeAll { Date().timeIntervalSince($0.time) > 30 }
                let source = DownloadSource(webView: webView, frame: navigationAction.sourceFrame, url: target, method: navigationAction.request.httpMethod ?? "GET", time: Date())
                if navigationAction.targetFrame?.isMainFrame == true {
                    pendingMainFrameSources[ObjectIdentifier(webView)] = source
                } else {
                    downloadSources.append(source)
                }
            } else if navigationAction.targetFrame?.isMainFrame == true {
                pendingMainFrameSources.removeValue(forKey: ObjectIdentifier(webView))
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if webView === model.webView, navigationResponse.isForMainFrame,
               let response = navigationResponse.response as? HTTPURLResponse {
                var event = AuthDiagnostics.responseEvent(stage: "return", response: response)
                event["event"] = "navigation"
                event["stage"] = AuthDiagnostics.safeRoute(response.url) == "meta-bootstrap" ? "bootstrap" : "return"
                model.authDiagnostics.record(event)
            }
            let disposition = (navigationResponse.response as? HTTPURLResponse)?
                .value(forHTTPHeaderField: "Content-Disposition") ?? ""
            if FileDownloads.isPDF(mimeType: navigationResponse.response.mimeType, filename: "") ||
                !navigationResponse.canShowMIMEType || disposition.lowercased().contains("attachment") {
                decisionHandler(.download)
                return
            }
            decisionHandler(.allow)
        }

        // Adopt the original WebKit request, including redirects, method and session.
        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            let source = navigationAction.request.url.map {
                DownloadSource(webView: webView, frame: navigationAction.sourceFrame, url: $0, method: navigationAction.request.httpMethod ?? "GET", time: Date())
            }
            adopt(download, webView: webView, source: source)
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            adopt(download, webView: webView, source: takeDownloadSource(download, webView: webView, isMainFrame: navigationResponse.isForMainFrame))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if webView === model.webView { pagePrewarmTask?.cancel() }
            if webView === model.webView { authCompatibility?.navigationDidFail() }
            recordNavigationFailure(webView, error: error)
            showError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if webView === model.webView { pagePrewarmTask?.cancel() }
            if webView === model.webView { authCompatibility?.navigationDidFail() }
            recordNavigationFailure(webView, error: error)
            if webView === model.webView, Self.isRecoverableNavigationError(error) {
                recoverBlankPage(webView, reason: "network")
                return
            }
            showError(error)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if webView === model.webView {
                model.authDiagnostics.record(["event": "navigation", "stage": "return", "result": "finished",
                                               "route": AuthDiagnostics.safeRoute(webView.url)])
            }
            Task { @MainActor in
                model.errorMessage = nil
                model.isLoading = false
                refreshControl?.endRefreshing()
            }
            schedulePagePrewarm(webView)
            scheduleBlankPageCheck(webView)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            // 一个主 frame 的整条导航共用最初的来源，307/302 后不以最终 URL 猜附件位置。
            let key = ObjectIdentifier(webView)
            provisionalMainFrameSources[key] = pendingMainFrameSources.removeValue(forKey: key)
            guard webView === model.webView else { return }
            model.authDiagnostics.resetPageBoot()
            gatewayRetryPageBootID = nil
            gatewayRetryUsed = false
            nativeActivationPageBootID = nil
            pagePrewarmTask?.cancel()
            blankRecoveryTask?.cancel()
            authCompatibility?.cancelForNavigation()
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            let key = ObjectIdentifier(webView)
            pendingMainFrameSources.removeValue(forKey: key)
            provisionalMainFrameSources.removeValue(forKey: key)
            guard webView === model.webView else { return }
            authCompatibility?.documentDidCommit()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard webView === model.webView else { return }
            pagePrewarmTask?.cancel()
            model.authDiagnostics.record(["event": "navigation", "stage": "return", "route": "muse-root",
                                          "result": "failed", "reason": "content-process-terminated"])
            recoverBlankPage(webView, reason: "content-process-terminated")
        }

        private func scheduleBlankPageCheck(_ webView: WKWebView) {
            guard webView === model.webView, webView.url?.host == "muse.ai" else { return }
            let expectedURL = webView.url
            blankRecoveryTask?.cancel()
            blankRecoveryTask = Task { @MainActor [weak self, weak webView] in
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled, let self, let webView else { return }
                webView.evaluateJavaScript("({children:document.body?document.body.children.length:0,html:document.body?document.body.innerHTML.length:0})") { [weak self, weak webView] result, _ in
                    guard let self, let webView, let state = result as? [String: Any],
                          webView.url == expectedURL, !webView.isLoading,
                          let children = state["children"] as? NSNumber, let html = state["html"] as? NSNumber else { return }
                    guard children.intValue == 0 && html.intValue == 0 else {
                        self.blankRecoveryAttempts = 0
                        return
                    }
                    self.recoverBlankPage(webView, reason: "blank-page")
                }
            }
        }

        private func schedulePagePrewarm(_ webView: WKWebView) {
            guard appIsActive, webView === model.webView, webView.url?.host == "muse.ai" else { return }
            pagePrewarmTask?.cancel()
            pagePrewarmTask = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                for pulse in 0..<3 {
                    let delay: UInt64 = pulse == 0 ? 500_000_000 : 1_000_000_000
                    try? await Task.sleep(nanoseconds: delay)
                    guard !Task.isCancelled else { return }
                    var ready = false
                    for _ in 0..<40 {
                        guard !Task.isCancelled, self.appIsActive,
                              webView === self.model.webView,
                              webView.url?.host == "muse.ai" else { return }
                        webView.setNeedsLayout()
                        webView.layoutIfNeeded()
                        if !webView.isLoading,
                           webView.window != nil,
                           webView.bounds.width > 0,
                           webView.bounds.height > 0,
                           self.gatewayRetryPageBootID != nil {
                            ready = true
                            break
                        }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    guard ready, let expectedPageBootID = self.gatewayRetryPageBootID else { continue }
                    self.performNativeActivationPulse(webView, pageBootID: expectedPageBootID)
                    let result = await self.awaitPagePrewarmResult(webView, expectedPageBootID: expectedPageBootID)
                    guard !Task.isCancelled, webView === self.model.webView,
                          webView.url?.host == "muse.ai",
                          self.gatewayRetryPageBootID == expectedPageBootID else { return }
                    var event: [String: Any] = ["event": "page_runtime", "stage": "prewarm", "result": result.label]
                    if result == .failed { event["reason"] = "context" }
                    if result == .timeout { event["reason"] = "timeout" }
                    if result == .deferred { event["reason"] = "visibility" }
                    self.model.authDiagnostics.record(event)
                    if result == .stale || result == .failed || result == .timeout { return }
                }
            }
        }

        private func performNativeActivationPulse(_ webView: WKWebView, pageBootID: String) {
            guard nativeActivationPageBootID != pageBootID,
                  appIsActive,
                  webView === model.webView,
                  webView.window != nil else { return }
            nativeActivationPageBootID = pageBootID

            webView.setNeedsLayout()
            webView.layoutIfNeeded()
            let scrollView = webView.scrollView
            let offset = scrollView.contentOffset
            let becameFirstResponder = webView.becomeFirstResponder()
            scrollView.setContentOffset(offset, animated: false)
            model.authDiagnostics.record([
                "event": "page_runtime",
                "stage": "native-activation",
                "result": "completed",
                "becameFirstResponder": becameFirstResponder
            ])
        }

        private func awaitPagePrewarmResult(_ webView: WKWebView, expectedPageBootID: String) async -> PagePrewarmResult {
            await withCheckedContinuation { continuation in
                var didResume = false
                var timeoutTask: Task<Void, Never>?
                let finish: @MainActor (PagePrewarmResult) -> Void = { result in
                    guard !didResume else { return }
                    didResume = true
                    timeoutTask?.cancel()
                    continuation.resume(returning: result)
                }
                webView.callAsyncJavaScript(AuthDiagnostics.prewarmScript,
                                            arguments: ["expectedPageBootId": expectedPageBootID], in: nil, in: .page) { result in
                    let resultValue: Any?
                    switch result {
                    case .success(let value):
                        resultValue = value
                    case .failure:
                        resultValue = nil
                    }
                    Task { @MainActor in finish(PagePrewarmResult(value: resultValue)) }
                }
                timeoutTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    finish(.timeout)
                }
            }
        }

        private func recoverBlankPage(_ webView: WKWebView, reason: String) {
            guard webView === model.webView else { return }
            blankRecoveryTask?.cancel()
            if blankRecoveryAttempts < 2 {
                blankRecoveryAttempts += 1
                model.authDiagnostics.record(["event": "navigation", "stage": "return", "route": "muse-root",
                                              "result": "started", "reason": reason])
                model.isLoading = true
                model.errorMessage = nil
                webView.reloadFromOrigin()
                return
            }
            model.authDiagnostics.record(["event": "navigation", "stage": "return", "route": "muse-root",
                                          "result": "failed", "reason": reason])
            model.isLoading = false
            model.errorMessage = "页面没有返回内容，请点“重试”重新加载。"
            refreshControl?.endRefreshing()
        }

        private func retryMuseErrorOnce(for webView: WKWebView?, pageBootID: String?) {
            guard let webView, webView === model.webView,
                  let pageBootID, pageBootID == gatewayRetryPageBootID,
                  !gatewayRetryUsed else { return }
            gatewayRetryUsed = true
            webView.callAsyncJavaScript(AuthDiagnostics.museRetryScript,
                                        arguments: ["expectedPageBootId": pageBootID],
                                        in: nil, in: .page) { [weak self] result in
                guard let self, case .success(let value) = result,
                      (value as? NSNumber)?.boolValue == true else { return }
                self.model.authDiagnostics.record(["event":"page_runtime", "stage":"muse-error-ui", "result":"started", "pageBootId":pageBootID])
            }
        }

        private static func isRecoverableNavigationError(_ error: Error) -> Bool {
            let failure = error as NSError
            guard failure.domain == NSURLErrorDomain else { return false }
            return [
                NSURLErrorNetworkConnectionLost,
                NSURLErrorTimedOut,
                NSURLErrorCannotConnectToHost,
                NSURLErrorCannotFindHost,
                NSURLErrorDNSLookupFailed,
                NSURLErrorNotConnectedToInternet,
                NSURLErrorSecureConnectionFailed
            ].contains(failure.code)
        }

        private func recordNavigationFailure(_ webView: WKWebView, error: Error) {
            guard webView === model.webView else { return }
            var event = AuthDiagnostics.networkEvent(stage: "return", error: error)
            event["event"] = "navigation"
            event["route"] = AuthDiagnostics.safeRoute(webView.url)
            model.authDiagnostics.record(event)
        }

        private func showError(_ error: Error) {
            let nsError = error as NSError
            // Ignore cancellations (e.g. link handed to Safari).
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            // Ignore frame-load-interrupted (downloads handled by WKDownload)
            // and unsupported-URL errors from blob/download navigations.
            if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
                return
            }
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorUnsupportedURL {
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
            if let popup = popupWebView {
                let key = ObjectIdentifier(popup)
                pendingMainFrameSources.removeValue(forKey: key)
                provisionalMainFrameSources.removeValue(forKey: key)
                downloadSources.removeAll { $0.webView === popup }
            }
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
