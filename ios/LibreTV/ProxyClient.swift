import Foundation

/// 上行代理：与安卓 `ProxyClient.java` 等价。
///
/// 职责：带上桌面 UA / Referer 去取上游、把 HLS 清单改写成同源地址、
/// 命中磁盘缓存直接返回（离线播放与不耗流量都靠这一层）。
enum ProxyClient {

    private static let desktopUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0 Safari/537.36"
    private static let minimalUserAgent = "Mozilla/5.0"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }()

    private static var tempDir: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-tmp", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func serve(target: String, prefix: String, range: String?, completion: @escaping (HTTPResult) -> Void) {
        guard let url = URL(string: target),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            completion(.text(400, "仅支持 http/https 地址"))
            return
        }

        // 1) 缓存命中（仅无 Range 的整段请求会命中缓存）
        if range == nil, let cached = MediaCache.shared.hit(target) {
            if let result = serveFromCache(target: target, file: cached, prefix: prefix) {
                completion(result)
                return
            }
        }

        // 2) 回源
        Task {
            do {
                var (temp, response) = try await download(url: url, range: range, useMinimalUA: false)
                if let http = response as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403 {
                    let retry = try await download(url: url, range: range, useMinimalUA: true)
                    temp = retry.0
                    response = retry.1
                }

                guard let http = response as? HTTPURLResponse else {
                    completion(.text(502, "代理请求失败：无响应"))
                    return
                }
                if http.statusCode >= 400 {
                    completion(.text(http.statusCode, "上游返回 HTTP \(http.statusCode)"))
                    return
                }

                let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? mimeType(for: url.path)
                let isPlaylist = contentType.lowercased().contains("mpegurl") || url.path.lowercased().hasSuffix(".m3u8")

                if isPlaylist {
                    let rawData = (try? Data(contentsOf: temp)) ?? Data()
                    try? FileManager.default.removeItem(at: temp)
                    let text = String(data: rawData, encoding: .utf8) ?? ""
                    if text.contains("#EXTM3U") {
                        // 缓存原始清单：改写依赖当前端口/前缀，存改写后的文本会失效
                        MediaCache.shared.put(target, data: Data(text.utf8), type: "application/vnd.apple.mpegurl")
                        let filtered = M3U8Rewriter.keepCachedVariants(text, base: target)
                        let body = M3U8Rewriter.rewrite(filtered, base: target, prefix: prefix)
                        completion(HTTPResult(
                            status: 200,
                            headers: ["Content-Type": "application/vnd.apple.mpegurl; charset=utf-8", "Cache-Control": "no-cache"],
                            body: Data(body.utf8)
                        ))
                        return
                    }
                    // 不是清单（例如加密二进制）→ 按原始字节返回
                    completion(HTTPResult(status: 200, headers: ["Content-Type": "application/octet-stream"], body: rawData))
                    return
                }

                let length = Int64(http.expectedContentLength)
                let isRange = http.statusCode == 206

                if !isRange, http.statusCode == 200, (length <= 0 || length <= 512 * 1024 * 1024) {
                    // 整段 200：直接“认领”为缓存文件（零拷贝）
                    if let cached = MediaCache.shared.adopt(target, temp: temp, type: contentType) {
                        let size = FileSize.of(cached)
                        completion(HTTPResult(
                            status: 200,
                            headers: ["Content-Type": contentType, "Accept-Ranges": "bytes", "Content-Length": String(size)],
                            file: cached,
                            offset: 0,
                            length: size
                        ))
                        return
                    }
                }

                // 206 或超大文件：流式从临时文件返回，稍后清理
                let staged = tempDir.appendingPathComponent(UUID().uuidString)
                if (try? FileManager.default.moveItem(at: temp, to: staged)) == nil {
                    completion(.text(502, "代理请求失败：临时文件不可用"))
                    return
                }
                let size = FileSize.of(staged)
                var headers: [String: String] = ["Content-Type": contentType, "Accept-Ranges": "bytes"]
                if let cr = http.value(forHTTPHeaderField: "Content-Range") { headers["Content-Range"] = cr }
                headers["Content-Length"] = String(size)
                scheduleCleanup(staged)
                completion(HTTPResult(status: http.statusCode, headers: headers, file: staged, offset: 0, length: size))
            } catch {
                completion(.text(502, "代理请求失败：\(error.localizedDescription)"))
            }
        }
    }

    // MARK: - 缓存命中

    private static func serveFromCache(target: String, file: URL, prefix: String) -> HTTPResult? {
        let type = MediaCache.shared.contentType(target) ?? mimeType(for: URL(string: target)?.path ?? "")
        let size = FileSize.of(file)
        guard size > 0 else { return nil }

        if type.lowercased().contains("mpegurl") {
            guard let raw = try? String(contentsOf: file, encoding: .utf8), raw.contains("#EXTM3U") else { return nil }
            let filtered = M3U8Rewriter.keepCachedVariants(raw, base: target)
            let body = M3U8Rewriter.rewrite(filtered, base: target, prefix: prefix)
            return HTTPResult(
                status: 200,
                headers: ["Content-Type": "application/vnd.apple.mpegurl; charset=utf-8", "Cache-Control": "no-cache"],
                body: Data(body.utf8)
            )
        }

        return HTTPResult(
            status: 200,
            headers: ["Content-Type": type, "Accept-Ranges": "bytes", "Content-Length": String(size), "Cache-Control": "no-cache"],
            file: file,
            offset: 0,
            length: size
        )
    }

    // MARK: - 内部

    private static func download(url: URL, range: String?, useMinimalUA: Bool) async throws -> (URL, URLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(useMinimalUA ? minimalUserAgent : desktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        if !useMinimalUA, let referer = refererFor(url) {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let range {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        return try await session.download(for: request)
    }

    /// 豆瓣图片做了 Referer 校验，其余按目标站点 origin 补 Referer（多数采集站要求）
    private static func refererFor(_ url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        if host.contains("doubanio.com") || host.contains("douban.com") {
            return "https://movie.douban.com/"
        }
        return "\(url.scheme ?? "https")://\(host)/"
    }

    private static func mimeType(for path: String) -> String {
        let ext = (path as NSString).pathExtension
        switch ext.lowercased() {
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "ts": return "video/mp2t"
        case "mp4": return "video/mp4"
        case "key": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }

    private static func scheduleCleanup(_ file: URL) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
