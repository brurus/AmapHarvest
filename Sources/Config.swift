import Foundation

struct AppConfig: Codable {
    var mapJSKey: String = "8e1619aa71c7054f4d4ac4031c16da02"   // 高德 JS API Key（回放地图用）
    var securityJsCode: String = ""   // 高德安全密钥（2021-12 后新建 Key 必填，和 Key 同页创建）

    static let shared: AppConfig = {
        if let d = UserDefaults.standard.data(forKey: "app_config"),
           let c = try? JSONDecoder().decode(AppConfig.self, from: d) { return c }
        return AppConfig()
    }()

    // 兼容旧版本已存配置：多余字段忽略、缺失字段用默认值
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mapJSKey = try c.decodeIfPresent(String.self, forKey: .mapJSKey) ?? Self().mapJSKey
        securityJsCode = try c.decodeIfPresent(String.self, forKey: .securityJsCode) ?? Self().securityJsCode
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(d, forKey: "app_config")
        }
    }
}
