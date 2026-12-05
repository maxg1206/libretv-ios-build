import SwiftUI

/// 应用入口：先起本地 HTTP 服务，再把 WKWebView 指向它。
///
/// 用 http://127.0.0.1 而不是自定义 scheme：localhost 属于安全上下文，
/// Cache Storage、WebCrypto（下载解密）等能力才可用，与安卓侧行为一致。
@main
struct LibreTVApp: App {
    @StateObject private var server = AppServer()

    var body: some Scene {
        WindowGroup {
            ZStack {
                Color.black.ignoresSafeArea()
                if let baseURL = server.baseURL {
                    WebHostView(baseURL: baseURL, version: server.version)
                        .ignoresSafeArea()
                } else {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text(server.errorMessage ?? "正在启动本地服务…")
                            .font(.footnote)
                            .foregroundColor(.gray)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                }
            }
            .preferredColorScheme(.dark)
            .statusBarHidden(true)
        }
    }
}

final class AppServer: ObservableObject {
    @Published private(set) var baseURL: URL?
    @Published private(set) var errorMessage: String?

    let version: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.7.1"

    private var server: HTTPServer?

    init() {
        MediaCache.shared.setup()

        let bundle = Bundle.main
        guard let web = bundle.url(forResource: "Web", withExtension: nil) else {
            errorMessage = "缺少内置前端资源（Web 目录）"
            return
        }
        let media = bundle.url(forResource: "Media", withExtension: nil)
        let catalog = bundle.url(forResource: "catalog", withExtension: "json").flatMap { Catalog(url: $0) }

        let instance = HTTPServer(webRoot: web, mediaRoot: media, catalog: catalog, version: version)
        do {
            try instance.start()
            server = instance
            baseURL = URL(string: instance.baseURL)
        } catch {
            errorMessage = "本地服务启动失败：\(error.localizedDescription)"
        }
    }
}
