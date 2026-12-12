import SwiftUI
import MapLibre
import QuartzCore
import Combine
import UniformTypeIdentifiers

// MARK: - GPX 文件列表 + 回放页

enum GPXDir {
    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GPX", isDirectory: true)
    }
    static func ensure() {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}

final class GPXLibrary: ObservableObject {
    @Published var files: [URL] = []
    @Published var importedNotice: String?

    func refresh() {
        GPXDir.ensure()
        let parsed = ((try? FileManager.default.contentsOfDirectory(
            at: GPXDir.url, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "gpx" }
            .map { (url: $0, date: $0.trackDate) }
        files = parsed.sorted { a, b in
            if a.date != b.date { return a.date > b.date }
            return (a.url.contentModDate ?? .distantPast) > (b.url.contentModDate ?? .distantPast)
        }.map { $0.url }
    }
}

private extension URL {
    var contentModDate: Date? {
        (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
    /// 从文件名解析轨迹记录时间（兼容 707 拆分版与 DETAILED 版），解析不到返回 distantPast
    var trackDate: Date {
        let name = deletingPathExtension().lastPathComponent
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        // 707 拆分版：2021-11-17 05_54 起点 → 终点
        if name.count >= 16 {
            df.dateFormat = "yyyy-MM-dd HH'_'mm"
            if let d = df.date(from: String(name.prefix(16))) { return d }
        }
        // DETAILED 版：DETAILED_20210907_1004_起点_to_终点
        if name.hasPrefix("DETAILED_"), name.count >= 22 {
            let st = name.index(name.startIndex, offsetBy: 9)
            df.dateFormat = "yyyyMMdd'_'HHmm"
            if let d = df.date(from: String(name[st...].prefix(13))) { return d }
        }
        return .distantPast
    }
    /// 拆出起点/终点地名，兼容 707 版「yyyy-MM-dd HH_mm 起点 → 终点」与 DETAILED 版「DETAILED_日期_起点_to_终点」
    var routeEndpoints: (from: String, to: String) {
        let name = deletingPathExtension().lastPathComponent
        // 707 版：前 16 字符是日期时间，第 17 位是空格，其后到箭头为起点
        if name.count > 17 {
            let head = String(name.prefix(16))
            if head.contains("-") && head.contains("_") && head.contains(" "),
               let r = name.range(of: " → ") {
                let s = name.index(name.startIndex, offsetBy: 17)
                return (String(name[s..<r.lowerBound]), String(name[r.upperBound...]))
            }
        }
        // DETAILED 版：DETAILED_20210907_1004_起点_to_终点
        if name.hasPrefix("DETAILED_"), let r = name.range(of: "_to_") {
            let head = String(name[..<r.lowerBound])
            if head.count > 23 {
                let s = head.index(head.startIndex, offsetBy: 23)
                return (String(head[s...]), String(name[r.upperBound...]))
            }
        }
        return (name, "")
    }
}

/// 外部 GPX 通过「打开方式」进来时的中转
enum GPXImportBus {
    static let didImport = Notification.Name("OpenGPX")
    static func receive(url: URL) {
        // 把外部文件复制进 Documents/GPX 再刷新
        GPXDir.ensure()
        let target = GPXDir.url.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: target)   // 同名覆盖
        let scoped = url.startAccessingSecurityScopedResource()
        try? FileManager.default.copyItem(at: url, to: target)
        if scoped { url.stopAccessingSecurityScopedResource() }
        NotificationCenter.default.post(name: didImport, object: target)
    }
}

struct GPXListView: View {
    @StateObject private var lib = GPXLibrary()
    @State private var viewing: URL?
    @State private var showImporter = false
    @State private var showSettings = false

    var body: some View {
        Group {
            if lib.files.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "map").font(.system(size: 44)).foregroundColor(.secondary)
                    Text("还没有轨迹文件").font(.footnote).foregroundColor(.secondary)
                    Text("把 GPX 拷进「文件」App → 我的位置 → 轨迹回放 → GPX，\n或点右上角 + 从文件里选").font(.caption2)
                        .foregroundColor(.secondary).multilineTextAlignment(.center)
                }
            } else {
                List(lib.files, id: \.self) { f in
                    Button { viewing = f } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                                .foregroundColor(.blue).padding(.top, 2)
                            VStack(alignment: .leading, spacing: 4) {
                                let ep = f.routeEndpoints
                                if ep.to.isEmpty {
                                    Text(ep.from)
                                        .font(.subheadline).lineLimit(2)
                                } else {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Image(systemName: "circle.fill")
                                            .font(.caption2).foregroundColor(.green)
                                            .frame(width: 14, alignment: .center)
                                        Text(ep.from)
                                            .font(.subheadline).lineLimit(2).foregroundColor(.primary)
                                    }
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Image(systemName: "mappin.circle.fill")
                                            .font(.caption2).foregroundColor(.red)
                                            .frame(width: 14, alignment: .center)
                                        Text(ep.to)
                                            .font(.subheadline).lineLimit(2).foregroundColor(.primary)
                                    }
                                }
                                Text("\(fmtDate(f)) · \(fmtSize(f))")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "play.circle").foregroundColor(.blue).padding(.top, 2)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("轨迹回放")
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showImporter = true } label: { Image(systemName: "folder.badge.plus") }
            }
        }
        .onAppear { lib.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: GPXImportBus.didImport)) { _ in
            lib.refresh()
        }
        .sheet(isPresented: $showImporter) {
            DocumentPicker { url in GPXImportBus.receive(url: url) }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(item: $viewing) { url in
            NavigationView { GPXPlayerView(url: url) }
        }
    }

    private func fmtSize(_ u: URL) -> String {
        let b = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        return b > 1024*1024 ? String(format: "%.1f MB", Double(b)/1048576) : "\(b/1024) KB"
    }
    private func fmtDate(_ u: URL) -> String {
        let d = u.trackDate
        if d == .distantPast { return "无时间" }
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }
}

// MARK: - 文件 App 导入选择器

struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var types: [UTType] = [.xml, .json, .text, .data]
        if let g = UTType(filenameExtension: "gpx") { types.insert(g, at: 0) }
        if let k = UTType(filenameExtension: "kml") { types.append(k) }
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        vc.allowsMultipleSelection = false
        vc.delegate = context.coordinator
        return vc
    }
    func updateUIViewController(_: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }
        func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let u = urls.first { onPick(u) }
        }
    }
}

// MARK: - 回放播放器（MapLibre GL：零 Key、12 套主题、3D 楼块、发光轨迹）

struct GPXPlayerView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var tracks: [GPXTrack] = []
    @State private var selected: GPXTrack?
    @State private var loading = true
    @State private var diag: String = ""
    @State private var query = ""

    private var filtered: [GPXTrack] {
        query.isEmpty ? tracks : tracks.filter {
            $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if loading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("解析中…").font(.footnote).foregroundColor(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let t = selected {
                ReplayPlayer(track: t).ignoresSafeArea(edges: .bottom).id(t.name + "#\(t.points.count)")
            } else if tracks.count == 1 {
                ReplayPlayer(track: tracks[0]).ignoresSafeArea(edges: .bottom).id(tracks[0].name)
            } else if tracks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 40)).foregroundColor(.orange)
                    Text("解析失败：无法识别的轨迹格式").font(.footnote)
                    Text(diag).font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary).multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
            } else {
                // 多轨迹选择列表
                VStack(spacing: 0) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                        TextField("搜索：日期 / 地名", text: $query)
                            .textFieldStyle(.plain)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                        }
                    }
                    .padding(10)
                    .background(Color(.systemGray6))
                    .cornerRadius(10)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    Text(diag).font(.caption2).foregroundColor(.secondary).padding(.top, 6)
                    List(filtered, id: \.name) { t in
                        Button { selected = t } label: {
                            HStack {
                                Image(systemName: "route").foregroundColor(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.name).font(.subheadline).lineLimit(2)
                                    Text("\(t.points.count) 点 · \(String(format: "%.1f", t.distance/1000)) km")
                                        .font(.caption2).foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "play.circle").foregroundColor(.blue)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
        }
        .navigationTitle(selected?.name ?? (tracks.count > 1 ? "共 \(tracks.count) 条轨迹" : (tracks.first?.name ?? "轨迹")))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if selected != nil {
                    Button("返回列表") { selected = nil }
                } else {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if let t = selected {
                    Text("\(t.points.count) 点 · \(String(format: "%.1f", t.distance/1000)) km")
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
        }
        .onAppear {
            let u = url
            Task.detached(priority: .userInitiated) {
                let r = GPXImporter.parseAll(url: u)
                await MainActor.run {
                    tracks = r.tracks
                    diag = r.diagnostic
                    loading = false
                }
            }
        }
    }
}

// MARK: - 地图风格系统（12 套主题，深浅两组；参照 route-map-studio 配色）

/// 单套主题的全部配色与画法参数
struct ReplayTheme {
    let id: String
    let label: String
    let dark: Bool
    let bg, res, green, water, waterEdge, waterway: UIColor
    let roadMinor, roadMajor, roadGlow, highway, rail: UIColor
    let building: (UIColor, UIColor, UIColor)
    let buildingOpacity: Double
    let buildingOutline: String?      // 楼块地面描边色（线框感），nil 表示不画
    let accent: UIColor               // 轨迹主色 / HUD 强调色
    let halo: UIColor                 // 轨迹光晕色
    let flat: Bool                    // 无发光：描边实线画法
    let roadCase: String?             // 主干道描边色
    let traceCase: String?            // 轨迹描边色 / 未走虚线色
    let buildingScale: Double         // 楼高倍率
    let grid: String?                 // 地面网格色
}

enum ReplayStyles {
    // 锁版本，保证重复渲染同一份瓦片数据
    static let tilesetURL = "https://tiles.openfreemap.org/planet/20261101_080013_pt/{z}/{x}/{y}.pbf"
    static let glyphsURL = "https://tiles.openfreemap.org/fonts/{fontstack}/{range}.pbf"
    static let attribution = "© OpenStreetMap contributors"

    static let all: [ReplayTheme] = [
        ReplayTheme(id: "cyan", label: "暗夜青", dark: true,
            bg: UIColor(red: 3/255, green: 6/255, blue: 12/255, alpha: 1), res: UIColor(red: 16/255, green: 24/255, blue: 37/255, alpha: 1), green: UIColor(red: 6/255, green: 21/255, blue: 15/255, alpha: 1), water: UIColor(red: 6/255, green: 25/255, blue: 44/255, alpha: 1), waterEdge: UIColor(red: 17/255, green: 70/255, blue: 110/255, alpha: 1), waterway: UIColor(red: 13/255, green: 53/255, blue: 86/255, alpha: 1),
            roadMinor: UIColor(red: 21/255, green: 34/255, blue: 54/255, alpha: 1), roadMajor: UIColor(red: 33/255, green: 64/255, blue: 95/255, alpha: 1), roadGlow: UIColor(red: 14/255, green: 42/255, blue: 70/255, alpha: 1), highway: UIColor(red: 44/255, green: 90/255, blue: 131/255, alpha: 1), rail: UIColor(red: 27/255, green: 42/255, blue: 62/255, alpha: 1),
            building: (UIColor(red: 10/255, green: 20/255, blue: 36/255, alpha: 1), UIColor(red: 16/255, green: 35/255, blue: 61/255, alpha: 1), UIColor(red: 23/255, green: 55/255, blue: 92/255, alpha: 1)), buildingOpacity: 0.88, buildingOutline: nil,
            accent: UIColor(red: 0/255, green: 242/255, blue: 254/255, alpha: 1), halo: UIColor(red: 0/255, green: 144/255, blue: 255/255, alpha: 1), flat: false, roadCase: nil, traceCase: nil,
            buildingScale: 1.0, grid: nil),
        ReplayTheme(id: "neon", label: "赛博霓虹", dark: true,
            bg: UIColor(red: 7/255, green: 3/255, blue: 15/255, alpha: 1), res: UIColor(red: 13/255, green: 6/255, blue: 25/255, alpha: 1), green: UIColor(red: 10/255, green: 10/255, blue: 28/255, alpha: 1), water: UIColor(red: 10/255, green: 11/255, blue: 46/255, alpha: 1), waterEdge: UIColor(red: 59/255, green: 42/255, blue: 154/255, alpha: 1), waterway: UIColor(red: 37/255, green: 26/255, blue: 112/255, alpha: 1),
            roadMinor: UIColor(red: 29/255, green: 16/255, blue: 54/255, alpha: 1), roadMajor: UIColor(red: 90/255, green: 31/255, blue: 120/255, alpha: 1), roadGlow: UIColor(red: 58/255, green: 15/255, blue: 85/255, alpha: 1), highway: UIColor(red: 0/255, green: 184/255, blue: 212/255, alpha: 1), rail: UIColor(red: 42/255, green: 24/255, blue: 70/255, alpha: 1),
            building: (UIColor(red: 18/255, green: 10/255, blue: 34/255, alpha: 1), UIColor(red: 38/255, green: 16/255, blue: 63/255, alpha: 1), UIColor(red: 70/255, green: 23/255, blue: 106/255, alpha: 1)), buildingOpacity: 0.90, buildingOutline: nil,
            accent: UIColor(red: 255/255, green: 43/255, blue: 214/255, alpha: 1), halo: UIColor(red: 138/255, green: 43/255, blue: 255/255, alpha: 1), flat: false, roadCase: nil, traceCase: nil,
            buildingScale: 1.0, grid: "#2c1450"),
        ReplayTheme(id: "holo", label: "全息线框", dark: true,
            bg: UIColor(red: 1/255, green: 8/255, blue: 6/255, alpha: 1), res: UIColor(red: 2/255, green: 12/255, blue: 9/255, alpha: 1), green: UIColor(red: 2/255, green: 16/255, blue: 8/255, alpha: 1), water: UIColor(red: 2/255, green: 20/255, blue: 24/255, alpha: 1), waterEdge: UIColor(red: 15/255, green: 90/255, blue: 85/255, alpha: 1), waterway: UIColor(red: 10/255, green: 61/255, blue: 58/255, alpha: 1),
            roadMinor: UIColor(red: 11/255, green: 42/255, blue: 32/255, alpha: 1), roadMajor: UIColor(red: 22/255, green: 96/255, blue: 74/255, alpha: 1), roadGlow: UIColor(red: 10/255, green: 58/255, blue: 42/255, alpha: 1), highway: UIColor(red: 34/255, green: 160/255, blue: 122/255, alpha: 1), rail: UIColor(red: 14/255, green: 51/255, blue: 38/255, alpha: 1),
            building: (UIColor(red: 3/255, green: 20/255, blue: 15/255, alpha: 1), UIColor(red: 6/255, green: 58/255, blue: 42/255, alpha: 1), UIColor(red: 11/255, green: 106/255, blue: 76/255, alpha: 1)), buildingOpacity: 0.35, buildingOutline: "#1fdc9a",
            accent: UIColor(red: 57/255, green: 255/255, blue: 176/255, alpha: 1), halo: UIColor(red: 0/255, green: 255/255, blue: 156/255, alpha: 1), flat: false, roadCase: nil, traceCase: nil,
            buildingScale: 1.0, grid: "#0b3426"),
        ReplayTheme(id: "blueprint", label: "工程蓝图", dark: true,
            bg: UIColor(red: 10/255, green: 35/255, blue: 64/255, alpha: 1), res: UIColor(red: 12/255, green: 39/255, blue: 71/255, alpha: 1), green: UIColor(red: 13/255, green: 43/255, blue: 74/255, alpha: 1), water: UIColor(red: 8/255, green: 28/255, blue: 53/255, alpha: 1), waterEdge: UIColor(red: 143/255, green: 180/255, blue: 224/255, alpha: 1), waterway: UIColor(red: 111/255, green: 151/255, blue: 200/255, alpha: 1),
            roadMinor: UIColor(red: 51/255, green: 88/255, blue: 138/255, alpha: 1), roadMajor: UIColor(red: 156/255, green: 187/255, blue: 230/255, alpha: 1), roadGlow: UIColor(red: 26/255, green: 63/255, blue: 110/255, alpha: 1), highway: UIColor(red: 230/255, green: 240/255, blue: 255/255, alpha: 1), rail: UIColor(red: 90/255, green: 127/255, blue: 174/255, alpha: 1),
            building: (UIColor(red: 14/255, green: 44/255, blue: 80/255, alpha: 1), UIColor(red: 22/255, green: 58/255, blue: 102/255, alpha: 1), UIColor(red: 31/255, green: 75/255, blue: 128/255, alpha: 1)), buildingOpacity: 0.55, buildingOutline: "#7fa3d6",
            accent: UIColor(red: 255/255, green: 138/255, blue: 61/255, alpha: 1), halo: UIColor(red: 255/255, green: 106/255, blue: 0/255, alpha: 1), flat: false, roadCase: nil, traceCase: nil,
            buildingScale: 1.0, grid: "#16375e"),
        ReplayTheme(id: "xhs", label: "暗夜朱砂", dark: true,
            bg: UIColor(red: 10/255, green: 5/255, blue: 6/255, alpha: 1), res: UIColor(red: 18/255, green: 8/255, blue: 9/255, alpha: 1), green: UIColor(red: 11/255, green: 10/255, blue: 8/255, alpha: 1), water: UIColor(red: 14/255, green: 10/255, blue: 18/255, alpha: 1), waterEdge: UIColor(red: 58/255, green: 26/255, blue: 34/255, alpha: 1), waterway: UIColor(red: 42/255, green: 18/255, blue: 24/255, alpha: 1),
            roadMinor: UIColor(red: 30/255, green: 16/255, blue: 18/255, alpha: 1), roadMajor: UIColor(red: 74/255, green: 28/255, blue: 36/255, alpha: 1), roadGlow: UIColor(red: 48/255, green: 12/255, blue: 20/255, alpha: 1), highway: UIColor(red: 122/255, green: 42/255, blue: 54/255, alpha: 1), rail: UIColor(red: 36/255, green: 18/255, blue: 26/255, alpha: 1),
            building: (UIColor(red: 20/255, green: 10/255, blue: 12/255, alpha: 1), UIColor(red: 42/255, green: 18/255, blue: 22/255, alpha: 1), UIColor(red: 74/255, green: 26/255, blue: 34/255, alpha: 1)), buildingOpacity: 0.90, buildingOutline: nil,
            accent: UIColor(red: 255/255, green: 36/255, blue: 66/255, alpha: 1), halo: UIColor(red: 255/255, green: 36/255, blue: 66/255, alpha: 1), flat: false, roadCase: nil, traceCase: nil,
            buildingScale: 1.0, grid: nil),
        ReplayTheme(id: "day", label: "清新日间", dark: false,
            bg: UIColor(red: 238/255, green: 241/255, blue: 244/255, alpha: 1), res: UIColor(red: 230/255, green: 233/255, blue: 238/255, alpha: 1), green: UIColor(red: 207/255, green: 232/255, blue: 196/255, alpha: 1), water: UIColor(red: 169/255, green: 211/255, blue: 242/255, alpha: 1), waterEdge: UIColor(red: 140/255, green: 192/255, blue: 230/255, alpha: 1), waterway: UIColor(red: 169/255, green: 211/255, blue: 242/255, alpha: 1),
            roadMinor: UIColor(red: 255/255, green: 255/255, blue: 255/255, alpha: 1), roadMajor: UIColor(red: 255/255, green: 255/255, blue: 255/255, alpha: 1), roadGlow: UIColor(red: 208/255, green: 214/255, blue: 222/255, alpha: 1), highway: UIColor(red: 255/255, green: 224/255, blue: 138/255, alpha: 1), rail: UIColor(red: 195/255, green: 202/255, blue: 211/255, alpha: 1),
            building: (UIColor(red: 227/255, green: 230/255, blue: 235/255, alpha: 1), UIColor(red: 215/255, green: 220/255, blue: 227/255, alpha: 1), UIColor(red: 201/255, green: 208/255, blue: 218/255, alpha: 1)), buildingOpacity: 0.95, buildingOutline: nil,
            accent: UIColor(red: 47/255, green: 124/255, blue: 246/255, alpha: 1), halo: UIColor(red: 47/255, green: 124/255, blue: 246/255, alpha: 1), flat: true, roadCase: "#d0d6de", traceCase: "#ffffff",
            buildingScale: 1.0, grid: nil),
        ReplayTheme(id: "mini", label: "微缩模型", dark: false,
            bg: UIColor(red: 223/255, green: 232/255, blue: 216/255, alpha: 1), res: UIColor(red: 233/255, green: 228/255, blue: 214/255, alpha: 1), green: UIColor(red: 169/255, green: 213/255, blue: 138/255, alpha: 1), water: UIColor(red: 124/255, green: 198/255, blue: 232/255, alpha: 1), waterEdge: UIColor(red: 95/255, green: 176/255, blue: 214/255, alpha: 1), waterway: UIColor(red: 124/255, green: 198/255, blue: 232/255, alpha: 1),
            roadMinor: UIColor(red: 246/255, green: 243/255, blue: 236/255, alpha: 1), roadMajor: UIColor(red: 255/255, green: 255/255, blue: 255/255, alpha: 1), roadGlow: UIColor(red: 199/255, green: 191/255, blue: 174/255, alpha: 1), highway: UIColor(red: 255/255, green: 209/255, blue: 102/255, alpha: 1), rail: UIColor(red: 185/255, green: 176/255, blue: 157/255, alpha: 1),
            building: (UIColor(red: 255/255, green: 180/255, blue: 162/255, alpha: 1), UIColor(red: 255/255, green: 209/255, blue: 102/255, alpha: 1), UIColor(red: 108/255, green: 197/255, blue: 176/255, alpha: 1)), buildingOpacity: 1.00, buildingOutline: nil,
            accent: UIColor(red: 239/255, green: 71/255, blue: 111/255, alpha: 1), halo: UIColor(red: 239/255, green: 71/255, blue: 111/255, alpha: 1), flat: true, roadCase: "#c7bfae", traceCase: "#ffffff",
            buildingScale: 1.0, grid: nil),
        ReplayTheme(id: "vintage", label: "复古纸图", dark: false,
            bg: UIColor(red: 234/255, green: 217/255, blue: 181/255, alpha: 1), res: UIColor(red: 226/255, green: 204/255, blue: 159/255, alpha: 1), green: UIColor(red: 207/255, green: 199/255, blue: 146/255, alpha: 1), water: UIColor(red: 184/255, green: 201/255, blue: 181/255, alpha: 1), waterEdge: UIColor(red: 125/255, green: 106/255, blue: 74/255, alpha: 1), waterway: UIColor(red: 169/255, green: 187/255, blue: 165/255, alpha: 1),
            roadMinor: UIColor(red: 233/255, green: 216/255, blue: 176/255, alpha: 1), roadMajor: UIColor(red: 244/255, green: 232/255, blue: 204/255, alpha: 1), roadGlow: UIColor(red: 125/255, green: 95/255, blue: 58/255, alpha: 1), highway: UIColor(red: 232/255, green: 194/255, blue: 122/255, alpha: 1), rail: UIColor(red: 138/255, green: 111/255, blue: 74/255, alpha: 1),
            building: (UIColor(red: 220/255, green: 196/255, blue: 154/255, alpha: 1), UIColor(red: 207/255, green: 180/255, blue: 135/255, alpha: 1), UIColor(red: 194/255, green: 163/255, blue: 115/255, alpha: 1)), buildingOpacity: 1.00, buildingOutline: "#7d5f3a",
            accent: UIColor(red: 179/255, green: 58/255, blue: 43/255, alpha: 1), halo: UIColor(red: 179/255, green: 58/255, blue: 43/255, alpha: 1), flat: true, roadCase: "#7d5f3a", traceCase: "#4a3420",
            buildingScale: 0.3, grid: nil),
        ReplayTheme(id: "ink", label: "钢笔线稿", dark: false,
            bg: UIColor(red: 251/255, green: 250/255, blue: 246/255, alpha: 1), res: UIColor(red: 243/255, green: 241/255, blue: 234/255, alpha: 1), green: UIColor(red: 231/255, green: 238/255, blue: 220/255, alpha: 1), water: UIColor(red: 227/255, green: 236/255, blue: 239/255, alpha: 1), waterEdge: UIColor(red: 34/255, green: 34/255, blue: 34/255, alpha: 1), waterway: UIColor(red: 201/255, green: 214/255, blue: 219/255, alpha: 1),
            roadMinor: UIColor(red: 189/255, green: 186/255, blue: 176/255, alpha: 1), roadMajor: UIColor(red: 255/255, green: 255/255, blue: 255/255, alpha: 1), roadGlow: UIColor(red: 34/255, green: 34/255, blue: 34/255, alpha: 1), highway: UIColor(red: 255/255, green: 255/255, blue: 255/255, alpha: 1), rail: UIColor(red: 85/255, green: 85/255, blue: 85/255, alpha: 1),
            building: (UIColor(red: 255/255, green: 255/255, blue: 255/255, alpha: 1), UIColor(red: 247/255, green: 247/255, blue: 244/255, alpha: 1), UIColor(red: 240/255, green: 239/255, blue: 233/255, alpha: 1)), buildingOpacity: 1.00, buildingOutline: "#222222",
            accent: UIColor(red: 230/255, green: 59/255, blue: 46/255, alpha: 1), halo: UIColor(red: 230/255, green: 59/255, blue: 46/255, alpha: 1), flat: true, roadCase: "#222222", traceCase: "#222222",
            buildingScale: 0.6, grid: nil),
        ReplayTheme(id: "toon", label: "绘本卡通", dark: false,
            bg: UIColor(red: 244/255, green: 231/255, blue: 200/255, alpha: 1), res: UIColor(red: 240/255, green: 220/255, blue: 174/255, alpha: 1), green: UIColor(red: 188/255, green: 217/255, blue: 140/255, alpha: 1), water: UIColor(red: 143/255, green: 207/255, blue: 230/255, alpha: 1), waterEdge: UIColor(red: 90/255, green: 159/255, blue: 191/255, alpha: 1), waterway: UIColor(red: 124/255, green: 192/255, blue: 220/255, alpha: 1),
            roadMinor: UIColor(red: 255/255, green: 248/255, blue: 230/255, alpha: 1), roadMajor: UIColor(red: 255/255, green: 255/255, blue: 255/255, alpha: 1), roadGlow: UIColor(red: 201/255, green: 167/255, blue: 122/255, alpha: 1), highway: UIColor(red: 255/255, green: 211/255, blue: 107/255, alpha: 1), rail: UIColor(red: 201/255, green: 167/255, blue: 122/255, alpha: 1),
            building: (UIColor(red: 247/255, green: 214/255, blue: 168/255, alpha: 1), UIColor(red: 242/255, green: 184/255, blue: 162/255, alpha: 1), UIColor(red: 169/255, green: 207/255, blue: 232/255, alpha: 1)), buildingOpacity: 1.00, buildingOutline: "#c49a68",
            accent: UIColor(red: 255/255, green: 107/255, blue: 74/255, alpha: 1), halo: UIColor(red: 255/255, green: 107/255, blue: 74/255, alpha: 1), flat: true, roadCase: "#c9a77a", traceCase: "#5a3a22",
            buildingScale: 0.5, grid: nil),
        ReplayTheme(id: "terrain", label: "山野地形", dark: false,
            bg: UIColor(red: 232/255, green: 226/255, blue: 207/255, alpha: 1), res: UIColor(red: 217/255, green: 206/255, blue: 178/255, alpha: 1), green: UIColor(red: 185/255, green: 207/255, blue: 152/255, alpha: 1), water: UIColor(red: 134/255, green: 185/255, blue: 208/255, alpha: 1), waterEdge: UIColor(red: 95/255, green: 151/255, blue: 179/255, alpha: 1), waterway: UIColor(red: 121/255, green: 174/255, blue: 203/255, alpha: 1),
            roadMinor: UIColor(red: 247/255, green: 243/255, blue: 232/255, alpha: 1), roadMajor: UIColor(red: 255/255, green: 250/255, blue: 240/255, alpha: 1), roadGlow: UIColor(red: 185/255, green: 171/255, blue: 140/255, alpha: 1), highway: UIColor(red: 255/255, green: 210/255, blue: 122/255, alpha: 1), rail: UIColor(red: 168/255, green: 156/255, blue: 128/255, alpha: 1),
            building: (UIColor(red: 236/255, green: 229/255, blue: 212/255, alpha: 1), UIColor(red: 221/255, green: 210/255, blue: 186/255, alpha: 1), UIColor(red: 203/255, green: 189/255, blue: 157/255, alpha: 1)), buildingOpacity: 0.95, buildingOutline: nil,
            accent: UIColor(red: 255/255, green: 90/255, blue: 31/255, alpha: 1), halo: UIColor(red: 255/255, green: 90/255, blue: 31/255, alpha: 1), flat: true, roadCase: "#b9ab8c", traceCase: "#ffffff",
            buildingScale: 1.0, grid: nil),
        ReplayTheme(id: "terrainNight", label: "夜色山城", dark: true,
            bg: UIColor(red: 5/255, green: 7/255, blue: 11/255, alpha: 1), res: UIColor(red: 11/255, green: 15/255, blue: 22/255, alpha: 1), green: UIColor(red: 10/255, green: 18/255, blue: 14/255, alpha: 1), water: UIColor(red: 6/255, green: 17/255, blue: 30/255, alpha: 1), waterEdge: UIColor(red: 27/255, green: 53/255, blue: 80/255, alpha: 1), waterway: UIColor(red: 18/255, green: 48/255, blue: 73/255, alpha: 1),
            roadMinor: UIColor(red: 26/255, green: 34/255, blue: 48/255, alpha: 1), roadMajor: UIColor(red: 52/255, green: 70/255, blue: 95/255, alpha: 1), roadGlow: UIColor(red: 26/255, green: 38/255, blue: 56/255, alpha: 1), highway: UIColor(red: 106/255, green: 85/255, blue: 48/255, alpha: 1), rail: UIColor(red: 28/255, green: 36/255, blue: 50/255, alpha: 1),
            building: (UIColor(red: 18/255, green: 26/255, blue: 38/255, alpha: 1), UIColor(red: 28/255, green: 40/255, blue: 58/255, alpha: 1), UIColor(red: 168/255, green: 122/255, blue: 53/255, alpha: 1)), buildingOpacity: 0.92, buildingOutline: nil,
            accent: UIColor(red: 255/255, green: 179/255, blue: 71/255, alpha: 1), halo: UIColor(red: 255/255, green: 122/255, blue: 0/255, alpha: 1), flat: false, roadCase: nil, traceCase: nil,
            buildingScale: 1.0, grid: nil),
    ]

    static func theme(_ id: String) -> ReplayTheme {
        all.first { $0.id == id } ?? all[0]
    }
    static var lightThemes: [ReplayTheme] { all.filter { !$0.dark } }
    static var darkThemes: [ReplayTheme] { all.filter { $0.dark } }

    /// 用 UIColor → #rrggbb 的辅助，供 style JSON 拼接
    private static func hex(_ c: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: nil)
        return String(format: "#%02x%02x%02x", Int(r*255), Int(g*255), Int(b*255))
    }

    /// 按主题生成完整 MapLibre style JSON（OpenFreeMap OMT 矢量瓦片）
    static func styleJSON(_ t: ReplayTheme) -> String {
        let bg = hex(t.bg), res = hex(t.res), green = hex(t.green)
        let water = hex(t.water), we = hex(t.waterEdge), ww = hex(t.waterway)
        let rmin = hex(t.roadMinor), rmaj = hex(t.roadMajor), rglow = hex(t.roadGlow)
        let hw = hex(t.highway), rail = hex(t.rail)
        let b0 = hex(t.building.0), b1 = hex(t.building.1), b2 = hex(t.building.2)
        let tcase = t.traceCase ?? hex(t.accent)
        // 道路描边（卡通、地形、纸感：实心描边；霓虹：柔光）
        let roadCaseLayer: String
        if let rc = t.roadCase {
            roadCaseLayer = """
            {"id":"road-major-case","type":"line","source":"omt","source-layer":"transportation",
             "filter":["match",["get","class"],["primary","secondary","tertiary","trunk","motorway"],true,false],
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(rc)","line-width":["interpolate",["exponential",1.5],["zoom"],12,2,15,5,17,11]}},
            """
        } else if !t.flat {
            roadCaseLayer = """
            {"id":"road-major-glow","type":"line","source":"omt","source-layer":"transportation",
             "filter":["match",["get","class"],["primary","secondary","tertiary","trunk","motorway"],true,false],
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(rglow)","line-width":["interpolate",["exponential",1.5],["zoom"],12,2,15,7,17,16],"line-blur":4,"line-opacity":0.7}},
            """
        } else { roadCaseLayer = "" }
        let roadCaseOn = t.roadCase != nil
        let majorW = roadCaseOn ? "12,1.2,15,3.4,17,8" : "12,0.7,15,2,17,5"
        let highwayW = roadCaseOn ? "11,1.4,15,3.8,17,9" : "11,1,15,3,17,7"
        // 地面网格需要按路线包围盒动态生成 GeoJSON，移动端省略以免引入不存在的 source
        let gridLayer: String = ""
        let outlineLayer: String
        if let ol = t.buildingOutline {
            outlineLayer = """
            {"id":"building-outline","type":"line","source":"omt","source-layer":"building","minzoom":13,
             "paint":{"line-color":"\(ol)","line-width":1,"line-opacity":0.55}},
            """
        } else { outlineLayer = "" }
        // 轨迹：flat 走描边实线；霓虹走三层发光
        let traceLayers: String
        if t.flat {
            traceLayers = """
            {"id":"trace-case","type":"line","source":"route-done",
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(tcase)","line-width":13}},
            {"id":"trace-core","type":"line","source":"route-done",
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(hex(t.accent))","line-width":6.5}},
            """
        } else {
            traceLayers = """
            {"id":"trace-halo","type":"line","source":"route-done",
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(hex(t.halo))","line-width":34,"line-blur":22,"line-opacity":0.32}},
            {"id":"trace-glow","type":"line","source":"route-done",
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(hex(t.accent))","line-width":14,"line-blur":6,"line-opacity":0.45}},
            {"id":"trace-core","type":"line","source":"route-done",
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(hex(t.accent))","line-width":6.5}},
            """
        }
        let bw = t.flat ? 0.55 : 0.32
        return """
        {
          "version": 8,
          "name": "\(t.id)",
          "sources": {
            "omt": {"type":"vector","tiles":["\(tilesetURL)"],"maxzoom":14,"attribution":"\(attribution)"},
            "route-full": {"type":"geojson","data":{"type":"FeatureCollection","features":[]}},
            "route-done": {"type":"geojson","data":{"type":"FeatureCollection","features":[]}},
            "car-pos": {"type":"geojson","data":{"type":"FeatureCollection","features":[]}},
            "pulse-pos": {"type":"geojson","data":{"type":"FeatureCollection","features":[]}},
            "flow": {"type":"geojson","data":{"type":"FeatureCollection","features":[]}}
          },
          "glyphs": "\(glyphsURL)",
          "layers": [
            {"id":"bg","type":"background","paint":{"background-color":"\(bg)"}},
            {"id":"residential","type":"fill","source":"omt","source-layer":"landuse",
             "filter":["match",["get","class"],["residential","commercial","retail"],true,false],
             "paint":{"fill-color":"\(res)","fill-opacity":0.8}},
            {"id":"green","type":"fill","source":"omt","source-layer":"landcover",
             "filter":["match",["get","class"],["grass","wood","farmland"],true,false],
             "paint":{"fill-color":"\(green)","fill-opacity":0.9}},
            {"id":"park","type":"fill","source":"omt","source-layer":"park",
             "paint":{"fill-color":"\(green)","fill-opacity":0.9}},
            {"id":"water","type":"fill","source":"omt","source-layer":"water",
             "paint":{"fill-color":"\(water)"}},
            {"id":"water-edge","type":"line","source":"omt","source-layer":"water",
             "paint":{"line-color":"\(we)","line-width":1.2,"line-opacity":0.8}},
            {"id":"waterway","type":"line","source":"omt","source-layer":"waterway",
             "paint":{"line-color":"\(ww)","line-width":["interpolate",["exponential",1.5],["zoom"],12,0.8,16,3]}},
            \(gridLayer)
            {"id":"road-minor","type":"line","source":"omt","source-layer":"transportation",
             "filter":["match",["get","class"],["minor","service","track"],true,false],
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(rmin)","line-width":["interpolate",["exponential",1.5],["zoom"],13,0.4,15,1.2,17,3]}},
            {"id":"rail","type":"line","source":"omt","source-layer":"transportation",
             "filter":["match",["get","class"],["rail","transit"],true,false],
             "paint":{"line-color":"\(rail)","line-width":["interpolate",["exponential",1.5],["zoom"],12,0.6,16,1.6],"line-dasharray":[3,2]}},
            \(roadCaseLayer)
            {"id":"road-major","type":"line","source":"omt","source-layer":"transportation",
             "filter":["match",["get","class"],["primary","secondary","tertiary"],true,false],
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(rmaj)","line-width":["interpolate",["exponential",1.5],["zoom"],\(majorW)]}},
            {"id":"road-highway","type":"line","source":"omt","source-layer":"transportation",
             "filter":["match",["get","class"],["trunk","motorway"],true,false],
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(hw)","line-width":["interpolate",["exponential",1.5],["zoom"],\(highwayW)]}},
            \(outlineLayer)
            {"id":"buildings","type":"fill-extrusion","source":"omt","source-layer":"building","minzoom":13,
             "paint":{
               "fill-extrusion-color":["interpolate",["linear"],["coalesce",["get","render_height"],10],0,"\(b0)",60,"\(b1)",180,"\(b2)"],
               "fill-extrusion-height":["*",["coalesce",["get","render_height"],10],\(t.buildingScale)],
               "fill-extrusion-base":["*",["coalesce",["get","render_min_height"],0],\(t.buildingScale)],
               "fill-extrusion-opacity":\(t.buildingOpacity)
             }},
            {"id":"route-ghost","type":"line","source":"route-full",
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(tcase)","line-opacity":\(bw),"line-width":3}},
            \(traceLayers)
            {"id":"flow-line","type":"line","source":"flow",
             "layout":{"line-cap":"round","line-join":"round"},
             "paint":{"line-color":"\(hex(t.accent))","line-width":5,"line-blur":2,"line-opacity":0.85}},
            {"id":"pulse-ring","type":"circle","source":"pulse-pos",
             "paint":{
               "circle-radius":["get","rr"],
               "circle-color":"\(hex(t.halo))",
               "circle-opacity":["get","ro"],
               "circle-stroke-width":2,
               "circle-stroke-color":"\(hex(t.accent))",
               "circle-stroke-opacity":["get","ro"]
             }},
            {"id":"car-halo","type":"circle","source":"car-pos",
             "paint":{"circle-color":"\(hex(t.accent))","circle-radius":13,"circle-opacity":0.4,"circle-blur":0.6}},
            {"id":"car-sym","type":"symbol","source":"car-pos",
             "layout":{"icon-image":"car-icon","icon-size":0.95,"icon-rotation-alignment":"map","icon-rotate":["get","heading"],"icon-allow-overlap":true}}
          ]
        }
        """
    }

    /// 写到 tmp 供 MLNMapView.styleURL 加载
    static func url(_ theme: ReplayTheme) -> URL {
        let f = FileManager.default.temporaryDirectory
            .appendingPathComponent("replay-\(theme.id).json")
        try? styleJSON(theme).data(using: .utf8)!.write(to: f)
        return f
    }
    static func url(_ id: String) -> URL { url(theme(id)) }

    /// 车头三角图标（朝上，随 heading 旋转）
    static func carIcon() -> UIImage {
        let size = CGSize(width: 28, height: 28)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 14, y: 3))
            p.addLine(to: CGPoint(x: 24, y: 24))
            p.addLine(to: CGPoint(x: 14, y: 18))
            p.addLine(to: CGPoint(x: 4, y: 24))
            p.close()
            UIColor(white: 1, alpha: 1).setFill()
            p.fill()
            UIColor(red: 0, green: 0.9, blue: 1, alpha: 1).setStroke()
            p.lineWidth = 2
            p.stroke()
        }
    }
}

enum GeoConverter {
    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    static func gcjToWgs(_ lat: Double, _ lon: Double) -> (Double, Double) {
        if outOfChina(lat, lon) { return (lat, lon) }
        var wLat = lat, wLon = lon
        for _ in 0..<3 {
            let g = wgsToGcj(wLat, wLon)
            wLat += lat - g.0
            wLon += lon - g.1
        }
        return (wLat, wLon)
    }
    private static func outOfChina(_ lat: Double, _ lon: Double) -> Bool {
        lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271
    }
    private static func wgsToGcj(_ lat: Double, _ lon: Double) -> (Double, Double) {
        let π = Double.pi
        var dLat = tLat(lon - 105.0, lat - 35.0)
        var dLon = tLng(lon - 105.0, lat - 35.0)
        let rad = lat / 180.0 * π
        var magic = sin(rad)
        magic = 1 - ee * magic * magic
        let sm = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sm) * π)
        dLon = (dLon * 180.0) / (a / sm * cos(rad) * π)
        return (lat + dLat, lon + dLon)
    }
    private static func tLat(_ x: Double, _ y: Double) -> Double {
        let π = Double.pi
        var r = -100.0 + 2.0*x + 3.0*y + 0.2*y*y + 0.1*x*y + 0.2*sqrt(abs(x))
        r += (20.0*sin(6.0*x*π) + 20.0*sin(2.0*x*π)) * 2.0/3.0
        r += (20.0*sin(y*π) + 40.0*sin(y/3.0*π)) * 2.0/3.0
        r += (160.0*sin(y/12.0*π) + 320.0*sin(y*π/30.0)) * 2.0/3.0
        return r
    }
    private static func tLng(_ x: Double, _ y: Double) -> Double {
        let π = Double.pi
        var r = 300.0 + x + 2.0*y + 0.1*x*x + 0.1*x*y + 0.1*sqrt(abs(x))
        r += (20.0*sin(6.0*x*π) + 20.0*sin(2.0*x*π)) * 2.0/3.0
        r += (20.0*sin(x*π) + 40.0*sin(x/3.0*π)) * 2.0/3.0
        r += (150.0*sin(x/12.0*π) + 300.0*sin(x/30.0*π)) * 2.0/3.0
        return r
    }
}

private let kBlue = UIColor(red: 22/255, green: 119/255, blue: 255/255, alpha: 1)
private let kOrange = UIColor(red: 1, green: 125/255, blue: 26/255, alpha: 1)

/// 双模式回放引擎（MapLibre GL）：
/// - 动画：CADisplayLink 逐帧，发光轨迹按里程平滑生长 + 车头插值滑行
/// - 播放：Timer 按真实时间轴逐点步进（x1/x2/x4/x8）
/// 图层结构（每次 style 加载后重建）：
///   route-full（灰底全程线）→ done-glow（宽模糊发光）→ done-core（亮芯线）→ car-halo → car-sym（车头三角）
final class ReplayEngine: NSObject, ObservableObject, MLNMapViewDelegate {
    @Published var info = ""
    @Published var playing = false
    @Published var animating = false
    @Published var mult = 1
    @Published var animDur = 20
    @Published var styleName = "cyan"
    @Published var followSystem = true
    private var systemIsDark = false
    var currentTheme: ReplayTheme { ReplayStyles.theme(styleName) }

    private struct P {
        let coord: CLLocationCoordinate2D
        let t: Date?
        let spd: Double?
    }
    private var pts: [P] = []
    private var cum: [Double] = []
    private var total: Double = 0
    /// GPS 跳点：索引 i 表示 pts[i] 与 pts[i-1] 之间是异常瞬移（>500m），此处轨迹断开
    private var brokenBefore: Set<Int> = []
    private static let jumpThreshold = 500.0

    private weak var map: MLNMapView?
    private var fullSrc: MLNShapeSource?
    private var doneSrc: MLNShapeSource?
    private var carSrc: MLNShapeSource?
    private var pulseSrc: MLNShapeSource?
    private var flowSrc: MLNShapeSource?
    private var lastCarCoord = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    private var lastHeading: Double = 0
    private var didInitialFit = false

    // 预计算的平滑航向（度），按里程点一一对应，避免逐帧在路口甩头
    private var smoothHeadings: [Double] = []
    // 巡航镜头基准朝向（起点→终点，环线回退正北）
    private var baseBearing: Double = 0
    private var fitCameraCenter = CLLocationCoordinate2D()
    private var fitCameraZoom: Double = 14

    private var idx = 0
    private var doneIdx = 0
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var animT0: CFTimeInterval = 0
    private lazy var timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    func attach(_ map: MLNMapView, track: GPXTrack) {
        self.map = map
        map.delegate = self
        map.logoView.isHidden = true
        map.isPitchEnabled = true
        map.isRotateEnabled = true

        // GCJ02 → WGS84（OSM 底图），国外轨迹自动直通
        pts = track.points.map {
            let w = GeoConverter.gcjToWgs($0.lat, $0.lon)
            return P(coord: CLLocationCoordinate2D(latitude: w.0, longitude: w.1),
                     t: $0.time, spd: $0.speed)
        }
        // 标记 GPS 跳点（相邻两点相距 >500m 视为瞬移），用于分段绘制与里程归零
        brokenBefore = []
        if pts.count > 1 {
            for i in 1..<pts.count {
                if hav(pts[i-1].coord, pts[i].coord) > Self.jumpThreshold {
                    brokenBefore.insert(i)
                }
            }
        }
        // ★ 高德式轨迹圆滑：拐角切角+贝塞尔弧线（BezierUtil 移植），重建 pts 与断点标记
        smoothTrajectory()
        // 累计里程：跳点段不计入（否则动画车会沿斜线飞过去、时长被跳点吃掉）
        cum = [0]
        if pts.count > 1 {
            for i in 1..<pts.count {
                let step = brokenBefore.contains(i) ? 0 : hav(pts[i-1].coord, pts[i].coord)
                cum.append(cum[i-1] + step)
            }
        }
        total = pts.count > 1 ? cum[cum.count-1] : 0

        // 预计算每个点的平滑航向：取前后 ~120m 路段方向加权平均，路口转弯成弧不跳变
        precomputeHeadings()
        baseBearing = calcBaseBearing()

        idx = 0
        // 静态默认展示全程实线轨迹；点动画时 resetAll 归零重新生长
        doneIdx = pts.count > 1 ? pts.count - 1 : 0
        lastCarCoord = pts.last?.coord ?? CLLocationCoordinate2D()
        info = "\(pts.count) 点 · 全程 \(fmt(total))"
        didInitialFit = false
        map.styleURL = ReplayStyles.url(styleName)   // 加载完成后 didFinishLoading 里绑定数据 + 首次 fit
        // 注意：此处不能 fitAll —— view 尚未布局、style 未加载，算出的 bounds 会失真
        // 把轨迹缩成一个点（只剩车头标记）。改到 didFinishLoading 后异步执行。
    }

    private func fitAll() {
        guard let map = map, !pts.isEmpty else { return }
        var minLat = 90.0, maxLat = -90.0, minLon = 180.0, maxLon = -180.0
        for p in pts {
            minLat = min(minLat, p.coord.latitude); maxLat = max(maxLat, p.coord.latitude)
            minLon = min(minLon, p.coord.longitude); maxLon = max(maxLon, p.coord.longitude)
        }
        if abs(maxLat - minLat) < 1e-4 && abs(maxLon - minLon) < 1e-4 {
            minLat -= 5e-4; maxLat += 5e-4; minLon -= 5e-4; maxLon += 5e-4
        }
        let b = MLNCoordinateBounds(sw: CLLocationCoordinate2D(latitude: minLat, longitude: minLon),
                                    ne: CLLocationCoordinate2D(latitude: maxLat, longitude: maxLon))
        // HUD 现在三行（播放/倍速 + 时长 + 风格 + 状态），底部留出约 140pt 即可；
        // 之前 230pt 在竖向小屏上会把可视区挤没，导致轨迹被缩成一个点。
        let pad = UIEdgeInsets(top: 40, left: 28, bottom: 140, right: 28)
        map.setVisibleCoordinateBounds(b, edgePadding: pad, animated: false)
        // 记录全景镜头参数，供动画收尾拉高复位
        fitCameraCenter = CLLocationCoordinate2D(latitude: (minLat+maxLat)/2, longitude: (minLon+maxLon)/2)
        fitCameraZoom = map.zoomLevel
    }

    /// 首次 fit 延后到 style 加载 + view 布局完成后，避免零尺寸下算出错误缩放
    private func scheduleInitialFit() {
        guard !didInitialFit else { return }
        didInitialFit = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let map = self.map else { return }
            if map.bounds.width < 1 || map.bounds.height < 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.fitAll() }
            } else {
                self.fitAll()
            }
        }
    }

    // MARK: 图层装配（style 加载完成 / 切风格后重建）
    func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
        // 所有图层已在 style JSON 中定义（按当前主题配色生成），这里只把轨迹数据绑到对应 source
        style.setImage(ReplayStyles.carIcon(), forName: "car-icon")
        fullSrc = style.source(withIdentifier: "route-full") as? MLNShapeSource
        doneSrc = style.source(withIdentifier: "route-done") as? MLNShapeSource
        carSrc  = style.source(withIdentifier: "car-pos") as? MLNShapeSource
        pulseSrc = style.source(withIdentifier: "pulse-pos") as? MLNShapeSource
        flowSrc = style.source(withIdentifier: "flow") as? MLNShapeSource
        pushSources()
        // 首次布局定帧：等 runloop 走完（view 拿到真实 frame）再把整条轨迹框进视野
        scheduleInitialFit()
    }

    // MARK: 形状构造
    /// 把 [0...end] 的点按跳点切成若干连续 polyline（跳点处断开，不画穿城斜线）
    private func segmentShapes(upTo end: Int, appendCar: Bool) -> [MLNShape] {
        guard pts.count > 1, end >= 1 else { return [] }
        let limit = min(end, pts.count - 1)
        var segs: [MLNShape] = []
        var cur: [CLLocationCoordinate2D] = [pts[0].coord]
        for i in 1...limit {
            if brokenBefore.contains(i) {
                if cur.count >= 2 { segs.append(MLNPolylineFeature(coordinates: cur, count: UInt(cur.count))) }
                cur = [pts[i].coord]
            } else {
                cur.append(pts[i].coord)
            }
        }
        // 车头补点：仅当它偏离当前段末端才补，避免重复接一段
        if appendCar, let tail = cur.last,
           tail.latitude != lastCarCoord.latitude || tail.longitude != lastCarCoord.longitude {
            cur.append(lastCarCoord)
        }
        if cur.count >= 2 { segs.append(MLNPolylineFeature(coordinates: cur, count: UInt(cur.count))) }
        return segs
    }
    private func fullShape() -> MLNShape? {
        let segs = segmentShapes(upTo: pts.count - 1, appendCar: false)
        guard !segs.isEmpty else { return nil }
        return MLNShapeCollectionFeature(shapes: segs)
    }
    private func doneShape() -> MLNShape? {
        guard doneIdx >= 1, pts.count > 1 else { return nil }
        let segs = segmentShapes(upTo: doneIdx, appendCar: true)
        guard !segs.isEmpty else { return nil }
        return MLNShapeCollectionFeature(shapes: segs)
    }
    private func carFeature() -> MLNShape {
        let f = MLNPointFeature()
        f.coordinate = lastCarCoord
        f.attributes = ["heading": lastHeading]
        return f
    }
    private func pushSources() {
        fullSrc?.shape = fullShape()
        doneSrc?.shape = doneShape()
        carSrc?.shape = carFeature()
    }

    // MARK: - 高级动画预处理（参照 route-map-studio）

    /// 高斯平滑（帧域），抹掉路口航向抖动
    private func gaussSmooth(_ xs: [Double], sigma: Double) -> [Double] {
        guard !xs.isEmpty else { return [] }
        let r = Int(ceil(sigma * 3))
        var weights: [Double] = []
        for k in -r...r { weights.append(exp(-Double(k*k) / (2*sigma*sigma))) }
        return xs.indices.map { i in
            var sum = 0.0, sw = 0.0
            for k in -r...r {
                let j = min(xs.count-1, max(0, i+k))
                sum += xs[j] * weights[k+r]; sw += weights[k+r]
            }
            return sum / sw
        }
    }
    private func wrap180(_ d: Double) -> Double { ((d + 540).truncatingRemainder(dividingBy: 360)) - 180 }

    /// 沿里程取插值坐标
    private func coordAt(_ d: Double) -> CLLocationCoordinate2D {
        guard !pts.isEmpty else { return CLLocationCoordinate2D() }
        let dd = min(max(d, 0), total)
        let i = idxAtDist(dd)
        if i <= 0 { return pts[0].coord }
        if i >= pts.count-1 { return pts[pts.count-1].coord }
        // 跳点段里程未增长，跨段时不插值，直接落到段新起点
        if brokenBefore.contains(i) { return pts[i].coord }
        let t = (dd - cum[i-1]) / max(cum[i] - cum[i-1], 1e-9)
        let a = pts[i-1].coord, b = pts[i].coord
        return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude-a.latitude)*t,
                                       longitude: a.longitude + (b.longitude-a.longitude)*t)
    }

    /// 预计算航向：前后各取若干点算路段方向 → 展开角度 → 高斯平滑
    private func precomputeHeadings() {
        guard pts.count > 1 else { smoothHeadings = []; return }
        var raw: [Double] = []
        for i in pts.indices {
            // 跳点两侧取航向会跨越瞬移，改用本段相邻点
            if brokenBefore.contains(i) {
                let nb = min(i + 1, pts.count - 1)
                let y0 = (pts[nb].coord.longitude - pts[i].coord.longitude) * cos(pts[i].coord.latitude * .pi/180)
                let x0 = (pts[nb].coord.latitude - pts[i].coord.latitude)
                raw.append(atan2(y0, x0) * 180 / .pi)
                continue
            }
            let d = cum[i]
            let a = coordAt(d - 60), b = coordAt(d + 60)
            let y = (b.longitude - a.longitude) * cos(pts[i].coord.latitude * .pi/180)
            let x = (b.latitude - a.latitude)
            raw.append(atan2(y, x) * 180 / .pi)
        }
        // 展开角度避免 ±180 跳变参与平滑
        var prev = 0.0
        let unwrapped = raw.enumerated().map { i, h -> Double in
            if i == 0 { prev = h; return h }
            prev = prev + wrap180(h - prev)
            return prev
        }
        smoothHeadings = gaussSmooth(unwrapped, sigma: 3)
    }

    /// 基准朝向：起点→终点；若起终点很近（环线）则正北
    private func calcBaseBearing() -> Double {
        guard let first = pts.first, let last = pts.last else { return 0 }
        let cosLat = cos(first.coord.latitude * .pi/180)
        let m = { (a: CLLocationCoordinate2D, b: CLLocationCoordinate2D) in
            hypot((b.longitude-a.longitude)*111320*cosLat, (b.latitude-a.latitude)*111320)
        }
        var far = 0.0
        for p in pts { far = max(far, m(first.coord, p.coord)) }
        if m(first.coord, last.coord) < far*0.35 || far < 1 { return 0 }
        let y = (last.coord.longitude - first.coord.longitude) * cosLat
        let x = (last.coord.latitude - first.coord.latitude)
        return atan2(y, x) * 180 / .pi
    }

    /// 平滑查表取航向
    private func headingAt(_ i: Int) -> Double {
        guard !smoothHeadings.isEmpty else { return lastHeading }
        return smoothHeadings[min(max(i, 0), smoothHeadings.count-1)]
    }

    /// 高德 cubic-bezier 缓动求解器（JS SDK 2.0 easing 明文移植，ease-in-out: 0.42,0,0.58,1）
    /// 给定进度 x∈[0,1]，反解贝塞尔参数 t（二分），返回缓动后进度
    private func gaEase(_ x: Double) -> Double {
        let x1 = 0.42, y1 = 0.0, x2 = 0.58, y2 = 1.0
        func bez(_ t: Double, _ a: Double, _ b: Double) -> Double {
            let ca = 1.0 + 3*a - 3*b, cb = 3*b - 6*a, cc = 3*a
            return ((ca*t + cb)*t + cc)*t
        }
        var lo = 0.0, hi = 1.0, t = min(max(x, 0), 1)
        for _ in 0..<14 {
            let v = bez(t, x1, x2)
            if abs(v - x) < 1e-7 { break }
            if v < x { lo = t } else { hi = t }
            t = (lo + hi) / 2
        }
        return bez(t, y1, y2)
    }

    /// 高德式轨迹圆滑（BezierUtil.getCoordsWithControlPoints 同源算法）：
    /// 拐角 >12° 时切角生成二次贝塞尔弧线，替代折线硬转；采样点数随切角长度自适应。
    /// 跳点断口两侧不跨段平滑；插入点时间按相邻原点线性插值，真实时间轴播放不受影响。
    private func smoothTrajectory() {
        guard pts.count > 3 else { return }
        let radius = 25.0          // 切角半径上限（米）
        let minTurn = 12.0         // 拐角小于 12° 视为直线不处理
        var starts = Array(brokenBefore).sorted() + [pts.count]
        var out: [P] = []
        var outBroken: Set<Int> = []
        var segA = 0
        for b in starts {
            let segEnd = min(b, pts.count - 1)
            if segA > segEnd { break }
            let firstIdx = out.count
            if segEnd - segA + 1 < 3 {
                for j in segA...segEnd { out.append(pts[j]) }
            } else {
                out.append(pts[segA])
                for i in (segA+1)..<segEnd {
                    let A = pts[i-1].coord, Pp = pts[i].coord, B = pts[i+1].coord
                    let d1 = hav(A, Pp), d2 = hav(Pp, B)
                    guard d1 > 1, d2 > 1 else { out.append(pts[i]); continue }
                    if abs(wrap180(headingDeg(A, Pp) - headingDeg(Pp, B))) < minTurn {
                        out.append(pts[i]); continue
                    }
                    // 切角长度：随段长收缩，封顶 radius（getSplitNum 思想的反向应用）
                    var k = min(d1, d2) * 0.35
                    if k > radius { k = radius }
                    if k > d1*0.4 { k = d1*0.4 }
                    if k > d2*0.4 { k = d2*0.4 }
                    // 切角端点（度坐标局部线性化：每米度差 × 米数）
                    let p1 = CLLocationCoordinate2D(latitude: Pp.latitude + (A.latitude-Pp.latitude)/d1*k,
                                                    longitude: Pp.longitude + (A.longitude-Pp.longitude)/d1*k)
                    let p2 = CLLocationCoordinate2D(latitude: Pp.latitude + (B.latitude-Pp.latitude)/d2*k,
                                                    longitude: Pp.longitude + (B.longitude-Pp.longitude)/d2*k)
                    func lerpT(_ a: Date?, _ b2: Date?, _ f: Double) -> Date? {
                        guard let x = a, let y = b2 else { return nil }
                        return x.addingTimeInterval(y.timeIntervalSince(x) * f)
                    }
                    let t1 = lerpT(pts[i-1].t, pts[i].t, k/d1)
                    let t2 = lerpT(pts[i].t, pts[i+1].t, k/d2)
                    out.append(P(coord: p1, t: t1, spd: pts[i].spd))
                    // 弧线采样：每 5m 一个点，2~6 点自适应
                    let nS = max(2, min(6, Int(k/5)))
                    for j in 1..<nS {
                        let u = Double(j)/Double(nS)
                        let c = CLLocationCoordinate2D(
                            latitude: (1-u)*(1-u)*p1.latitude + 2*(1-u)*u*Pp.latitude + u*u*p2.latitude,
                            longitude: (1-u)*(1-u)*p1.longitude + 2*(1-u)*u*Pp.longitude + u*u*p2.longitude)
                        out.append(P(coord: c, t: lerpT(t1, t2, u), spd: pts[i].spd))
                    }
                    out.append(P(coord: p2, t: t2, spd: pts[i].spd))
                }
                out.append(pts[segEnd])
            }
            if firstIdx > 0 { outBroken.insert(firstIdx) }
            segA = segEnd + 1
            if segEnd >= pts.count - 1 { break }
        }
        pts = out
        brokenBefore = outBroken
    }

    private func emptyFeatures() -> MLNShape {
        return MLNShapeCollectionFeature(shapes: [])
    }

    /// 生成车头双圈呼吸波纹特征
    private func pulseFeatures(_ phase: Double) -> MLNShape {
        func ring(_ p: Double) -> MLNPointFeature {
            let f = MLNPointFeature()
            f.coordinate = lastCarCoord
            f.attributes = ["rr": 16 + 54*p, "ro": 0.75 * pow(1-p, 1.6)]
            return f
        }
        let arr: [MLNShape] = [
            ring(phase.truncatingRemainder(dividingBy: 1)),
            ring((phase+0.5).truncatingRemainder(dividingBy: 1))
        ]
        return MLNShapeCollectionFeature(shapes: arr)
    }

    /// 生成轨迹流光（沿已走路线滑动的一段亮线）
    private func flowFeatures(_ t: Double, km: Double) -> MLNShape {
        let flowLen = max(0.25, total*0.05)
        guard km > flowLen*0.6, total > 0 else { return MLNShapeCollectionFeature(shapes: []) }
        var arr: [MLNShape] = []
        for offset in [0.0, 0.5] {
            let p = ((t/1.6 + offset).truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1)
            let end = p * (km + flowLen*0.5)
            let a = max(0, end - flowLen), b = min(km, end)
            if b - a > 5 {
                let dists = stride(from: a, through: b, by: max((b-a)/12, 1))
                var cs: [CLLocationCoordinate2D] = []
                var lastI = -1
                for dd in dists {
                    let ii = idxAtDist(dd)
                    if lastI >= 0 && brokenBefore.contains(ii) {
                        if cs.count >= 2 { arr.append(MLNPolylineFeature(coordinates: cs, count: UInt(cs.count))) }
                        cs = []
                    }
                    cs.append(coordAt(dd)); lastI = ii
                }
                if cs.count >= 2 { arr.append(MLNPolylineFeature(coordinates: cs, count: UInt(cs.count))) }
            }
        }
        return MLNShapeCollectionFeature(shapes: arr)
    }


    // MARK: 工具
    private func hav(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let r = Double.pi / 180
        let x = pow(sin((b.latitude - a.latitude) * r / 2), 2)
            + cos(a.latitude * r) * cos(b.latitude * r) * pow(sin((b.longitude - a.longitude) * r / 2), 2)
        return 6371000 * 2 * asin(sqrt(x))
    }
    private func headingDeg(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let r = Double.pi / 180
        let y = sin((b.longitude - a.longitude) * r) * cos(b.latitude * r)
        let x = cos(a.latitude * r) * sin(b.latitude * r)
            - sin(a.latitude * r) * cos(b.latitude * r) * cos((b.longitude - a.longitude) * r)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
    private func idxAtDist(_ d: Double) -> Int {
        var lo = 0, hi = cum.count - 1
        while lo < hi {
            let m = (lo + hi) / 2
            if cum[m] < d { lo = m + 1 } else { hi = m }
        }
        return lo
    }
    private func fmt(_ m: Double) -> String {
        m >= 1000 ? String(format: "%.1f km", m/1000) : String(format: "%.0f m", m)
    }
    private func timeStr(_ i: Int) -> String {
        guard i >= 0, i < pts.count, let t = pts[i].t else { return "" }
        return " · " + timeFmt.string(from: t)
    }
    private func segMs(_ i: Int) -> Double {
        if i + 1 < pts.count, let t0 = pts[i].t, let t1 = pts[i+1].t {
            return max(t1.timeIntervalSince(t0) * 1000, 600)
        }
        return 1000
    }
    private func playInfo() {
        let d = idx < cum.count ? cum[idx] : 0
        var s = "点 \(idx+1)/\(pts.count) · \(fmt(d))"
        if let spd = pts[min(idx, pts.count-1)].spd { s += " · \(Int(spd*3.6)) km/h" }
        s += timeStr(idx)
        info = s
    }

    // MARK: 播放（真实时间轴）
    func togglePlay() {
        playing ? pause() : play()
    }
    private func play() {
        if animating { stopAnim(); resetAll() }
        // 静态全程态（刚进入、idx 仍在起点但 doneIdx 为全程）从头播放前先归零，避免闪跳
        else if idx == 0 && doneIdx >= pts.count - 1 { resetAll() }
        playing = true
        schedule()
    }
    private func pause() {
        playing = false
        timer?.invalidate(); timer = nil
    }
    private func resetAll() {
        idx = 0
        doneIdx = 0
        lastCarCoord = pts.first?.coord ?? CLLocationCoordinate2D()
        lastHeading = 0
        pushSources()
    }
    private func schedule() {
        timer?.invalidate()
        guard playing, idx < pts.count else { return }
        timer = Timer.scheduledTimer(withTimeInterval: segMs(idx) / 1000 / Double(mult), repeats: false) {
            [weak self] _ in self?.step()
        }
    }
    private func step() {
        guard !pts.isEmpty else { return }
        if idx >= pts.count - 1 {
            pause()
            idx = 0
            resetAll()
            playInfo()
            return
        }
        idx += 1
        doneIdx = idx
        lastCarCoord = pts[idx].coord
        if idx > 0 && !brokenBefore.contains(idx) {
            lastHeading = headingDeg(pts[idx-1].coord, pts[idx].coord)
        }
        pushSources()
        playInfo()
        schedule()
    }
    func setMult(_ x: Int) {
        mult = x
        if playing { schedule() }
    }

    // MARK: 动画（发光线平滑生长）
    func toggleAnim() {
        animating ? stopAnim() : startAnim()
    }
    private func startAnim() {
        pause()
        resetAll()
        animating = true
        animT0 = 0
        didFitBack = false
        displayLink?.invalidate()
        displayLink = CADisplayLink(target: self, selector: #selector(animFrame))
        displayLink?.add(to: .main, forMode: .common)
    }
    func stopAnim() {
        animating = false
        displayLink?.invalidate(); displayLink = nil
    }
    func setDur(_ d: Int) {
        animDur = d
        if animating { stopAnim(); startAnim() }   // 换时长重放
    }
    func setStyle(_ name: String) {
        guard name != styleName else { return }
        styleName = name
        map?.styleURL = ReplayStyles.url(name)     // didFinishLoading 里自动重建图层
    }
    /// 系统深浅模式变化：跟随开启时切到对应默认主题（浅色清新日间 / 深色暗夜青）
    func applySystemMode(_ dark: Bool) {
        systemIsDark = dark
        guard followSystem else { return }
        setStyle(dark ? "cyan" : "day")
    }
    /// 开关"跟随系统"，打开时立即应用当前系统模式
    func setFollowSystem(_ on: Bool) {
        followSystem = on
        if on { setStyle(systemIsDark ? "cyan" : "day") }
    }
    @objc private func animFrame() {
        guard animating, !pts.isEmpty else { return }
        if animT0 == 0 { animT0 = CACurrentMediaTime() }
        let t = CACurrentMediaTime() - animT0
        let dur = Double(animDur)

        // ── 三段式时间轴 ──
        let introEnd = min(1.05, dur*0.12)              // 镜头俯冲进入
        let travelStart = min(0.55, dur*0.07)
        let pullStart = dur * 0.82                       // 开始拉高
        let pullEnd = dur

        // 梯形速度曲线：匀加速 → 匀速 → 匀减速，位移解析积分无跳变
        let u = min(max((t-travelStart)/(pullStart-travelStart), 0), 1)
        let progress = gaEase(u)
        let km = progress * total

        let i = idxAtDist(km)
        let coord = coordAt(km)
        doneIdx = min(i, pts.count-1)
        lastCarCoord = coord
        lastHeading = headingAt(i)

        // ── 车头双圈呼吸波纹 ──
        pulseSrc?.shape = pulseFeatures(t/1.1)
        // ── 轨迹流光 ──
        flowSrc?.shape = flowFeatures(t, km: km)
        pushSources()

        // ── 镜头贴地飞行 ──
        // 巡航：pitch 58° 俯视、zoom 拉近、bearing 跟随平滑航向；
        // 收尾：pull 缓动拉高回全景（pitch 32°、zoom 回到 fit、bearing 回基准）。
        if let map = map {
            let introK = easeOutCubic(min(t/introEnd, 1))             // 0→1 俯冲进入
            let pullK = easeInOutCubic(min(max((t-pullStart)/(pullEnd-pullStart),0),1)) // 0→1 拉高
            let camHeading = lastHeading
            let followBearing = baseBearing + wrap180(camHeading - baseBearing) * 0.75
            let cruiseBearing = baseBearing - 35 + wrap180(followBearing - (baseBearing-35)) * introK
            let bearing = cruiseBearing + wrap180(baseBearing - cruiseBearing) * pullK
            // 巡航拉远 + 降低俯角，避免贴地放大带来的压迫感
            let cruisePitch = 35.0
            let cruiseZoom = fitCameraZoom - 2.0
            let pitch = (18 + (cruisePitch-18)*introK) + (32-cruisePitch)*pullK
            let zoom = ((fitCameraZoom-2.0) + (cruiseZoom-(fitCameraZoom-2.0))*introK) + (fitCameraZoom-cruiseZoom)*pullK
            let cam = MLNMapCamera(lookingAtCenter: coord,
                                   acrossDistance: 0,
                                   pitch: CGFloat(pitch),
                                   heading: CGFloat(bearing))
            map.setCamera(cam, animated: false)
            map.setZoomLevel(zoom, animated: false)   // 关键：让巡航缩放真正生效，避免贴地放大
            // 收尾末尾恢复全景
            if pullK >= 1 && !didFitBack {
                didFitBack = true
                fitAll()
            }
        }

        info = "动画 \(Int(progress*100))% · \(fmt(km)) / \(fmt(total))" + timeStr(min(i, pts.count-1))
        if t >= dur {
            stopAnim()
            doneIdx = pts.count-1
            lastCarCoord = pts[pts.count-1].coord
            pulseSrc?.shape = pulseFeatures(0)
            flowSrc?.shape = emptyFeatures()
            pushSources()
            if let map = map {
                map.setCamera(MLNMapCamera(lookingAtCenter: fitCameraCenter,
                                           acrossDistance: 0,
                                           pitch: 32,
                                           heading: CGFloat(baseBearing)), animated: true)
            }
            info = "动画完成 · 全程 \(fmt(total))"
        }
    }

    private var didFitBack = false
    private func easeOutCubic(_ x: Double) -> Double { 1 - pow(1-x, 3) }
    private func easeInOutCubic(_ x: Double) -> Double {
        x < 0.5 ? 4*x*x*x : 1 - pow(-2*x+2, 3)/2
    }
}

/// MapLibre 地图宿主
struct MapViewHost: UIViewRepresentable {
    @ObservedObject var engine: ReplayEngine
    let track: GPXTrack

    func makeUIView(context: Context) -> MLNMapView {
        let m = MLNMapView()
        m.showsScale = false
        engine.attach(m, track: track)
        return m
    }
    func updateUIView(_: MLNMapView, context: Context) {}
}

/// 主题选择器：浅色 / 深色两组，12 套主题
struct ThemePicker: View {
    @ObservedObject var engine: ReplayEngine
    @Environment(\.dismiss) private var dismiss

    private func section(_ title: String, icon: String, themes: [ReplayTheme]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundColor(.secondary)
                Text(title).font(.headline)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))], spacing: 10) {
                ForEach(themes, id: \.id) { t in
                    Button {
                        engine.followSystem = false
                        engine.setStyle(t.id)
                        dismiss()
                    } label: {
                        VStack(spacing: 5) {
                            // 配色预览条：背景 + 主路 + 轨迹色
                            HStack(spacing: 0) {
                                Color(t.bg).frame(height: 18)
                                Color(t.roadMajor).frame(height: 18)
                                Color(t.accent).frame(height: 18)
                            }
                            .cornerRadius(4)
                            Text(t.label)
                                .font(.caption)
                                .foregroundColor(engine.styleName == t.id ? .white : .primary)
                                .padding(.vertical, 3)
                                .frame(maxWidth: .infinity)
                                .background(engine.styleName == t.id ? Color(t.accent) : Color(.systemGray5))
                                .cornerRadius(5)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Toggle("跟随系统深浅模式", isOn: Binding(
                        get: { engine.followSystem },
                        set: { engine.setFollowSystem($0) }
                    ))
                    section("浅色主题", icon: "sun.max.fill", themes: ReplayStyles.lightThemes)
                    section("深色主题", icon: "moon.fill", themes: ReplayStyles.darkThemes)
                }
                .padding()
            }
            .navigationTitle("地图风格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// 回放页：地图 + HUD
struct ReplayPlayer: View {
    let track: GPXTrack
    @StateObject private var engine = ReplayEngine()
    @State private var showThemes = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .bottom) {
            MapViewHost(engine: engine, track: track).ignoresSafeArea(edges: .bottom)
            hud.padding(.bottom, 10).padding(.horizontal, 8)
        }
        .onAppear { engine.applySystemMode(colorScheme == .dark) }
        .onChange(of: colorScheme) { scheme in engine.applySystemMode(scheme == .dark) }
        .sheet(isPresented: $showThemes) {
            ThemePicker(engine: engine)
        }
    }

    private var hud: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                hudButton(engine.playing ? "暂停" : "播放", bg: kBlue) { engine.togglePlay() }
                hudButton(engine.animating ? "停止" : "动画", bg: kOrange) {
                    engine.toggleAnim()
                }
                ForEach([1, 2, 4], id: \.self) { x in
                    chip("\(x)x", on: engine.mult == x, onColor: kBlue) { engine.setMult(x) }
                }
            }
            HStack(spacing: 8) {
                Text("动画时长").font(.caption).foregroundColor(.secondary)
                ForEach([20, 40, 90, 180], id: \.self) { d in
                    chip("\(d)s", on: engine.animDur == d, onColor: kOrange) {
                        engine.setDur(d)
                    }
                }
            }
            HStack(spacing: 8) {
                Text("风格").font(.caption).foregroundColor(.secondary)
                Button { showThemes = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: engine.currentTheme.dark ? "moon.fill" : "sun.max.fill")
                        Text(engine.currentTheme.label)
                    }
                    .font(.caption).foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color(engine.currentTheme.accent)).cornerRadius(6)
                }
            }
            Text(engine.info)
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(.secondary)
        }
        .padding(12)
        .background(Color(.systemBackground).opacity(0.92))
        .cornerRadius(12)
        .shadow(radius: 4)
    }

    private func hudButton(_ t: String, bg: UIColor, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.footnote.weight(.medium)).foregroundColor(.white)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(Color(bg)).cornerRadius(8)
        }
    }
    private func chip(_ t: String, on: Bool, onColor: UIColor, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.caption).foregroundColor(on ? .white : .primary)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(on ? Color(onColor) : Color(.systemGray5)).cornerRadius(6)
        }
    }
}
