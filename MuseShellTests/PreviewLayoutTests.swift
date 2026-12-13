import XCTest
import WebKit
import UIKit
import SwiftUI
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

    func testWordContentHeightSurvivesScaledFlexViewerAndEndIsReachable() async throws {
        let html = "<!doctype html><meta name='viewport' content='width=device-width,initial-scale=1'><style>html,body{margin:0}</style><button id=toolbar style='height:60px;font-size:16px'>Word</button><div data-file-preview style='width:430px;height:813px;overflow:hidden'><div id=slot style='width:430px;height:248px;display:flex;flex-direction:column;overflow:auto;transform:scale(2.0558);transform-origin:0 0'><iframe id=word style='border:0;width:430px;height:248px'></iframe></div></div>"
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
        let word = "<style>html,body{margin:0}.docx-wrapper{padding:30px;display:flex;flex-direction:column;align-items:center}.docx{box-sizing:border-box;flex:none;width:816px;height:1056px;padding:96px;overflow:hidden}</style><div class=docx-wrapper><section class=docx><p>First paragraph</p><p id=last style='margin-top:420px'>Last paragraph</p></section></div>"
        _ = try await webView.callAsyncJavaScript("const doc=document.querySelector('#word').contentDocument;doc.open();doc.write(html);doc.close();", arguments: ["html": word], in: nil, contentWorld: .page)
        try await waitUntil(webView, expression: "(() => {const f=document.querySelector('#word'),p=f.contentDocument.querySelector('#last');return p && f.clientHeight>=539 && p.getBoundingClientRect().bottom<f.contentWindow.innerHeight;})()")
        let reachable = try await webView.evaluateJavaScript("(() => {const f=document.querySelector('#word'),s=document.querySelector('#slot'),end=f.contentDocument.querySelector('#last').getBoundingClientRect();s.scrollTop=Math.ceil(end.bottom-s.clientHeight)+1;const r=f.getBoundingClientRect(),sr=s.getBoundingClientRect(),scale=r.height/f.clientHeight;return s.scrollTop>0 && r.top+end.top*scale>=sr.top-1 && r.top+end.bottom*scale<=sr.bottom+1 && s.style.transform==='scale(2.0558)' && getComputedStyle(document.querySelector('#toolbar')).fontSize==='16px';})()") as? Bool
        XCTAssertEqual(reachable, true)
        _ = try await webView.callAsyncJavaScript("const doc=document.querySelector('#word').contentDocument;doc.open();doc.write('<p>Ordinary content</p>');doc.close();", arguments: [:], in: nil, contentWorld: .page)
        try await waitUntil(webView, expression: "document.querySelector('#word').style.getPropertyValue('flex-shrink')===''")
    }

    func testProductionScriptsFitWordContainerAndExposeLastSection() async throws {
        let html = "<!doctype html><meta name='viewport' content='width=device-width,initial-scale=1'><style>html,body{margin:0}</style><button id=toolbar style='font-size:16px'>Word</button><div class=docx-container style='width:390px;height:760px;overflow:auto'><iframe id=word style='border:0;width:884px;height:248px'></iframe></div>"
        try await withProductionViewer(html) { webView in
            let word = "<style>html,body{margin:0}.docx-wrapper{padding:30px;display:flex;flex-direction:column;align-items:center}.docx{box-sizing:border-box;flex:none;width:816px;height:1056px;padding:96px;overflow:hidden}</style><div class=docx-wrapper><section class=docx><p>First paragraph</p><p id=last style='margin-top:700px'>Last paragraph</p></section></div>"
            _ = try await webView.callAsyncJavaScript("const d=document.querySelector('#word').contentDocument;d.open();d.write(html);d.close();", arguments: ["html": word], in: nil, contentWorld: .page)
            try await waitUntil(webView, expression: "(() => {const f=document.querySelector('#word'),p=f.contentDocument.querySelector('#last');return p && f.clientWidth===390 && f.clientHeight>=487 && p.getBoundingClientRect().bottom<f.contentWindow.innerHeight;})()")
            let font = try await webView.evaluateJavaScript("getComputedStyle(document.querySelector('#toolbar')).fontSize") as? String
            XCTAssertEqual(font, "16px")
            XCTAssertEqual(AppVersion.version, Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        }
    }

    func testDirectWordTableAndEndAreVisibleThroughZoomedViewer() async throws {
        let html = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>html,body{margin:0}*{box-sizing:border-box}</style>
        <iframe id=measure style="position:absolute;left:-9999px;width:600px;min-width:600px;height:646px;border:0"></iframe>
        <div data-file-preview style="position:fixed;top:60px;width:100%;height:813px;overflow:hidden">
          <button id=toolbar style="height:68px;font-size:16px">Word 示例</button>
          <div id=reader style="margin:4px;width:calc(100% - 8px);height:730px;overflow:hidden">
            <div id=slot style="zoom:0.481735;width:876px;height:499px;overflow:hidden">
              <iframe id=word scrolling=no style="display:block;border:0;width:876px;min-width:876px;height:499px;max-height:499px"></iframe>
            </div>
          </div>
        </div>
        """
        try await withProductionViewer(html) { webView in
            let word = """
            <!doctype html><style>html,body{margin:0}.docx-wrapper{padding:30px 30px 0;display:flex;flex-direction:column;align-items:center}
            .docx{box-sizing:border-box;flex:none;margin-bottom:30px;width:816px;height:1056px;padding:96px;overflow:hidden}</style>
            <div class=docx-wrapper><section class=docx><p>Word 示例</p>
            <table style="margin-top:360px"><tr><td id=table>三、示例表格</td></tr></table>
            <p id=last style="margin-top:136px">四、结尾</p></section></div>
            """
            _ = try await webView.callAsyncJavaScript("const d=document.querySelector('#word').contentDocument;d.open();d.write(html);d.close();", arguments: ["html": word], in: nil, contentWorld: .page)
            try await waitUntil(webView, expression: """
                (() => {
                  const f=document.querySelector('#word'),d=f.contentDocument,m=document.querySelector('#measure');
                  const page=d.querySelector('section'),box=f.getBoundingClientRect();
                  if(!page || m.clientWidth!==600 || Math.abs(box.width-422)>2) return false;
                  const scale=box.width/f.contentWindow.innerWidth, paper=page.getBoundingClientRect();
                  const width=paper.width*scale, bottom=page.parentElement.getBoundingClientRect().bottom;
                  if(width<390 || width>423 || Math.abs(bottom*scale-box.height)>2 || (bottom-paper.bottom)*scale<12) return false;
                  return ['table','last'].every(id=>{
                    const cell=d.getElementById(id),r=cell.getBoundingClientRect(),x=r.left+r.width/2,y=r.top+r.height/2;
                    return d.elementFromPoint(x,y)===cell && document.elementFromPoint(box.left+x*scale,box.top+y*scale)===f;
                  });
                })()
                """)
        }
    }

    func testWordPageMarginAndReadingPositionSurviveRelayout() async throws {
        let html = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>html,body{margin:0}</style>
        <div id=reader data-file-preview style="width:422px;height:730px;overflow:hidden">
          <iframe id=word scrolling=no style="display:block;border:0;width:422px;height:498px"></iframe>
        </div>
        """
        try await withProductionViewer(html) { webView in
            let word = """
            <!doctype html><style>html,body{margin:0}.docx-wrapper{padding:30px 30px 0;display:flex;flex-direction:column;align-items:center}
            .docx{flex:none;width:816px;height:1056px;margin-bottom:30px}</style>
            <div class=docx-wrapper><section class=docx>第一页</section><section class=docx>第二页</section></div>
            """
            _ = try await webView.callAsyncJavaScript("const d=document.querySelector('#word').contentDocument;d.open();d.write(html);d.close();", arguments: ["html": word], in: nil, contentWorld: .page)
            try await waitUntil(webView, expression: """
                (() => {
                  const f=document.querySelector('#word'),d=f.contentDocument,p=d.querySelector('section:last-child');
                  if(!p || Math.abs(p.getBoundingClientRect().width-406)>1) return false;
                  const gap=f.contentWindow.innerHeight-p.getBoundingClientRect().bottom;
                  return gap>=29 && gap<=32 && f.clientHeight>1100;
                })()
                """)
            let retained = try await webView.callAsyncJavaScript("""
                const reader=document.querySelector('#reader');reader.scrollTop=reader.scrollHeight;
                const top=reader.scrollTop;window.dispatchEvent(new Event('resize'));
                await new Promise(resolve=>setTimeout(resolve,180));
                return top>0 && Math.abs(reader.scrollTop-top)<2;
                """, arguments: [:], in: nil, contentWorld: .page) as? Bool
            XCTAssertEqual(retained, true)
        }
    }

    private func withProductionViewer(_ html: String, check: (WKWebView) async throws -> Void) async throws {
        let server = try LoopbackHTTPServer { _ in
            (200, ["Content-Type": "text/html"], Data(html.utf8))
        }
        defer { server.stop() }
        let model = WebViewModel()
        let host = UIHostingController(rootView: WebView(url: server.url, model: model).frame(width: 430, height: 873))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 873)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }
        let deadline = Date().addingTimeInterval(30)
        while model.webView == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let webView = try XCTUnwrap(model.webView)
        XCTAssertEqual(webView.bounds.width, 430, accuracy: 1, "The production WebView needs a laid-out test host")
        XCTAssertEqual(webView.bounds.height, 873, accuracy: 1)
        try await waitUntil(webView, expression: "document.readyState==='complete' && !!document.querySelector('#word')")
        try await check(webView)
    }

    private func waitUntil(_ webView: WKWebView, expression: String) async throws {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if try await webView.evaluateJavaScript(expression) as? Bool == true { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let snapshot = try await webView.evaluateJavaScript("JSON.stringify((() => {const f=document.querySelector('#word'),d=f&&f.contentDocument,p=d&&d.querySelector('#last'),r=document.querySelector('.docx-container');return {viewport:[innerWidth,innerHeight],root:r&&[r.clientWidth,r.clientHeight,r.className],frame:f&&[f.clientWidth,f.clientHeight,f.style.cssText],child:d&&[f.contentWindow.innerWidth,f.contentWindow.innerHeight,!!f.contentWindow.__musePreviewLayoutInstalled],paper:d&&d.querySelector('section')&&d.querySelector('section').getBoundingClientRect().toJSON(),last:p&&p.getBoundingClientRect().toJSON(),layout:!!window.__musePreviewLayoutInstalled,css:!!document.querySelector('#shellDockCss'),errors:window.__shellErrors};})())")
        let message = expression + "; bounds=" + String(describing: webView.bounds) + "; snapshot=" + String(describing: snapshot)
        throw NSError(domain: "PreviewLayoutTest", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
