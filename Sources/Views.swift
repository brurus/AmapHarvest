import SwiftUI

struct ContentView: View {
    @State private var showSettings = false

    var body: some View {
        NavigationView {
            GPXListView()
        }
    }
}

// MARK: - 设置页（回放地图 Key）

extension URL: Identifiable { public var id: String { absoluteString } }

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var cfg = AppConfig.shared

    var body: some View {
        NavigationView {
            Form {
                Section("回放地图 Key（高德 Web端 JS API 类型）") {
                    TextField("lbs.amap.com 创建的 JS API Key", text: $cfg.mapJSKey).font(.footnote)
                    TextField("安全密钥 securityJsCode（2021-12 后的新 Key 必填）", text: $cfg.securityJsCode).font(.footnote)
                    Text("地图空白时：lbs.amap.com → 控制台 → 应用管理 → 你的 Key 旁边有「安全密钥」，复制填进来。Key 必须是 Web端(JS API) 类型，域名白名单留空")
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            .navigationTitle("配置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { cfg.save(); dismiss() }
                }
            }
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
