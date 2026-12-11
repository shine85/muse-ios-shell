import XCTest
import PDFKit
import UIKit
@testable import MuseShell

@MainActor
final class PDFPreviewTests: XCTestCase {
    // 若绕过真实解析或只保留首页，损坏文件或多页附件会被误报为可阅读。
    func testStoreParsesEveryPageOfRealPDF() throws {
        let store = PDFPreviewStore()
        let id = store.begin(title: "三页附件")
        store.complete(id: id, data: try makeDocumentData())
        guard case .loaded(let document) = store.item?.state else {
            return XCTFail("有效 PDF 应进入阅读状态")
        }
        XCTAssertEqual(document.pageCount, 3)
        XCTAssertTrue(try XCTUnwrap(document.page(at: 2)?.string).contains("Page 3"))
        XCTAssertEqual(store.item?.id, id)
    }

    func testMalformedAndEmptyDataShowFailure() {
        for data in [Data(), Data("not a PDF".utf8)] {
            let store = PDFPreviewStore()
            let id = store.begin(title: "附件")
            store.complete(id: id, data: data)
            assertFailed(store)
        }
    }

    func testPDFWithoutPagesShowsFailure() throws {
        let data = makeEmptyPDF()
        XCTAssertEqual(try XCTUnwrap(PDFDocument(data: data)).pageCount, 0)
        let store = PDFPreviewStore()
        let id = store.begin(title: "空文档")
        store.complete(id: id, data: data)
        assertFailed(store)
    }

    func testPasswordProtectedPDFShowsFailure() throws {
        let document = try XCTUnwrap(PDFDocument(data: makeDocumentData()))
        let data = try XCTUnwrap(document.dataRepresentation(options: [
            PDFDocumentWriteOption.ownerPasswordOption: "owner-test",
            PDFDocumentWriteOption.userPasswordOption: "reader-test"
        ]))
        XCTAssertTrue(try XCTUnwrap(PDFDocument(data: data)).isEncrypted)
        let store = PDFPreviewStore()
        let id = store.begin(title: "受保护文档")
        store.complete(id: id, data: data)
        assertFailed(store)
    }

    // 去掉身份与 loading 检查会让迟到下载替换新附件，或重新打开已关闭的阅读页。
    func testOldResultCannotReplaceNewPreview() throws {
        let store = PDFPreviewStore()
        let old = store.begin(title: "旧附件")
        let current = store.begin(title: "新附件")
        store.complete(id: old, data: try makeDocumentData())
        store.fail(id: old, message: "迟到错误")
        XCTAssertEqual(store.item?.id, current)
        guard case .loading = store.item?.state else { return XCTFail("新附件仍应加载中") }
    }

    func testDismissInvalidatesLateSuccessAndFailure() throws {
        let store = PDFPreviewStore()
        let id = store.begin(title: "附件")
        store.dismiss()
        store.complete(id: id, data: try makeDocumentData())
        store.fail(id: id, message: "迟到错误")
        XCTAssertNil(store.item)
    }

    func testLoadedAndFailedStatesAreTerminal() throws {
        let store = PDFPreviewStore()
        let loaded = store.begin(title: "已读附件")
        store.complete(id: loaded, data: try makeDocumentData())
        store.fail(id: loaded, message: "迟到错误")
        guard case .loaded = store.item?.state else { return XCTFail("成功结果不得被旧错误改写") }
        let failed = store.begin(title: "失败附件")
        store.fail(id: failed, message: "连接已断开")
        store.complete(id: failed, data: try makeDocumentData())
        guard case .failed(let message) = store.item?.state else { return XCTFail("失败结果不得被迟到成功改写") }
        XCTAssertEqual(message, "连接已断开")
    }

    func testReplacingPreviewInvalidatesIdentityBeforeEndingOldWork() {
        let store = PDFPreviewStore()
        let old = store.begin(title: "旧附件")
        var ended: [UUID] = []
        store.onEnd = { [weak store] id in
            ended.append(id)
            XCTAssertNotEqual(store?.item?.id, id)
            store?.fail(id: id, message: "取消引发的迟到失败")
        }
        let current = store.begin(title: "新附件")
        XCTAssertEqual(ended, [old])
        XCTAssertEqual(store.item?.id, current)
        guard case .loading = store.item?.state else { return XCTFail("取消旧请求不得改变新附件") }
    }

    func testDismissEndsWorkExactlyOnceAfterClearingItem() {
        let store = PDFPreviewStore()
        let id = store.begin(title: "附件")
        var ended: [UUID] = []
        store.onEnd = { [weak store] endedID in
            ended.append(endedID)
            XCTAssertNil(store?.item)
        }
        store.dismiss()
        store.dismiss()
        XCTAssertEqual(ended, [id])
    }

    // 只按首页宽度缩放、忽略 PDF 页旋转或每次 layout 都重置，都会破坏这些可见行为。
    func testMixedAndRotatedPagesFitNarrowWidthAndLastPageIsReachable() throws {
        let document = try XCTUnwrap(PDFDocument(data: makeDocumentData()))
        let (window, reader) = makeReader(document, size: CGSize(width: 320, height: 300))
        defer { window.isHidden = true }
        assertPageWidthsFit(reader, document: document)
        XCTAssertFalse(reader.visiblePages.contains { document.index(for: $0) == 2 })
        reader.go(to: try XCTUnwrap(document.page(at: 1)))
        reader.layoutIfNeeded()
        XCTAssertEqual(document.index(for: try XCTUnwrap(reader.currentPage)), 1)
        reader.go(to: try XCTUnwrap(document.page(at: 2)))
        reader.layoutIfNeeded()
        XCTAssertEqual(document.index(for: try XCTUnwrap(reader.currentPage)), 2)
        XCTAssertTrue(reader.visiblePages.contains { document.index(for: $0) == 2 })
    }

    func testWidthChangeRefitsAndPreservesCurrentPage() throws {
        let document = try XCTUnwrap(PDFDocument(data: makeDocumentData()))
        let (window, reader) = makeReader(document, size: CGSize(width: 320, height: 300))
        defer { window.isHidden = true }
        reader.go(to: try XCTUnwrap(document.page(at: 2)))
        let originalScale = reader.scaleFactor
        reader.frame.size = CGSize(width: 640, height: 320)
        reader.setNeedsLayout()
        reader.layoutIfNeeded()
        XCTAssertGreaterThan(reader.scaleFactor, originalScale)
        XCTAssertEqual(document.index(for: try XCTUnwrap(reader.currentPage)), 2)
        assertPageWidthsFit(reader, document: document)
    }

    func testOrdinaryLayoutPreservesZoomAndFitButtonRestoresWidth() throws {
        let document = try XCTUnwrap(PDFDocument(data: makeDocumentData()))
        let (window, reader) = makeReader(document, size: CGSize(width: 320, height: 640))
        defer { window.isHidden = true }
        let fittedScale = reader.scaleFactor
        reader.scaleFactor = fittedScale * 2
        reader.setNeedsLayout()
        reader.layoutIfNeeded()
        XCTAssertEqual(reader.scaleFactor, fittedScale * 2, accuracy: 0.001)
        reader.fitToWidth()
        XCTAssertEqual(reader.scaleFactor, fittedScale, accuracy: 0.001)
        assertPageWidthsFit(reader, document: document)
    }

    func testInstallingAnotherDocumentRecalculatesWidth() throws {
        let document = try XCTUnwrap(PDFDocument(data: makeDocumentData()))
        let (window, reader) = makeReader(document, size: CGSize(width: 320, height: 640))
        defer { window.isHidden = true }
        let oldScale = reader.scaleFactor
        let replacement = PDFDocument()
        replacement.insert(try XCTUnwrap(document.page(at: 0)), at: 0)
        reader.install(document: replacement)
        reader.layoutIfNeeded()
        XCTAssertGreaterThan(reader.scaleFactor, oldScale)
        assertPageWidthsFit(reader, document: replacement)
    }

    func testReaderPermitsPinchZoomBeyondFittedWidth() throws {
        let document = try XCTUnwrap(PDFDocument(data: makeDocumentData()))
        let (window, reader) = makeReader(document, size: CGSize(width: 320, height: 640))
        defer { window.isHidden = true }
        let scrollView = try XCTUnwrap(findScrollView(in: reader))
        XCTAssertTrue(scrollView.pinchGestureRecognizer?.isEnabled == true)
        XCTAssertGreaterThan(reader.maxScaleFactor, reader.scaleFactor)
        XCTAssertLessThan(reader.minScaleFactor, reader.scaleFactor)
    }

    private func makeDocumentData() throws -> Data {
        let sizes = [CGSize(width: 612, height: 792), CGSize(width: 1000, height: 612), CGSize(width: 612, height: 1100)]
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: sizes[0]))
        let data = renderer.pdfData { context in
            for (index, size) in sizes.enumerated() {
                context.beginPage(withBounds: CGRect(origin: .zero, size: size), pageInfo: [:])
                ("Page \(index + 1)" as NSString).draw(at: CGPoint(x: 36, y: 36), withAttributes: [.font: UIFont.systemFont(ofSize: 24)])
            }
        }
        let document = try XCTUnwrap(PDFDocument(data: data))
        try XCTUnwrap(document.page(at: 2)).rotation = 90
        return try XCTUnwrap(document.dataRepresentation())
    }

    private func makeReader(_ document: PDFDocument, size: CGSize) -> (UIWindow, PDFReadingView) {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        let reader = PDFReadingView(frame: CGRect(origin: .zero, size: size))
        controller.view.addSubview(reader)
        reader.install(document: document)
        reader.setNeedsLayout()
        reader.layoutIfNeeded()
        return (window, reader)
    }

    private func assertPageWidthsFit(_ reader: PDFReadingView, document: PDFDocument, file: StaticString = #filePath, line: UInt = #line) {
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else {
                XCTFail("页面丢失", file: file, line: line)
                continue
            }
            let rectangle = reader.convert(page.bounds(for: .cropBox), from: page)
            XCTAssertGreaterThan(rectangle.width, 0, file: file, line: line)
            XCTAssertLessThanOrEqual(rectangle.width, reader.bounds.width + 1, file: file, line: line)
        }
    }

    private func findScrollView(in view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView { return scrollView }
        return view.subviews.lazy.compactMap { self.findScrollView(in: $0) }.first
    }

    private func assertFailed(_ store: PDFPreviewStore, file: StaticString = #filePath, line: UInt = #line) {
        guard case .failed(let message) = store.item?.state else {
            return XCTFail("无效文件必须显示失败", file: file, line: line)
        }
        XCTAssertFalse(message.isEmpty, file: file, line: line)
    }

    private func makeEmptyPDF() -> Data {
        let objects = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [] /Count 0 >>"]
        var pdf = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(pdf.utf8.count)
            pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = pdf.utf8.count
        pdf += "xref\n0 3\n0000000000 65535 f \n"
        for offset in offsets { pdf += String(format: "%010d 00000 n \n", offset) }
        pdf += "trailer\n<< /Size 3 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(pdf.utf8)
    }
}
