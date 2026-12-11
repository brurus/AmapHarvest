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
        files = ((try? FileManager.default.contentsOfDirectory(
            at: GPXDir.url, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "gpx" }
            .sorted { ($0.contentModDate ?? .distantPast) > ($1.contentModDate ?? .distantPast) }
    }
}

private extension URL {
    var contentModDate: Date? {
        (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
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
                        HStack {
                            Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                                .foregroundColor(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.deletingPathExtension().lastPathComponent)
                                    .font(.subheadline).lineLimit(1)
                                Text("\(fmtSize(f)) · \(fmtDate(f))")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "play.circle").foregroundColor(.blue)
                        }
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
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"
        return f.string(from: u.contentModDate ?? .distantPast)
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

// MARK: - 回放播放器（MapLibre GL：零 Key、霓虹/日间双风格、3D 楼块、发光轨迹）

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

// MARK: - 地图风格（MapLibre style JSON，OSM 矢量瓦片，无 Key）

enum ReplayStyles {
    static let tilesetURL = "https://tiles.openfreemap.org/planet"
    static let attribution = "© OpenStreetMap contributors"

    /// 霓虹暗夜：深底 + 霓虹道路 + 3D 楼块
    static let neon = """
    {
      "version": 8,
      "name": "neon",
      "sources": {
        "osm": {"type": "vector", "url": "\(tilesetURL)", "attribution": "\(attribution)"}
      },
      "layers": [
        {"id": "bg", "type": "background", "paint": {"background-color": "#060a14"}},
        {"id": "water", "type": "fill", "source": "osm", "source-layer": "water",
         "paint": {"fill-color": "#0a1c30"}},
        {"id": "road-minor", "type": "line", "source": "osm", "source-layer": "transportation",
         "minzoom": 11,
         "filter": ["match", ["get", "class"],
             ["motorway", "trunk", "primary", "secondary"], false, true],
         "paint": {"line-color": "#14213b",
             "line-width": ["interpolate", ["linear"], ["zoom"], 11, 0.6, 16, 2]}},
        {"id": "road-major", "type": "line", "source": "osm", "source-layer": "transportation",
         "minzoom": 5,
         "filter": ["match", ["get", "class"],
             ["motorway", "trunk", "primary", "secondary"], true, false],
         "paint": {"line-color": "#1b2d50",
             "line-width": ["interpolate", ["linear"], ["zoom"], 5, 0.5, 12, 2.2, 16, 4]}},
        {"id": "bld", "type": "fill-extrusion", "source": "osm", "source-layer": "building",
         "minzoom": 13,
         "paint": {"fill-extrusion-color": "#152c4e",
             "fill-extrusion-height": ["coalesce", ["get", "render_height"], 8],
             "fill-extrusion-base": ["coalesce", ["get", "render_min_height"], 0],
             "fill-extrusion-opacity": 0.85}}
      ]
    }
    """

    /// 清新日间：浅底 + 暖灰道路 + 3D 楼块
    static let day = """
    {
      "version": 8,
      "name": "day",
      "sources": {
        "osm": {"type": "vector", "url": "\(tilesetURL)", "attribution": "\(attribution)"}
      },
      "layers": [
        {"id": "bg", "type": "background", "paint": {"background-color": "#f7f4ee"}},
        {"id": "water", "type": "fill", "source": "osm", "source-layer": "water",
         "paint": {"fill-color": "#c3d9ea"}},
        {"id": "road-minor", "type": "line", "source": "osm", "source-layer": "transportation",
         "minzoom": 11,
         "filter": ["match", ["get", "class"],
             ["motorway", "trunk", "primary", "secondary"], false, true],
         "paint": {"line-color": "#e4dcca",
             "line-width": ["interpolate", ["linear"], ["zoom"], 11, 0.6, 16, 2]}},
        {"id": "road-major", "type": "line", "source": "osm", "source-layer": "transportation",
         "minzoom": 5,
         "filter": ["match", ["get", "class"],
             ["motorway", "trunk", "primary", "secondary"], true, false],
         "paint": {"line-color": "#d8d0bd",
             "line-width": ["interpolate", ["linear"], ["zoom"], 5, 0.5, 12, 2.2, 16, 4]}},
        {"id": "bld", "type": "fill-extrusion", "source": "osm", "source-layer": "building",
         "minzoom": 13,
         "paint": {"fill-extrusion-color": "#ddd3c2",
             "fill-extrusion-height": ["coalesce", ["get", "render_height"], 8],
             "fill-extrusion-base": ["coalesce", ["get", "render_min_height"], 0],
             "fill-extrusion-opacity": 0.9}}
      ]
    }
    """

    /// 写到 tmp 供 MLNMapView.styleURL 加载
    static func url(_ name: String) -> URL {
        let json = name == "day" ? day : neon
        let f = FileManager.default.temporaryDirectory
            .appendingPathComponent("replay-\(name).json")
        try? json.data(using: .utf8)!.write(to: f)
        return f
    }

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

/// GCJ-02 → WGS-84（迭代反解，误差 <1m）；国外坐标原样返回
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
    @Published var animDur = 10
    @Published var styleName = "neon"

    private struct P {
        let coord: CLLocationCoordinate2D
        let t: Date?
        let spd: Double?
    }
    private var pts: [P] = []
    private var cum: [Double] = []
    private var total: Double = 0

    private weak var map: MLNMapView?
    private var fullSrc: MLNShapeSource?
    private var doneSrc: MLNShapeSource?
    private var carSrc: MLNShapeSource?
    private var lastCarCoord = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    private var lastHeading: Double = 0

    private static let ourSourceIds = ["route-full", "route-done", "car-pos"]
    private static let ourLayerIds: Set<String> = ["route-full", "done-glow", "done-core", "car-halo", "car-sym"]

    private var idx = 0
    private var doneIdx = 0
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var animT0: CFTimeInterval = 0
    private lazy var timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    private var trackColor: UIColor {
        styleName == "day" ? kBlue : UIColor(red: 0, green: 0.9, blue: 1, alpha: 1) // #00E5FF
    }
    private var baseColor: UIColor {
        styleName == "day"
            ? UIColor(red: 185/255, green: 198/255, blue: 216/255, alpha: 1)
            : UIColor(red: 43/255, green: 63/255, blue: 99/255, alpha: 1)
    }

    func attach(_ map: MLNMapView, track: GPXTrack) {
        self.map = map
        map.delegate = self
        map.compassVisibility = .hidden
        map.logoView.isHidden = true
        map.isPitchEnabled = true
        map.isRotateEnabled = true

        // GCJ02 → WGS84（OSM 底图），国外轨迹自动直通
        pts = track.points.map {
            let w = GeoConverter.gcjToWgs($0.lat, $0.lon)
            return P(coord: CLLocationCoordinate2D(latitude: w.0, longitude: w.1),
                     t: $0.time, spd: $0.speed)
        }
        // 累计里程
        cum = [0]
        if pts.count > 1 {
            for i in 1..<pts.count {
                cum.append(cum[i-1] + hav(pts[i-1].coord, pts[i].coord))
            }
        }
        total = pts.count > 1 ? cum[cum.count-1] : 0

        idx = 0
        doneIdx = 0
        lastCarCoord = pts.first?.coord ?? CLLocationCoordinate2D()
        info = "\(pts.count) 点 · 全程 \(fmt(total))"
        map.styleURL = ReplayStyles.url(styleName)   // 加载完成后 didFinishLoading 里装图层
        fitAll()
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
        map.setVisibleCoordinateBounds(b, edgePadding: UIEdgeInsets(top: 90, left: 40, bottom: 230, right: 40),
                                       animated: false)
    }

    // MARK: 图层装配（style 加载完成 / 切风格后重建）
    func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
        // 清掉上一轮自己的图层与数据源（底图层不动）
        for l in style.layers where Self.ourLayerIds.contains(l.identifier) { style.removeLayer(l) }
        for s in style.sources where Self.ourSourceIds.contains(s.identifier) { style.removeSource(s) }

        let full = MLNShapeSource(identifier: "route-full", shape: fullShape(), options: nil)
        let done = MLNShapeSource(identifier: "route-done", shape: doneShape(), options: nil)
        let car = MLNShapeSource(identifier: "car-pos", shape: carFeature(), options: nil)
        style.addSource(full); style.addSource(done); style.addSource(car)
        fullSrc = full; doneSrc = done; carSrc = car

        style.setImage(ReplayStyles.carIcon(), forName: "car-icon")

        // 全程灰底
        let base = MLNLineStyleLayer(identifier: "route-full", source: full)
        base.lineColor = NSExpression(forConstantValue: baseColor)
        base.lineWidth = NSExpression(forConstantValue: 5.0)
        base.lineOpacity = NSExpression(forConstantValue: styleName == "day" ? 0.8 : 0.55)
        base.lineCap = NSExpression(forConstantValue: "round")
        base.lineJoin = NSExpression(forConstantValue: "round")
        style.addLayer(base)

        // 已走部分：宽模糊发光 + 亮芯
        let glow = MLNLineStyleLayer(identifier: "done-glow", source: done)
        glow.lineColor = NSExpression(forConstantValue: trackColor)
        glow.lineWidth = NSExpression(forConstantValue: 14.0)
        glow.lineBlur = NSExpression(forConstantValue: 6.0)
        glow.lineOpacity = NSExpression(forConstantValue: 0.45)
        glow.lineCap = NSExpression(forConstantValue: "round")
        glow.lineJoin = NSExpression(forConstantValue: "round")
        style.addLayer(glow)

        let core = MLNLineStyleLayer(identifier: "done-core", source: done)
        core.lineColor = NSExpression(forConstantValue: trackColor)
        core.lineWidth = NSExpression(forConstantValue: 6.5)
        core.lineOpacity = NSExpression(forConstantValue: 0.95)
        core.lineCap = NSExpression(forConstantValue: "round")
        core.lineJoin = NSExpression(forConstantValue: "round")
        style.addLayer(core)

        // 车：光晕圈 + 三角车头（随 heading 旋转，贴地图方向）
        let halo = MLNCircleStyleLayer(identifier: "car-halo", source: car)
        halo.circleColor = NSExpression(forConstantValue: trackColor)
        halo.circleRadius = NSExpression(forConstantValue: 11.0)
        halo.circleOpacity = NSExpression(forConstantValue: 0.35)
        style.addLayer(halo)

        let sym = MLNSymbolStyleLayer(identifier: "car-sym", source: car)
        sym.iconImageName = NSExpression(forConstantValue: "car-icon")
        sym.iconSize = NSExpression(forConstantValue: 0.85)
        sym.iconRotationAlignment = NSExpression(forConstantValue: "map")
        sym.iconRotation = NSExpression(forKeyPath: "heading")
        sym.iconAllowsOverlap = NSExpression(forConstantValue: true)
        style.addLayer(sym)
    }

    // MARK: 形状构造
    private func fullShape() -> MLNShape? {
        guard pts.count > 1 else { return nil }
        let cs = pts.map { $0.coord }
        return MLNPolylineFeature(coordinates: cs, count: cs.count)
    }
    private func doneShape() -> MLNShape? {
        guard doneIdx >= 1, pts.count > 1 else { return nil }
        var cs = Array(pts[0...min(doneIdx, pts.count-1)].map { $0.coord })
        cs.append(lastCarCoord)
        return MLNPolylineFeature(coordinates: cs, count: cs.count)
    }
    private func carFeature() -> MLNShape {
        let f = MLNPointFeature(coordinate: lastCarCoord)
        f.attributes = ["heading": lastHeading]
        return f
    }
    private func pushSources() {
        fullSrc?.shape = fullShape()
        doneSrc?.shape = doneShape()
        carSrc?.shape = carFeature()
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
            return max(t1.timeIntervalSince(t0) * 1000, 200)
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
        if idx > 0 { lastHeading = headingDeg(pts[idx-1].coord, pts[idx].coord) }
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
    @objc private func animFrame() {
        guard animating, !pts.isEmpty else { return }
        if animT0 == 0 { animT0 = CACurrentMediaTime() }
        let frac = min((CACurrentMediaTime() - animT0) / Double(animDur), 1)
        let target = frac * max(total, 1e-9)
        let i = idxAtDist(target)
        var coord: CLLocationCoordinate2D
        if i <= 0 {
            coord = pts[0].coord
        } else if i >= pts.count - 1 {
            coord = pts[pts.count-1].coord
        } else {
            let t = (target - cum[i-1]) / max(cum[i] - cum[i-1], 1e-9)
            let a = pts[i-1].coord, b = pts[i].coord
            coord = CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                           longitude: a.longitude + (b.longitude - a.longitude) * t)
        }
        doneIdx = min(i, pts.count - 1)
        lastCarCoord = coord
        if i > 0 { lastHeading = headingDeg(pts[i-1].coord, coord) }
        pushSources()
        info = "动画 \(Int(frac*100))% · \(fmt(target)) / \(fmt(total))" + timeStr(min(i, pts.count-1))
        if frac >= 1 {
            stopAnim()
            doneIdx = pts.count - 1
            lastCarCoord = pts[pts.count-1].coord
            pushSources()
            info = "动画完成 · 全程 \(fmt(total))"
        }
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

/// 回放页：地图 + HUD
struct ReplayPlayer: View {
    let track: GPXTrack
    @StateObject private var engine = ReplayEngine()

    var body: some View {
        ZStack(alignment: .bottom) {
            MapViewHost(engine: engine, track: track).ignoresSafeArea(edges: .bottom)
            hud.padding(.bottom, 10).padding(.horizontal, 8)
        }
    }

    private var hud: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                hudButton(engine.playing ? "暂停" : "播放", bg: kBlue) { engine.togglePlay() }
                hudButton(engine.animating ? "停止" : "动画", bg: kOrange) {
                    engine.toggleAnim()
                }
                ForEach([1, 2, 4, 8], id: \.self) { x in
                    chip("\(x)x", on: engine.mult == x, onColor: kBlue) { engine.setMult(x) }
                }
            }
            HStack(spacing: 8) {
                Text("动画时长").font(.caption).foregroundColor(.secondary)
                ForEach([10, 20, 40, 90], id: \.self) { d in
                    chip("\(d)s", on: engine.animDur == d, onColor: kOrange) {
                        engine.setDur(d)
                    }
                }
            }
            HStack(spacing: 8) {
                Text("风格").font(.caption).foregroundColor(.secondary)
                chip("霓虹", on: engine.styleName == "neon", onColor: .darkGray) { engine.setStyle("neon") }
                chip("日间", on: engine.styleName == "day", onColor: .darkGray) { engine.setStyle("day") }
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
