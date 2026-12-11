import XCTest
@testable import MuseShell

@MainActor
final class DocumentPreviewTests: XCTestCase {
    func testUTF8SourceIsReadAsTextAndDoesNotCreateSupplementalPage() throws {
        let store = DocumentPreviewStore()
        let id = store.begin(title: "script.sh", inline: true)
        let file = try fixture("script.sh", Data("echo 中文".utf8))
        store.complete(id: id, file: file, mimeType: "text/x-shellscript")
        guard case .loaded(.text(let text)) = store.items[id]?.state else { return XCTFail("源码应在只读文本区阅读") }
        XCTAssertEqual(text, "echo 中文")
        XCTAssertNil(store.presentationID)
        store.dismiss(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testUTF16BOMAndMissingExtensionMIME() throws {
        let store = DocumentPreviewStore()
        let id = store.begin(title: "文本")
        var data = Data([0xff, 0xfe]); data.append(try XCTUnwrap("中文".data(using: .utf16LittleEndian)))
        let file = try FileDownloads.destination(filename: "文本", mimeType: "text/plain")
        try data.write(to: file)
        store.complete(id: id, file: file, mimeType: "text/plain")
        guard case .loaded(.text(let text)) = store.items[id]?.state else { return XCTFail("UTF16 BOM 应可读") }
        XCTAssertEqual(text, "中文")
        XCTAssertEqual(file.pathExtension, "txt")
        store.dismiss(id)
    }

    func testShareKeepsFileAliveAfterReaderClosesAndLastShareReleasesIt() throws {
        let store = DocumentPreviewStore()
        let id = store.begin(title: "notes.txt")
        let file = try fixture("notes.txt", Data("hello".utf8))
        store.complete(id: id, file: file, mimeType: "text/plain")
        XCTAssertEqual(store.retainForShare(id), file)
        XCTAssertEqual(store.retainForShare(id), file)
        store.dismiss(id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        store.finishShare(file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        store.finishShare(file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testSupplementalQueueIsFIFOAndInlineDoesNotBlockIt() {
        let store = DocumentPreviewStore()
        let inline = store.begin(title: "原位", inline: true)
        let first = store.begin(title: "第一份")
        let second = store.begin(title: "第二份")
        XCTAssertEqual(store.presentationID, first)
        store.dismiss(first)
        XCTAssertEqual(store.presentationID, second)
        store.dismiss(second); store.dismiss(inline)
        XCTAssertNil(store.presentationID)
    }

    func testClosedIdentityRejectsLateFileAndEmptyFileFailsExplicitly() throws {
        let store = DocumentPreviewStore()
        let id = store.begin(title: "已关闭")
        store.dismiss(id)
        let late = try fixture("late.txt", Data("late".utf8))
        store.complete(id: id, file: late, mimeType: "text/plain")
        XCTAssertNil(store.items[id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.path))
        let emptyID = store.begin(title: "空文件")
        let empty = try fixture("empty.txt", Data())
        store.complete(id: emptyID, file: empty, mimeType: "text/plain")
        guard case .failed = store.items[emptyID]?.state else { return XCTFail("空文件不能报告成功") }
        store.dismiss(emptyID)
    }

    func testCacheOwnershipRejectsArbitraryParentDirectories() {
        XCTAssertFalse(FileDownloads.ownsCache(URL(fileURLWithPath: "/Documents/important.txt")))
        XCTAssertFalse(FileDownloads.ownsCache(FileManager.default.temporaryDirectory.appendingPathComponent("other.txt")))
    }

    private func fixture(_ name: String, _ data: Data) throws -> URL {
        let file = try FileDownloads.destination(filename: name)
        try data.write(to: file)
        return file
    }
}
