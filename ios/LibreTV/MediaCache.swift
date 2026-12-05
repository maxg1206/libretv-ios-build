import Foundation
import CryptoKit

/// 磁盘缓存：与安卓侧 `MediaCache.java` 同构。
///
/// 存在的理由和安卓一致——离线要能播，就必须连「播放列表」一起缓存；
/// WebView 侧的 Cache Storage 只能存分片，断网时解析不到分片地址。
/// 文件本身就是索引（`<sha1>.bin` + `<sha1>.meta`），冷启动即可用。
final class MediaCache {
    static let shared = MediaCache()

    private let queue = DispatchQueue(label: "org.libretv.mediacache")
    private var dir: URL?
    private let limitBytes: Int64 = 2 * 1024 * 1024 * 1024

    private init() {}

    func setup() {
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let target = caches.appendingPathComponent("proxy-cache", isDirectory: true)
        if !fm.fileExists(atPath: target.path) {
            try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        }
        dir = target
    }

    private func key(_ url: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data(url.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func binURL(_ url: String) -> URL? {
        guard let dir else { return nil }
        return dir.appendingPathComponent(key(url) + ".bin")
    }

    private func metaURL(_ url: String) -> URL? {
        guard let dir else { return nil }
        return dir.appendingPathComponent(key(url) + ".meta")
    }

    /// 命中返回文件，同时刷新修改时间供 LRU 淘汰使用
    func hit(_ url: String) -> URL? {
        guard let file = binURL(url) else { return nil }
        guard FileManager.default.fileExists(atPath: file.path),
              FileSize.of(file) > 0 else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return file
    }

    func contentType(_ url: String) -> String? {
        guard let meta = metaURL(url),
              let text = try? String(contentsOf: meta, encoding: .utf8) else { return nil }
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    func put(_ url: String, data: Data, type: String?) {
        guard let bin = binURL(url), let meta = metaURL(url), !data.isEmpty else { return }
        queue.async {
            do {
                try data.write(to: bin, options: .atomic)
                try "\(url)\n\(type ?? "")".write(to: meta, atomically: true, encoding: .utf8)
                self.evictIfNeeded()
            } catch {
                try? FileManager.default.removeItem(at: bin)
            }
        }
    }

    /// 把 URLSession 下载好的临时文件直接“认领”为缓存（大文件零拷贝）
    func adopt(_ url: String, temp: URL, type: String?) -> URL? {
        guard let bin = binURL(url), let meta = metaURL(url) else { return temp }
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: bin.path) { try? fm.removeItem(at: bin) }
            try fm.moveItem(at: temp, to: bin)
            try "\(url)\n\(type ?? "")".write(to: meta, atomically: true, encoding: .utf8)
            evictIfNeeded()
            return bin
        } catch {
            return temp
        }
    }

    func stats() -> (count: Int, bytes: Int64) {
        guard let dir else { return (0, 0) }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var count = 0
        var bytes: Int64 = 0
        for f in files where f.pathExtension == "bin" {
            count += 1
            bytes += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return (count, bytes)
    }

    func clear() {
        guard let dir else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files {
            let ext = f.pathExtension
            if ext == "bin" || ext == "meta" || ext == "tmp" {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    /// 超限时按最后访问时间淘汰最旧的文件
    private func evictIfNeeded() {
        guard let dir else { return }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        )) ?? []
        var entries: [(URL, Int64, Date)] = []
        var total: Int64 = 0
        for f in files where f.pathExtension == "bin" {
            let values = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append((f, size, values?.contentModificationDate ?? .distantPast))
        }
        guard total > self.limitBytes else { return }
        for (file, size, _) in entries.sorted(by: { $0.2 < $1.2 }) {
            if total <= self.limitBytes { break }
            try? FileManager.default.removeItem(at: file)
            let meta = file.deletingPathExtension().appendingPathExtension("meta")
            try? FileManager.default.removeItem(at: meta)
            total -= size
        }
    }
}
