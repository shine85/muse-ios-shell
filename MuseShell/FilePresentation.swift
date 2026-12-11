import SwiftUI
import Combine
import UIKit

/// Present attachment UI from the visible controller, including a WebKit popup.
struct FilePresentation: UIViewControllerRepresentable {
    let model: WebViewModel

    func makeUIViewController(context: Context) -> FilePresentationController {
        FilePresentationController(model: model)
    }

    func updateUIViewController(_ controller: FilePresentationController, context: Context) {}
}

@MainActor
final class FilePresentationController: UIViewController {
    private enum Presented {
        case pdf
        case document(UUID)
        case share(URL)
        case error(String)
    }

    private let model: WebViewModel
    private var subscriptions: Set<AnyCancellable> = []
    private var activeController: UIViewController?
    private var presented: Presented?
    private var transitioning = false
    private var readerShare: UIActivityViewController?

    init(model: WebViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        model.pdfPreview.$item.sink { [weak self] _ in self?.schedule() }.store(in: &subscriptions)
        model.$shareURL.sink { [weak self] _ in self?.schedule() }.store(in: &subscriptions)
        model.$fileError.sink { [weak self] _ in self?.schedule() }.store(in: &subscriptions)
        model.documentPreview.$presentationID.sink { [weak self] _ in self?.schedule() }.store(in: &subscriptions)
    }

    required init?(coder: NSCoder) { fatalError("FilePresentationController 仅通过代码创建") }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        synchronize()
    }

    private func schedule() {
        DispatchQueue.main.async { [weak self] in self?.synchronize() }
    }

    private func synchronize() {
        guard !transitioning else { return }
        if let activeController {
            // 阅读页保持在原处，分享呈现在阅读页上方；引用由完成回调释放。
            if readerShare != nil { return }
            if case .document = presented, let url = model.shareURL {
                let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                readerShare = share
                share.completionWithItemsHandler = { [weak self, weak share] _, _, _, error in
                    guard let self, let share else { return }
                    self.model.finishShare(url)
                    if let error { self.model.fileError = "附件分享失败：\(error.localizedDescription)" }
                    share.dismiss(animated: true) { [weak self] in self?.readerShare = nil; self?.schedule() }
                }
                share.popoverPresentationController?.sourceView = activeController.view
                share.popoverPresentationController?.sourceRect = CGRect(x: activeController.view.bounds.midX, y: activeController.view.bounds.midY, width: 1, height: 1)
                activeController.present(share, animated: true)
                return
            }
            let ended: Bool
            switch presented {
            case .pdf: ended = model.pdfPreview.item == nil
            case .document(let id): ended = model.documentPreview.items[id] == nil
            default: ended = false
            }
            if ended {
                transitioning = true
                activeController.dismiss(animated: true) { [weak self] in
                    self?.activeController = nil
                    self?.presented = nil
                    self?.transitioning = false
                    self?.schedule()
                }
            }
            return
        }
        guard isViewLoaded, view.window != nil else { return }
        var presenter = view.window?.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        guard let presenter else { return }
        if presenter.isBeingDismissed || presenter.isBeingPresented {
            presenter.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in self?.schedule() }
            return
        }
        let controller: UIViewController
        if model.pdfPreview.item != nil {
            let reader = ReaderHost(rootView: PDFPreviewScreen(store: model.pdfPreview))
            reader.modalPresentationStyle = .fullScreen
            reader.isModalInPresentation = true
            reader.didLeave = { [weak self, weak reader] in
                guard let self, let reader, self.activeController === reader, !self.transitioning else { return }
                self.activeController = nil
                self.presented = nil
                self.model.pdfPreview.dismiss()
                self.schedule()
            }
            controller = reader
            presented = .pdf
        } else if let id = model.documentPreview.presentationID {
            let reader = DocumentReaderHost(rootView: DocumentPreviewScreen(model: model, id: id))
            reader.modalPresentationStyle = .fullScreen
            reader.isModalInPresentation = true
            reader.didLeave = { [weak self, weak reader] in
                guard let self, let reader, self.activeController === reader, !self.transitioning else { return }
                self.activeController = nil; self.presented = nil
                self.model.documentPreview.dismiss(id); self.schedule()
            }
            controller = reader; presented = .document(id)
        } else if let url = model.shareURL {
            let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            share.completionWithItemsHandler = { [weak self, weak share] _, _, _, error in
                guard let self, let share else { return }
                self.model.finishShare(url)
                if let error { self.model.fileError = "附件分享失败：\(error.localizedDescription)" }
                self.finishPresentation(share)
            }
            share.popoverPresentationController?.sourceView = presenter.view
            share.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            controller = share
            presented = .share(url)
        } else if let message = model.fileError {
            let alert = UIAlertController(title: "附件处理失败", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "关闭", style: .cancel) { [weak self, weak alert] _ in
                guard let self, let alert else { return }
                if self.model.fileError == message { self.model.fileError = nil }
                self.finishPresentation(alert)
            })
            controller = alert
            presented = .error(message)
        } else { return }
        activeController = controller
        transitioning = true
        presenter.present(controller, animated: true) { [weak self] in
            self?.transitioning = false
            self?.schedule()
        }
    }

    private func finishPresentation(_ controller: UIViewController) {
        guard activeController === controller else { return }
        transitioning = true
        controller.dismiss(animated: true) { [weak self] in
            self?.activeController = nil
            self?.presented = nil
            self?.transitioning = false
            self?.schedule()
        }
    }
}

private final class DocumentReaderHost: UIHostingController<DocumentPreviewScreen> {
    var didLeave: (() -> Void)?
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil || presentingViewController?.isBeingDismissed == true { didLeave?() }
    }
}

private struct DocumentPreviewScreen: View {
    @ObservedObject var model: WebViewModel
    @ObservedObject var store: DocumentPreviewStore
    let id: UUID

    init(model: WebViewModel, id: UUID) { self.model = model; store = model.documentPreview; self.id = id }

    var body: some View {
        if let item = store.items[id] {
            NavigationStack {
                DocumentContent(item: item)
                    .navigationTitle(item.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { store.dismiss(id) } }
                        ToolbarItem(placement: .primaryAction) { Button("分享或另存") { model.shareDocument(id) }.disabled(item.file == nil) }
                    }
            }
        }
    }
}

private struct DocumentContent: UIViewControllerRepresentable {
    let item: DocumentPreviewItem
    func makeUIViewController(context: Context) -> DocumentContentController { DocumentContentController() }
    func updateUIViewController(_ controller: DocumentContentController, context: Context) { controller.show(item) }
}

private final class ReaderHost: UIHostingController<PDFPreviewScreen> {
    var didLeave: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil || presentingViewController?.isBeingDismissed == true { didLeave?() }
    }
}
