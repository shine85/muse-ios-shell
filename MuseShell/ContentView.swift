import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = WebViewModel()
    @State private var showCookieImport = false
    @State private var showDebug = false
    @State private var showMenu = false
    // Floating button position as fractions of the screen; default right-middle.
    @AppStorage("gearX") private var gearX: Double = 0.92
    @AppStorage("gearY") private var gearY: Double = 0.5
    @State private var dragStart: CGPoint?
    private let homeURL = URL(string: "https://muse.ai")!

    var body: some View {
        ZStack(alignment: .top) {
            WebView(url: homeURL, model: model, isAppActive: scenePhase == .active)
                .ignoresSafeArea(edges: .bottom)

            GeometryReader { geo in
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 18))
                    .padding(10)
                    .background(.ultraThinMaterial, in: Circle())
                    .position(x: geo.size.width * gearX, y: geo.size.height * gearY)
                    .onTapGesture { showMenu = true }
                    .gesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { value in
                                if dragStart == nil {
                                    dragStart = CGPoint(x: geo.size.width * gearX, y: geo.size.height * gearY)
                                }
                                let start = dragStart ?? .zero
                                let newX = min(max(start.x + value.translation.width, 24), geo.size.width - 24)
                                let newY = min(max(start.y + value.translation.height, 40), geo.size.height - 40)
                                gearX = newX / geo.size.width
                                gearY = newY / geo.size.height
                            }
                            .onEnded { _ in dragStart = nil }
                    )
            }
            .confirmationDialog("MuseShell " + AppVersion.display, isPresented: $showMenu, titleVisibility: .visible) {
                Button("导入登录 Cookie") { showCookieImport = true }
                Button("页面错误（调试）") { showDebug = true }
                Button("取消", role: .cancel) {}
            }
            .sheet(isPresented: $showCookieImport) {
                CookieImportView(model: model)
            }
            .sheet(isPresented: $showDebug) {
                DebugView(model: model)
            }

            if model.isLoading {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .padding(.horizontal, 0)
            }

            if let error = model.errorMessage {
                VStack(spacing: 12) {
                    Text("加载失败")
                        .font(.headline)
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        model.reload()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(.systemBackground))
        .onChange(of: scenePhase) { phase in
            let state: String
            switch phase {
            case .active: state = "active"
            case .inactive: state = "inactive"
            case .background: state = "background"
            @unknown default: state = "inactive"
            }
            model.recordDiagnosticAppState(state)
        }
        .background(FilePresentation(model: model).frame(width: 0, height: 0))
    }
}

struct CookieImportView: View {
    @ObservedObject var model: WebViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var resultText: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("把电脑浏览器里 muse.ai 的登录 Cookie 粘贴到下面，导入后自动刷新。Cookie 只存在这台手机的 App 里，不会上传。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                TextEditor(text: $text)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 180)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
                if let resultText {
                    Text(resultText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button("导入并刷新") {
                    let count = model.importCookies(from: text)
                    resultText = count > 0 ? "已导入 \(count) 个 Cookie，正在刷新…" : "没识别到 Cookie，检查粘贴内容"
                    if count > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
            }
            .padding()
            .navigationTitle("导入登录 Cookie")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

struct DebugView: View {
    @ObservedObject var model: WebViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var errorsText = "读取中…"
    @State private var showScan = false
    @State private var copied = false
    @State private var exportURL: URL?

    private var currentText: String { showScan ? model.debugText : errorsText }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(currentText)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("页面错误 · " + AppVersion.display)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { showScan = false; Task { errorsText = await model.pageErrors() } }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Menu("诊断") {
                        Button("页面状态") { showScan = true; model.probePage() }
                        Button("面板诊断") { showScan = true; model.panelDiag() }
                    }
                    Spacer()
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = currentText
                        copied = true
                    }
                    Button("导出") {
                        let name = "museshell-debug-\(Int(Date().timeIntervalSince1970)).txt"
                        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                        try? currentText.write(to: url, atomically: true, encoding: .utf8)
                        exportURL = url
                    }
                }
            }
            .task { errorsText = await model.pageErrors() }
            .sheet(item: $exportURL) { url in
                ShareSheet(items: [url])
            }
        }
    }
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#Preview {
    ContentView()
}
