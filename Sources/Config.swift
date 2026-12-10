import Foundation

struct AppConfig: Codable {
    var listURL: String = "https://mcp.amap.com/[列表接口URL，含{page}与{size}占位]"
    var detailURLTemplate: String = "https://mcp.amap.com/[详情接口URL，含{travel_id}占位]"
    var rawHeaders: String = ""   // mitmproxy 抓到的完整请求头，每行 "Key: Value"
    var pageSize: Int = 50
    var requestInterval: Double = 1.5

    static let shared: AppConfig = {
        if let d = UserDefaults.standard.data(forKey: "app_config"),
           let c = try? JSONDecoder().decode(AppConfig.self, from: d) { return c }
        return AppConfig()
    }()

    func save() {
        if let d = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(d, forKey: "app_config")
        }
    }

    /// 把粘贴的原始请求头解析成字典，剔除会冲突的 host/content-length
    var headers: [String: String] {
        var out: [String: String] = [:]
        for line in rawHeaders.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            out[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                parts[1].trimmingCharacters(in: .whitespaces)
        }
        out.removeValue(forKey: "host")
        out.removeValue(forKey: "content-length")
        out.removeValue(forKey: "accept-encoding")
        if out["content-type"] == nil { out["content-type"] = "application/json" }
        return out
    }
}
