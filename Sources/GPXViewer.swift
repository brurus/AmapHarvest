import SwiftUI
import MapKit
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

// MARK: - 回放播放器（原生 MapKit，零 Key，GCJ02 直画）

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

// MARK: - 回放引擎（MapKit）

private let kBlue = UIColor(red: 22/255, green: 119/255, blue: 255/255, alpha: 1)
private let kGray = UIColor(red: 185/255, green: 198/255, blue: 216/255, alpha: 1)
private let kOrange = UIColor(red: 1, green: 125/255, blue: 26/255, alpha: 1)

final class CarAnnotation: NSObject, MKAnnotation {
    dynamic var coordinate: CLLocationCoordinate2D
    init(_ c: CLLocationCoordinate2D) { coordinate = c }
}

/// 双模式回放引擎：
/// - 动画：CADisplayLink 逐帧，蓝线按里程平滑生长 + 小车插值滑行
/// - 播放：Timer 按真实时间轴逐点步进（x1/x2/x4/x8）
final class ReplayEngine: NSObject, ObservableObject, MKMapViewDelegate {
    @Published var info = ""
    @Published var playing = false
    @Published var animating = false
    @Published var mult = 1
    @Published var animDur = 10

    private struct P {
        let coord: CLLocationCoordinate2D
        let t: Date?
        let spd: Double?
    }
    private var pts: [P] = []
    private var cum: [Double] = []
    private var total: Double = 0

    private weak var map: MKMapView?
    private var fullLine: MKPolyline?
    private var doneLine: MKPolyline?
    private var tailLine: MKPolyline?
    private var car: CarAnnotation?
    private weak var carView: MKAnnotationView?

    private var idx = 0
    private var doneIdx = -1
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var animT0: CFTimeInterval = 0
    private lazy var timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    func attach(_ map: MKMapView, track: GPXTrack) {
        self.map = map
        map.delegate = self
        map.isRotateEnabled = false

        pts = track.points.map { P(coord: CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon),
                                   t: $0.time, spd: $0.speed) }
        // 累计里程
        cum = [0]
        if pts.count > 1 {
            for i in 1..<pts.count {
                cum.append(cum[i-1] + hav(pts[i-1].coord, pts[i].coord))
            }
        }
        total = pts.count > 1 ? cum[cum.count-1] : 0

        // 全程灰线打底 + 蓝线起点 + 小车
        let all = pts.map { $0.coord }
        fullLine = MKPolyline(coordinates: all, count: all.count)
        if let f = fullLine { map.addOverlay(f, level: .aboveLabels) }
        resetLine()
        if let c = all.first {
            car = CarAnnotation(c)
            if let car = car { map.addAnnotation(car) }
        }
        info = "\(pts.count) 点 · 全程 \(fmt(total))"
        fitAll()
    }

    private func fitAll() {
        guard let map = map, !pts.isEmpty else { return }
        var rect = MKMapRect.null
        for p in pts {
            let mp = MKMapPoint(p.coord)
            let pr = MKMapRect(x: mp.x - 0.5, y: mp.y - 0.5, width: 1, height: 1)
            rect = rect.isNull ? pr : rect.union(pr)
        }
        if rect.width < 50 || rect.height < 50 {
            rect = MKMapRect(x: rect.midX - 25, y: rect.midY - 25, width: 50, height: 50)
        }
        map.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 90, left: 40, bottom: 210, right: 40),
                              animated: false)
    }

    // MARK: 线更新
    private func resetLine() {
        if let d = doneLine { map?.removeOverlay(d) }
        if let t = tailLine { map?.removeOverlay(t) }
        let first = pts.first?.coord ?? CLLocationCoordinate2D()
        doneLine = MKPolyline(coordinates: [first], count: 1)
        if let d = doneLine { map?.addOverlay(d, level: .aboveLabels) }
        tailLine = nil
        doneIdx = 0
    }
    private func growTo(_ i: Int) {
        guard i > doneIdx, let map = map, !pts.isEmpty else { return }
        if let d = doneLine { map.removeOverlay(d) }
        if let t = tailLine { map.removeOverlay(t); tailLine = nil }
        let cs = pts[0...min(i, pts.count-1)].map { $0.coord }
        let line = MKPolyline(coordinates: cs, count: cs.count)
        map.addOverlay(line, level: .aboveLabels)
        doneLine = line
        doneIdx = i
    }
    private func updateTail(i: Int, pos: CLLocationCoordinate2D) {
        guard let map = map else { return }
        if let t = tailLine { map.removeOverlay(t); tailLine = nil }
        guard i > 0, i < pts.count - 1 else { return }
        let cs = [pts[i-1].coord, pos]
        let line = MKPolyline(coordinates: cs, count: 2)
        map.addOverlay(line, level: .aboveLabels)
        tailLine = line
    }
    private func rotateCar(i: Int) {
        guard i > 0, i < pts.count - 1, let car = car else { return }
        if carView == nil { carView = map?.view(for: car) }
        let a = pts[i-1].coord, b = pts[i].coord
        let y = log(tan((b.latitude - a.latitude) * .pi / 360 + .pi / 4))
        let x = (b.longitude - a.longitude) * .pi / 180
        let deg = (atan2(x, y) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        carView?.transform = CGAffineTransform(rotationAngle: CGFloat(deg) * .pi / 180)
    }

    // MARK: 工具
    private func hav(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let r = Double.pi / 180
        let x = pow(sin((b.latitude - a.latitude) * r / 2), 2)
            + cos(a.latitude * r) * cos(b.latitude * r) * pow(sin((b.longitude - a.longitude) * r / 2), 2)
        return 6371000 * 2 * asin(sqrt(x))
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
        if animating { stopAnim(); resetLine(); idx = 0 }
        playing = true
        schedule()
    }
    private func pause() {
        playing = false
        timer?.invalidate(); timer = nil
    }
    private func schedule() {
        timer?.invalidate()
        guard playing, idx < pts.count else { return }
        timer = Timer.scheduledTimer(withTimeInterval: segMs(idx) / 1000 / Double(mult), repeats: false) {
            [weak self] _ in self?.step()
        }
    }
    private func step() {
        guard let map = map, !pts.isEmpty else { return }
        if idx >= pts.count - 1 {
            pause(); idx = 0
            car?.coordinate = pts[0].coord
            resetLine(); playInfo()
            return
        }
        idx += 1
        car?.coordinate = pts[idx].coord
        growTo(idx)
        rotateCar(i: idx)
        playInfo()
        schedule()
    }
    func setMult(_ x: Int) {
        mult = x
        if playing { schedule() }
    }

    // MARK: 动画（线绘平滑生长）
    func toggleAnim() {
        animating ? stopAnim() : startAnim()
    }
    private func startAnim() {
        pause()
        idx = 0; resetLine()
        car?.coordinate = pts.first?.coord ?? CLLocationCoordinate2D()
        animating = true
        animT0 = 0
        displayLink?.invalidate()
        displayLink = CADisplayLink(target: self, selector: #selector(animFrame))
        displayLink?.add(to: .main, forMode: .common)
    }
    func stopAnim() {
        animating = false
        displayLink?.invalidate(); displayLink = nil
        if let t = tailLine { map?.removeOverlay(t); tailLine = nil }
    }
    func setDur(_ d: Int) {
        animDur = d
        if animating { stopAnim(); startAnim() }   // 换时长重放
    }
    @objc private func animFrame() {
        guard animating, let map = map, !pts.isEmpty else { return }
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
        growTo(min(i, pts.count - 1))
        updateTail(i: i, pos: coord)
        car?.coordinate = coord
        rotateCar(i: i)
        info = "动画 \(Int(frac*100))% · \(fmt(target)) / \(fmt(total))" + timeStr(min(i, pts.count-1))
        if frac >= 1 {
            stopAnim()
            growTo(pts.count - 1)
            car?.coordinate = pts[pts.count-1].coord
            info = "动画完成 · 全程 \(fmt(total))"
        }
    }

    // MARK: MKMapViewDelegate
    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        guard let line = overlay as? MKPolyline else {
            return MKOverlayRenderer(overlay: overlay)
        }
        let r = MKPolylineRenderer(polyline: line)
        if line === fullLine {
            r.strokeColor = kGray; r.lineWidth = 5; r.alpha = 0.65
        } else {
            r.strokeColor = kBlue; r.lineWidth = 6; r.alpha = 0.95
        }
        return r
    }
    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        guard annotation is CarAnnotation else { return nil }
        let v = MKAnnotationView(annotation: annotation, reuseIdentifier: "car")
        v.frame = CGRect(x: 0, y: 0, width: 22, height: 22)
        v.layer.cornerRadius = 11
        v.backgroundColor = kBlue
        v.layer.borderColor = UIColor.white.cgColor
        v.layer.borderWidth = 3
        v.layer.shadowColor = kBlue.cgColor
        v.layer.shadowOpacity = 0.5
        v.layer.shadowRadius = 4
        v.displayPriority = .defaultHigh
        return v
    }
}

/// MKMapView 宿主
struct MapViewHost: UIViewRepresentable {
    @ObservedObject var engine: ReplayEngine
    let track: GPXTrack

    func makeUIView(context: Context) -> MKMapView {
        let m = MKMapView()
        m.showsCompass = true
        m.showsScale = true
        engine.attach(m, track: track)
        return m
    }
    func updateUIView(_: MKMapView, context: Context) {}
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
