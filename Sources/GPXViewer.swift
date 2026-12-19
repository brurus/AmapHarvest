import SwiftUI
import MapKit
import QuartzCore
import Combine
import UniformTypeIdentifiers

// MARK: - 屏幕物理圆角读取（私有 KVC，各机型 39~55pt 不等；读不到回退估算值）

extension UIScreen {
    /// 设备屏幕显示圆角（iPhone 15/16 Pro ≈55，标准机型 ≈47，X/mini ≈39）
    /// 三级兜底：① KVC 私有键（部分系统仍可用）② 机型标识映射表（iOS 27 已移除私有键时的主通道）
    /// ③ 按屏幕宽度启发式；SE/Home 键机型无圆角返回 0
    var displayCornerRadius: CGFloat {
        if let n = (try? value(forKey: "_displayCornerRadius")) as? CGFloat, n > 0 { return n }
        var sysinfo = utsname()
        uname(&sysinfo)
        let machine = withUnsafeBytes(of: &sysinfo.machine) { raw in
            String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
        let table: [String: CGFloat] = [
            // X / XS / 11 Pro / 12 mini / 13 mini
            "iPhone10,3": 39, "iPhone10,6": 39, "iPhone11,2": 39, "iPhone12,3": 39,
            "iPhone13,1": 39, "iPhone14,4": 39,
            // XR / XS Max / 11 / 11 Pro Max
            "iPhone11,4": 41.5, "iPhone11,6": 41.5, "iPhone11,8": 41.5,
            "iPhone12,1": 41.5, "iPhone12,5": 41.5,
            // 12 / 12 Pro / 13 / 13 Pro / 14
            "iPhone13,2": 47, "iPhone13,3": 47, "iPhone14,5": 47,
            "iPhone14,7": 47,
            // Pro Max / Plus 系
            "iPhone13,4": 48.5, "iPhone14,2": 48.5, "iPhone14,8": 48.5, "iPhone15,5": 55,
            // 14 Pro / 15 / 15 Pro / 16 / 17 全系
            "iPhone15,2": 55, "iPhone15,3": 55, "iPhone15,4": 55,
            "iPhone16,1": 55, "iPhone16,2": 55,
            "iPhone17,1": 55, "iPhone17,2": 55, "iPhone17,3": 55, "iPhone17,4": 55,
            "iPhone17,5": 55,
        ]
        if let r = table[machine] { return r }
        // 未知新机型：按逻辑宽度启发式（>=400pt 全新大屏 55；390~399 标准 47；375~389 老款 39）
        let w = UIScreen.main.bounds.width
        if w >= 400 { return 55 }
        if w >= 390 { return 47 }
        if w >= 375 { return 39 }
        return 0
    }
}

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

@MainActor
final class GPXLibrary: ObservableObject {
    @Published var files: [URL] = []
    @Published var categories: [URL: String] = [:]   // 分类预加载缓存，避免列表逐行读盘
    @Published var importedNotice: String?

    /// 允许在 View 的 @StateObject 默认初始化器（nonisolated 上下文）里构造
    nonisolated init() {}

    func refresh() {
        GPXDir.ensure()
        let parsed = ((try? FileManager.default.contentsOfDirectory(
            at: GPXDir.url, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "gpx" }
            .map { (url: $0, date: $0.trackDate) }
        let ordered = parsed.sorted { a, b in
            if a.date != b.date { return a.date > b.date }
            return (a.url.contentModDate ?? .distantPast) > (b.url.contentModDate ?? .distantPast)
        }.map { $0.url }
        files = ordered
        // 分类预加载全部走文件名前缀（零 IO，快）；文件名无前缀的极少见，交由后台补扫
        var cats: [URL: String] = [:]
        for u in ordered { if let c = URL.categoryPrefix(in: u.deletingPathExtension().lastPathComponent) { cats[u] = URL.normalizeCat(c) } }
        categories = cats
        // 对文件名无前缀的文件后台补扫内部 <name>，避免主线程逐文件读盘卡顿
        let need = ordered.filter { cats[$0] == nil }
        if !need.isEmpty {
            Task { @MainActor [weak self] in
                let extra: [URL: String] = await Task.detached(priority: .utility) {
                    var e: [URL: String] = [:]
                    for u in need { if let c = URL.categoryPrefixFromFile(u) { e[u] = URL.normalizeCat(c) } }
                    return e
                }.value
                if !extra.isEmpty { self?.categories.merge(extra) { _, new in new } }
            }
        }
    }
}

private extension URL {
    var contentModDate: Date? {
        (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
    /// 剥离类别前缀，返回纯轨迹名。兼容半角 [导航] / 全角 【导航】（导航）/ 无括号「导航 xxx」
    var strippedName: String {
        var name = deletingPathExtension().lastPathComponent
        for (o, cl) in [("[", "]"), ("【", "】"), ("（", "）")] {
            if name.hasPrefix(o), let r = name.range(of: cl) {
                let rest = String(name[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { name = rest; break }
            }
        }
        for kw in ["导航", "巡航"] {
            if name.hasPrefix(kw) {
                let rest = String(name.dropFirst(kw.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \t_-：:"))
                if !rest.isEmpty { name = rest }
                break
            }
        }
        return name
    }
    /// 类别前缀（导航/巡航/其他）：文件名前缀优先，无前缀时读 GPX 内部 <name> 兜底
    var categoryTag: String? {
        let name = deletingPathExtension().lastPathComponent
        if let c = URL.categoryPrefix(in: name) { return URL.normalizeCat(c) }
        return URL.categoryPrefixFromFile(self).map(URL.normalizeCat)
    }
    /// 标签归一化：只要含「导航/巡航」字样就归对应类，其余一律归「其他」
    static func normalizeCat(_ raw: String) -> String {
        if raw.contains("导航") { return "导航" }
        if raw.contains("巡航") { return "巡航" }
        return "其他"
    }
    /// 读文件头抓 <name>[类别] 前缀（nonisolated，供后台补扫调用）
    static func categoryPrefixFromFile(_ url: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url),
              let head = try? fh.read(upToCount: 16384),
              let text = String(data: head, encoding: .utf8) else { return nil }
        try? fh.close()
        if let ns = text.range(of: "<name>"), let ne = text.range(of: "</name>"), ns.lowerBound < ne.lowerBound {
            let inner = String(text[ns.upperBound..<ne.lowerBound])
            if let c = URL.categoryPrefix(in: inner) { return c }
        }
        return URL.categoryPrefix(in: text)
    }
    /// 从一个字符串里取首个分类前缀。兼容：
    /// 半角 [导航] / 全角 【导航】 / 全角（导航）/ 无括号开头「导航xxx」「巡航xxx」
    static func categoryPrefix(in text: String) -> String? {
        if text.contains("["), let l = text.firstIndex(of: "["), let r = text.firstIndex(of: "]"), l < r {
            let c = String(text[text.index(after: l)..<r]).trimmingCharacters(in: .whitespaces)
            if !c.isEmpty { return c }
        }
        for (o, cl) in [("【", "】"), ("（", "）")] {
            if let lr = text.range(of: o), let rr = text.range(of: cl), lr.lowerBound < rr.lowerBound {
                let c = String(text[lr.upperBound..<rr.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !c.isEmpty { return c }
            }
        }
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("导航") { return "导航" }
        if t.hasPrefix("巡航") { return "巡航" }
        return nil
    }
    /// 从文件名解析轨迹记录时间（兼容 707 拆分版与 DETAILED 版），解析不到返回 distantPast
    /// 文件名日期解析：formatter 静态缓存（DateFormatter 创建 ~0.5ms/个，
    /// 707 文件逐个 new 曾在启动主线程阻塞 0.3~0.7s——开屏卡顿主源之一）
    private static let dfFull: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH'_'mm"
        return df
    }()
    private static let dfDetailed: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd'_'HHmm"
        return df
    }()

    var trackDate: Date {
        let name = strippedName
        // 707 拆分版：2021-11-17 05_54 起点 → 终点
        if name.count >= 16, let d = Self.dfFull.date(from: String(name.prefix(16))) { return d }
        // DETAILED 版：DETAILED_20210907_1004_起点_to_终点
        if name.hasPrefix("DETAILED_"), name.count >= 22 {
            let st = name.index(name.startIndex, offsetBy: 9)
            if let d = Self.dfDetailed.date(from: String(name[st...].prefix(13))) { return d }
        }
        return .distantPast
    }
    /// 拆出起点/终点地名，兼容 707 版「yyyy-MM-dd HH_mm 起点 → 终点」与 DETAILED 版「DETAILED_日期_起点_to_终点」
    var routeEndpoints: (from: String, to: String) {
        let name = strippedName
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
    /// 按分类分好组、组内按时间倒序的列表数据
    @State private var sections: [(cat: String, files: [URL])] = []

    var body: some View {
        Group {
            if lib.files.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "map").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("还没有轨迹文件").font(.footnote).foregroundStyle(.secondary)
                    Text("把 GPX 拷进「文件」App → 我的位置 → 轨迹回放 → GPX，\n或点右上角 + 从文件里选").font(.caption2)
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            } else {
                // 分类统计条已移除（单独占一行、与分组标题重复）；分类/条数由下方 Section 标题承载
                List {
                    ForEach(sections, id: \.cat) { sec in
                        Section("\(sec.cat) · \(sec.files.count) 条") {
                            ForEach(sec.files, id: \.self) { f in
                                trackRow(f)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("轨迹回放")
        .navigationBarTitleDisplayMode(.inline)   // 标题钉在导航栏：默认 large 模式会随列表滚动下移
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showImporter = true } label: { Image(systemName: "folder.badge.plus") }
            }
        }
        .onAppear {
            lib.refresh()
            rebuildSections()
        }
        .onReceive(lib.$categories) { _ in rebuildSections() }   // 后台补扫 <name> 分类到位后重组
        .onReceive(NotificationCenter.default.publisher(for: GPXImportBus.didImport)) { _ in
            lib.refresh()
            rebuildSections()
        }
        .sheet(isPresented: $showImporter) {
            DocumentPicker { url in GPXImportBus.receive(url: url) }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(item: $viewing) { url in
            NavigationStack { GPXPlayerView(url: url) }
        }
    }

    /// 单条轨迹行：分类徽章恒显示（不明=其他），起点/终点、时间、大小
    private func trackRow(_ f: URL) -> some View {
        Button { viewing = f } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                    .foregroundStyle(Color(uiColor: AllTracksScreen.color(for: lib.categories[f] ?? f.categoryTag ?? "其他"))).padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    let cat = (lib.categories[f] ?? f.categoryTag.map(URL.normalizeCat)) ?? "其他"
                    Text(cat)
                        .font(.system(.caption2, design: .rounded)).bold()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(categoryColor(cat))
                        .clipShape(Capsule())
                    let ep = f.routeEndpoints
                    if ep.to.isEmpty {
                        Text(ep.from)
                            .font(.subheadline).lineLimit(2)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "circle.fill")
                                .font(.caption2).foregroundStyle(.green)
                                .frame(width: 14, alignment: .center)
                            Text(ep.from)
                                .font(.subheadline).lineLimit(2).foregroundStyle(.primary)
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "mappin.circle.fill")
                                .font(.caption2).foregroundStyle(.red)
                                .frame(width: 14, alignment: .center)
                            Text(ep.to)
                                .font(.subheadline).lineLimit(2).foregroundStyle(.primary)
                        }
                    }
                    Text("\(fmtDate(f)) · \(fmtSize(f))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "play.circle").foregroundStyle(.blue).padding(.top, 2)
            }
            .padding(.vertical, 2)
        }
    }

    /// 按分类分组 + 组内时间倒序；导航 → 巡航 → 其他 固定顺序
    private func rebuildSections() {
        var b: [String: [(url: URL, date: Date)]] = [:]
        for f in lib.files {
            let cat = (lib.categories[f] ?? f.categoryTag.map(URL.normalizeCat)) ?? "其他"
            b[cat, default: []].append((f, f.trackDate))   // 日期每文件只解析一次
        }
        // Schwartzian transform：先带键排序再展开。此前 sort 闭包每次比较都调 trackDate，
        // 707 条 ≈ 6500 比较 × 2 次解析 ≈ 1.3 万次文件名解析——切列表卡顿主源
        for k in b.keys { b[k]?.sort { $0.date > $1.date } }
        sections = ["导航", "巡航", "其他"].compactMap { c in
            guard let fs = b[c], !fs.isEmpty else { return nil }
            return (cat: c, files: fs.map(\.url))
        }
    }

    private func categoryColor(_ cat: String) -> Color {
        cat == "导航" ? .blue : cat == "巡航" ? .orange : Color(.systemGray)
    }

    private func fmtSize(_ u: URL) -> String {
        let b = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        return b > 1024*1024 ? String(format: "%.1f MB", Double(b)/1048576) : "\(b/1024) KB"
    }
    private static let listDateFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private func fmtDate(_ u: URL) -> String {
        let d = u.trackDate
        if d == .distantPast { return "无时间" }
        return Self.listDateFmt.string(from: d)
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

// MARK: - 回放播放器（MapKit 系统底图 + 自绘轨迹层：矢量不糊、3D 楼块、发光轨迹）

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
                    Text("解析中…").font(.footnote).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let t = selected {
                ReplayPlayer(track: t, onBack: { selected = nil }).id(t.name + "#\(t.points.count)")
            } else if tracks.count == 1 {
                ReplayPlayer(track: tracks[0], onBack: { dismiss() }).id(tracks[0].name)
            } else if tracks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 40)).foregroundStyle(.orange)
                    Text("解析失败：无法识别的轨迹格式").font(.footnote)
                    Text(diag).font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
            } else {
                // 多轨迹选择列表
                VStack(spacing: 0) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索：日期 / 地名", text: $query)
                            .textFieldStyle(.plain)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        }
                    }
                    .padding(10)
                    .background {
                        Color.clear.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    Text(diag).font(.caption2).foregroundStyle(.secondary).padding(.top, 6)
                    List(filtered, id: \.name) { t in
                        Button { selected = t } label: {
                            HStack {
                                Image(systemName: "route").foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.name).font(.subheadline).lineLimit(2)
                                    Text("\(t.points.count) 点 · \(String(format: "%.1f", t.distance/1000)) km")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "play.circle").foregroundStyle(.blue)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
        }
        .navigationTitle(selected?.name ?? (tracks.count > 1 ? "共 \(tracks.count) 条轨迹" : (tracks.first?.name ?? "轨迹")))
        .navigationBarTitleDisplayMode(.inline)
        // 回放态（多轨迹选中 or 单轨迹直开）：系统导航栏整个隐藏，标题/返回键改由 ReplayPlayer 顶部悬浮层呈现；
        // 多轨迹列表态：导航栏照常
        .toolbar((selected != nil || tracks.count == 1) ? .hidden : .visible, for: .navigationBar)
        .toolbarBackground((selected != nil || tracks.count == 1) ? .hidden : .visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if selected == nil && tracks.count > 1 {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .task {
            let u = url
            // 解析在 detached 线程做；闭包只捕获 Sendable 的 URL，
            // 回传的元组元素（[GPXTrack]/String）均已 Sendable，@State 赋值留在继承的 MainActor 上下文。
            let r = await Task.detached(priority: .userInitiated) {
                GPXImporter.parseAll(url: u)
            }.value
            tracks = r.tracks
            diag = r.diagnostic
            loading = false
        }
    }
}

// MARK: - 地图风格系统（MapKit 系统底图：标准 / 卫星混合）

/// 单套风格：系统底图类型 + 轨迹配色画法参数
/// MapKit 国内底图为 GCJ02 对齐显示，轨迹坐标直画 → 与底图贴合（同高德栅格方案）
/// - "standard" 系统标准图（矢量渲染，放大不糊，含 3D 建筑），浅底
/// - "hybrid"   卫星影像 + 地名路网注记，深底
struct ReplayStyle {
    let id: String
    let label: String
    let dark: Bool
    let isHybrid: Bool           // true=卫星影像(.hybrid)，false=标准地图(.standard)
    let accent: UIColor          // 轨迹主色 / HUD 强调色
    let halo: UIColor            // 轨迹光晕色
    let ghostColor: String       // 未走底线色

    var ghost: UIColor { UIColor(hex: ghostColor) }
}

enum ReplayStyles {
    // 标准 / 卫星两种底图共用同一套轨迹画法与配色（蓝主色 + 浅蓝光晕），观感完全一致
    static let all: [ReplayStyle] = [
        ReplayStyle(id: "standard", label: "标准地图", dark: false, isHybrid: false,
            accent: UIColor(red: 22/255, green: 119/255, blue: 255/255, alpha: 1),
            halo: UIColor(red: 79/255, green: 168/255, blue: 255/255, alpha: 1),
            ghostColor: "#1a5fb8"),
        ReplayStyle(id: "hybrid", label: "卫星影像", dark: true, isHybrid: true,
            accent: UIColor(red: 22/255, green: 119/255, blue: 255/255, alpha: 1),
            halo: UIColor(red: 79/255, green: 168/255, blue: 255/255, alpha: 1),
            ghostColor: "#1a5fb8"),
    ]

    static func theme(_ id: String) -> ReplayStyle {
        all.first { $0.id == id } ?? all[0]
    }

    /// iOS 16+ 新版底图配置（替代已废弃的 mapType/showsBuildings）。
    /// visiblePOI：要显示的兴趣点类别 id 集合；只显示集合内的，其余全部隐藏。
    static func configuration(for style: ReplayStyle, visiblePOI: Set<String>) -> MKMapConfiguration {
        let shown = POICatalog.all.filter { visiblePOI.contains($0.id) }.map { $0.category }
        let filter = shown.isEmpty ? MKPointOfInterestFilter.excludingAll
                                   : MKPointOfInterestFilter(including: shown)
        if style.isHybrid {
            let c = MKHybridMapConfiguration()
            c.pointOfInterestFilter = filter
            return c
        } else {
            let c = MKStandardMapConfiguration()
            c.pointOfInterestFilter = filter
            c.emphasisStyle = .default
            return c
        }
    }
}

/// 可逐类显隐的兴趣点清单（MapKit 唯一开放的要素级过滤；道路/铁路/建筑无此能力）
struct POIItem: Identifiable {
    let id: String
    let label: String
    let category: MKPointOfInterestCategory
}
enum POICatalog {
    static let all: [POIItem] = [
        POIItem(id: "restaurant", label: "餐饮", category: .restaurant),
        POIItem(id: "cafe",       label: "咖啡", category: .cafe),
        POIItem(id: "bakery",     label: "烘焙", category: .bakery),
        POIItem(id: "foodMarket", label: "超市", category: .foodMarket),
        POIItem(id: "gasStation", label: "加油", category: .gasStation),
        POIItem(id: "parking",    label: "停车", category: .parking),
        POIItem(id: "hotel",      label: "酒店", category: .hotel),
        POIItem(id: "hospital",   label: "医院", category: .hospital),
        POIItem(id: "pharmacy",   label: "药店", category: .pharmacy),
        POIItem(id: "atm",        label: "银行/ATM", category: .atm),
        POIItem(id: "bank",       label: "银行", category: .bank),
        POIItem(id: "school",     label: "学校", category: .school),
        POIItem(id: "park",       label: "公园", category: .park),
        POIItem(id: "museum",     label: "博物馆", category: .museum),
        POIItem(id: "cinema",     label: "影院", category: .movieTheater),
        POIItem(id: "store",      label: "商店", category: .store),
        POIItem(id: "postOffice", label: "邮局", category: .postOffice),
        POIItem(id: "restroom",   label: "公厕", category: .restroom),
    ]
    /// 默认显示：驾驶实用类，其余隐藏 → 画面干净
    static let defaultVisible: Set<String> = ["gasStation", "parking", "hospital", "pharmacy", "atm", "restroom"]
}

extension UIColor {
    convenience init(hex: String) {
        var v: UInt64 = 0
        let str = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        Scanner(string: str).scanHexInt64(&v)
        self.init(red: CGFloat((v >> 16) & 0xFF)/255,
                  green: CGFloat((v >> 8) & 0xFF)/255,
                  blue: CGFloat(v & 0xFF)/255, alpha: 1)
    }
}

private let kBlue = UIColor(red: 22/255, green: 119/255, blue: 255/255, alpha: 1)
private let kOrange = UIColor(red: 1, green: 125/255, blue: 26/255, alpha: 1)

// MARK: - 轨迹覆盖层（MapKit 自绘：一层画完全部元素）

/// 携带全部绘制状态；引擎每帧更新字段后触发 renderer 重绘
final class TraceOverlay: NSObject, MKOverlay {
    var segmentsFull: [[CLLocationCoordinate2D]] = []   // 未走幽灵线（按跳点分段，建一次后不变）
    var segmentsDone: [[CLLocationCoordinate2D]] = []   // 已走线（含车头补点）
    var doneVersion = 0                                 // 已走线版本号，renderer 据此缓存 CGPath
    var flowSegs: [[CLLocationCoordinate2D]] = []       // 流光段（空 = 隐藏）
    var pulsePhase: Double = -1                         // <0 隐藏，否则双圈呼吸相位
    var carCoord = CLLocationCoordinate2D()
    var carHeading: Double = 0                          // 地面航向（正北起顺时针）
    var mapHeading: Double = 0                          // 相机朝向，屏幕角 = carHeading - mapHeading
    var style: ReplayStyle
    let boundingMapRect: MKMapRect
    let coordinate: CLLocationCoordinate2D

    init(style: ReplayStyle, coords: [CLLocationCoordinate2D]) {
        self.style = style
        var minLat = 0.0, maxLat = 0.0, minLon = 0.0, maxLon = 0.0
        if let f = coords.first {
            minLat = f.latitude; maxLat = f.latitude
            minLon = f.longitude; maxLon = f.longitude
            for c in coords {
                minLat = min(minLat, c.latitude); maxLat = max(maxLat, c.latitude)
                minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
            }
        }
        let pSW = MKMapPoint(CLLocationCoordinate2D(latitude: minLat, longitude: minLon))
        let pNE = MKMapPoint(CLLocationCoordinate2D(latitude: maxLat, longitude: maxLon))
        boundingMapRect = MKMapRect(x: min(pSW.x, pNE.x), y: min(pSW.y, pNE.y),
                                    width: abs(pNE.x - pSW.x), height: abs(pNE.y - pSW.y))
        coordinate = CLLocationCoordinate2D(latitude: (minLat+maxLat)/2, longitude: (minLon+maxLon)/2)
    }
}

/// 统一绘制：幽灵全程线 → 已走光晕/芯线 → 流光 → 双圈波纹 → 车头光斑/圆标
/// 坐标系：context 单位 = map point，屏幕像素宽度 = 期望pt / zoomScale
final class TraceRenderer: MKOverlayPathRenderer {
    private let ov: TraceOverlay
    // 坐标只转换一次：MKMapPoint 缓存，避免每次 draw 重复把上千 CLLocationCoordinate2D 转换
    private var fullMapPts: [[MKMapPoint]] = []
    private var doneMapPts: [[MKMapPoint]] = []
    private var cachedDoneVersion = -1

    init(overlay: TraceOverlay) {
        self.ov = overlay
        super.init(overlay: overlay)
    }

    private func pt(_ c: CLLocationCoordinate2D) -> CGPoint {
        point(for: MKMapPoint(c))
    }

    private func path(ofPoints segs: [[MKMapPoint]]) -> CGMutablePath {
        let p = CGMutablePath()
        for seg in segs {
            guard seg.count >= 2 else { continue }
            p.move(to: point(for: seg[0]))
            p.addLines(between: seg.dropFirst().map { point(for: $0) })
        }
        return p
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let st = ov.style
        let zs = CGFloat(zoomScale)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        // ── 幽灵全程线（MKMapPoint 只转换一次，屏幕坐标必须每次 draw 重算：相机会转/缩放）──
        if fullMapPts.isEmpty { fullMapPts = ov.segmentsFull.map { $0.map(MKMapPoint.init) } }
        if !fullMapPts.isEmpty {
            context.addPath(path(ofPoints: fullMapPts))
            context.setStrokeColor(st.ghost.withAlphaComponent(0.28).cgColor)
            context.setLineWidth(2 / zs)
            context.strokePath()
        }
        // ── 已走线：光晕描边 + 芯线（标准/卫星统一画法）──
        if !ov.segmentsDone.isEmpty {
            if cachedDoneVersion != ov.doneVersion {
                doneMapPts = ov.segmentsDone.map { $0.map(MKMapPoint.init) }
                cachedDoneVersion = ov.doneVersion
            }
            let p = path(ofPoints: doneMapPts)
            context.addPath(p)
            context.setStrokeColor(st.halo.withAlphaComponent(0.45).cgColor)
            context.setLineWidth(9 / zs)
            context.strokePath()
            context.addPath(p)
            context.setStrokeColor(st.accent.cgColor)
            context.setLineWidth(5.5 / zs)
            context.strokePath()
        }
        // ── 流光（沿已走路线滑动的一段亮线，带光晕）──
        if !ov.flowSegs.isEmpty {
            let fp = path(ofPoints: ov.flowSegs.map { $0.map(MKMapPoint.init) })
            context.addPath(fp)
            context.setStrokeColor(st.accent.withAlphaComponent(0.35).cgColor)
            context.setLineWidth(7 / zs)
            context.strokePath()
            context.addPath(fp)
            context.setStrokeColor(st.accent.withAlphaComponent(0.9).cgColor)
            context.setLineWidth(4.5 / zs)
            context.strokePath()
        }
    }
}

/// 车头标记绘制层：尺寸固定 pt、不随地图缩放/俯仰/旋转变形。
/// 位置不再手动投影——由外层 CarAnnotationView 交给 MapKit 跟踪坐标，
/// 与底图同帧合成，拖动/缩放/相机动画期间永不闪烁、永不漂移。
@MainActor
final class CarMarkerView: UIView {
    var pulse: Double = -1          // <0 隐藏呼吸波纹
    var accent: UIColor = .systemBlue
    var halo: UIColor = .systemTeal

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let c = CGPoint(x: rect.midX, y: rect.midY)
        // 中心光斑（固定 13pt）
        ctx.setFillColor(accent.withAlphaComponent(0.4).cgColor)
        ctx.fillEllipse(in: CGRect(x: c.x-13, y: c.y-13, width: 26, height: 26))
        // 双圈呼吸波纹（固定 pt 半径，屏幕坐标下恒定）
        if pulse >= 0 {
            for off in [0.0, 0.5] {
                let ph = (pulse + off).truncatingRemainder(dividingBy: 1)
                let rr = 16 + 54 * ph
                let ro = 0.75 * pow(1 - ph, 1.6)
                let r = CGRect(x: c.x-rr, y: c.y-rr, width: 2*rr, height: 2*rr)
                ctx.setFillColor(halo.withAlphaComponent(ro).cgColor)
                ctx.fillEllipse(in: r)
                ctx.setStrokeColor(accent.withAlphaComponent(ro).cgColor)
                ctx.setLineWidth(2)
                ctx.strokeEllipse(in: r)
            }
        }
        // 白底彩边实心圆（不随航向旋转，固定 8pt）
        let cr: CGFloat = 8
        let crect = CGRect(x: c.x-cr, y: c.y-cr, width: 2*cr, height: 2*cr)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: crect)
        ctx.setStrokeColor(accent.cgColor)
        ctx.setLineWidth(3)
        ctx.strokeEllipse(in: crect)
    }
}

/// 车头标注（坐标载体）：坐标更新由 MapKit 在渲染帧内完成投影定位，
/// 替代旧的 map.convert 手动投影 + regionDidChange 手动同步（正是闪烁/漂移的根源）。
final class CarAnnotation: NSObject, MKAnnotation {
    var coordinate: CLLocationCoordinate2D
    init(coord: CLLocationCoordinate2D) {
        coordinate = coord
        super.init()
    }
}

/// 车头标注视图：固定 160×160 pt，内嵌 CarMarkerView 绘制层，不随地图缩放变形
final class CarAnnotationView: MKAnnotationView {
    let marker: CarMarkerView
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        marker = CarMarkerView(frame: CGRect(x: 0, y: 0, width: 160, height: 160))
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        bounds = CGRect(x: 0, y: 0, width: 160, height: 160)
        addSubview(marker)
        canShowCallout = false
        displayPriority = .defaultHigh
        collisionMode = .circle
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 双模式回放引擎（MapKit 系统底图 + 自绘轨迹层）：
/// - 动画：CADisplayLink 逐帧，发光轨迹按里程平滑生长 + 车头插值滑行
/// - 播放：Timer 按真实时间轴逐点步进（x1/x2/x4/x8）
/// - 轨迹层：TraceOverlay + TraceRenderer（幽灵线 → 光晕/芯线 → 流光 → 波纹 → 车头圆标）
@MainActor
final class ReplayEngine: NSObject, ObservableObject, MKMapViewDelegate {
    @Published var info = ""
    @Published var playing = false
    @Published var animating = false
    @Published var mult: Double = 1.0              // 动画/播放倍速（滑块 0.25~4x，实时生效）
    @Published var animDur = 20
    @Published var styleName = "standard"
    @Published var followSystem = true
    @Published var animPaused = false              // 动画是否处于暂停态（主播放键控制）
    @Published var curSpeedKmh: Int = -1            // 实时车速（km/h），-1 = 无数据
    @Published var visiblePOI: Set<String> = POICatalog.defaultVisible  // 显示的兴趣点类别
    @Published var showPOIPanel = false             // 要素面板展开态
    @Published var zoomLevel: Int = 1               // 动画视角档位：0=概览(×4) 1=跟随(×2,默认) 2=特写(×1.15)
    @Published var zoomCustom = false               // 用户捏合后进入自定义缩放（松手保持视野）
    @Published var animPct: Double = 0              // 动画进度 0...1（进度条驱动，逐帧发布）
    private var pinchActive = false                 // 捏合手势进行中
    private let zoomFactors: [CGFloat] = [4.0, 2.0, 1.15]
    private var systemIsDark = false

    /// @StateObject 默认初始化发生在 nonisolated 的 View 构造上下文
    nonisolated override init() { super.init() }

    private struct P {
        let coord: CLLocationCoordinate2D
        let t: Date?
        let spd: Double?
    }
    private var pts: [P] = []
    private var cum: [Double] = []
    private var total: Double = 0
    /// GPS 跳点：索引 i 表示 pts[i] 与 pts[i-1] 之间是异常瞬移，此处轨迹断开
    /// 判据用速度而非固定距离：高速导航 20s 一个采样点正常跑 500~900m，
    /// 固定 500m 阈值会把长途高速轨迹切成几百截（707 条全库实测误伤 3997 段/64 条）。
    /// 真瞬移 = 距离大且时间极短（速度 >216km/h，物理不可能），全库真跳点仅 10 段/5 条。
    private var brokenBefore: Set<Int> = []
    private static let jumpThreshold = 500.0        // 距离下限：500m 内不算
    private static let jumpSpeed = 60.0             // 速度上限：60m/s = 216km/h，超过视为瞬移
    private static let jumpFallback = 5000.0        // 无时间戳兜底：5km 以上视为瞬移

    private(set) weak var map: MKMapView?
    private var overlay: TraceOverlay?
    private var renderer: TraceRenderer?
    weak var carView: CarMarkerView?               // 车头绘制层（annotation view 内嵌，引擎只改样式/波纹）
    var carAnnotation: CarAnnotation?              // 坐标载体：拖动/缩放/相机动画时 MapKit 据此跟踪圆点
    weak var carAnnotView: CarAnnotationView?      // annotation view：动画帧手动投影中心（MapKit 不会因坐标变更自动重投影）
    var carScreen: CarMarkerView?                  // 动画态独占屏幕层：摘除 annotation 后由引擎逐帧投影，单写者无竞态
    private var lastCarCoord = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    private var lastHeading: Double = 0
    private var didInitialFit = false

    // 预计算的平滑航向（度），按里程点一一对应，避免逐帧在路口甩头
    private var smoothHeadings: [Double] = []
    // 巡航镜头基准朝向（起点→终点，环线回退正北）
    private var baseBearing: Double = 0
    private var fitCameraCenter = CLLocationCoordinate2D()
    private var fitSpanW: Double = 0      // fit 后可视宽度（map point）
    private var fitAlt: Double = 0        // fit 后相机高度（米）

    private var idx = 0
    private var doneIdx = 0
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var animElapsed: CFTimeInterval = 0    // 动画已播放时长（按倍速累加，暂停不增长）
    private var lastFrameTime: CFTimeInterval = 0  // 上一帧真实时刻，逐帧增量推进
    private var camTargetHeading: Double = 0       // 相机朝向平滑状态（转弯不瞬转）
    private var camCenter: MKMapPoint = MKMapPoint()   // 相机中心平滑跟随状态（倍速快时限速，底图跟得上）
    private var camCenterInit = false              // 相机中心是否已初始化（首帧/重启直接对齐车头）
    private var lastCamStamp: CFTimeInterval = 0   // 相机上次写入时刻（限频 20Hz）
    private var lastUIStamp: CFTimeInterval = 0    // SwiftUI 状态上次发布时刻（限频 8Hz）
    private lazy var timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    func attach(_ map: MKMapView, track: GPXTrack) {
        self.map = map
        map.delegate = self
        map.isPitchEnabled = true
        map.isRotateEnabled = true
        map.preferredConfiguration = ReplayStyles.configuration(for: ReplayStyles.theme(styleName), visiblePOI: visiblePOI)

        // MapKit 国内底图 GCJ02 对齐显示，轨迹坐标直画 → 与底图贴合
        pts = track.points.map {
            P(coord: CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon),
              t: $0.time, spd: $0.speed)
        }
        // 标记 GPS 跳点：距离 >500m 且速度 >216km/h（时间戳缺失时 5km 兜底），
        // 用于分段绘制与里程归零；高速长途正常行驶（大距离+合理时间）不断开
        brokenBefore = []
        if pts.count > 1 {
            for i in 1..<pts.count {
                let step = hav(pts[i-1].coord, pts[i].coord)
                guard step > Self.jumpThreshold else { continue }
                let isJump: Bool
                if let t0 = pts[i-1].t, let t1 = pts[i].t {
                    let dt = t1.timeIntervalSince(t0)
                    isJump = dt > 0 ? (step / dt > Self.jumpSpeed) : (step > Self.jumpFallback)
                } else {
                    isJump = step > Self.jumpFallback
                }
                if isJump { brokenBefore.insert(i) }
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
        // 时长随轨迹长度自适应：短轨迹 10s 不拖沓，中轨迹 20s，长轨迹 40s（手动档位仍可覆盖）
        animDur = total < 3 ? 10 : (total < 8 ? 20 : 40)

        // 预计算每个点的平滑航向：取前后 ~120m 路段方向加权平均，路口转弯成弧不跳变
        precomputeHeadings()
        baseBearing = calcBaseBearing()

        idx = 0
        // 静态默认展示全程实线轨迹；点动画时 resetAll 归零重新生长
        doneIdx = pts.count > 1 ? pts.count - 1 : 0
        lastCarCoord = pts.last?.coord ?? CLLocationCoordinate2D()
        info = "\(pts.count) 点 · 全程 \(fmt(total))"
        didInitialFit = false
        rebuildOverlay()   // 建覆盖层挂到地图，完成后异步 fit
        // 注意：此处不能 fitAll —— view 尚未布局，算出的 bounds 会失真
    }

    /// 重建轨迹覆盖层（attach / 复位后调用）
    private func rebuildOverlay() {
        guard let map = map else { return }
        if let old = overlay { map.removeOverlay(old) }
        let ov = TraceOverlay(style: ReplayStyles.theme(styleName), coords: pts.map { $0.coord })
        ov.segmentsFull = pts.count > 1 ? segmentCoords(upTo: pts.count - 1, appendCar: false) : []
        ov.carCoord = lastCarCoord
        overlay = ov
        map.addOverlay(ov, level: .aboveLabels)
        pushOverlay()
        scheduleInitialFit()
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
        let pSW = MKMapPoint(CLLocationCoordinate2D(latitude: minLat, longitude: minLon))
        let pNE = MKMapPoint(CLLocationCoordinate2D(latitude: maxLat, longitude: maxLon))
        let rect = MKMapRect(x: min(pSW.x, pNE.x), y: min(pSW.y, pNE.y),
                             width: abs(pNE.x - pSW.x), height: abs(pNE.y - pSW.y))
        // HUD 现在三行（播放/倍速 + 时长 + 风格 + 状态），底部留出约 140pt 即可；
        // 之前 230pt 在竖向小屏上会把可视区挤没，导致轨迹被缩成一个点。
        let pad = UIEdgeInsets(top: 40, left: 28, bottom: 140, right: 28)
        map.setVisibleMapRect(rect, edgePadding: pad, animated: false)
        // 记录全景镜头参数（可视宽度 + 相机高度），巡航/收尾按比例推拉，收尾与拉高末态一致不跳变
        fitCameraCenter = CLLocationCoordinate2D(latitude: (minLat+maxLat)/2, longitude: (minLon+maxLon)/2)
        fitSpanW = map.visibleMapRect.size.width
        fitAlt = map.camera.centerCoordinateDistance   // = fromDistance 同义量纲（pitch 0 时与 altitude 相等），非弃用
        syncCarView(pulse: overlay?.pulsePhase ?? -1)
    }

    /// 首次 fit 延后到 style 加载 + view 布局完成后，避免零尺寸下算出错误缩放
    private func scheduleInitialFit() {
        guard !didInitialFit else { return }
        didInitialFit = true
        Task { @MainActor [weak self] in
            guard let self = self, let map = self.map else { return }
            if map.bounds.width < 1 || map.bounds.height < 1 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                self.fitAll()
            } else {
                self.fitAll()
            }
        }
    }

    // MARK: 图层装配
    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        if let o = overlay as? TraceOverlay {
            let r = TraceRenderer(overlay: o)
            self.renderer = r
            return r
        }
        return MKOverlayRenderer(overlay: overlay)
    }

    /// 车头标注视图出列：坐标真值 + 动画帧手动投影双通道，regionDidChange 无需参与
    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        guard annotation is CarAnnotation else { return nil }
        let v = mapView.dequeueReusableAnnotationView(withIdentifier: "car") as? CarAnnotationView
            ?? CarAnnotationView(annotation: annotation, reuseIdentifier: "car")
        v.annotation = annotation
        carAnnotView = v
        if v.marker !== carView { carView = v.marker }
        return v
    }

    /// 动画暂停态兜底：屏幕层不走 displayLink，用户拖动/缩放地图时圆点会停在旧屏幕坐标——
    /// 区域变化结束（手势结束/惯性停）后重新投影一次，钉回地面坐标。
    func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
        if animating && animPaused { syncCarView(pulse: carScreen?.pulse ?? -1) }
    }

    // MARK: 形状构造
    /// 把 [0...end] 的点按跳点切成若干连续坐标段（跳点处断开，不画穿城斜线）
    private func segmentCoords(upTo end: Int, appendCar: Bool) -> [[CLLocationCoordinate2D]] {
        guard pts.count > 1, end >= 1 else { return [] }
        let limit = min(end, pts.count - 1)
        var segs: [[CLLocationCoordinate2D]] = []
        var cur: [CLLocationCoordinate2D] = [pts[0].coord]
        for i in 1...limit {
            if brokenBefore.contains(i) {
                if cur.count >= 2 { segs.append(cur) }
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
        if cur.count >= 2 { segs.append(cur) }
        return segs
    }
    /// 把当前全部绘制状态写进覆盖层并重绘（只重绘可视区域，动画帧不整屏刷）
    private func pushOverlay() {
        guard let ov = overlay else { return }
        // 全程线只在 attach 时构造一次：转弯卡顿主因就是这里每帧重建全程 4510 点坐标数组
        ov.segmentsDone = (doneIdx >= 1 && pts.count > 1) ? segmentCoords(upTo: doneIdx, appendCar: true) : []
        ov.doneVersion += 1
        ov.carCoord = lastCarCoord
        ov.carHeading = lastHeading
        ov.mapHeading = map?.camera.heading ?? 0
        ov.style = ReplayStyles.theme(styleName)
        if let m = map {
            let vis = m.visibleMapRect.intersection(ov.boundingMapRect)
            renderer?.setNeedsDisplay(vis.isNull ? m.visibleMapRect : vis)
        } else {
            renderer?.setNeedsDisplay()
        }
    }

    /// 车头定位模式切换：动画态与静态态各留唯一写入者，杜绝双写竞态。
    /// 动画错位根因：动画帧里既改 annotation.coordinate 又手动写 view.center——
    /// MapKit 在相机变化后按它自己的渲染节拍异步重投影 annotation（可能用上一帧相机），
    /// 和我们的手动投影交替覆盖 → 圆点在两个位置间跳 → 错位。
    /// 动画态：摘除 annotation，独立屏幕层 + map.convert 单写者（CATransaction 禁隐式动画）；
    /// 静态态：恢复 annotation，MapKit 同帧合成（拖动/缩放钉死地面坐标，无漂移）。
    private func useScreenCar() {
        guard let map = map else { return }
        if let ann = carAnnotation { map.removeAnnotation(ann) }
        if carScreen == nil {
            let v = CarMarkerView(frame: CGRect(x: 0, y: 0, width: 160, height: 160))
            map.addSubview(v)
            carScreen = v
        }
        carView = carScreen
    }
    private func useAnnotationCar() {
        guard let map = map else { return }
        carScreen?.removeFromSuperview()
        carScreen = nil
        if let ann = carAnnotation, map.view(for: ann) == nil { map.addAnnotation(ann) }
        carView = carAnnotView?.marker
    }

    /// 车头定位（按模式单写者）：
    /// 动画态 → 独立屏幕层逐帧投影（annotation 已摘除，MapKit 不再异步抢写 center）；
    /// 静态态 → annotation.coordinate = 地面真值，MapKit 同帧跟踪（拖动/缩放无漂移）。
    /// 中心变更包在 CATransaction（禁用隐式动画）里，闪烁根源消除。
    private func syncCarView(pulse: Double) {
        let st = ReplayStyles.theme(styleName)
        // 自定义缩放态：圆点已切回 annotation，走地面坐标通道（MapKit 同帧投影，
        // 缩放/平移时钉死轨迹跟随地图）；屏幕层只在引擎驱动相机的动画态用。
        if animating && !zoomCustom {
            if let map = map, let sl = carScreen {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                sl.center = map.convert(lastCarCoord, toPointTo: map)
                CATransaction.commit()
                sl.accent = st.accent
                sl.halo = st.halo
                sl.pulse = pulse
                sl.setNeedsDisplay()
            }
        } else {
            carAnnotation?.coordinate = lastCarCoord
            guard let cv = carView else { return }
            cv.accent = st.accent
            cv.halo = st.halo
            cv.pulse = pulse
            cv.setNeedsDisplay()
        }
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

    /// 流光段坐标（沿已走路线滑动的一段亮线，按跳点分段；空 = 隐藏）
    private func flowCoords(_ t: Double, km: Double) -> [[CLLocationCoordinate2D]] {
        // 流光固定短长度（300m~1.2km）：原 total*0.05 在 800km 长途上算出 40km 超长流光，
        // 两段 offset 叠加后看起来像第二条平行轨迹（短轨迹时长度正常故此前未暴露）
        let flowLen = min(max(300.0, total*0.006), 1200.0)
        guard km > flowLen*0.6, total > 0 else { return [] }
        var segs: [[CLLocationCoordinate2D]] = []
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
                        if cs.count >= 2 { segs.append(cs) }
                        cs = []
                    }
                    cs.append(coordAt(dd)); lastI = ii
                }
                if cs.count >= 2 { segs.append(cs) }
            }
        }
        return segs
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

    /// 实时车速 km/h：优先 GPX `<speed>`（m/s，高德源数据 km/h 换算存储）；
    /// 缺失时用邻点距离/时间实测兜底；跳点段速度归零（瞬移不算车速）
    private func speedAt(_ i: Int) -> Int {
        guard i >= 0, i < pts.count else { return -1 }
        if let s = pts[i].spd { return Int((s * 3.6).rounded()) }
        guard i > 0, !brokenBefore.contains(i),
              let t0 = pts[i-1].t, let t1 = pts[i].t else { return -1 }
        let dt = t1.timeIntervalSince(t0)
        guard dt > 0.2 else { return -1 }
        let v = hav(pts[i-1].coord, pts[i].coord) / dt * 3.6
        return Int(v.rounded())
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
    /// 主播放键统一入口：动画中 → 暂停/继续动画（不重置进度）；否则 → 普通时间轴播放/暂停
    func togglePrimary() {
        if animating { toggleAnimPause() } else { togglePlay() }
    }
    private func toggleAnimPause() {
        if animPaused {
            animPaused = false
            lastFrameTime = CACurrentMediaTime()
            displayLink?.invalidate()
            displayLink = CADisplayLink(target: self, selector: #selector(animFrame))
            // 显式声明高帧率区间：ProMotion(120Hz) 设备跑满 120fps，普通屏自动回落 60
            displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            displayLink?.add(to: .main, forMode: .common)
        } else {
            animPaused = true
            displayLink?.invalidate(); displayLink = nil
        }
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
        curSpeedKmh = speedAt(0)
        pushOverlay()
        syncCarView(pulse: -1)
    }
    private func schedule() {
        timer?.invalidate()
        guard playing, idx < pts.count else { return }
        timer = Timer.scheduledTimer(withTimeInterval: segMs(idx) / 1000 / mult, repeats: false) {
            [weak self] _ in
            Task { @MainActor in self?.step() }   // Timer 回调非隔离，显式切回 MainActor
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
        curSpeedKmh = speedAt(idx)
        if idx > 0 && !brokenBefore.contains(idx) {
            lastHeading = headingDeg(pts[idx-1].coord, pts[idx].coord)
        }
        pushOverlay()
        syncCarView(pulse: -1)
        playInfo()
        schedule()
    }
    func setMult(_ x: Double) {
        mult = x
        if playing { schedule() }       // 普通播放重排下一步；动画逐帧读 mult，零重启
    }

    // MARK: 动画（发光线平滑生长）
    func toggleAnim() {
        animating ? stopAnim() : startAnim()
    }

    /// 视角档位：切回预设缩放（清除捏合自定义态，引擎重新接管相机）
    func setZoomLevel(_ i: Int) {
        zoomLevel = i
        zoomCustom = false
        pinchActive = false
        // 退出自定义：相机重新由引擎驱动，下一帧必须对齐车头当前位置（否则从用户捏合的旧中心跳变）
        camCenterInit = false
        if animating { useScreenCar() }
    }

    /// 捏合手势回调：自定义态把相机完全交还 MapKit 原生手势（放大/缩小/平移/旋转都自由）。
    /// 旧实现每帧仍 setCamera 把 distance 读回钳位重写 → 打断捏合手势（放大回弹、只剩缩小有效），
    /// 且圆点走屏幕层 subview 不随 MapKit 相机变换 → 缩放时圆点钉在屏幕上不跟地图。
    /// 现在：引擎停止 setCamera；圆点切回 annotation 由 MapKit 按地面坐标同帧投影，缩放/平移钉死轨迹。
    func notifyPinch(active: Bool) {
        if active {
            guard !pinchActive else { return }   // .changed 每帧重复触发，只切一次
            pinchActive = true
            zoomCustom = true
            useAnnotationCar()
        } else {
            pinchActive = false
        }
    }

    private func startAnim() {
        pause()
        resetAll()
        animating = true
        animPaused = false
        animElapsed = 0
        lastFrameTime = CACurrentMediaTime()
        camTargetHeading = baseBearing
        camCenterInit = false
        lastCamStamp = 0
        didFitBack = false
        // 重播恢复默认视角：清除上一次捏合遗留的自定义缩放态，
        // 否则引擎永远走「只跟中心/俯角、距离交还用户」分支，预设档位失效
        zoomCustom = false
        pinchActive = false
        useScreenCar()          // 摘 annotation → 屏幕层单写者（错位根修）
        displayLink?.invalidate()
        displayLink = CADisplayLink(target: self, selector: #selector(animFrame))
        // 显式声明高帧率区间：ProMotion(120Hz) 设备跑满 120fps，普通屏自动回落 60
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        displayLink?.add(to: .main, forMode: .common)
    }
    func stopAnim() {
        animating = false
        animPaused = false
        animElapsed = 0
        animPct = 0
        displayLink?.invalidate(); displayLink = nil
        useAnnotationCar()      // 恢复 annotation：MapKit 全权跟踪静态/手势态
    }
    func setDur(_ d: Int) {
        animDur = d
        if animating { stopAnim(); startAnim() }   // 换时长重放
    }
    /// 滑杆实时调时长：animDur 逐帧读取，拖动即时生效，不重置进度、不重启动画
    func setDurLive(_ d: Int) {
        animDur = max(5, d)
    }

    /// 进度条拖动跳转：直接改时钟，镜头中心瞬移贴车头（camCenterInit 复位），
    /// 拉高标记复位保证回跳后收尾仍正常；暂停态手动渲染一帧即时出画
    func seekAnim(_ fraction: Double) {
        guard animating, !pts.isEmpty else { return }
        let f = min(max(fraction, 0), 0.999)
        animElapsed = Double(animDur) * f
        lastFrameTime = CACurrentMediaTime()
        camCenterInit = false
        didFitBack = false
        if animPaused { animFrame() }
    }
    func setStyle(_ name: String) {
        guard name != styleName else { return }
        styleName = name
        map?.preferredConfiguration = ReplayStyles.configuration(for: ReplayStyles.theme(name), visiblePOI: visiblePOI)
        overlay?.style = ReplayStyles.theme(name)
        renderer?.setNeedsDisplay()
    }
    /// 切换某类兴趣点显隐（选中=显示，取消=隐藏），实时重建底图配置
    func togglePOI(_ id: String) {
        if visiblePOI.contains(id) { visiblePOI.remove(id) } else { visiblePOI.insert(id) }
        applyPOIFilter()
    }
    func setAllPOI(_ on: Bool) {
        visiblePOI = on ? Set(POICatalog.all.map { $0.id }) : []
        applyPOIFilter()
    }
    private func applyPOIFilter() {
        map?.preferredConfiguration = ReplayStyles.configuration(for: ReplayStyles.theme(styleName), visiblePOI: visiblePOI)
    }
    /// 用户手动选风格：深浅模式统一生效，并关闭"跟随系统"防止深浅切换时被覆盖
    func selectStyle(_ name: String) {
        followSystem = false
        setStyle(name)
    }
    /// 系统深浅模式变化：跟随开启时两种模式都回到标准地图
    func applySystemMode(_ dark: Bool) {
        systemIsDark = dark
        guard followSystem else { return }
        setStyle("standard")
    }
    /// 开关"跟随系统"，打开时统一回标准地图（深浅一致）
    func setFollowSystem(_ on: Bool) {
        followSystem = on
        if on { setStyle("standard") }
    }
    @objc private func animFrame() {
        guard animating, !pts.isEmpty else { return }
        // 逐帧增量时钟：倍速直接乘进时间增量，滑块随时拖动即时生效、不重启动画；
        // 暂停只停 displayLink，animElapsed 保持 → 继续时从原进度接着走
        let now = CACurrentMediaTime()
        if lastFrameTime == 0 { lastFrameTime = now }
        let dt = min(max(now - lastFrameTime, 0), 0.05)   // 单帧上限 50ms（切后台回来不跳帧）
        animElapsed += dt * mult
        lastFrameTime = now
        let t = animElapsed
        let dur = Double(animDur)

        // ── 三段式时间轴 ──
        let introEnd = min(1.05, dur*0.12)              // 镜头俯冲进入
        let travelStart = min(0.55, dur*0.07)
        let pullStart = dur * 0.82                       // 开始拉高
        let pullEnd = dur

        // 高德 MoveAnimation 默认 Linear 匀速推进（easing||"Linear"）：
        // 丝滑感来自拐角贝塞尔弧线 + 车头朝向跟随，而非加减速；起止各 4% 用短缓动避免瞬间猛冲
        let u = min(max((t-travelStart)/(pullStart-travelStart), 0), 1)
        let progress = u < 0.04 ? gaEase(u/0.04)*0.04
                     : u > 0.96 ? 0.96 + gaEase((u-0.96)/0.04)*0.04
                     : u
        let km = progress * total

        let i = idxAtDist(km)
        let coord = coordAt(km)
        doneIdx = min(i, pts.count-1)
        lastCarCoord = coord
        lastHeading = headingAt(i)

        // ── 车头双圈呼吸波纹 + 轨迹流光 ──
        overlay?.pulsePhase = t / 1.1
        overlay?.flowSegs = flowCoords(t, km: km)
        pushOverlay()

        // ── 镜头贴地飞行（MapKit：可视宽度驱动缩放，相机距离随宽度线性推拉）──
        // 巡航：pitch 35° 俯视、可视宽度 = fit×4（约 -2 zoom，封顶 zoom15 等效）、bearing 跟随平滑航向；
        // 收尾：pull 缓动拉高回全景（pitch 30°、宽度/距离回到 fit、bearing 回基准）。
        // 自定义态（zoomCustom）：相机完全交还 MapKit 原生手势，引擎一个相机参数都不写——
        // 否则每帧 setCamera 既打断捏合（放大回弹）又与手势争夺相机，圆点/视野都错乱。
        if let map = map, !zoomCustom {
            let introK = easeOutCubic(min(t/introEnd, 1))             // 0→1 俯冲进入
            let pullK = easeInOutCubic(min(max((t-pullStart)/(pullEnd-pullStart),0),1)) // 0→1 拉高
            // 高速系数：倍速 2x 以内不补偿；4x 时为 1，用于视野/前视/平滑的强度调节
            let speedK = min(max((mult - 2) / 2, 0), 1)

            // ① bearing 平滑：时间常数随倍速放大（0.35s → 最多 0.70s），转弯不瞬转、少触发整图重投影
            let carHdg = lastHeading
            let bearingTau = 0.35 * (1 + speedK)
            let alpha = min(1, dt / bearingTau)
            camTargetHeading = camTargetHeading + wrap180(carHdg - camTargetHeading) * alpha
            let followBearing = baseBearing + wrap180(camTargetHeading - baseBearing) * 0.75
            let cruiseBearing = baseBearing - 35 + wrap180(followBearing - (baseBearing-35)) * introK
            let bearing = cruiseBearing + wrap180(baseBearing - cruiseBearing) * pullK
            let cruisePitch = 35.0
            let pitch = (18 + (cruisePitch-18)*introK) + (30-cruisePitch)*pullK

            // ② 视野缩放：预设档位驱动，捏合后视野交还用户（每帧读当前相机高度，只写中心/朝向/俯角不写距离）
            //    概览×4 单屏覆盖更多已缓存区域，降低新瓦片进入频率（4x 倍速时 ×1.30 补偿）
            let worldW = MKMapRect.world.size.width
            let visW: Double, dist: CGFloat
            if zoomCustom || pinchActive {
                // 捏合自定义：读/写都用 centerCoordinateDistance（= fromDistance 同义量纲）。
                // 不能用 altitude——altitude = distance × cos(pitch)（Apple 文档明示），
                // pitch 35° 下读高度写距离每帧 ×0.82 连乘塌缩，镜头被吸到最小高度后钳死：
                // 表现为「只能缩小不能放大、重播也不恢复」
                let d = min(max(map.camera.centerCoordinateDistance, fitAlt * 0.5), fitAlt * 6.0)
                dist = CGFloat(d)
                visW = fitSpanW * d / max(fitAlt, 1e-9)
            } else {
                let factor = Double(zoomFactors[min(zoomLevel, zoomFactors.count - 1)])
                // 封顶只防"缩到世界级"误操作：2^8=256 → worldW/256≈156km。
                // 旧值 worldW/32768(zoom15≈1.2km) 太低：轨迹 fitSpanW 本身就近 1km，
                // 概览×4 / 跟随×2 / 特写×1.15 全被压到同一个封顶 → 三档视觉完全一样（重复）。
                let cruiseW = min(fitSpanW * factor * (1 + speedK * 0.30), worldW / 256.0)
                visW = cruiseW + (fitSpanW - cruiseW) * pullK
                dist = fitAlt * visW / max(fitSpanW, 1e-9)
            }

            // ③ 前视随倍速放大（4x 时 ×2.2）：相机中心限速跟随的滞后由前视补偿，车头不跑出视野
            let zoomEquiv = log2(worldW / max(visW, 1e-9))
            let lookAhead = 70.0 * pow(2, 15.0 - zoomEquiv) * (1 + speedK * 1.2)
            let target = MKMapPoint(coordAhead(coord, bearingDeg: camTargetHeading, meters: lookAhead))

            // ④ 相机中心平滑跟随 + 每帧位移硬上限：倍速再快，地图平移速率也被限住，底图加载跟得上
            //   一阶跟随时间常数 0.30s → 稳态滞后 ≈ 车速×0.30，由 ③ 的前视补偿抵消
            //   硬上限 = 可视宽度 25%：正常推进远达不到，仅防切后台/异常跳变导致的整屏重投影
            if !camCenterInit {
                camCenter = target
                camCenterInit = true
            } else {
                let a = min(1, dt / 0.30)
                var nx = camCenter.x + (target.x - camCenter.x) * a
                var ny = camCenter.y + (target.y - camCenter.y) * a
                let dx = nx - camCenter.x, dy = ny - camCenter.y
                let step = hypot(dx, dy)
                let maxStep = visW * 0.25
                if step > maxStep {
                    nx = camCenter.x + dx / step * maxStep
                    ny = camCenter.y + dy / step * maxStep
                }
                camCenter = MKMapPoint(x: nx, y: ny)
            }
            let cam = MKMapCamera(lookingAtCenter: camCenter.coordinate, fromDistance: dist,
                                  pitch: CGFloat(pitch), heading: CGFloat(bearing))
            // ⑤ 相机限频 20Hz → 60Hz：120Hz 屏上 20Hz 会让镜头滞后车头 6 帧、台阶感明显；
            //   提到 60Hz（每 2 帧一次）镜头紧跟车头，重投影开销可控；终点拉高段 pullK>=1 绕过限频逐帧贴合
            if now - lastCamStamp >= 1.0/60 || pullK >= 1 {
                map.setCamera(cam, animated: false)
                lastCamStamp = now
            }
            // 收尾末尾恢复全景
            if pullK >= 1 && !didFitBack {
                didFitBack = true
                fitAll()
            }
        }
        // 车头标记走独立屏幕层：相机更新后再 convert，与底图/轨迹共用当前投影，逐帧只重绘小视图
        syncCarView(pulse: t / 1.1)

        // UI 发布限频 8Hz：animPct/curSpeedKmh/info 每 0.12s 才发布一次。
        // 若逐帧发布（60Hz），整个回放页 body 每帧重算——展开层玻璃与胶囊按钮被
        // 反复重建，点击/拖动手势被打断（表现为要点好几次才生效）；
        // 相机、车头、轨迹渲染不走 @Published，仍逐帧，流畅度不受影响
        if now - lastUIStamp >= 0.12 || t >= dur {
            animPct = min(max(t / dur, 0), 1)
            curSpeedKmh = speedAt(min(i, pts.count-1))
            info = "动画 \(Int(progress*100))% · \(fmt(km)) / \(fmt(total))" + timeStr(min(i, pts.count-1))
            lastUIStamp = now
        }
        if t >= dur {
            stopAnim()
            animPct = 1
            doneIdx = pts.count-1
            lastCarCoord = pts[pts.count-1].coord
            overlay?.pulsePhase = -1
            overlay?.flowSegs = []
            pushOverlay()
            syncCarView(pulse: -1)
            if let map = map {
                // 收尾相机参数与拉高结束态完全一致（中心/距离/俯角/朝向），无跳变
                let cam = MKMapCamera(lookingAtCenter: fitCameraCenter, fromDistance: fitAlt,
                                      pitch: 30, heading: CGFloat(baseBearing))
                map.setCamera(cam, animated: true)
            }
            info = "动画完成 · 全程 \(fmt(total))"
        }
    }

    /// 沿方位角偏移坐标（look-ahead 镜头用）
    private func coordAhead(_ c: CLLocationCoordinate2D, bearingDeg: Double, meters: Double) -> CLLocationCoordinate2D {
        let rad = bearingDeg * .pi / 180
        let dLat = meters * cos(rad) / 111320.0
        let dLon = meters * sin(rad) / (111320.0 * max(cos(c.latitude * .pi / 180), 0.1))
        return CLLocationCoordinate2D(latitude: c.latitude + dLat, longitude: c.longitude + dLon)
    }

    private var didFitBack = false
    private func easeOutCubic(_ x: Double) -> Double { 1 - pow(1-x, 3) }
    private func easeInOutCubic(_ x: Double) -> Double {
        x < 0.5 ? 4*x*x*x : 1 - pow(-2*x+2, 3)/2
    }
}

/// MapKit 地图宿主
struct MapViewHost: UIViewRepresentable {
    @ObservedObject var engine: ReplayEngine
    let track: GPXTrack

    @MainActor final class PinchBridge: NSObject {
        let engine: ReplayEngine
        init(engine: ReplayEngine) { self.engine = engine }
        // UIPinchGestureRecognizer 回调固定在主线程；@MainActor 声明使 Swift 6 隔离检查通过
        @objc func onPinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began, .changed: engine.notifyPinch(active: true)
            case .ended, .cancelled, .failed: engine.notifyPinch(active: false)
            default: break
            }
        }
    }

    func makeCoordinator() -> PinchBridge { PinchBridge(engine: engine) }

    func makeUIView(context: Context) -> MKMapView {
        let m = MKMapView()
        m.showsScale = false
        m.showsCompass = false   // 原生指南针钉在地图右上角、尺寸固定不可调，改用 MKCompassButton 由布局层统一排布
        // 车头标记 = MKAnnotation + 固定 160×160 pt 视图：
        // MapKit 逐帧跟踪坐标（拖动/缩放/相机动画同帧渲染，钉死地面坐标无闪烁），
        // 固定 pt 尺寸 → 不随缩放/俯仰变形
        let car = CarAnnotation(coord: CLLocationCoordinate2D(latitude: 0, longitude: 0))
        m.addAnnotation(car)
        m.register(CarAnnotationView.self, forAnnotationViewWithReuseIdentifier: "car")
        engine.carAnnotation = car
        engine.attach(m, track: track)
        // 播放中捏合缩放：手势期间引擎让出相机距离写入权，只跟中心/朝向/俯角
        m.addGestureRecognizer(UIPinchGestureRecognizer(
            target: context.coordinator, action: #selector(PinchBridge.onPinch(_:))))
        return m
    }
    func updateUIView(_: MKMapView, context: Context) {}
}

/// 官方指南针按钮（MKCompassButton）：自带原生液态玻璃底（iOS 26+），外面不能再套玻璃——
/// 双层玻璃就是"两层"的病根；尺寸用默认大小，外框只做承载并透传按钮固有尺寸给 SwiftUI
struct CompassHost: UIViewRepresentable {
    let engine: ReplayEngine

    final class HostView: UIView {
        override var intrinsicContentSize: CGSize {
            subviews.first?.intrinsicContentSize ?? super.intrinsicContentSize
        }
    }

    func makeUIView(context: Context) -> HostView {
        let host = HostView()
        host.backgroundColor = .clear
        rebuild(in: host)
        return host
    }
    func updateUIView(_ host: HostView, context: Context) {
        rebuild(in: host)
    }
    private func rebuild(in host: HostView) {
        guard let m = engine.map, host.subviews.isEmpty else { return }
        let btn = MKCompassButton(mapView: m)
        btn.compassVisibility = .visible
        btn.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(btn)
        NSLayoutConstraint.activate([
            btn.topAnchor.constraint(equalTo: host.topAnchor),
            btn.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            btn.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            btn.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        ])
        host.invalidateIntrinsicContentSize()
    }
}

/// 风格选择：标准地图 / 卫星影像
/// 回放页：地图 + HUD
struct ReplayPlayer: View {
    let track: GPXTrack
    var onBack: (() -> Void)? = nil
    @StateObject private var engine = ReplayEngine()
    @Environment(\.colorScheme) private var colorScheme
    @State private var expanded = false            // 面板展开态：收起=高德式主控条，展开=全部调节项
    @State private var scrubbing = false           // 进度条拖动中（拖动显示本地值，松手才 seek）
    @State private var scrubPct = 0.0

    private var isRunning: Bool { engine.animating ? !engine.animPaused : engine.playing }

    var body: some View {
        ZStack(alignment: .bottom) {
            MapViewHost(engine: engine, track: track).ignoresSafeArea()
            hud.padding(.horizontal, 14).padding(.bottom, 26)
        }
        // 顶部悬浮条走单一 safeAreaInset：自动落在状态栏/灵动岛下方（Liquid Glass 规范）。
        // 只能有一个 .top inset——两个叠加时后应用的会跑到更外侧（更靠上），
        // 速度卡曾被顶到标题栏上方贴状态栏、压住指南针。速度卡改为标题栏同一容器内的
        // 浮动 overlay（offset 不占布局高度），落在标题行下方右侧，不挤压地图也不压指南针。
        .safeAreaInset(edge: .top, spacing: 16) {
            ZStack(alignment: .top) {
                titleBar
                speedOverlay
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: engine.animating || engine.playing)
        .onAppear { engine.applySystemMode(colorScheme == .dark) }
        .onChange(of: colorScheme) { scheme in engine.applySystemMode(scheme == .dark) }
    }

    // 速度卡：叠在标题栏容器内、浮动到标题行下方右侧（offset 54 = 标题行46 + 间隙8）
    private var speedOverlay: some View {
        HStack {
            Spacer()
            if (engine.animating || engine.playing), engine.curSpeedKmh >= 0 {
                SpeedCard(kmh: engine.curSpeedKmh)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .padding(.trailing, 12)
        .offset(y: 54)
    }

    // ── 顶部悬浮标题栏：玻璃返回圆钮 + 分类色点胶囊标题（替代系统导航栏）──
    private var titleBar: some View {
        HStack(spacing: 10) {
            if let onBack {
                Button { onBack() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                // 玻璃必须套在 Button 外层（容器），不能套在 label 里——
                // glassEffect 在 label 内部时效果视图叠在图标上方参与命中测试，
                // 点击被玻璃层吞掉（返回键无效的病根）；外层套法玻璃在按钮下层，触摸直达手势
                .glassEffect(.regular, in: Circle())
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
            Spacer()
            titlePill
            Spacer()
            // 右侧：指南针与返回键同一水平线（44×44 同尺寸，原生自带玻璃底不套外圈）
            CompassHost(engine: engine)
                .frame(width: 44, height: 44)
        }
        .padding(.horizontal, 12)
        .padding(.top, 2)   // 垂直位置由 safeAreaInset 管理（状态栏/灵动岛下方），这里只留呼吸空隙
    }

    private var titlePill: some View {
        HStack(spacing: 7) {
            Circle().fill(catColor).frame(width: 7, height: 7)
            Text(metaLine)
                .font(.system(.footnote, design: .monospaced).weight(.semibold))
                .monospacedDigit()
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .glassEffect(.regular, in: Capsule())
        .overlay(Capsule().strokeBorder(catColor.opacity(0.35), lineWidth: 1))
    }

    /// 第 3 行：起止时间取轨迹点真实时间戳；缺时间戳时回退文件名里的出发时刻
    private var metaLine: String {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        var parts: [String] = []
        let ts = track.points.compactMap(\.time)
        if let f = ts.first, let l = ts.last {
            parts.append("\(df.string(from: f)) → \(df.string(from: l))")
        } else if let r = track.name.range(of: #"(\d{2})_(\d{2})"#, options: .regularExpression) {
            parts.append(track.name[r].replacingOccurrences(of: "_", with: ":") + " 起")
        }
        parts.append(String(format: "%.1f", track.distance / 1000) + " km")
        return parts.joined(separator: " · ")
    }

    private var catColor: Color {
        if track.name.hasPrefix("[导航]") { return Color(UIColor(hex: "#0061F2")) }
        if track.name.hasPrefix("[巡航]") { return Color(UIColor(hex: "#ED6605")) }
        if track.name.hasPrefix("[其他]") { return Color(UIColor(hex: "#8C3DD1")) }
        return Color(.systemGray)
    }

    private var cleanName: String {
        var n = track.name
        if let r = n.range(of: #"^\[[^\]]+\]"#, options: .regularExpression) { n.removeSubrange(r) }
        if n.hasSuffix(".gpx") { n.removeLast(4) }
        return n
    }

    private var hud: some View {
        // Liquid Glass 原生形态：展开层与主控条各自独立成玻璃形状；
        // 用普通 .regular（不用 .interactive()）：interactive 的玻璃层自己参与命中测试并渲染
        // 按压高光——按下时会出现与玻璃边框错位的阴影、且首触被玻璃层吞掉（按钮要按 2~3 次才生效）；
        // 普通 .regular 是纯背景效果，按钮走 SwiftUI 原生命中，触控一次即达、无按压阴影
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 10) {
                if expanded {
                    detailPanel
                        .padding(12)
                        .padding(.horizontal, 8)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                }
                controlBar
                    .padding(.horizontal, 16).padding(.vertical, 16)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: panelGlassRadius, style: .continuous))
            }
        }
    }

    /// 面板圆角：四周统一 = 屏幕物理圆角 − 14（水平 14 / 底部 26，以底弧为基准同心），
    /// 面板整体上移避开 Home 条；读不到屏幕圆角（SE/Home 键机型）时回退 26
    private var panelGlassRadius: CGFloat {
        let screenR = UIScreen.main.displayCornerRadius
        return screenR > 0 ? max(20, screenR - 14) : 26
    }

    // ── 主控条：大圆播放钮 + 动画钮 + 可拖进度条 + 百分比 + 展开钮 ──
    // 常驻条按拇指操作标准加大：圆钮 46pt（≥44 命中区）、图标 +3、行高 +8，捏握不误触
    private var controlBar: some View {
        HStack(spacing: 14) {
            Button { engine.togglePrimary() } label: {
                Image(systemName: isRunning ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(Color(kBlue)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            Button { engine.toggleAnim() } label: {
                Image(systemName: engine.animating ? "stop.fill" : "car.side.fill")
                    .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(Color(kOrange)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            Slider(value: Binding(
                get: { scrubbing ? scrubPct : engine.animPct },
                set: { scrubPct = $0 }
            ), in: 0...1, onEditingChanged: { editing in
                if editing { scrubbing = true }
                else { engine.seekAnim(scrubPct); scrubbing = false }
            })
            .tint(.blue)
            .disabled(!engine.animating)
            Text(engine.animating || engine.animPct > 0
                 ? "\(Int((scrubbing ? scrubPct : engine.animPct) * 100))%" : "待机")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .minimumScaleFactor(0.6)
                .frame(width: 52, alignment: .trailing)
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { expanded.toggle() }
            } label: {
                Image(systemName: expanded ? "chevron.down.circle.fill" : "slider.horizontal.3")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 48, height: 46)
                    .contentShape(Rectangle())   // 整框可点，图标小时热区不打折
            }
            .buttonStyle(.plain)
        }
    }

    // ── 展开层：倍速 / 时长 / 视角 / 风格 / 地图要素 ──
    private var detailPanel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("倍速").font(.caption).foregroundStyle(.secondary)
                Slider(value: $engine.mult, in: 0.25...4, step: 0.05).tint(.blue)
                Text(String(format: "%.2fx", engine.mult))
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 52, alignment: .trailing)
            }
            HStack(spacing: 8) {
                Text("动画时长").font(.caption).foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { Double(engine.animDur) },
                    set: { engine.setDurLive(Int($0)) }
                ), in: 5...120, step: 1).tint(.orange)
                Text("\(engine.animDur)s")
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 52, alignment: .trailing)
            }
            HStack(spacing: 8) {
                Text("视角").font(.caption).foregroundStyle(.secondary)
                ForEach([0, 1, 2], id: \.self) { i in
                    chip(["概览", "跟随", "特写"][i], on: engine.zoomLevel == i && !engine.zoomCustom, onColor: kBlue) {
                        engine.setZoomLevel(i)
                    }
                }
                if engine.zoomCustom {
                    chip("自定义", on: true, onColor: kOrange) {
                        engine.setZoomLevel(engine.zoomLevel)
                    }
                }
                Spacer()
            }
            HStack(spacing: 8) {
                Text("风格").font(.caption).foregroundStyle(.secondary)
                ForEach(ReplayStyles.all, id: \.id) { t in
                    chip(t.label, on: engine.styleName == t.id, onColor: t.accent) {
                        engine.selectStyle(t.id)
                    }
                }
                chip("跟随", on: engine.followSystem, onColor: kBlue) {
                    engine.setFollowSystem(!engine.followSystem)
                }
                chip("要素", on: engine.showPOIPanel, onColor: kBlue) {
                    engine.showPOIPanel.toggle()
                }
            }
            if engine.showPOIPanel {
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        Text("地图要素").font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Button("全显") { engine.setAllPOI(true) }
                            .font(.caption2)
                        Button("全隐") { engine.setAllPOI(false) }
                            .font(.caption2)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 62), spacing: 6)], spacing: 6) {
                        ForEach(POICatalog.all, id: \.id) { item in
                            chip(item.label, on: engine.visiblePOI.contains(item.id), onColor: kBlue) {
                                engine.togglePOI(item.id)
                            }
                        }
                    }
                }
                // 外层已是玻璃容器，去掉旧的实色底，避免实色盖住玻璃透视
                .padding(8)
            }
            Text(engine.info)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }
    private func chip(_ t: String, on: Bool, onColor: UIColor, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.caption).foregroundStyle(on ? .white : .primary)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background {
                    // 选中态保留分类实色；未选中态用轻透填充——玻璃面板内不再嵌套 per-chip
                    // glassEffect（玻璃容器内套玻璃层每帧重挂命中层，点击会被吞）
                    if on {
                        Capsule().fill(Color(onColor))
                    } else {
                        Capsule().fill(Color.primary.opacity(0.10))
                    }
                }
                .contentShape(Capsule())   // 整个胶囊可点，文字外热区不打折
        }
        .buttonStyle(.plain)
    }
}

/// 高德导航风格实时速度卡：
/// - 悬浮右上角，玻璃卡 + 描边色随速度变化，大号等宽数字远看清晰
/// - 底部比例条 = 速度 / 120km/h，蓝→绿→橙→红四档色阶，扫一眼即知快慢
/// - 数字 monospacedDigit，逐帧刷新不跳动
struct SpeedCard: View {
    let kmh: Int

    private var tint: Color {
        switch kmh {
        case ..<10:  return Color(red: 0.30, green: 0.55, blue: 1.00)   // 蓝 · 低速/起步
        case ..<35:  return Color(red: 0.16, green: 0.72, blue: 0.38)   // 绿 · 常速
        case ..<70:  return Color(red: 1.00, green: 0.49, blue: 0.10)   // 橙 · 加速
        default:     return Color(red: 0.92, green: 0.28, blue: 0.20)   // 红 · 高速
        }
    }

    var body: some View {
        VStack(spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(kmh)")
                    .font(.system(size: 21, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                Text("km/h")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .center)   // 数字在卡内水平居中
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(.systemGray4)).frame(height: 3)
                    Capsule().fill(tint)
                        .frame(width: max(4, geo.size.width * CGFloat(min(Double(kmh) / 120.0, 1.0))), height: 3)
                }
            }
            .frame(height: 3)
        }
        .frame(width: 92)   // 定宽收口：GeometryReader 是贪婪组件，不定宽会撑满整个 overlay 提案宽度
        .padding(.horizontal, 9).padding(.vertical, 7)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(tint.opacity(0.4), lineWidth: 1.2))
    }
}

// MARK: - 全景叠加图（所有轨迹画在一张地图上）

/// 后台扫描所有 GPX 的坐标，按分类分组。每条轨迹独立成段，避免跨轨迹连线。
@MainActor
final class AllTracksLoader: ObservableObject {
    @Published var groups: [LineLine] = []
    @Published var counts: [String: Int] = [:]
    @Published var pointCount = 0
    @Published var loading = false
    @Published var diag = ""
    /// 全量重建信号：force 刷新时 +1，地图层据此清空重加；增量加载不动它
    @Published var revision = 0

    nonisolated init() {}

    /// 用 Sendable 纯值在后台扫点，主线程再构造 MKPolyline（MK 类型非 Sendable）
    private struct RawLine: Sendable { let cat: String; let pts: [(Double, Double)] }

    /// 已加载标记：避免切 tab 时 .task 与 onReceive 反复触发全量重扫
    private var didLoad = false
    private var loadedFileCount = 0

    func load(urls: [URL], categories: [URL: String], force: Bool = false) async {
        // 同一批文件已扫过且非强制刷新 → 直接跳过，消除切换卡顿/重复加载
        if !force && didLoad && urls.count == loadedFileCount { return }
        if force {
            revision += 1
            groups = []
            counts = [:]
            pointCount = 0
        }
        loading = true
        diag = "准备扫描 \(urls.count) 个文件…"
        didLoad = false
        loadedFileCount = urls.count

        let snapshot = urls
        let cats = categories
        // 指纹：文件名+大小（纯 stat，零内容 IO）→ 文件没变就能命中缓存
        let fp = await Task.detached(priority: .userInitiated) { Self.fingerprint(snapshot) }.value

        // 记忆秒开：指纹一致直接从磁盘缓存回放折线，跳过全部 GPX 解析
        if !force,
           let cached = await Task.detached(priority: .userInitiated) { Self.readCache(fp) }.value,
           !cached.isEmpty {
            var cnt: [String: Int] = [:]
            var total = 0
            var k = 0
            let step = 80
            while k < cached.count {
                let end = min(k + step, cached.count)
                var newLines: [LineLine] = []
                for r in cached[k..<end] {
                    var coords = [CLLocationCoordinate2D]()
                    coords.reserveCapacity(r.pts.count)
                    for (la, lo) in r.pts { coords.append(CLLocationCoordinate2D(latitude: la, longitude: lo)) }
                    newLines.append(LineLine(cat: r.cat, polyline: MKPolyline(coordinates: &coords, count: coords.count)))
                    cnt[r.cat, default: 0] += 1
                    total += r.pts.count
                }
                groups.append(contentsOf: newLines)
                counts = cnt
                pointCount = total
                diag = "缓存回放 \(end)/\(cached.count) 段…"
                k = end
                await Task.yield()   // 每批让主线程喘口气，界面不掉帧
            }
            loading = false
            didLoad = true
            diag = "缓存秒开：\(urls.count) 文件 · \(groups.count) 段 · \(total) 点"
            return
        }

        // 渐进式：每批 24 文件扫完立刻回主线程画线，不等全部扫完
        // 优先级 utility：不与单条轨迹解析（userInitiated）抢后台线程池
        var cnt: [String: Int] = counts
        var total = pointCount
        var done = 0
        let batch = 24
        var i = 0
        var rawAll: [RawLine] = []   // 全量原始点，扫完写缓存
        while i < snapshot.count {
            let end = min(i + batch, snapshot.count)
            let slice = Array(snapshot[i..<end])
            let raw = await Task.detached(priority: .utility) {
                var out: [RawLine] = []
                for u in slice {
                    guard let text = try? String(contentsOf: u, encoding: .utf8) else { continue }
                    let cat = cats[u]
                        ?? URL.categoryPrefixFromFile(u).map(URL.normalizeCat)
                        ?? URL.categoryPrefix(in: text).map(URL.normalizeCat)
                        ?? "其他"
                    let blocks = AllTracksLoader.trkBlocks(text)
                    for b in blocks {
                        let pts = GPXImporter.scanPoints(b).map { ($0.lat, $0.lon) }
                        if pts.count >= 2 { out.append(RawLine(cat: cat, pts: AllTracksLoader.thin(pts))) }
                    }
                }
                return out
            }.value
            rawAll.append(contentsOf: raw)
            // 主线程构造这一批 polyline（抽稀后每批仅数千点，<20ms）
            var newLines: [LineLine] = []
            for r in raw {
                var coords = [CLLocationCoordinate2D]()
                coords.reserveCapacity(r.pts.count)
                for (la, lo) in r.pts { coords.append(CLLocationCoordinate2D(latitude: la, longitude: lo)) }
                newLines.append(LineLine(cat: r.cat, polyline: MKPolyline(coordinates: &coords, count: coords.count)))
                cnt[r.cat, default: 0] += 1
                total += coords.count
            }
            groups.append(contentsOf: newLines)
            counts = cnt
            pointCount = total
            done = end
            diag = "已扫 \(done)/\(urls.count) 文件 · \(groups.count) 段 · \(total) 点"
            i = end
        }
        // 扫描结果落盘，下次启动秒开
        let cacheLines = rawAll
        Task.detached(priority: .utility) { Self.writeCache(cacheLines, fp: fp) }
        loading = false
        didLoad = true
        diag = "\(urls.count) 文件 · \(groups.count) 段 · \(total) 点"
        if groups.isEmpty { diag = "扫描 \(urls.count) 文件后无轨迹点，请确认已导入 GPX" }
    }

    /// 全国视野抽稀：相邻点距离 <150m 丢弃，保留首尾点；点数降一个量级，主线程构造与渲染负担大减
    nonisolated private static func thin(_ pts: [(Double, Double)]) -> [(Double, Double)] {
        guard pts.count > 3 else { return pts }
        var out: [(Double, Double)] = [pts[0]]
        var last = pts[0]
        for p in pts.dropFirst() {
            let dLa = (p.0 - last.0) * 110540
            let dLo = (p.1 - last.1) * 111320 * 0.83   // 中纬度 cos≈0.83
            if dLa * dLa + dLo * dLo >= 150 * 150 { out.append(p); last = p }
        }
        if let lastPt = pts.last, let outLast = out.last, outLast != lastPt { out.append(lastPt) }
        return out
    }

    // MARK: 全景缓存（记忆功能）

    nonisolated private static var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("alltracks.cache")
    }

    /// 指纹 = FNV-1a(文件名 + 文件大小)，只 stat 不读内容，707 文件 <10ms
    nonisolated private static func fingerprint(_ urls: [URL]) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        let fm = FileManager.default
        for u in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let sz = (try? fm.attributesOfItem(atPath: u.path)[.size] as? Int64) ?? 0
            for byte in u.lastPathComponent.utf8 { h = (h ^ UInt64(byte)) &* 0x100000001b3 }
            for byte in ":\(sz)\n".utf8 { h = (h ^ UInt64(byte)) &* 0x100000001b3 }
        }
        return h
    }

    /// 读缓存。格式：magic "ATC1" + u64 指纹 + u32 行数 + 每行(cat u16len+bytes / u32 点数 / 每点 i32 度*1e6)
    nonisolated private static func readCache(_ fp: UInt64) -> [RawLine]? {
        guard let d = try? Data(contentsOf: cacheURL) else { return nil }
        let b = [UInt8](d)
        guard b.count > 16, Array(b[0..<4]) == Array("ATC1".utf8) else { return nil }
        func u16(_ i: Int) -> UInt32 { UInt32(b[i]) | UInt32(b[i+1]) << 8 }
        func u32(_ i: Int) -> UInt32 { u16(i) | u16(i+2) << 16 }
        func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) | UInt64(u32(i+4)) << 32 }
        guard u64(4) == fp else { return nil }
        let n = Int(u32(12))
        var i = 16
        var out: [RawLine] = []
        out.reserveCapacity(n)
        for _ in 0..<n {
            let cl = Int(u16(i)); i += 2
            guard i + cl + 4 <= b.count else { return nil }
            let cat = String(decoding: b[i..<i+cl], as: UTF8.self); i += cl
            let pc = Int(u32(i)); i += 4
            var pts: [(Double, Double)] = []
            pts.reserveCapacity(pc)
            for _ in 0..<pc {
                guard i + 8 <= b.count else { return nil }
                let la = Double(Int32(bitPattern: u32(i))) / 1e6; i += 4
                let lo = Double(Int32(bitPattern: u32(i))) / 1e6; i += 4
                pts.append((la, lo))
            }
            if pts.count >= 2 { out.append(RawLine(cat: URL.normalizeCat(cat), pts: pts)) }
        }
        return out
    }

    /// 写缓存（原子写，小端序；坐标乘 1e6 存整数，精度≈0.1m 足够全景）
    nonisolated private static func writeCache(_ lines: [RawLine], fp: UInt64) {
        var d = Data()
        d.append(contentsOf: Array("ATC1".utf8))
        withUnsafeBytes(of: fp.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(lines.count).littleEndian) { d.append(contentsOf: $0) }
        for l in lines {
            let cs = Array(l.cat.utf8)
            withUnsafeBytes(of: UInt16(cs.count).littleEndian) { d.append(contentsOf: $0) }
            d.append(contentsOf: cs)
            withUnsafeBytes(of: UInt32(l.pts.count).littleEndian) { d.append(contentsOf: $0) }
            for p in l.pts {
                withUnsafeBytes(of: UInt32(bitPattern: Int32(p.0 * 1e6)).littleEndian) { d.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(bitPattern: Int32(p.1 * 1e6)).littleEndian) { d.append(contentsOf: $0) }
            }
        }
        try? d.write(to: cacheURL, options: .atomic)
    }

    /// 拆 <trk> 块；无 <trk> 则整篇当一块
    nonisolated static func trkBlocks(_ text: String) -> [String] {
        let re = try? NSRegularExpression(pattern: "<trk\\b[^>]*>([\\s\\S]*?)</trk>")
        guard let re = re else { return [text] }
        let ns = text as NSString
        let ms = re.matches(in: text, range: NSRange(text.startIndex..., in: text))
        if ms.isEmpty { return [text] }
        return ms.map { ns.substring(with: $0.range(at: 1)) }
    }
}

/// 单条轨迹段（分类 + 折线）
struct LineLine: Identifiable {
    let id = UUID()
    let cat: String
    let polyline: MKPolyline
}

/// 全景地图：系统底图 + 三色折线叠加 + 净化 POI + 一次性 fitAll
struct AllTracksMap: UIViewRepresentable {
    @ObservedObject var loader: AllTracksLoader

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let m = MKMapView()
        m.showsScale = false
        let shown = POICatalog.all.filter { POICatalog.defaultVisible.contains($0.id) }.map { $0.category }
        let conf = MKStandardMapConfiguration()
        conf.pointOfInterestFilter = MKPointOfInterestFilter(including: shown)
        conf.emphasisStyle = .default
        m.preferredConfiguration = conf
        m.delegate = context.coordinator
        return m
    }

    func updateUIView(_ m: MKMapView, context: Context) {
        let co = context.coordinator
        // 数据没变（段数 + 版本都一致）→ 不动地图，杜绝无谓重绘
        if co.builtCount == loader.groups.count && co.lastRevision == loader.revision { return }
        // 渐进加载期间换装限频 0.4s：缓存回放/后台扫描每批追加都会触发本方法，
        // 若每批都 removeOverlays+重建全部 MKMultiPolyline+重算 bounding union，
        // 707 段要全量换装 ~9 次（一次比一次重）——开屏卡顿主源之二。
        // 加载结束（loading=false）必做最终换装，进度由 HUD 文本呈现
        let now = CACurrentMediaTime()
        if loader.loading && now - co.lastBuild < 0.4 { return }
        co.lastBuild = now
        co.lastRevision = loader.revision
        co.builtCount = loader.groups.count
        // 全量换装：把几百条散线合并成每分类一条 MKMultiPolyline
        // renderer 从 707 个降到 ≤3 个，缩小视野拖动时每帧重绘开销降两个数量级
        m.removeOverlays(m.overlays)
        co.catMap.removeAll()
        var overlays: [MKMultiPolyline] = []
        let byCat = Dictionary(grouping: loader.groups, by: \.cat)
        for (cat, ls) in byCat {
            guard !ls.isEmpty else { continue }
            let mp = MKMultiPolyline(ls.map { $0.polyline })
            co.catMap[ObjectIdentifier(mp)] = cat
            overlays.append(mp)
        }
        m.addOverlays(overlays)
        // 全国 bounding fit（无动画，避免逐帧重绘）
        if let first = loader.groups.first {
            var rect = first.polyline.boundingMapRect
            for g in loader.groups.dropFirst() { rect = rect.union(g.polyline.boundingMapRect) }
            m.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 70, left: 40, bottom: 120, right: 40), animated: false)
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var catMap: [ObjectIdentifier: String] = [:]
        var lastRevision = -1
        var builtCount = -1
        var lastBuild: CFTimeInterval = 0   // 换装限频时间戳（渐进加载期间 0.4s 一次）
        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let mp = overlay as? MKMultiPolyline {
                let r = MKMultiPolylineRenderer(multiPolyline: mp)
                let cat = catMap[ObjectIdentifier(mp)] ?? "其他"
                r.strokeColor = AllTracksScreen.color(for: cat).withAlphaComponent(0.92)
                r.lineWidth = cat == "导航" ? 2.8 : 2.5
                return r
            }
            guard let pl = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let r = MKPolylineRenderer(polyline: pl)
            let cat = catMap[ObjectIdentifier(pl)] ?? "其他"
            r.strokeColor = AllTracksScreen.color(for: cat).withAlphaComponent(0.92)
            r.lineWidth = cat == "导航" ? 2.8 : 2.5
            return r
        }
    }
}

/// 全景页外壳：进度、统计、图例、刷新
struct AllTracksScreen: View {
    @StateObject private var loader = AllTracksLoader()
    @StateObject private var lib = GPXLibrary()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .top) {
            AllTracksMap(loader: loader).ignoresSafeArea()
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Label("全景轨迹", systemImage: "map").font(.headline)
                    Spacer()
                    Button { Task { await reload(force: true) } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.glass)
                }
                HStack(spacing: 14) {
                    legend(Self.color(for: "导航"), "导航 \(loader.counts["导航"] ?? 0)")
                    legend(Self.color(for: "巡航"), "巡航 \(loader.counts["巡航"] ?? 0)")
                    legend(Self.color(for: "其他"), "其他 \(loader.counts["其他"] ?? 0)")
                }
                Text(loader.diag).font(.caption2).foregroundStyle(.secondary)
                if loader.loading { ProgressView().scaleEffect(0.8) }
            }
            .padding(12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        .navigationTitle("全景")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: GPXImportBus.didImport)) { _ in
            Task { await reload(force: true) }
        }
    }

    @MainActor private func reload(force: Bool = false) async {
        lib.refresh()
        await loader.load(urls: lib.files, categories: lib.categories, force: force)
    }

    private func legend(_ c: UIColor, _ t: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(Color(uiColor: c)).frame(width: 8, height: 8)
            Text(t).font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// 轨迹分类色：不用 system 系（在地图底图上对比度差），改用高饱和专用色，
    /// 并按深/浅色模式动态解析——深色模式取亮色版，浅色模式取浓色版
    static func color(for cat: String) -> UIColor {
        UIColor { trait in
            let dark = trait.userInterfaceStyle == .dark
            switch cat {
            case "导航":
                return dark ? UIColor(red: 0.30, green: 0.65, blue: 1.00, alpha: 1)   // 亮蓝 #4DA6FF
                            : UIColor(red: 0.00, green: 0.38, blue: 0.95, alpha: 1)   // 浓蓝 #0061F2
            case "巡航":
                return dark ? UIColor(red: 1.00, green: 0.63, blue: 0.18, alpha: 1)   // 亮橙 #FFA12E
                            : UIColor(red: 0.93, green: 0.40, blue: 0.02, alpha: 1)   // 浓橙 #ED6605
            default:
                return dark ? UIColor(red: 0.80, green: 0.52, blue: 1.00, alpha: 1)   // 亮紫 #CC85FF
                            : UIColor(red: 0.55, green: 0.24, blue: 0.82, alpha: 1)   // 浓紫 #8C3DD1
            }
        }
    }
}
