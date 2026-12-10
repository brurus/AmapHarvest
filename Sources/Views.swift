import SwiftUI

struct ContentView: View {
    @StateObject private var store = HarvestStore()
    @State private var showSettings = false
    @State private var shareURL: URL?

    var body: some View {
        NavigationView {
            List {
                Section("状态") {
                    Text(store.status).font(.footnote)
                    if store.running { ProgressView().progressViewStyle(.linear) }
                }
                Section {
                    Button { Task { await store.harvest() } } label: {
                        Label(store.running ? "采集中…" : "开始采集", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .disabled(store.running)

                    Button { store.exportGPX() } label: {
                        Label("全部转 GPX", systemImage: "square.and.arrow.down")
                    }
                    .disabled(store.running)

                    Button {
                        let files = (try? FileManager.default.contentsOfDirectory(
                            at: store.gpxDir, includingPropertiesForKeys: nil))?.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
                        shareURL = files.first
                    } label: {
                        Label("分享第一个 GPX（更多用文件 App）", systemImage: "square.and.arrow.up")
                    }
                    .disabled(store.gpxCount == 0)
                }
                Section("行程列表（\(store.trips.count)）") {
                    ForEach(store.trips) { t in
                        HStack {
                            Image(systemName: t.detailFetched ? "checkmark.circle.fill" : "circle")
                            Text(t.id).font(.system(.footnote, design: .monospaced))
                        }
                    }
                }
            }
            .navigationTitle("轨迹抓取")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(item: $shareURL) { url in ShareSheet(items: [url]) }
        }
    }
}

extension URL: Identifiable { public var id: String { absoluteString } }

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var cfg = AppConfig.shared

    var body: some View {
        NavigationView {
            Form {
                Section("列表接口（含 {page} {size} 占位）") {
                    TextField("https://mcp.amap.com/…", text: $cfg.listURL).font(.footnote)
                }
                Section("详情接口（含 {travel_id} 占位）") {
                    TextField("https://mcp.amap.com/…", text: $cfg.detailURLTemplate).font(.footnote)
                }
                Section("请求头（mitmproxy 抓的，每行 Key: Value）") {
                    TextEditor(text: $cfg.rawHeaders).font(.system(.footnote, design: .monospaced)).frame(height: 180)
                }
                Section("节奏") {
                    HStack {
                        Text("每页条数")
                        TextField("50", value: $cfg.pageSize, formatter: NumberFormatter())
                    }
                    HStack {
                        Text("请求间隔(s)")
                        TextField("1.5", value: $cfg.requestInterval, formatter: NumberFormatter())
                    }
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
