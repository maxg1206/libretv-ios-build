import Foundation
import Network

/// HTTP 响应（内存体或文件分段）
struct HTTPResult {
    var status: Int = 200
    var headers: [String: String] = [:]
    var body: Data?
    var file: URL?
    var offset: Int64 = 0
    /// -1 表示从 offset 到文件末尾
    var length: Int64 = -1

    static func text(_ code: Int, _ message: String) -> HTTPResult {
        HTTPResult(
            status: code,
            headers: ["Content-Type": "text/plain; charset=utf-8"],
            body: Data(message.utf8)
        )
    }

    static func json(_ data: Data) -> HTTPResult {
        HTTPResult(status: 200, headers: ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"], body: data)
    }
}

/// 极简 HTTP/1.1 服务：只服务 127.0.0.1 上的 WKWebView。
///
/// 为什么不用 WKURLSchemeHandler：自定义 scheme 不是安全上下文，
/// `caches`、`crypto.subtle`（下载 AES 解密要用）、部分存储能力都会失效；
/// http://127.0.0.1 属于 localhost 安全上下文，与安卓侧行为完全一致。
final class HTTPServer {

    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private let queue = DispatchQueue(label: "org.libretv.http", qos: .userInitiated)
    private let webRoot: URL
    private let mediaRoot: URL?
    private let catalog: Catalog?
    private let version: String

    init(webRoot: URL, mediaRoot: URL?, catalog: Catalog?, version: String) {
        self.webRoot = webRoot
        self.mediaRoot = mediaRoot
        self.catalog = catalog
        self.version = version
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // 只监听回环：不暴露到局域网，系统也不会弹本地网络权限
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state, let p = listener.port {
                self.port = p.rawValue
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        listener.start(queue: queue)
        self.listener = listener

        // 同步等端口就绪（最多 3 秒）：WKWebView 的初始 URL 依赖它
        let deadline = Date().addingTimeInterval(3)
        while port == 0 && Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        if port == 0 { throw NSError(domain: "LibreTV", code: 1, userInfo: [NSLocalizedDescriptionKey: "本地服务启动失败"]) }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - 连接处理

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var acc = buffer
            if let data { acc.append(data) }

            if let range = acc.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = acc.subdata(in: 0..<range.lowerBound)
                self.handle(conn, headerData: headerData)
                return
            }
            if isComplete || error != nil || acc.count > 128 * 1024 {
                conn.cancel()
                return
            }
            self.receive(conn, buffer: acc)
        }
    }

    private func handle(_ conn: NWConnection, headerData: Data) {
        guard let text = String(data: headerData, encoding: .utf8) else {
            send(conn, .text(400, "坏的请求"))
            return
        }
        var lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            send(conn, .text(400, "坏的请求"))
            return
        }
        lines.removeFirst()

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            send(conn, .text(400, "坏的请求"))
            return
        }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        if method != "GET" && method != "HEAD" {
            send(conn, .text(405, "只支持 GET"))
            return
        }

        var headers: [String: String] = [:]
        for line in lines {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<idx]).lowercased()
            let value = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        var path = rawPath
        var query = ""
        if let q = rawPath.firstIndex(of: "?") {
            path = String(rawPath[..<q])
            query = String(rawPath[rawPath.index(after: q)...])
        }

        route(conn, path: path.removingPercentEncoding ?? path, query: parseQuery(query), headers: headers)
    }

    private func parseQuery(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        for pair in raw.split(separator: "&") {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let k = String(pair[..<eq])
            let v = String(pair[pair.index(after: eq)...])
            out[k] = v.removingPercentEncoding ?? v
        }
        return out
    }

    private func route(_ conn: NWConnection, path: String, query: [String: String], headers: [String: String]) {
        let range = headers["range"]

        // 代理：路径与查询都交给 ProxyClient
        if path == "/api/proxy" || path == "/api/live/stream" {
            let prefix = path + "?url="
            guard let target = query["url"], !target.isEmpty else {
                send(conn, .text(400, "缺少 url 参数"))
                return
            }
            ProxyClient.serve(target: target, prefix: prefix, range: range) { [weak self] result in
                self?.send(conn, result)
            }
            return
        }

        if path.hasPrefix("/__native/") {
            send(conn, native(path: path, query: query))
            return
        }

        if path.hasPrefix("/media/"), let mediaRoot {
            let name = String(path.dropFirst("/media/".count))
            let file = mediaRoot.appendingPathComponent(name)
            if isRegularFile(file) {
                send(conn, ranged(file: file, mime: Self.mimeType(for: file.pathExtension), range: range))
            } else {
                send(conn, .text(404, "媒体文件不存在"))
            }
            return
        }

        serveStatic(conn, path: path, range: range)
    }

    // MARK: - 静态资源

    private func serveStatic(_ conn: NWConnection, path: String, range: String?) {
        var relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if relative.isEmpty { relative = "index.html" }
        if relative.hasSuffix("/") { relative += "index.html" }

        let candidates = [relative, relative + ".html", relative + "/index.html"]
        for candidate in candidates {
            if candidate.contains("..") { continue }
            let file = webRoot.appendingPathComponent(candidate)
            if isRegularFile(file) {
                send(conn, ranged(file: file, mime: Self.mimeType(for: file.pathExtension), range: range))
                return
            }
        }

        let fallback = webRoot.appendingPathComponent("404.html")
        if isRegularFile(fallback) {
            var r = ranged(file: fallback, mime: "text/html; charset=utf-8", range: nil)
            r.status = 404
            send(conn, r)
        } else {
            send(conn, .text(404, "页面不存在"))
        }
    }

    /// 普通文件判定：fileExists 对目录也返回 true，
    /// 若把目录当文件发送，FileHandle 打开失败 → 空响应 → 页面白屏。
    private func isRegularFile(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
        return !isDir.boolValue
    }

    /// 支持 Range：视频拖动进度依赖 206 + Content-Range
    private func ranged(file: URL, mime: String, range: String?) -> HTTPResult {
        let size = FileSize.of(file)
        var headers: [String: String] = ["Content-Type": mime, "Accept-Ranges": "bytes"]
        guard let range, range.hasPrefix("bytes="), size > 0 else {
            headers["Content-Length"] = String(size)
            return HTTPResult(status: 200, headers: headers, file: file, offset: 0, length: size)
        }
        let spec = range.dropFirst("bytes=".count)
        let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2 else {
            headers["Content-Length"] = String(size)
            return HTTPResult(status: 200, headers: headers, file: file, offset: 0, length: size)
        }
        var start = Int64(bounds[0]) ?? 0
        var end = bounds[1].isEmpty ? size - 1 : (Int64(bounds[1]) ?? size - 1)
        if start < 0 { start = 0 }
        if end >= size { end = size - 1 }
        if start > end {
            headers["Content-Range"] = "bytes */\(size)"
            return HTTPResult(status: 416, headers: headers, body: Data())
        }
        headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
        headers["Content-Length"] = String(end - start + 1)
        return HTTPResult(status: 206, headers: headers, file: file, offset: start, length: end - start + 1)
    }

    // MARK: - 内置接口

    private func native(path: String, query: [String: String]) -> HTTPResult {
        let base = baseURL
        if path == "/__native/ping" {
            return .json(Data("{\"ok\":true,\"version\":\"\(version)\",\"port\":\(port)}".utf8))
        }
        if path == "/__native/sources" {
            return .json(catalog?.sourcesJSON() ?? Data("{\"sources\":[]}".utf8))
        }
        if path == "/__native/library" {
            return .json(catalog?.libraryJSON(baseURL: base) ?? Data("{\"items\":[]}".utf8))
        }
        if path.hasPrefix("/__native/vod/") {
            let key = String(path.dropFirst("/__native/vod/".count))
            return .json(catalog?.vodJSON(key: key, ids: query["ids"], wd: query["wd"], baseURL: base) ?? Data("{}".utf8))
        }
        if path == "/__native/cache/stats" {
            let stats = MediaCache.shared.stats()
            return .json(Data("{\"enabled\":true,\"count\":\(stats.count),\"bytes\":\(stats.bytes),\"limit\":\(2 * 1024 * 1024 * 1024)}".utf8))
        }
        if path == "/__native/cache/clear" {
            MediaCache.shared.clear()
            return .json(Data("{\"enabled\":true,\"count\":0,\"bytes\":0}".utf8))
        }
        if path == "/__native/cache/has" {
            let url = query["url"] ?? ""
            let cached = !url.isEmpty && MediaCache.shared.hit(url) != nil
            return .json(Data("{\"cached\":\(cached)}".utf8))
        }
        return .text(404, "未知的内置接口")
    }

    // MARK: - 发送

    private func send(_ conn: NWConnection, _ result: HTTPResult) {
        var headers = result.headers
        headers["Access-Control-Allow-Origin"] = "*"
        headers["Connection"] = "close"

        var length: Int64 = 0
        if let body = result.body {
            length = Int64(body.count)
            headers["Content-Length"] = String(length)
        } else if let file = result.file {
            let size = FileSize.of(file)
            length = result.length >= 0 ? result.length : max(0, size - result.offset)
            if headers["Content-Length"] == nil { headers["Content-Length"] = String(length) }
        } else {
            headers["Content-Length"] = "0"
        }

        var head = "HTTP/1.1 \(result.status) \(Self.reason(result.status))\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"

        var payload = Data(head.utf8)
        if let body = result.body { payload.append(body) }

        conn.send(content: payload, completion: .contentProcessed { [weak self] error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            if let file = result.file {
                self.sendFile(conn, file: file, offset: result.offset, length: length)
            } else {
                conn.cancel()
            }
        })
    }

    private func sendFile(_ conn: NWConnection, file: URL, offset: Int64, length: Int64) {
        guard length > 0, let handle = try? FileHandle(forReadingFrom: file) else {
            conn.cancel()
            return
        }
        do {
            try handle.seek(toOffset: UInt64(max(0, offset)))
        } catch {
            try? handle.close()
            conn.cancel()
            return
        }
        var remaining = length
        func pump() {
            if remaining <= 0 {
                try? handle.close()
                conn.cancel()
                return
            }
            let want = Int(min(64 * 1024, remaining))
            // 注意：read(upToCount:) 本身就是 optional，再套 try? 会变成 Data??，
            // 这里用显式 do/try 避免多一层可选值
            var chunk = Data()
            do { chunk = try handle.read(upToCount: want) ?? Data() } catch { }
            if chunk.isEmpty {
                try? handle.close()
                conn.cancel()
                return
            }
            remaining -= Int64(chunk.count)
            conn.send(content: chunk, completion: .contentProcessed { error in
                if error != nil {
                    try? handle.close()
                    conn.cancel()
                    return
                }
                pump()
            })
        }
        pump()
    }

    private static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 416: return "Range Not Satisfiable"
        case 502: return "Bad Gateway"
        default: return "OK"
        }
    }

    static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "txt": return "text/plain; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "webmanifest", "manifest": return "application/manifest+json"
        case "woff2": return "font/woff2"
        case "mp4", "m4v": return "video/mp4"
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "ts": return "video/mp2t"
        case "map": return "application/json"
        default: return "application/octet-stream"
        }
    }
}
