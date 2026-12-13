import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            Tab("记录", systemImage: "figure.run") {
                RecordScreen()
            }
            Tab("全景地图", systemImage: "map") {
                NavigationStack { AllTracksScreen() }
            }
            Tab("轨迹列表", systemImage: "list.bullet") {
                NavigationStack { GPXListView() }
            }
        }
    }
}

// MARK: - 设置页（关于）

extension URL: Identifiable { public var id: String { absoluteString } }

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("回放地图") {
                    Label("Apple MapKit 原生引擎，无需任何 Key", systemImage: "checkmark.seal")
                        .font(.footnote)
                    Label("中国区底图数据源为高德，GCJ02 轨迹零偏移", systemImage: "scope")
                        .font(.footnote)
                }
                Section("数据") {
                    Label("轨迹全部来自本地 GPX 文件，不经任何服务器", systemImage: "lock.shield")
                        .font(.footnote)
                    Label("解析支持 GPX / KML / 高德 JSON / CSV", systemImage: "doc.text")
                        .font(.footnote)
                }
            }
            .navigationTitle("关于")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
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
