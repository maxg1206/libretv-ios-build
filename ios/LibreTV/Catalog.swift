import Foundation

/// 内置目录（演示片库）：把打包的 `catalog.json` 转成 CMS v10 兼容的 JSON。
/// 与安卓 `CatalogStore.java` 输出结构一致，网页侧无需区分平台。
final class Catalog {
    private var root: [String: Any] = [:]

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url),
              let any = try? JSONSerialization.jsonObject(with: data),
              let obj = any as? [String: Any] else {
            return nil
        }
        root = obj
    }

    private var sources: [[String: Any]] {
        (root["sources"] as? [[String: Any]]) ?? []
    }

    func sourcesJSON() -> Data {
        let payload: [String: Any] = ["sources": sources, "version": root["version"] ?? ""]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
    }

    /// 片库页：把所有源的条目拍平成搜索结果条目
    func libraryJSON(baseURL: String) -> Data {
        var items: [[String: Any]] = []
        for source in sources {
            guard let key = source["key"] as? String,
                  let name = source["name"] as? String,
                  let list = source["items"] as? [[String: Any]] else { continue }
            for item in list {
                var o: [String: Any] = [:]
                o["sourceKey"] = key
                o["sourceName"] = name
                o["sourceUrl"] = "\(baseURL)/__native/vod/\(key)"
                o["vodId"] = item["id"] as? String ?? ""
                o["name"] = item["name"] as? String ?? ""
                o["pic"] = item["pic"] as? String ?? ""
                o["typeName"] = item["type"] as? String ?? ""
                o["year"] = item["year"] as? String ?? ""
                o["area"] = item["area"] as? String ?? ""
                o["remarks"] = item["remarks"] as? String ?? ""
                items.append(o)
            }
        }
        return (try? JSONSerialization.data(withJSONObject: ["items": items])) ?? Data("{\"items\":[]}".utf8)
    }

    /// 详情 / 搜索：`ac=videolist&ids=…` 或 `wd=…`
    func vodJSON(key: String, ids: String?, wd: String?, baseURL: String) -> Data {
        guard let source = sources.first(where: { ($0["key"] as? String) == key }),
              let list = source["items"] as? [[String: Any]] else {
            return Data("{\"code\":0,\"msg\":\"内置源不存在\",\"list\":[]}".utf8)
        }
        let detailMode = !(ids ?? "").isEmpty
        var result: [[String: Any]] = []
        for item in list {
            let id = item["id"] as? String ?? ""
            if detailMode {
                if ids != id { continue }
            } else if let wd, !wd.isEmpty, !matches(item, wd) {
                continue
            }
            var o: [String: Any] = [:]
            o["vod_id"] = id
            o["vod_name"] = item["name"] as? String ?? ""
            o["vod_pic"] = item["pic"] as? String ?? ""
            o["type_name"] = item["type"] as? String ?? ""
            o["vod_year"] = item["year"] as? String ?? ""
            o["vod_area"] = item["area"] as? String ?? ""
            o["vod_remarks"] = item["remarks"] as? String ?? ""
            o["vod_content"] = item["intro"] as? String ?? ""
            o["vod_director"] = item["director"] as? String ?? ""
            o["vod_actor"] = item["actor"] as? String ?? ""
            if detailMode { o["vod_play_url"] = playURL(item, baseURL: baseURL) }
            result.append(o)
        }
        let payload: [String: Any] = [
            "code": 1, "msg": "ok", "page": 1, "pagecount": 1,
            "limit": "20", "total": result.count, "list": result,
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
    }

    private func playURL(_ item: [String: Any], baseURL: String) -> String {
        guard let episodes = item["episodes"] as? [[String: Any]] else { return "" }
        var parts: [String] = []
        for (index, ep) in episodes.enumerated() {
            let name = ep["name"] as? String ?? "第 \(index + 1) 集"
            let url = (ep["url"] as? String ?? "").replacingOccurrences(of: "{{BASE}}", with: baseURL)
            if url.isEmpty { continue }
            parts.append("\(name)$\(url)")
        }
        return parts.joined(separator: "#")
    }

    private func matches(_ item: [String: Any], _ wd: String) -> Bool {
        let keyword = wd.lowercased().trimmingCharacters(in: .whitespaces)
        if keyword.isEmpty { return true }
        let fields = ["name", "type", "area", "year", "intro", "remarks"]
        let haystack = fields.map { (item[$0] as? String ?? "").lowercased() }.joined(separator: " ")
        let tokens = keyword.split(separator: " ").map(String.init)
        if tokens.count > 1 { return tokens.allSatisfy { haystack.contains($0) } }
        return haystack.contains(keyword)
    }
}
