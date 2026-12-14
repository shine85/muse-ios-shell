import XCTest
import WebKit
import UIKit
@testable import MuseShell

@MainActor
final class FileDownloadTests: XCTestCase {
    // A second URLSession/GET loses the original POST and WebKit's authentication.
    func testOriginalPOSTRedirectAndWebKitCookieReachPDFDownloadOnce() async throws {
        let pdf = makePDF()
        let server = try LoopbackHTTPServer { request in
            switch request.url?.path {
            case "/submit":
                guard request.httpMethod == "POST", request.httpBody == Data("document=one".utf8) else { return (400, [:], Data()) }
                return (307, ["Location": "/document"], Data())
            case "/document":
                guard request.httpMethod == "POST", request.httpBody == Data("document=one".utf8),
                      request.value(forHTTPHeaderField: "Cookie")?.contains("preview_session=fixture") == true else { return (403, [:], Data()) }
                return (200, ["Content-Type": "application/pdf"], pdf)
            default: return (404, [:], Data())
            }
        }
        defer { server.stop() }
        let (model, coordinator, webView, window) = makeWebView()
        defer { window.isHidden = true; withExtendedLifetime(coordinator) {} }
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/", .name: "preview_session", .value: "fixture"]))
        await webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        var request = URLRequest(url: server.url.appendingPathComponent("submit"))
        request.httpMethod = "POST"
        request.httpBody = Data("document=one".utf8)
        webView.load(request)
        try await waitUntil { model.pdfPreview.item != nil && !self.isLoading(model) }
        guard case .loaded(let document) = model.pdfPreview.item?.state else { return XCTFail("原始 WebKit 请求应完成 PDF 阅读") }
        XCTAssertEqual(document.pageCount, 3)
        XCTAssertEqual(server.received.map { $0.url?.path }, ["/submit", "/document"])
        XCTAssertNil(model.shareURL)
    }

    func testPDFResponseWithInvalidBytesShowsFailure() async throws {
        let server = try LoopbackHTTPServer { _ in (200, ["Content-Type": "application/pdf"], Data("not-pdf".utf8)) }
        defer { server.stop() }
        let (model, coordinator, webView, window) = makeWebView()
        defer { window.isHidden = true; withExtendedLifetime(coordinator) {} }
        webView.load(URLRequest(url: server.url))
        try await waitUntil { model.pdfPreview.item != nil && !self.isLoading(model) }
        guard case .failed(let message) = model.pdfPreview.item?.state else { return XCTFail("无效 PDF 必须显式失败") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertNil(model.shareURL)
    }

    func testPagehideInvalidatesCompletedLocalPDFSource() async throws {
        let (model, coordinator, webView, window) = makeWebView()
        defer { window.isHidden = true; withExtendedLifetime(coordinator) {} }
        let scripts = webView.configuration.userContentController
        scripts.add(coordinator, name: "shellFilePreview")
        scripts.addUserScript(WKUserScript(source: FilePreviewBridge.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        defer { scripts.removeScriptMessageHandler(forName: "shellFilePreview") }
        let base64 = makePDF().base64EncodedString()
        webView.loadHTMLString("<embed type='application/pdf' src='data:application/pdf;base64,\(base64)'>", baseURL: nil)
        try await waitUntil { model.pdfPreview.item != nil && !self.isLoading(model) }
        guard case .loaded = model.pdfPreview.item?.state else { return XCTFail("来源 PDF 应先完成真实解析") }
        _ = try await webView.evaluateJavaScript("window.dispatchEvent(new Event('pagehide'))")
        try await waitUntil { model.pdfPreview.item == nil }
        XCTAssertNil(model.shareURL)
    }

    // Same names must not overwrite earlier downloads, including ordinary non-PDF files.
    func testOrdinaryDownloadsWithSameNameHaveSeparateFiles() async throws {
        let server = try LoopbackHTTPServer { request in
            (200, ["Content-Type": "application/octet-stream", "Content-Disposition": "attachment; filename=report.txt"], Data((request.url?.path ?? "").utf8))
        }
        defer { server.stop() }
        let (model, coordinator, webView, window) = makeWebView()
        defer { window.isHidden = true; withExtendedLifetime(coordinator) {} }
        var files: [URL] = []
        var ids: [UUID] = []
        defer { ids.forEach(model.documentPreview.dismiss) }
        for path in ["first", "second"] {
            webView.load(URLRequest(url: server.url.appendingPathComponent(path)))
            try await waitUntil { model.documentPreview.items.count == ids.count + 1 && model.documentPreview.items.values.allSatisfy { $0.file != nil } }
            let item = try XCTUnwrap(model.documentPreview.items.values.first { !ids.contains($0.id) })
            ids.append(item.id)
            files.append(try XCTUnwrap(item.file))
        }
        XCTAssertNotEqual(files[0], files[1])
        XCTAssertEqual(try String(contentsOf: files[0], encoding: .utf8), "/first")
        XCTAssertEqual(try String(contentsOf: files[1], encoding: .utf8), "/second")
        XCTAssertNil(model.pdfPreview.item)
        XCTAssertNil(model.shareURL)
    }

    func testPOSTAttachmentIsMountedInOriginalConversationAndKeepsWebKitCookie() async throws {
        let server = try LoopbackHTTPServer { request in
            switch request.url?.path {
            case "/": return (200, ["Content-Type": "text/html"], Data("<form method='post' action='/submit'><input name='document' value='one'><button>打开附件</button></form>".utf8))
            case "/submit": return (307, ["Location": "/document"], Data())
            case "/document":
                guard request.httpMethod == "POST", request.httpBody == Data("document=one".utf8), request.value(forHTTPHeaderField: "Cookie")?.contains("preview_session=fixture") == true else { return (403, [:], Data()) }
                return (200, ["Content-Type": "text/plain", "Content-Disposition": "attachment; filename=notes.txt"], Data("真实原位文本".utf8))
            default: return (404, [:], Data())
            }
        }
        defer { server.stop() }
        let (model, coordinator, webView, window) = makeWebView()
        defer { window.isHidden = true; withExtendedLifetime(coordinator) {} }
        let scripts = webView.configuration.userContentController
        scripts.add(coordinator, name: "shellFilePreview")
        scripts.addUserScript(WKUserScript(source: FilePreviewBridge.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        defer { scripts.removeScriptMessageHandler(forName: "shellFilePreview") }
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/", .name: "preview_session", .value: "fixture"]))
        await webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        webView.load(URLRequest(url: server.url))
        try await waitUntil { !webView.isLoading && webView.url != nil }
        _ = try await webView.evaluateJavaScript("document.querySelector('button').click()")
        try await waitUntil { model.documentPreview.items.values.contains { $0.file != nil } }
        let item = try XCTUnwrap(model.documentPreview.items.values.first)
        defer { model.documentPreview.dismiss(item.id) }
        XCTAssertTrue(item.inline)
        XCTAssertNil(model.documentPreview.presentationID)
        try await waitUntil { self.containsText(webView.scrollView, text: "真实原位文本") }
        XCTAssertEqual(server.received.map { $0.url?.path }, ["/", "/submit", "/document"])
        XCTAssertNil(model.shareURL)
    }

    // A generated download has no persistent DOM anchor; removing its helper must not cancel it.
    func testHiddenTemporaryBlobDownloadOpensSupplementalReader() async throws {
        let (model, coordinator, webView, window) = makeWebView()
        defer { window.isHidden = true; withExtendedLifetime(coordinator) {} }
        let scripts = webView.configuration.userContentController
        scripts.add(coordinator, name: "shellFilePreview")
        scripts.addUserScript(WKUserScript(source: FilePreviewBridge.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        defer { scripts.removeScriptMessageHandler(forName: "shellFilePreview") }
        webView.loadHTMLString("<p id='conversation'>原对话</p>", baseURL: nil)
        try await waitUntil { !webView.isLoading }
        let helpers = [("display:none", "", "download"), ("visibility:hidden", "", "download"),
                       ("opacity:0", "", "download"), ("", "visibility:hidden", "download"),
                       ("visibility:visible", "visibility:hidden", "download"), ("", "opacity:0", "download"),
                       ("", "", ""), ("", "", "下载")]
        for (anchorStyle, parentStyle, linkText) in helpers {
            _ = try await webView.evaluateJavaScript("""
            (() => {
              const parent = document.createElement('div');
              parent.style.cssText = '\(parentStyle)';
              const anchor = document.createElement('a');
              anchor.download = 'generated.txt';
              anchor.style.cssText = '\(anchorStyle)';
              anchor.textContent = '\(linkText)';
              anchor.href = URL.createObjectURL(new Blob(['生成的真实文件内容'], {type:'text/plain'}));
              parent.appendChild(anchor);
              document.body.appendChild(parent);
              anchor.click();
              parent.remove();
              URL.revokeObjectURL(anchor.href);
              return true;
            })();
            """)
            try await waitUntil { model.documentPreview.items.values.contains { $0.file != nil } }
            let item = try XCTUnwrap(model.documentPreview.items.values.first)
            defer { model.documentPreview.dismiss(item.id) }
            XCTAssertFalse(item.inline)
            XCTAssertEqual(model.documentPreview.presentationID, item.id)
            guard case .loaded(.text(let text)) = item.state else { return XCTFail("临时下载链接应完整读取文本") }
            XCTAssertEqual(text, "生成的真实文件内容")
            let saved = try XCTUnwrap(model.fileDiagnostics.events.last)
            XCTAssertEqual(saved["state"] as? String, "save")
            XCTAssertEqual(saved["result"] as? String, "finished")
            XCTAssertNotNil(saved["timeMs"] as? Int64)
            let slots = try await webView.evaluateJavaScript("document.querySelectorAll('[data-shell-document-slot]').length") as? Int
            XCTAssertEqual(slots, 0)
            XCTAssertNil(model.fileError)
            _ = try await webView.evaluateJavaScript("window.dispatchEvent(new Event('pagehide')); true;")
            try await waitUntil { model.documentPreview.items[item.id] == nil }
        }
    }

    // PDF sniffing changes the reader identity; parent-frame removal must end that identity too.
    func testRemovingChildFrameInvalidatesPromotedPDF() async throws {
        let (model, coordinator, webView, window) = makeWebView()
        defer { window.isHidden = true; withExtendedLifetime(coordinator) {} }
        let scripts = webView.configuration.userContentController
        scripts.add(coordinator, name: "shellFilePreview")
        // Keep this regression dependent on the parent's missing-frame message only.
        scripts.addUserScript(WKUserScript(source: "window.addEventListener('pagehide', function(event) { event.stopImmediatePropagation(); }, true);", injectionTime: .atDocumentStart, forMainFrameOnly: false))
        scripts.addUserScript(WKUserScript(source: FilePreviewBridge.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        defer { scripts.removeScriptMessageHandler(forName: "shellFilePreview") }
        let base64 = makePDF().base64EncodedString()
        webView.loadHTMLString("<iframe srcdoc=\"<a id='attachment' download='document.bin'>打开附件</a>\"></iframe>", baseURL: nil)
        try await waitUntil { !webView.isLoading }
        _ = try await webView.evaluateJavaScript("""
        const child = document.querySelector('iframe').contentWindow;
        const anchor = child.document.getElementById('attachment');
        const bytes = Uint8Array.from(atob('\(base64)'), character => character.charCodeAt(0));
        anchor.href = child.URL.createObjectURL(new child.Blob([bytes], {type:'application/octet-stream'}));
        anchor.click();
        """)
        try await waitUntil { model.pdfPreview.item != nil && !self.isLoading(model) }
        guard case .loaded = model.pdfPreview.item?.state else { return XCTFail("PDF 字节应从普通附件转换为阅读身份") }
        let previewID = try XCTUnwrap(model.pdfPreview.item?.id)
        let onEnd = model.pdfPreview.onEnd
        var ended: [UUID] = []
        model.pdfPreview.onEnd = { id in ended.append(id); onEnd?(id) }
        XCTAssertTrue(model.documentPreview.items.isEmpty)
        _ = try await webView.evaluateJavaScript("document.querySelector('iframe').remove();")
        try await waitUntil { model.pdfPreview.item == nil }
        XCTAssertEqual(ended, [previewID])
    }

    private func containsText(_ view: UIView, text: String) -> Bool {
        if let field = view as? UITextView, field.text == text { return true }
        return view.subviews.contains { containsText($0, text: text) }
    }

    private func makeWebView() -> (WebViewModel, DownloadTraceDelegate, WKWebView, UIWindow) {
        let model = WebViewModel()
        let coordinator = DownloadTraceDelegate(coordinator: WebView.Coordinator(model: model))
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        webView.navigationDelegate = coordinator
        model.webView = webView
        let window = UIWindow(frame: webView.frame)
        let host = UIViewController()
        window.rootViewController = host
        host.view.addSubview(webView)
        window.isHidden = false
        return (model, coordinator, webView, window)
    }

    private func isLoading(_ model: WebViewModel) -> Bool {
        guard case .loading = model.pdfPreview.item?.state else { return false }
        return true
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        // Cold WebKit networking startup exceeded eight seconds on the CI simulator.
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "附件结果超时")
    }

    private func makePDF() -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            for page in 1...3 { context.beginPage(); ("Page \(page)" as NSString).draw(at: CGPoint(x: 30, y: 30), withAttributes: [.font: UIFont.systemFont(ofSize: 24)]) }
        }
    }
}

/// Logs only controlled loopback fixture requests, never production traffic.
@MainActor
private final class DownloadTraceDelegate: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let coordinator: WebView.Coordinator
    init(coordinator: WebView.Coordinator) { self.coordinator = coordinator }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        coordinator.userContentController(userContentController, didReceive: message)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        print("Fixture action: \(action.navigationType.rawValue) \(action.request.httpMethod ?? "GET") \(action.request.url?.absoluteString ?? "nil")")
        coordinator.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        print("Fixture response: \(response.response.mimeType ?? "nil") \(response.response.url?.absoluteString ?? "nil")")
        coordinator.webView(webView, decidePolicyFor: response, decisionHandler: decisionHandler)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        print("Fixture action download: \(download.originalRequest?.httpMethod ?? "nil") \(download.originalRequest?.url?.absoluteString ?? "nil")")
        coordinator.webView(webView, navigationAction: navigationAction, didBecome: download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        print("Fixture response download: \(download.originalRequest?.httpMethod ?? "nil") \(download.originalRequest?.url?.absoluteString ?? "nil")")
        coordinator.webView(webView, navigationResponse: navigationResponse, didBecome: download)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        print("Fixture navigation error: \(error)")
        coordinator.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        coordinator.webView(webView, didStartProvisionalNavigation: navigation)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        coordinator.webView(webView, didCommit: navigation)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        coordinator.webView(webView, didFinish: navigation)
    }
}
