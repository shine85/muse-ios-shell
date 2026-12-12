import XCTest
import WebKit
import UIKit
@testable import MuseShell

@MainActor
final class PreviewLayoutTests: XCTestCase {
    // A replacement iframe document must keep both its paper and last page reachable.
    func testRewrittenWordFrameFitsAndGrowsWithItsPages() async throws {
        let html = "<!doctype html><meta name='viewport' content='width=device-width,initial-scale=1'><style>html,body{margin:0}</style><div data-file-preview style='width:100%;height:800px;overflow:auto'><iframe id=word style='width:100%;height:71px;border:0'></iframe></div>"
        let server = try LoopbackHTTPServer { _ in
            (200, ["Content-Type": "text/html"], Data(html.utf8))
        }
        defer { server.stop() }
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(WKUserScript(source: PreviewLayout.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 430, height: 873), configuration: configuration)
        let window = UIWindow(frame: webView.frame)
        let host = UIViewController()
        window.rootViewController = host
        host.view.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }
        webView.load(URLRequest(url: server.url))
        try await waitUntil(webView, expression: "document.readyState==='complete' && !!document.querySelector('#word')")
        let word = "<style>html,body{margin:0}.docx-wrapper{padding:30px 0;display:flex;flex-direction:column;align-items:center}.docx{box-sizing:border-box;flex:none;width:816px;height:1056px;padding:96px;overflow:hidden}</style><div class=docx-wrapper><section class=docx><p>First paragraph</p><p style='margin-top:700px'>Last paragraph</p></section></div>"
        _ = try await webView.callAsyncJavaScript("const doc=document.querySelector('#word').contentDocument;doc.open();doc.write(html);doc.close();", arguments: ["html": word], in: nil, contentWorld: .page)
        try await waitUntil(webView, expression: "(() => {const f=document.querySelector('#word'),p=f.contentDocument.querySelector('section');if(!p)return false;const r=p.getBoundingClientRect();return Math.abs(r.width-430)<1 && Math.abs(r.x)<1 && f.clientHeight>=617;})()")
        _ = try await webView.evaluateJavaScript("(() => { const d=document.querySelector('#word').contentDocument; d.querySelector('.docx-wrapper').appendChild(d.querySelector('section').cloneNode(true)); return true; })()")
        try await waitUntil(webView, expression: "document.querySelector('#word').clientHeight>=1173")
        let reachable = try await webView.evaluateJavaScript("(() => {const f=document.querySelector('#word'),d=f.contentDocument;return d.querySelector('section:last-child p:last-child').getBoundingClientRect().bottom<f.clientHeight;})()") as? Bool
        XCTAssertEqual(reachable, true)
    }

    private func waitUntil(_ webView: WKWebView, expression: String) async throws {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if try await webView.evaluateJavaScript(expression) as? Bool == true { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw NSError(domain: "PreviewLayoutTest", code: 1, userInfo: [NSLocalizedDescriptionKey: expression])
    }
}
