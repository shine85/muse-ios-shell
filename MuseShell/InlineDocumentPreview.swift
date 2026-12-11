import UIKit
import WebKit
import Combine

/// 子控制器位于网页滚动内容坐标内，裁剪区域来自真实 DOM 阅读位置。
@MainActor
final class InlineDocumentPreview {
    private struct Source {
        let key: String
        let frame: WKFrameInfo
        let webView: WKWebView
        var controller: DocumentContentController?
        var clip: UIView?
        var geometry: (CGRect, CGRect)?
    }
    private let store: DocumentPreviewStore
    private var sources: [UUID: Source] = [:]
    private var subscription: AnyCancellable?

    init(store: DocumentPreviewStore) {
        self.store = store
        subscription = store.$items.sink { [weak self] items in
            DispatchQueue.main.async { [weak self] in self?.update(items) }
        }
    }

    func register(_ id: UUID, key: String, frame: WKFrameInfo, webView: WKWebView) {
        sources[id] = Source(key: key, frame: frame, webView: webView)
    }

    func layout(key: String, webView: WKWebView, rect: CGRect, clip: CGRect) {
        guard let id = sources.first(where: { $0.value.key == key && $0.value.webView === webView })?.key else { return }
        sources[id]?.geometry = (rect, clip)
        place(id)
    }

    func remove(_ id: UUID, preserveSource: Bool = false) {
        guard let source = sources.removeValue(forKey: id) else { return }
        source.controller?.willMove(toParent: nil)
        source.controller?.view.removeFromSuperview()
        source.controller?.removeFromParent()
        source.clip?.removeFromSuperview()
        let script = preserveSource ? "if(window.__museHideDocument)window.__museHideDocument(id);" : "if(window.__museRemoveDocument)window.__museRemoveDocument(id);"
        source.webView.callAsyncJavaScript(script, arguments: ["id": source.key], in: source.frame, in: .page, completionHandler: nil)
    }

    private func update(_ items: [UUID: DocumentPreviewItem]) {
        for (id, item) in items where sources[id] != nil {
            if sources[id]?.controller == nil { place(id) }
            sources[id]?.controller?.show(item)
            let message: String
            switch item.state { case .loading: message = "正在获取附件…"; case .loaded: message = ""; case .failed(let reason): message = reason }
            if let source = sources[id] { source.webView.callAsyncJavaScript("if(window.__museDocumentState)window.__museDocumentState(id,message);", arguments: ["id": source.key, "message": message], in: source.frame, in: .page, completionHandler: nil) }
        }
    }

    private func place(_ id: UUID) {
        guard var source = sources[id], let (rect, visible) = source.geometry else { return }
        let scrollView = source.webView.scrollView
        if source.controller == nil {
            var responder: UIResponder? = source.webView
            while responder != nil && !(responder is UIViewController) { responder = responder?.next }
            guard let parent = responder as? UIViewController else { return }
            let controller = DocumentContentController()
            let clip = UIView(); clip.clipsToBounds = true
            parent.addChild(controller); scrollView.addSubview(clip)
            clip.addSubview(controller.view); controller.didMove(toParent: parent)
            source.controller = controller; source.clip = clip
            if let item = store.items[id] { controller.show(item) }
            sources[id] = source
        }
        source.clip?.isHidden = visible.isEmpty || source.webView.isHidden
        source.clip?.frame = visible.offsetBy(dx: scrollView.contentOffset.x, dy: scrollView.contentOffset.y)
        source.controller?.view.frame = CGRect(x: rect.minX-visible.minX, y: rect.minY-visible.minY, width: rect.width, height: rect.height)
    }
}
