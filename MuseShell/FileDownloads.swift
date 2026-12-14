import Foundation
import WebKit
import UniformTypeIdentifiers

/// WebKit owns HTTP transfer and its cookie store; this object owns only each transfer's result.
@MainActor
final class FileDownloads: NSObject, WKDownloadDelegate {
    private struct Transfer {
        let download: WKDownload
        var destination: URL?
        var previewID: UUID?
        var documentID: UUID?
        var mimeType = ""
        var source: ((String, @escaping (UUID?) -> Void) -> Void)?
    }

    private let model: WebViewModel
    private var transfers: [ObjectIdentifier: Transfer] = [:]
    var didPromoteToPDF: ((UUID, UUID) -> Void)?

    init(model: WebViewModel) {
        self.model = model
    }

    func attach(_ download: WKDownload, previewID: UUID? = nil, source: ((String, @escaping (UUID?) -> Void) -> Void)? = nil) {
        model.fileDiagnostics.record(["source": "wk-download", "result": "started"])
        transfers[ObjectIdentifier(download)] = Transfer(download: download, previewID: previewID, source: source)
        download.delegate = self
    }

    func cancel(previewID: UUID) {
        let matches = transfers.filter { $0.value.previewID == previewID || $0.value.documentID == previewID }
        for (key, transfer) in matches {
            transfers.removeValue(forKey: key)
            transfer.download.cancel { [weak self] _ in
                self?.removePartialFile(transfer.destination)
            }
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let key = ObjectIdentifier(download)
        guard var transfer = transfers[key] else {
            model.fileDiagnostics.record(["source": "wk-download", "result": "failed", "error": "other"])
            completionHandler(nil)
            return
        }
        let isPDF = Self.isPDF(mimeType: response.mimeType, filename: suggestedFilename)
        transfer.mimeType = response.mimeType ?? ""
        var event: [String: Any] = ["source": "wk-download", "result": "response", "mime": FilePreviewDiagnostics.mime(response.mimeType)]
        if let response = response as? HTTPURLResponse { event["status"] = response.statusCode }
        model.fileDiagnostics.record(event)
        if transfer.previewID == nil && isPDF {
            transfer.previewID = model.pdfPreview.begin(title: suggestedFilename)
        }
        if let id = transfer.previewID, model.pdfPreview.item?.id != id {
            transfers.removeValue(forKey: key)
            completionHandler(nil)
            return
        }
        if let response = response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
            transfers.removeValue(forKey: key)
            reportFailure(transfer.previewID, message: "附件获取失败（HTTP \(response.statusCode)）。")
            completionHandler(nil)
            return
        }
        transfers[key] = transfer
        if !isPDF, let source = transfer.source {
            source(suggestedFilename) { [weak self] id in
                guard let self, var current = self.transfers[key] else { completionHandler(nil); return }
                current.documentID = id ?? self.model.documentPreview.begin(title: suggestedFilename)
                current.source = nil
                self.transfers[key] = current
                self.prepareDestination(key: key, filename: suggestedFilename, completionHandler: completionHandler)
            }
            return
        }
        if !isPDF { transfers[key]?.documentID = model.documentPreview.begin(title: suggestedFilename) }
        prepareDestination(key: key, filename: suggestedFilename, completionHandler: completionHandler)
    }

    private func prepareDestination(key: ObjectIdentifier, filename: String, completionHandler: @escaping (URL?) -> Void) {
        guard var transfer = transfers[key] else { completionHandler(nil); return }
        if let id = transfer.documentID, model.documentPreview.items[id] == nil { transfers.removeValue(forKey: key); completionHandler(nil); return }
        do {
            let destination = try Self.destination(filename: filename, mimeType: transfer.mimeType)
            transfer.destination = destination
            transfers[key] = transfer
            completionHandler(destination)
        } catch {
            transfers.removeValue(forKey: key)
            reportFailure(transfer, message: "无法缓存附件：\(error.localizedDescription)")
            completionHandler(nil)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let transfer = transfers.removeValue(forKey: ObjectIdentifier(download)) else {
            model.fileDiagnostics.record(["source": "wk-download", "result": "failed", "error": "other"])
            return
        }
        guard let destination = transfer.destination else {
            model.fileDiagnostics.record(["source": "wk-download", "result": "failed", "error": "other"])
            reportFailure(transfer, message: "附件下载未生成本地文件。")
            return
        }
        model.fileDiagnostics.record(["source": "wk-download", "result": "finished"])
        deliver(destination, mimeType: transfer.mimeType, previewID: transfer.previewID, documentID: transfer.documentID)
    }

    func deliver(_ destination: URL, mimeType: String, previewID: UUID?, documentID: UUID?) {
        do {
            if let id = previewID {
                defer { removePartialFile(destination) }
                guard model.pdfPreview.item?.id == id else { return }
                model.pdfPreview.complete(id: id, data: try Data(contentsOf: destination, options: .alwaysMapped))
                return
            }
            guard let documentID, model.documentPreview.items[documentID] != nil else {
                removePartialFile(destination)
                return
            }
            let handle = try FileHandle(forReadingFrom: destination)
            let prefix: Data
            do {
                prefix = try handle.read(upToCount: 1024) ?? Data()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            if Self.isPDF(mimeType: mimeType, filename: destination.lastPathComponent) || prefix.range(of: Data("%PDF-".utf8)) != nil {
                let data = try Data(contentsOf: destination, options: .alwaysMapped)
                let id = model.pdfPreview.begin(title: destination.lastPathComponent)
                didPromoteToPDF?(documentID, id)
                model.documentPreview.dismiss(documentID)
                model.pdfPreview.complete(id: id, data: data)
                removePartialFile(destination)
            } else {
                model.documentPreview.complete(id: documentID, file: destination, mimeType: mimeType)
            }
        } catch {
            let message = "附件读取失败：\(error.localizedDescription)"
            if let documentID { model.documentPreview.fail(id: documentID, message: message) }
            else { reportFailure(previewID, message: message) }
            removePartialFile(destination)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let transfer = transfers.removeValue(forKey: ObjectIdentifier(download)) else { return }
        model.fileDiagnostics.record(["source": "wk-download", "result": "failed", "code": (error as NSError).code])
        removePartialFile(transfer.destination)
        reportFailure(transfer, message: "附件下载失败：\(error.localizedDescription)")
    }

    static func isPDF(mimeType: String?, filename: String) -> Bool {
        mimeType?.split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "application/pdf" ||
            (filename as NSString).pathExtension.lowercased() == "pdf"
    }

    /// A separate UUID directory prevents same-name downloads from overwriting each other.
    static func destination(filename: String, mimeType: String = "") throws -> URL {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory
            .appendingPathComponent("MuseAttachmentPreviews", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeName = filename.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters))
            .joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        var name = safeName.isEmpty || safeName == "." || safeName == ".." ? "附件" : safeName
        if (name as NSString).pathExtension.isEmpty, let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension { name += "." + ext }
        return directory.appendingPathComponent(name)
    }

    static func ownsCache(_ file: URL) -> Bool {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MuseAttachmentPreviews", isDirectory: true).standardizedFileURL
        let directory = file.deletingLastPathComponent().standardizedFileURL
        return directory.deletingLastPathComponent().path == root.path && UUID(uuidString: directory.lastPathComponent) != nil
    }

    private func reportFailure(_ transfer: Transfer, message: String) {
        if let id = transfer.documentID { model.documentPreview.fail(id: id, message: message) }
        else { reportFailure(transfer.previewID, message: message) }
    }

    private func reportFailure(_ previewID: UUID?, message: String) {
        if let id = previewID { model.pdfPreview.fail(id: id, message: message) }
        else { model.fileError = message }
    }

    private func removePartialFile(_ url: URL?) {
        guard let url, Self.ownsCache(url), FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else { return }
        do {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        } catch {
            model.fileError = "附件临时文件清理失败：\(error.localizedDescription)"
        }
    }
}

/// 每个网页附件独占一个写入器。只有校验完最后一块后，临时文件才交给阅读和分享。
final class LocalAttachmentWriter {
    static let blockBytes = 384 * 1024
    enum Failure: LocalizedError {
        case invalidBlock, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalidBlock: return "附件分块不完整或顺序错误，请重新下载。"
            case .tooLarge: return "此临时附件超过 512 MiB，无法在 App 内保存。"
            }
        }
    }

    let name: String
    private(set) var destination: URL?
    private var handle: FileHandle?
    private var total: Int?
    private var written = 0
    private(set) var mimeType = ""
    private var ended = false
    var timeout: Task<Void, Never>? { didSet { oldValue?.cancel() } }

    init(name: String) { self.name = name }

    @MainActor
    func append(_ fields: [String: Any]) throws -> URL? {
        guard !ended, let size = fields["total"] as? Int, size >= 0,
              let offset = fields["offset"] as? Int, offset == written, offset <= size,
              let mime = fields["mimeType"] as? String,
              total == nil || (total == size && mime == mimeType) else { throw Failure.invalidBlock }
        guard size <= 512 * 1024 * 1024 else { throw Failure.tooLarge }
        let count = min(Self.blockBytes, size - offset)
        guard let encoded = fields["data"] as? String, encoded.utf8.count == ((count + 2) / 3) * 4,
              let bytes = Data(base64Encoded: encoded), bytes.count == count else { throw Failure.invalidBlock }
        if total == nil {
            total = size
            mimeType = mime
            let url = try FileDownloads.destination(filename: name, mimeType: mime)
            destination = url
            try Data().write(to: url, options: .withoutOverwriting)
            handle = try FileHandle(forWritingTo: url)
        }
        guard let handle, let destination else { throw Failure.invalidBlock }
        try handle.write(contentsOf: bytes)
        written += count
        guard written == size else { return nil }
        try handle.close()
        self.handle = nil
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        guard (attributes[.size] as? NSNumber)?.intValue == size else { throw Failure.invalidBlock }
        ended = true
        timeout = nil
        self.destination = nil
        return destination
    }

    deinit {
        timeout?.cancel()
        do {
            try handle?.close()
        } catch { NSLog("附件关闭失败：%@", error.localizedDescription) }
        if let destination {
            do { try FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
            catch { NSLog("附件缓存清理失败：%@", error.localizedDescription) }
        }
    }
}
