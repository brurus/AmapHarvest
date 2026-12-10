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
                    Text("地图空白时更换此 Key：lbs.amap.com → 控制台 → 应用管理 → 添加 Key → 类型选 Web端(JS API)，域名白名单留空")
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
