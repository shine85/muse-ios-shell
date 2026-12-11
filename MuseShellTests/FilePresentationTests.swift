import XCTest
import SwiftUI
@testable import MuseShell

@MainActor
final class FilePresentationTests: XCTestCase {
    func testConcurrentShareResultsAreDeliveredInOrderWithoutOverwriting() {
        let model = WebViewModel()
        let urls = ["first", "second", "third"].map { URL(fileURLWithPath: "/fixture/" + $0) }
        urls.forEach(model.enqueueShare)
        for url in urls {
            XCTAssertEqual(model.shareURL, url)
            model.finishShare(URL(fileURLWithPath: "/fixture/stale"))
            XCTAssertEqual(model.shareURL, url)
            model.finishShare(url)
        }
        XCTAssertNil(model.shareURL)
    }

    // Presenting from ContentView alone leaves the reader underneath a WebKit popup.
    func testReaderAppearsAbovePopupAndClosingKeepsChatAndPopup() async throws {
        let model = WebViewModel()
        let anchor = FilePresentationController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        root.addChild(anchor)
        root.view.addSubview(anchor.view)
        anchor.didMove(toParent: root)
        window.isHidden = false
        defer { window.isHidden = true }
        let popup = UIViewController()
        root.present(popup, animated: false)
        let id = model.pdfPreview.begin(title: "popup 附件")
        await settle()
        XCTAssertNotNil(popup.presentedViewController)
        XCTAssertTrue(root.presentedViewController === popup)
        model.pdfPreview.dismiss()
        await settle()
        XCTAssertNil(popup.presentedViewController)
        XCTAssertTrue(root.presentedViewController === popup)
        XCTAssertNil(model.pdfPreview.item)
        model.pdfPreview.fail(id: id, message: "迟到结果")
        await settle()
        XCTAssertNil(popup.presentedViewController)
    }

    func testReplacingLoadingPDFKeepsOneReaderAndCloseCancelsLatestIdentity() async {
        let model = WebViewModel()
        let anchor = FilePresentationController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = anchor
        window.isHidden = false
        defer { window.isHidden = true }
        var ended: [UUID] = []
        model.pdfPreview.onEnd = { ended.append($0) }
        let first = model.pdfPreview.begin(title: "第一份")
        await settle()
        let reader = anchor.presentedViewController
        let second = model.pdfPreview.begin(title: "第二份")
        await settle()
        XCTAssertTrue(anchor.presentedViewController === reader)
        XCTAssertNil(reader?.presentedViewController)
        XCTAssertEqual(model.pdfPreview.item?.id, second)
        XCTAssertEqual(ended, [first])
        model.pdfPreview.dismiss()
        await settle()
        XCTAssertNil(anchor.presentedViewController)
        XCTAssertEqual(ended, [first, second])
    }

    func testSupplementalReaderCanPresentShareWithoutDismissingReader() async throws {
        let model = WebViewModel()
        let anchor = FilePresentationController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = anchor; window.isHidden = false
        defer { window.isHidden = true }
        let id = model.documentPreview.begin(title: "notes.txt")
        let file = try FileDownloads.destination(filename: "notes.txt")
        try Data("hello".utf8).write(to: file)
        model.documentPreview.complete(id: id, file: file, mimeType: "text/plain")
        defer { model.documentPreview.dismiss(id); model.finishShare(file) }
        try await waitUntil { anchor.presentedViewController?.viewIfLoaded?.window != nil && anchor.presentedViewController?.isBeingPresented == false }
        let reader = try XCTUnwrap(anchor.presentedViewController)
        model.shareDocument(id)
        try await waitUntil { reader.presentedViewController is UIActivityViewController }
        XCTAssertTrue(anchor.presentedViewController === reader)
        XCTAssertTrue(reader.presentedViewController is UIActivityViewController)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    private func settle() async {
        try? await Task.sleep(nanoseconds: 650_000_000)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "阅读或分享呈现超时")
    }
}
