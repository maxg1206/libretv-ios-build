import Foundation

/// HLS 清单改写：与安卓侧 `M3u8Rewriter.java` 行为一致。
///
/// 把清单里所有对外资源（分片、密钥、初始化段、子清单）改写成
/// `prefix + encodeURIComponent(绝对地址)`，这样 hls.js 的后续请求全部同源，
/// 既能绕开跨域/防盗链，也能被代理层的磁盘缓存命中。
enum M3U8Rewriter {

    /// 通过 URI="…" 属性引用外部资源的标签
    private static let uriAttrTags = [
        "#EXT-X-KEY", "#EXT-X-MAP", "#EXT-X-MEDIA:", "#EXT-X-I-FRAME-STREAM-INF", "#EXT-X-SESSION-KEY",
    ]

    static func rewrite(_ content: String, base: String, prefix: String) -> String {
        if content.isEmpty { return "" }
        var out: [String] = []
        for line in content.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if uriAttrTags.contains(where: { line.hasPrefix($0) }) {
                out.append(rewriteUriAttrs(line, base: base, prefix: prefix))
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                out.append(line)
                continue
            }
            if isProxied(trimmed) {
                out.append(line)
                continue
            }
            out.append(prefix + encode(makeAbsolute(trimmed, base: base)))
        }
        return out.joined(separator: "\n")
    }

    /// 主清单只保留「子清单已缓存」的码率，保证离线时播放器选得到可播的码率。
    /// 一条都没命中时原样返回，避免把清单清空。
    static func keepCachedVariants(_ content: String, base: String) -> String {
        guard content.contains("#EXT-X-STREAM-INF") else { return content }
        let lines = content.components(separatedBy: "\n")
        var out: [String] = []
        var hasCached = false
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                var j = i + 1
                while j < lines.count {
                    let t = lines[j].trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty && !t.hasPrefix("#") { break }
                    j += 1
                }
                guard j < lines.count else { break }
                let uri = makeAbsolute(lines[j].trimmingCharacters(in: .whitespaces), base: base)
                if MediaCache.shared.hit(uri) != nil {
                    hasCached = true
                    out.append(line)
                    out.append(lines[j])
                }
                i = j + 1
                continue
            }
            out.append(line)
            i += 1
        }
        return hasCached ? out.joined(separator: "\n") : content
    }

    // MARK: - 内部

    private static func rewriteUriAttrs(_ line: String, base: String, prefix: String) -> String {
        var result = ""
        var rest = Substring(line)
        while let range = rest.range(of: "URI=\"") {
            result += rest[..<range.upperBound]
            let after = rest[range.upperBound...]
            guard let end = after.firstIndex(of: "\"") else {
                result += after
                return result
            }
            let uri = String(after[..<end])
            if isProxied(uri) {
                result += uri
            } else {
                result += prefix + encode(makeAbsolute(uri, base: base))
            }
            result += "\""
            rest = after[after.index(after: end)...]
        }
        result += rest
        return result
    }

    private static func isProxied(_ uri: String) -> Bool {
        uri.hasPrefix("/api/proxy") || uri.hasPrefix("/api/live/stream")
    }

    private static func makeAbsolute(_ uri: String, base: String) -> String {
        if uri.hasPrefix("http://") || uri.hasPrefix("https://") { return uri }
        guard let baseURL = URL(string: base), let resolved = URL(string: uri, relativeTo: baseURL) else {
            return uri
        }
        return resolved.absoluteString
    }

    /// 与 JS `encodeURIComponent` 对齐：保留 A-Z a-z 0-9 - _ . ! ~ * ' ( )
    private static func encode(_ raw: String) -> String {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        var bytes: [UInt8] = []
        for scalar in raw.unicodeScalars {
            let ch = Character(scalar)
            if unreserved.contains(ch) {
                bytes.append(contentsOf: Array(String(ch).utf8))
            } else {
                for byte in Array(String(ch).utf8) {
                    let hex = String(byte, radix: 16, uppercase: true)
                    bytes.append(0x25) // '%'
                    if hex.count < 2 { bytes.append(0x30) }
                    bytes.append(contentsOf: Array(hex.utf8))
                }
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
