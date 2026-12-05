import Foundation

/// 取文件大小：`attributesOfItem` 会抛错，且返回 `Any`，
/// 直接写 `(try? ... as? Int64) ?? 0` 会得到 `Int64??`，编译不过。
enum FileSize {
    static func of(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64 else { return 0 }
        return size
    }
}
