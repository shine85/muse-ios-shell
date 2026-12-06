import SwiftUI

struct ContentView: View {
    @StateObject private var model = WebViewModel()
    private let homeURL = URL(string: "https://muse.ai")!

    var body: some View {
        ZStack(alignment: .top) {
            WebView(url: homeURL, model: model)
                .ignoresSafeArea(edges: .bottom)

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
    }
}

#Preview {
    ContentView()
}
