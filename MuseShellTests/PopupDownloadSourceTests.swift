import XCTest
import WebKit
import UIKit
@testable import MuseShell

@MainActor
final class PopupDownloadSourceTests: XCTestCase {
    func testClosingPopupAfterFailedNavigationReleasesWebView() async throws {
        let unavailableServer = try LoopbackHTTPServer { _ in (200, [:], Data()) }
        let unavailableURL = unavailableServer.url.appendingPathComponent("failed")
        unavailableServer.stop()
        let server = try LoopbackHTTPServer { request in
            switch request.url?.path {
            case "/":
                return (200, ["Content-Type": "text/html"], Data("<button onclick=\"window.open('/popup')\">Open</button>".utf8))
            case "/popup":
                return (200, ["Content-Type": "text/html"], Data("<a href='\(unavailableURL.absoluteString)'>Fail navigation</a>".utf8))
            default: return (404, [:], Data())
            }
        }
        defer { server.stop() }
        let model = WebViewModel()
        let coordinator = WebView.Coordinator(model: model)
        let observer = PopupObserver(coordinator: coordinator)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let chat = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        chat.navigationDelegate = coordinator
        chat.uiDelegate = observer
        model.webView = chat
        let window = UIWindow(frame: chat.frame)
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let root = UIViewController()
        window.rootViewController = root
        root.view.addSubview(chat)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; withExtendedLifetime(coordinator) {} }
        chat.load(URLRequest(url: server.url))
        try await waitUntil { !chat.isLoading && chat.url == server.url }
        print("Popup fixture: chat loaded")
        _ = try await chat.evaluateJavaScript("document.querySelector('button').click()")
        try await waitUntil { observer.popup?.url?.path == "/popup" && observer.popup?.isLoading == false }
        print("Popup fixture: popup loaded")
        XCTAssertTrue(try XCTUnwrap(observer.popup).customUserAgent?.isEmpty ?? true, "Popups must keep WebKit's default UA")
        let popupRequest = try XCTUnwrap(server.received.first { $0.url?.path == "/popup" })
        let popupUA = try await observer.popup?.evaluateJavaScript("navigator.userAgent") as? String
        XCTAssertFalse(try XCTUnwrap(popupUA).isEmpty)
        XCTAssertEqual(popupRequest.value(forHTTPHeaderField: "User-Agent"), popupUA)
        try await failAndClosePopup(observer, coordinator: coordinator)
        print("Popup fixture: failed navigation observed and close requested")
        try await waitUntil { root.presentedViewController == nil && observer.popup == nil }
        XCTAssertNotNil(model.webView, "Closing the popup must preserve the chat")
    }

    private func failAndClosePopup(_ observer: PopupObserver, coordinator: WebView.Coordinator) async throws {
        let popup = try XCTUnwrap(observer.popup)
        _ = try await popup.evaluateJavaScript("document.querySelector('a').click()")
        try await waitUntil { observer.failed }
        coordinator.webViewDidClose(popup)
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "Popup navigation or release timed out", file: file, line: line)
        if !condition() { throw URLError(.timedOut) }
    }
}

@MainActor
private final class PopupObserver: NSObject, WKUIDelegate, WKNavigationDelegate {
    let coordinator: WebView.Coordinator
    weak var popup: WKWebView?
    var failed = false

    init(coordinator: WebView.Coordinator) { self.coordinator = coordinator }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let created = coordinator.webView(webView, createWebViewWith: configuration, for: action, windowFeatures: windowFeatures)
        popup = created
        created?.navigationDelegate = self
        return created
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        coordinator.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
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

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed = true
        coordinator.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
}
