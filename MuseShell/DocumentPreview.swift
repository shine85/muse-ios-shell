import Foundation
import Combine
import QuickLook
import UniformTypeIdentifiers
import UIKit

struct DocumentPreviewItem: Identifiable {
    enum Content: Equatable { case text(String), quickLook(URL) }
    enum State: Equatable { case loading, loaded(Content), failed(String) }
    let id: UUID
    let title: String
    let inline: Bool
    var state: State
    var file: URL?
}

/// 阅读和分享持有同一份临时文件，最后一个使用者结束后才释放。
@MainActor
final class DocumentPreviewStore: ObservableObject {
    @Published private(set) var items: [UUID: DocumentPreviewItem] = [:]
    @Published private(set) var presentationID: UUID?
    var onEnd: ((UUID) -> Void)?
    private var order: [UUID] = []
    private var shares: [URL: Int] = [:]

    @discardableResult
    func begin(title: String, inline: Bool = false, id: UUID = UUID()) -> UUID {
        items[id] = DocumentPreviewItem(id: id, title: title.isEmpty ? "附件" : title, inline: inline, state: .loading)
        if !inline { order.append(id); presentationID = order.first }
        return id
    }

    func complete(id: UUID, file: URL, mimeType: String) {
        guard var item = items[id], case .loading = item.state else { release(file); return }
        item.file = file
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else { throw PreviewError.message("附件为空，无法预览。") }
            let type = UTType(filenameExtension: file.pathExtension) ?? UTType(mimeType: mimeType)
            if type?.conforms(to: .plainText) == true || Self.sourceExtensions.contains(file.pathExtension.lowercased()) {
                guard size <= 32 * 1024 * 1024 else { throw PreviewError.message("文本过大，已完整下载，可选择分享或另存。") }
                let data = try Data(contentsOf: file)
                let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
                guard let text = String(data: data, encoding: encoding), !text.utf8.contains(0) else { throw PreviewError.message("文本编码不受支持；可选择分享或另存后打开。") }
                item.state = .loaded(.text(text))
            } else if QLPreviewController.canPreview(file as NSURL) {
                item.state = .loaded(.quickLook(file))
            } else {
                item.state = .failed("系统无法预览此文件类型；可选择分享或另存后打开。")
            }
        } catch { item.state = .failed(error.localizedDescription) }
        items[id] = item
    }

    func fail(id: UUID, message: String) {
        guard var item = items[id], case .loading = item.state else { return }
        item.state = .failed(message)
        items[id] = item
    }

    func dismiss(_ id: UUID) {
        guard let item = items.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        presentationID = order.first
        onEnd?(id)
        if let file = item.file { release(file) }
    }

    func retainForShare(_ id: UUID) -> URL? {
        guard let file = items[id]?.file else { return nil }
        shares[file, default: 0] += 1
        return file
    }

    func finishShare(_ file: URL) {
        guard let count = shares[file] else { return }
        if count > 1 { shares[file] = count - 1 } else { shares.removeValue(forKey: file) }
        release(file)
    }

    private func release(_ file: URL) {
        guard shares[file] == nil, !items.values.contains(where: { $0.file == file }) else { return }
        guard FileDownloads.ownsCache(file), FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path) else { return }
        do { try FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        catch { NSLog("附件临时缓存释放失败：%@", error.localizedDescription) }
    }

    private static let sourceExtensions: Set<String> = ["txt", "md", "markdown", "sh", "bash", "zsh", "js", "ts", "tsx", "jsx", "swift", "py", "json", "xml", "yaml", "yml", "css", "html", "htm", "log", "sql", "c", "h", "cpp", "rs", "go"]
    private enum PreviewError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
    }
}

/// 不执行附件里的 HTML/脚本，也不允许系统编辑写回源文件。
@MainActor
final class DocumentContentController: UIViewController, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
    private var file: URL?
    private var reader: QLPreviewController?
    private var state: DocumentPreviewItem.State?

    func show(_ item: DocumentPreviewItem) {
        loadViewIfNeeded()
        guard state != item.state else { return }
        state = item.state
        if let reader { reader.dataSource = nil; reader.willMove(toParent: nil); reader.view.removeFromSuperview(); reader.removeFromParent() }
        reader = nil
        file = nil
        view.subviews.forEach { $0.removeFromSuperview() }
        switch item.state {
        case .loading: showMessage("正在获取附件…")
        case .failed(let message): showMessage(message)
        case .loaded(.text(let text)):
            let field = UITextView(frame: view.bounds)
            field.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            field.isEditable = false; field.isSelectable = true
            field.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
            field.text = text; view.addSubview(field)
        case .loaded(.quickLook(let url)):
            file = url
            let controller = QLPreviewController()
            controller.dataSource = self; controller.delegate = self
            addChild(controller); controller.view.frame = view.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(controller.view); controller.didMove(toParent: self)
            reader = controller; controller.reloadData()
        }
    }

    private func showMessage(_ message: String) {
        let label = UILabel(frame: view.bounds.insetBy(dx: 12, dy: 12))
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        label.numberOfLines = 0; label.textAlignment = .center; label.text = message
        view.addSubview(label)
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { file == nil ? 0 : 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        guard let file, index == 0 else { preconditionFailure("Quick Look 请求了不存在的附件") }
        return file as NSURL
    }
    nonisolated func previewController(_ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem) -> QLPreviewItemEditingMode { .disabled }
}
