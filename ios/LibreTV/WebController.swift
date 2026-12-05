import SwiftUI
import UIKit
import WebKit

/// WKWebView 容器：负责页面加载、同步桥、锁屏暂停、亮度/常亮、下载落盘。
///
/// 只做原生侧无法由网页完成的事；播放手势、单击/双击、横屏全屏、离线缓存、
/// AbortSignal 兼容等都在网页层，安卓与 iOS 共用同一份前端产物。
final class WebHostController: UIViewController, WKUIDelegate, WKNavigationDelegate {

    private var webView: WKWebView!
    private let baseURL: URL
    private let version: String
    private var initialBrightness: CGFloat = UIScreen.main.brightness
    private var toastLabel: UILabel?

    /// 网页生成的下载会话
    private struct SaveSession {
        let handle: FileHandle
        let name: String
        let temp: URL
    }
    private var saveSessions: [String: SaveSession] = [:]

    init(baseURL: URL, version: String) {
        self.baseURL = baseURL
        self.version = version
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.addUserScript(
            WKUserScript(source: Bridge.script, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        webView = WKWebView(frame: view.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.allowsBackForwardNavigationGestures = false
        webView.uiDelegate = self
        webView.navigationDelegate = self
        view.addSubview(webView)

        webView.load(URLRequest(url: baseURL))

        NotificationCenter.default.addObserver(
            self, selector: #selector(didEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 生命周期：锁屏/切后台暂停

    @objc private func didEnterBackground() {
        webView.evaluateJavaScript("window.__libretvPause__ && window.__libretvPause__()", completionHandler: nil)
        if #available(iOS 15.0, *) {
            webView.pauseAllMediaPlayback(completionHandler: nil)
        }
        // 交还系统亮度，避免退出后屏幕一直停在播放页的亮度
        UIScreen.main.brightness = initialBrightness
    }

    // MARK: - 导航

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        if url.scheme == "http" || url.scheme == "https" {
            if url.host == "127.0.0.1" || url.host == "localhost" {
                decisionHandler(.allow)
                return
            }
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        if url.scheme == "about" || url.scheme == "blob" || url.scheme == "data" {
            decisionHandler(.allow)
            return
        }
        UIApplication.shared.open(url)
        decisionHandler(.cancel)
    }

    // MARK: - 同步桥

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard prompt.hasPrefix(Bridge.prefix) else {
            completionHandler(defaultText)
            return
        }
        let json = String(prompt.dropFirst(Bridge.prefix.count))
        completionHandler(handleBridge(json))
    }

    private func handleBridge(_ json: String) -> String {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = obj["m"] as? String else {
            return ""
        }
        let arg = obj["a"]

        switch method {
        case "isNative":
            return "1"
        case "getBaseUrl":
            return baseURL.absoluteString
        case "getConfig":
            let config: [String: Any] = [
                "baseUrl": baseURL.absoluteString,
                "version": version,
                "platform": "ios",
                "sdk": UIDevice.current.systemVersion,
                "brand": "Apple",
                "model": UIDevice.current.model,
            ]
            if let out = try? JSONSerialization.data(withJSONObject: config),
               let text = String(data: out, encoding: .utf8) {
                return text
            }
            return "{\"baseUrl\":\"\(baseURL.absoluteString)\"}"
        case "toast":
            if let message = arg as? String { showToast(message) }
            return ""
        case "openBrowser", "openPlayer":
            if let url = arg as? String, let target = URL(string: url) {
                DispatchQueue.main.async { UIApplication.shared.open(target) }
            } else if let list = arg as? [Any], let url = list.first as? String, let target = URL(string: url) {
                DispatchQueue.main.async { UIApplication.shared.open(target) }
            }
            return ""
        case "getStorageState":
            return "scoped"
        case "requestStoragePermission", "exitApp":
            return ""
        case "setScreenBrightness":
            let value = (arg as? NSNumber)?.doubleValue ?? 1
            DispatchQueue.main.async { UIScreen.main.brightness = CGFloat(min(1, max(0.05, value))) }
            return ""
        case "getScreenBrightness":
            return String(Double(UIScreen.main.brightness))
        case "resetScreenBrightness":
            DispatchQueue.main.async { UIScreen.main.brightness = self.initialBrightness }
            return ""
        case "setKeepScreenOn":
            let on = ((arg as? NSNumber)?.intValue ?? 0) == 1
            DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = on }
            return ""
        case "beginFileSave":
            let name = (arg as? String) ?? "libretv-download"
            return beginSave(name: name)
        case "appendFileChunk":
            guard let list = arg as? [Any], list.count == 2,
                  let token = list[0] as? String, let base64 = list[1] as? String else { return "0" }
            return appendSave(token: token, base64: base64) ? "1" : "0"
        case "endFileSave":
            guard let token = arg as? String else { return "" }
            return endSave(token: token)
        default:
            return ""
        }
    }

    // MARK: - 下载落盘（写入「文件 App › 我的 iPhone › LibreTV」）

    private func saveDir() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("LibreTV", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func beginSave(name: String) -> String {
        var safe = name.replacingOccurrences(of: "/", with: "_")
        safe = safe.replacingOccurrences(of: ":", with: "_")
        if safe.isEmpty { safe = "libretv-download" }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: temp.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: temp) else { return "" }
        let token = UUID().uuidString
        saveSessions[token] = SaveSession(handle: handle, name: safe, temp: temp)
        return token
    }

    private func appendSave(token: String, base64: String) -> Bool {
        guard let session = saveSessions[token], let data = Data(base64Encoded: base64) else { return false }
        do {
            try session.handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    private func endSave(token: String) -> String {
        guard let session = saveSessions.removeValue(forKey: token) else { return "" }
        try? session.handle.close()
        let dest = saveDir().appendingPathComponent(session.name)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: session.temp, to: dest)
            return "文件 App › 我的 iPhone › LibreTV › \(session.name)"
        } catch {
            return ""
        }
    }

    private func showToast(_ message: String) {
        DispatchQueue.main.async {
            self.toastLabel?.removeFromSuperview()
            let label = UILabel()
            label.text = message
            label.textColor = .white
            label.font = .systemFont(ofSize: 13)
            label.numberOfLines = 0
            label.textAlignment = .center
            label.backgroundColor = UIColor.black.withAlphaComponent(0.78)
            label.layer.cornerRadius = 10
            label.clipsToBounds = true
            label.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: self.view.centerXAnchor),
                label.bottomAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.bottomAnchor, constant: -60),
                label.widthAnchor.constraint(lessThanOrEqualTo: self.view.widthAnchor, multiplier: 0.85),
            ])
            label.layoutIfNeeded()
            self.toastLabel = label
            UIView.animate(withDuration: 0.25, delay: 2.2, options: .curveEaseOut) {
                label.alpha = 0
            } completion: { _ in
                label.removeFromSuperview()
                if self.toastLabel == label { self.toastLabel = nil }
            }
        }
    }
}

/// SwiftUI 入口
struct WebHostView: UIViewControllerRepresentable {
    let baseURL: URL
    let version: String

    func makeUIViewController(context: Context) -> WebHostController {
        WebHostController(baseURL: baseURL, version: version)
    }

    func updateUIViewController(_ uiViewController: WebHostController, context: Context) {}
}
