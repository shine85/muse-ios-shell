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
        if let id = transfer.previewID {
            guard model.pdfPreview.item?.id == id else { removePartialFile(destination); return }
            do {
                model.pdfPreview.complete(id: id, data: try Data(contentsOf: destination, options: .mappedIfSafe))
            } catch {
                model.pdfPreview.fail(id: id, message: "无法读取 PDF：\(error.localizedDescription)")
            }
            removePartialFile(destination)
        } else {
            do {
                let handle = try FileHandle(forReadingFrom: destination)
                let prefix: Data
                do {
                    prefix = try handle.read(upToCount: 1024) ?? Data()
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }
                if prefix.range(of: Data("%PDF-".utf8)) != nil {
                    if let id = transfer.documentID, model.documentPreview.items[id] == nil { removePartialFile(destination); return }
                    let data = try Data(contentsOf: destination, options: .mappedIfSafe)
                    let id = model.pdfPreview.begin(title: destination.lastPathComponent)
                    if let documentID = transfer.documentID {
                        didPromoteToPDF?(documentID, id)
                        model.documentPreview.dismiss(documentID)
                    }
                    model.pdfPreview.complete(id: id, data: data)
                    removePartialFile(destination)
                } else if let id = transfer.documentID {
                    model.documentPreview.complete(id: id, file: destination, mimeType: transfer.mimeType)
                } else {
                    removePartialFile(destination)
                }
            } catch {
                reportFailure(transfer, message: "附件读取失败：\(error.localizedDescription)")
                removePartialFile(destination)
            }
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let transfer = transfers.removeValue(forKey: ObjectIdentifier(download)) else { return }
        model.fileDiagnostics.record(["source": "wk-download", "result": "failed", "code": (error as NSError).code])
        removePartialFile(transfer.destination)
        reportFailure(transfer, message: "附件下载失败：\(error.localizedDescription)")
    }

    func saveLocal(data: Data, name: String, mimeType: String, previewID: UUID?, documentID: UUID? = nil) {
        if let documentID, model.documentPreview.items[documentID] == nil { return }
        if let id = previewID {
            model.pdfPreview.complete(id: id, data: data)
            return
        }
        if Self.isPDF(mimeType: mimeType, filename: name) || data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil {
            let id = model.pdfPreview.begin(title: name)
            if let documentID { didPromoteToPDF?(documentID, id); model.documentPreview.dismiss(documentID) }
            model.pdfPreview.complete(id: id, data: data)
            return
        }
        let id = documentID ?? model.documentPreview.begin(title: name)
        var destination: URL?
        do {
            guard model.documentPreview.items[id] != nil else { return }
            let file = try Self.destination(filename: name, mimeType: mimeType)
            destination = file
            try data.write(to: file, options: .atomic)
            model.fileDiagnostics.record(["source": "bridge", "result": "finished", "state": "save"])
            model.documentPreview.complete(id: id, file: file, mimeType: mimeType)
        } catch {
            model.fileDiagnostics.record(["source": "bridge", "result": "failed", "state": "save", "code": (error as NSError).code])
            model.documentPreview.fail(id: id, message: "附件保存失败：\(error.localizedDescription)")
            removePartialFile(destination)
        }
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
