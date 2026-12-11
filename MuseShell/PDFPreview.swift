import SwiftUI
import PDFKit
import UIKit

struct PDFPreviewItem: Identifiable {
    enum State {
        case loading
        case loaded(PDFDocument)
        case failed(String)
    }

    let id: UUID
    let title: String
    var state: State
}

@MainActor
final class PDFPreviewStore: ObservableObject {
    @Published private(set) var item: PDFPreviewItem?
    var onEnd: ((UUID) -> Void)?

    @discardableResult
    func begin(title: String) -> UUID {
        let previousID = item?.id
        let id = UUID()
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        item = PDFPreviewItem(id: id, title: title.isEmpty ? "PDF 附件" : title, state: .loading)
        // 先使旧身份失效，取消回调即使同步返回也不能污染新附件。
        if let previousID { onEnd?(previousID) }
        return id
    }

    func complete(id: UUID, data: Data) {
        guard isLoading(id: id) else { return }
        guard !data.isEmpty, let document = PDFDocument(data: data) else {
            fail(id: id, message: "无法解析 PDF，文件可能为空或已损坏。")
            return
        }
        guard !document.isLocked, !document.isEncrypted else {
            fail(id: id, message: "该 PDF 已加密或锁定，暂不支持阅读。")
            return
        }
        guard document.pageCount > 0 else {
            fail(id: id, message: "PDF 不包含可阅读的页面。")
            return
        }
        guard let current = item, current.id == id else { return }
        item = PDFPreviewItem(id: id, title: current.title, state: .loaded(document))
    }

    func fail(id: UUID, message: String) {
        guard isLoading(id: id), let current = item else { return }
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        item = PDFPreviewItem(id: id, title: current.title, state: .failed(message.isEmpty ? "PDF 获取失败。" : message))
    }

    func dismiss() {
        let previousID = item?.id
        item = nil
        if let previousID { onEnd?(previousID) }
    }

    private func isLoading(id: UUID) -> Bool {
        guard let item, item.id == id, case .loading = item.state else { return false }
        return true
    }
}

struct PDFPreviewScreen: View {
    @ObservedObject var store: PDFPreviewStore

    var body: some View {
        if let item = store.item {
            NavigationStack {
                Group {
                    switch item.state {
                    case .loading:
                        ProgressView("正在加载 PDF…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .loaded(let document):
                        PDFReader(document: document)
                            .id(item.id)
                    case .failed(let message):
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("PDF 打开失败")
                                .font(.headline)
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .navigationTitle(item.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { store.dismiss() }
                    }
                }
            }
        }
    }
}

private struct PDFReader: View {
    let document: PDFDocument
    @State private var currentPage = 1
    @State private var widthFitRequest = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("第 \(currentPage) / \(document.pageCount) 页")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("第 \(currentPage) 页，共 \(document.pageCount) 页")
                Spacer()
                Button("适合宽度") { widthFitRequest += 1 }
                    .font(.footnote)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            PDFCanvas(document: document, widthFitRequest: widthFitRequest, currentPage: $currentPage)
                .padding(.horizontal, 8)
                .background(Color(.secondarySystemBackground))
        }
    }
}

private struct PDFCanvas: UIViewRepresentable {
    let document: PDFDocument
    let widthFitRequest: Int
    @Binding var currentPage: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(currentPage: $currentPage, widthFitRequest: widthFitRequest)
    }

    func makeUIView(context: Context) -> PDFReadingView {
        let view = PDFReadingView(frame: .zero)
        context.coordinator.observe(view)
        view.install(document: document)
        return view
    }

    func updateUIView(_ view: PDFReadingView, context: Context) {
        context.coordinator.currentPage = $currentPage
        if view.document !== document { view.install(document: document) }
        guard context.coordinator.widthFitRequest != widthFitRequest else { return }
        context.coordinator.widthFitRequest = widthFitRequest
        view.fitToWidth()
    }

    static func dismantleUIView(_ view: PDFReadingView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    @MainActor
    final class Coordinator {
        var currentPage: Binding<Int>
        var widthFitRequest: Int
        private var pageObserver: NSObjectProtocol?

        init(currentPage: Binding<Int>, widthFitRequest: Int) {
            self.currentPage = currentPage
            self.widthFitRequest = widthFitRequest
        }

        func observe(_ view: PDFReadingView) {
            stopObserving()
            pageObserver = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self, weak view] _ in
                Task { @MainActor in
                    guard let self, let view, let page = view.currentPage, let document = view.document else { return }
                    let index = document.index(for: page)
                    guard index != NSNotFound else { return }
                    self.currentPage.wrappedValue = index + 1
                }
            }
        }

        func stopObserving() {
            guard let pageObserver else { return }
            NotificationCenter.default.removeObserver(pageObserver)
            self.pageObserver = nil
        }
    }
}

@MainActor
final class PDFReadingView: PDFView {
    private var fittedWidth: CGFloat = 0
    private var widestPage: CGFloat = 0
    private var isFitting = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        displayMode = .singlePageContinuous
        displayDirection = .vertical
        autoScales = false
        displaysPageBreaks = true
        pageBreakMargins = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        pageShadowsEnabled = false
        backgroundColor = .secondarySystemBackground
    }

    required init?(coder: NSCoder) {
        fatalError("PDFReadingView 仅通过代码创建")
    }

    func install(document: PDFDocument) {
        self.document = document
        widestPage = (0..<document.pageCount).compactMap { index -> CGFloat? in
            guard let page = document.page(at: index) else { return nil }
            // PDF bounds 是未旋转的页空间；横向页必须先交换宽高。
            let rectangle = page.bounds(for: displayBox).standardized
            let rotation = ((page.rotation % 360) + 360) % 360
            let width = rotation == 90 || rotation == 270 ? rectangle.height : rectangle.width
            return width.isFinite && width > 0 ? width : nil
        }.max() ?? 0
        fittedWidth = 0
        setNeedsLayout()
    }

    override func layoutSubviews() {
        let pageBeforeLayout = currentPage
        super.layoutSubviews()
        guard bounds.width > 0, abs(bounds.width - fittedWidth) > 0.5 else { return }
        fitToWidth(preserving: pageBeforeLayout)
    }

    func fitToWidth() {
        fitToWidth(preserving: currentPage)
    }

    private func fitToWidth(preserving page: PDFPage?) {
        guard !isFitting, bounds.width > 0, widestPage > 0, let document else { return }
        let scale = bounds.width / widestPage
        guard scale.isFinite, scale > 0 else { return }
        isFitting = true
        fittedWidth = bounds.width
        defer { isFitting = false }
        // 范围跟随实际页宽，超大/超小页面也能复位并继续双指缩放。
        minScaleFactor = min(scale / 4, 0.1)
        maxScaleFactor = max(scale * 8, 8)
        scaleFactor = scale
        layoutDocumentView()
        if let page, document.index(for: page) != NSNotFound { go(to: page) }
    }
}
