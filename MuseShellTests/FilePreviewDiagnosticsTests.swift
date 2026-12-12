import XCTest
import WebKit
import UIKit
@testable import MuseShell

@MainActor
final class FilePreviewDiagnosticsTests: XCTestCase {
    func testMediaAndTransientDownloadFailureUseBoundedLabels() throws {
        let log = FilePreviewDiagnostics()
        log.record(["source": "media", "result": "waiting", "media": "video", "state": "waiting", "readyState": 2, "networkState": 2, "code": 4, "url": "private"])
        log.record(["source": "media", "result": "failed", "media": "video", "state": "error", "readyState": 0, "networkState": 3, "code": 3])
        log.record(["source": "click", "result": "failed", "state": "download-failure", "text": "下载文件失败"])
        XCTAssertEqual(log.events.count, 3)
        XCTAssertEqual(log.events[0]["media"] as? String, "video")
        XCTAssertEqual(log.events[0]["readyState"] as? Int, 2)
        XCTAssertNil(log.events[0]["url"])
        XCTAssertEqual(log.events[2]["state"] as? String, "download-failure")
        XCTAssertNil(log.events[2]["text"])
    }

    // Page messages are untrusted: arbitrary keys, strings and numeric booleans must not leak.
    func testExportValidatesEveryFieldAndBoundsHistoryAndGeometry() throws {
        let log = FilePreviewDiagnostics()
        let secret = "PRIVATE_DOCUMENT_CANARY"
        for _ in 0..<70 {
            log.record(["source": "fetch", "result": "response", "status": 403, "url": secret, "error": secret])
        }
        log.record(["source": secret, "result": "response"])
        XCTAssertEqual(log.events.count, 64)
        XCTAssertEqual(log.events.last?["status"] as? Int, 403)
        let snapshot: [String: Any] = ["downloadFailureVisible": true, "secret": secret, "frames": [[
            "access": "readable", "width": 390, "height": 844, "url": secret, "nodes": [[
                "role": "paragraph", "width": 600, "y": 900, "text": secret, "visible": 1, "overflowX": secret, "zoom": 1e20
            ], ["role": secret, "width": 200]]
        ]]]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: snapshot), as: UTF8.self)
        let report = log.export(snapshot: text)
        let output = String(decoding: try JSONSerialization.data(withJSONObject: report), as: UTF8.self)
        XCTAssertFalse(output.contains(secret))
        let frames = try XCTUnwrap(report["frames"] as? [[String: Any]])
        let nodes = try XCTUnwrap(frames.first?["nodes"] as? [[String: Any]])
        XCTAssertEqual(nodes.count, 1)
        XCTAssertEqual(nodes.first?["y"] as? Double, 900)
        XCTAssertNil(nodes.first?["visible"])
        XCTAssertNil(nodes.first?["zoom"])
        XCTAssertEqual(report["downloadFailureVisible"] as? Bool, true)
    }

    // Export must retain page geometry even with no fetch error, and preserve HTTP/caller bytes.
    func testRealWebKitFailureAndWordGeometryReachUserExportWithoutPrivateValues() async throws {
        let secret = "PRIVATE_DOCUMENT_CANARY"
        let html = "<!doctype html><div data-file-preview><div class=docx-wrapper><section class=docx style='width:800px;height:1000px'><h1>" + secret + "</h1><p>" + secret + "</p></section></div></div>"
        let server = try LoopbackHTTPServer { request in
            if request.url?.path == "/denied" { return (403, ["Content-Type": "application/json"], Data(secret.utf8)) }
            return (200, ["Content-Type": "text/html"], Data(html.utf8))
        }
        defer { server.stop() }
        let model = WebViewModel()
        let coordinator = WebView.Coordinator(model: model)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(coordinator, name: "shellFileDiagnostic")
        configuration.userContentController.addUserScript(WKUserScript(source: FilePreviewDiagnostics.script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        let window = UIWindow(frame: webView.frame)
        let host = UIViewController()
        window.rootViewController = host
        host.view.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }
        model.webView = webView
        defer { configuration.userContentController.removeScriptMessageHandler(forName: "shellFileDiagnostic") }
        webView.load(URLRequest(url: server.url))
        try await waitUntil { !webView.isLoading && webView.url != nil }
        let result = try await webView.callAsyncJavaScript("const r=await fetch('/denied?token='+secret,{method:'POST',body:secret});return {status:r.status,body:await r.text()};", arguments: ["secret": secret], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(result?["status"] as? Int, 403)
        XCTAssertEqual(result?["body"] as? String, secret)
        try await waitUntil { model.fileDiagnostics.events.contains { $0["status"] as? Int == 403 } }
        let text = await model.pageErrors()
        XCTAssertFalse(text.contains(secret))
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(report["fileSnapshotAvailable"] as? Bool, true)
        XCTAssertEqual(report["version"] as? String, Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        XCTAssertEqual(report["build"] as? String, Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        let files = try XCTUnwrap(report["filePreviewDiagnostics"] as? [String: Any])
        let frames = try XCTUnwrap(files["frames"] as? [[String: Any]])
        let nodes = try XCTUnwrap(frames.first?["nodes"] as? [[String: Any]])
        XCTAssertTrue(nodes.contains { $0["role"] as? String == "fixed-page" && $0["width"] as? Double == 800 })
        XCTAssertTrue(nodes.contains { $0["role"] as? String == "paragraph" })
        XCTAssertEqual(server.received.filter { $0.url?.path == "/denied" }.count, 1)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition() {
            if Date() > deadline { throw NSError(domain: "FileDiagnosticTest", code: 1) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
