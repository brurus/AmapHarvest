import Foundation

struct TripSummary: Identifiable, Equatable {
    let id: String          // travel_id
    var detailFetched = false
}

enum AmapError: LocalizedError {
    case badURL
    case http(Int)
    case notJSON
    var errorDescription: String? {
        switch self {
        case .badURL: return "URL 非法，检查配置"
        case .http(let c): return "HTTP \(c)（401/403 = Cookie 失效，重抓）"
        case .notJSON: return "返回体不是 JSON，接口或路径配错"
        }
    }
}

final class AmapClient {
    let cfg: AppConfig
    init(cfg: AppConfig) { self.cfg = cfg }

    func get(_ url: String) async throws -> Any {
        guard let u = URL(string: url), u.scheme != nil else { throw AmapError.badURL }
        var req = URLRequest(url: u)
        req.timeoutInterval = 20
        for (k, v) in cfg.headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AmapError.http(http.statusCode)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { throw AmapError.notJSON }
        return obj
    }
}

/// 防御式 JSON 游走：接口字段结构随时会变，按特征键搜而不是按固定路径取
enum Walk {
    /// 收集所有 travel_id（去重保序）
    static func travelIDs(in obj: Any) -> [String] {
        var ids: [String] = []
        var seen = Set<String>()
        func rec(_ o: Any) {
            if let d = o as? [String: Any] {
                for (k, v) in d where k == "travel_id" || k == "trip_id" || k == "navi_id" {
                    if let s = v as? String, !seen.contains(s) { seen.insert(s); ids.append(s) }
                    else if let n = v as? NSNumber, !seen.contains(n.stringValue) { seen.insert(n.stringValue); ids.append(n.stringValue) }
                }
                d.values.forEach(rec)
            } else if let a = o as? [Any] { a.forEach(rec) }
        }
        rec(obj)
        return ids
    }

    /// 收集所有含 point2ds 的轨迹字典
    static func trackInfos(in obj: Any) -> [[String: Any]] {
        var out: [[String: Any]] = []
        func rec(_ o: Any) {
            if let d = o as? [String: Any] {
                if d["point2ds"] is [Any] { out.append(d) }
                d.values.forEach(rec)
            } else if let a = o as? [Any] { a.forEach(rec) }
        }
        rec(obj)
        return out
    }

    /// 从详情 JSON 里抓行程元信息（起终点名、里程、时长）
    static func meta(in obj: Any) -> (origin: String, dest: String, distance: String, t0: Int) {
        var origin = "unknown", dest = "unknown", distance = "?", t0 = 0
        func rec(_ o: Any) {
            if let d = o as? [String: Any] {
                if let v = d["origin_name"] as? String { origin = v }
                if let v = d["destination_name"] as? String { dest = v }
                if let n = d["action_time"] as? NSNumber { t0 = n.intValue / 1000 }
                if let nd = d["navi_data"] as? [String: Any], let dist = nd["distance"] as? NSNumber {
                    distance = "\(dist.intValue)m"
                }
                d.values.forEach(rec)
            } else if let a = o as? [Any] { a.forEach(rec) }
        }
        rec(obj)
        return (origin, dest, distance, t0)
    }
}
