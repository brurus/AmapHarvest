import SwiftUI
import WebKit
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

// MARK: - 回放播放器（内嵌高德 JS API 地图，支持多轨迹文件）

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
                ReplayWebView(track: t).ignoresSafeArea(edges: .bottom).id(t.name + "#\(t.points.count)")
            } else if tracks.count == 1 {
                ReplayWebView(track: tracks[0]).ignoresSafeArea(edges: .bottom).id(tracks[0].name)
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

struct ReplayWebView: UIViewRepresentable {
    let track: GPXTrack

    func makeUIView(context: Context) -> WKWebView {
        let w = WKWebView()
        // 落成临时文件再 loadFileURL：nil baseURL 的 loadHTMLString 会禁 localStorage，
        // 高德 JS loader 在那种环境下起不来
        let html = Self.html(for: track)
        let dir = FileManager.default.temporaryDirectory
        let f = dir.appendingPathComponent("replay_\(Int.random(in: 0..<1_000_000)).html")
        if let d = html.data(using: .utf8) { try? d.write(to: f) }
        w.loadFileURL(f, allowingReadAccessTo: dir)
        return w
    }
    func updateUIView(_: WKWebView, context: Context) {}

    // MARK: 回放 HTML（高德 JS API 2.0，GCJ02 零偏移，带自诊断浮层）
    static func html(for t: GPXTrack) -> String {
        let cfg = AppConfig.shared
        let key = cfg.mapJSKey
        // 安全密钥进 JS 字符串前做基础转义
        let sec = cfg.securityJsCode
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        let pts: [[String: Any]] = t.points.map { p in
            var d: [String: Any] = ["lng": p.lon, "lat": p.lat]
            if let ti = p.time { d["t"] = Int(ti.timeIntervalSince1970 * 1000) }
            if let s = p.speed { d["spd"] = s }
            return d
        }
        let json = (try? JSONSerialization.data(withJSONObject: pts)).flatMap {
            String(data: $0, encoding: .utf8)
        } ?? "[]"
        let hasTime = pts.first?["t"] != nil && pts.count > 1 && pts[1]["t"] != nil
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
        <script>
        window._AMapSecurityConfig = { securityJsCode: '\(sec)' };
        </script>
        <script src="https://webapi.amap.com/maps?v=2.0&key=\(key)"></script>
        <style>
        html,body,#map{height:100%;margin:0} body{font-family:-apple-system,sans-serif}
        #dbg{position:fixed;top:8px;left:8px;right:8px;z-index:999;max-height:40%;
             overflow:hidden;background:rgba(255,235,235,.95);color:#b00;font-size:11px;
             padding:6px 8px;border-radius:8px;white-space:pre-wrap;word-break:break-all;
             box-shadow:0 1px 6px rgba(0,0,0,.2)}
        #hud{position:fixed;left:8px;right:8px;bottom:8px;background:rgba(255,255,255,.92);
             border-radius:12px;padding:10px 12px;box-shadow:0 2px 12px rgba(0,0,0,.18)}
        .row{display:flex;align-items:center;gap:8px}
        button{border:none;border-radius:8px;padding:6px 14px;font-size:14px;
               background:#1677ff;color:#fff}
        .spd,.dur{background:#eee;color:#333;padding:4px 10px;border-radius:6px;font-size:13px;cursor:pointer}
        .spd.on,.dur.on{background:#1677ff;color:#fff}
        .dur.on{background:#ff7d1a}
        #anim{background:#ff7d1a}
        #info{font-size:12px;color:#555;margin-top:6px}
        </style></head><body><div id="map"></div><div id="dbg"></div><div id="hud">
        <div class="row">
          <button id="btn">播放</button>
          <button id="anim">动画</button>
          <span class="spd on" data-x="1">x1</span>
          <span class="spd" data-x="2">x2</span>
          <span class="spd" data-x="4">x4</span>
          <span class="spd" data-x="8">x8</span>
        </div>
        <div class="row" style="margin-top:6px">
          <span style="font-size:12px;color:#666">动画时长</span>
          <span class="dur on" data-d="10">10s</span>
          <span class="dur" data-d="20">20s</span>
          <span class="dur" data-d="40">40s</span>
          <span class="dur" data-d="90">90s</span>
        </div>
        <div id="info"></div></div>
        <script>
        const dbg = document.getElementById('dbg');
        let hasErr = false;
        function dmsg(m){ hasErr = true; dbg.style.display='block';
          dbg.textContent = (dbg.textContent + '\\n' + m).slice(-600); }
        window.onerror = (m,s,l)=>{ dmsg('JS错误: ' + m + ' (行' + l + ')'); };
        window.addEventListener('unhandledrejection', e => dmsg('Promise: ' + e.reason));
        const PTS = \(json);
        const HAST = \(hasTime ? "true" : "false");
        dbg.textContent = '加载中… ' + PTS.length + ' 点' + (HAST ? ' · 含时间轴' : ' · 无时间(1秒/点)') + ' · Key=' + '\(key.prefix(6))…';
        dbg.style.display = 'block';
        let mapInited = false;
        function startMap(){
          if (mapInited || typeof AMap === 'undefined') return;
          mapInited = true;
          dbg.textContent = '高德JS就绪，初始化地图…';
        let map = new AMap.Map('map', {zoom:14});
        map.on('error', e => dmsg('地图错误: ' + (e && e.info ? e.info : JSON.stringify(e))));
        map.on('complete', () => { if (!hasErr) setTimeout(()=>{ dbg.style.display='none'; }, 2500);
                                   else dbg.textContent += '\\n(地图已渲染完成，报错可能不影响回放)'; });
        const path = PTS.map(p => new AMap.LngLat(p.lng, p.lat));
        const line = new AMap.Polyline({path, strokeColor:'#b9c6d8', strokeWeight:5,
            strokeOpacity:.65, lineJoin:'round'});          // 全程灰线打底
        map.add(line);
        map.setFitView([line], false, [60,60,140,60]);
        const done = new AMap.Polyline({path:[path[0]], strokeColor:'#1677ff', strokeWeight:6,
            strokeOpacity:.95, showDir:true, lineJoin:'round'});   // 已走过的蓝线
        map.add(done);
        const tail = new AMap.Polyline({path:[], strokeColor:'#1677ff', strokeWeight:6,
            strokeOpacity:.95, lineJoin:'round'});          // 动画中当前段的平滑尾巴
        map.add(tail);
        const car = new AMap.Marker({map, position: path[0], content:
          '<div style="width:22px;height:22px;background:#1677ff;border-radius:50%;'+
          'border:3px solid #fff;box-shadow:0 0 8px rgba(22,119,255,.6)"></div>', anchor:'center'});
        let idx = 0, mult = 1, timer = null, playing = false;
        let doneIdx = 0;                       // 蓝线已画到的点下标

        function segMs(i){                       // 相邻两点间的真实毫秒
          if (HAST && PTS[i+1] && PTS[i].t) return Math.max(PTS[i+1].t - PTS[i].t, 200);
          return 1000;
        }
        function growTo(i){                      // 蓝线长到第 i 个点
          if (i > doneIdx) { done.setPath(path.slice(0, Math.min(i+1, PTS.length))); doneIdx = i; }
        }
        function resetLine(){ done.setPath([path[0]]); tail.setPath([]); doneIdx = 0; }
        function step(){
          if (idx >= PTS.length - 1) { pause(); idx = 0; car.setPosition(path[0]); resetLine(); update(); return; }
          idx++;
          car.setPosition(path[idx]);
          growTo(idx);
          update();
          schedule();
        }
        function schedule(){
          clearTimeout(timer);
          timer = setTimeout(step, segMs(idx) / mult);
        }
        function update(){
          const d = Math.round(dist(0, idx));
          const el = document.getElementById('info');
          el.textContent = `点 ${idx+1}/${PTS.length} · ${fmt(d)} ` +
            (PTS[idx].spd !== undefined ? `· ${(PTS[idx].spd*3.6).toFixed(0)} km/h` : '') +
            (PTS[idx].t ? `· ${new Date(PTS[idx].t).toLocaleTimeString()}` : '');
          car.setAngle && HAST && idx < PTS.length-1 &&
            car.setAngle(bearing(PTS[idx], PTS[idx+1]));
        }
        function play(){
          if (animating) { stopAnim(false); resetLine(); idx = 0; }   // 从动画切回时间轴播放
          playing = true; document.getElementById('btn').textContent='暂停'; schedule();
        }
        function pause(){ playing = false; clearTimeout(timer); document.getElementById('btn').textContent='播放'; }
        document.getElementById('btn').onclick = () => playing ? pause() : play();
        document.querySelectorAll('.spd').forEach(el => el.onclick = () => {
          mult = +el.dataset.x;
          document.querySelectorAll('.spd').forEach(e => e.classList.remove('on'));
          el.classList.add('on');
          if (playing) schedule();
        });

        // ---------- 线绘动画：起点到终点平滑长线 + 小车滑行 ----------
        const CUM = [0];
        for (let i = 1; i < PTS.length; i++) CUM.push(CUM[i-1] + dist(i-1, i));
        const TOTAL = CUM[CUM.length-1] || 1;
        let raf = null, animT0 = 0, animDur = 10, animating = false;

        function idxAtDist(d){                    // 按累计里程二分定位
          let lo = 0, hi = CUM.length - 1;
          while (lo < hi) { const m = (lo+hi)>>1; if (CUM[m] < d) lo = m+1; else hi = m; }
          return lo;
        }
        function stopAnim(hideTail){
          animating = false;
          if (raf) cancelAnimationFrame(raf); raf = null;
          tail.setPath([]);
          document.getElementById('anim').textContent = '动画';
        }
        function startAnim(){
          pause();                                // 停掉时间轴播放
          idx = 0; resetLine();
          car.setPosition(path[0]);
          animating = true; animT0 = 0;
          document.getElementById('anim').textContent = '停止';
          raf = requestAnimationFrame(animFrame);
        }
        function animFrame(ts){
          if (!animating) return;
          if (!animT0) animT0 = ts;
          const frac = Math.min((ts - animT0)/1000/animDur, 1);
          const target = frac * TOTAL;
          const i = idxAtDist(target);
          let pos;
          if (i <= 0) pos = path[0];
          else if (i >= PTS.length - 1) pos = path[PTS.length-1];
          else {
            const t = (target - CUM[i-1]) / Math.max(CUM[i] - CUM[i-1], 1e-9);
            const a = PTS[i-1], b = PTS[i];
            pos = new AMap.LngLat(a.lng + (b.lng-a.lng)*t, a.lat + (b.lat-a.lat)*t);
          }
          growTo(Math.min(i, PTS.length-1));
          if (i > 0 && i < PTS.length-1) tail.setPath([path[i-1], pos]); else tail.setPath([]);
          car.setPosition(pos);
          if (i > 0 && i < PTS.length-1) car.setAngle(bearing(PTS[i-1], PTS[i]));
          const el = document.getElementById('info');
          el.textContent = `动画 ${(frac*100).toFixed(0)}% · ${fmt(Math.round(target))} / ${fmt(Math.round(TOTAL))}` +
            (PTS[Math.min(i, PTS.length-1)].t ? ` · ${new Date(PTS[Math.min(i, PTS.length-1)].t).toLocaleTimeString()}` : '');
          if (frac >= 1) {                        // 到终点
            stopAnim(false);
            done.setPath(path); doneIdx = PTS.length-1;
            car.setPosition(path[PTS.length-1]);
            document.getElementById('info').textContent =
              `动画完成 · 全程 ${fmt(Math.round(TOTAL))}`;
            return;
          }
          raf = requestAnimationFrame(animFrame);
        }
        document.getElementById('anim').onclick = () => animating ? stopAnim(false) : startAnim();
        document.querySelectorAll('.dur').forEach(el => el.onclick = () => {
          animDur = +el.dataset.d;
          document.querySelectorAll('.dur').forEach(e => e.classList.remove('on'));
          el.classList.add('on');
          if (animating) { stopAnim(false); startAnim(); }   // 换时长重放
        });
        function fmt(m){ return m>=1000 ? (m/1000).toFixed(1)+' km' : m+' m'; }
        function dist(a,b){ let s=0; for(let i=a+1;i<=b;i++){
          const p=PTS[i-1],q=PTS[i],r=Math.PI/180;
          const dl=(q.lat-p.lat)*r,dn=(q.lng-p.lng)*r;
          const x=Math.pow(Math.sin(dl/2),2)+Math.cos(p.lat*r)*Math.cos(q.lat*r)*Math.pow(Math.sin(dn/2),2);
          s+=6371000*2*Math.asin(Math.sqrt(x)); } return s; }
        function bearing(p,q){ const r=Math.PI/180,y=Math.log(Math.tan((q.lat-p.lat)*r/2+Math.PI/4));
          const x=(q.lng-p.lng)*r; return (Math.atan2(x,y)*180/Math.PI+360)%360; }
        update();
        }
        // ---- 高德JS加载重试：静态 script 失败后动态补拉 3 次 ----
        function tryLoad(n){
          if (typeof AMap !== 'undefined') { startMap(); return; }
          if (n <= 0) {
            dmsg('高德JS重试3次仍未加载。请确认：① 手机能打开其他网页；② Key 类型是 Web端(JS API)。点右上角齿轮可换 Key。Key前6位=' + '\(key.prefix(6))');
            return;
          }
          dbg.textContent = '高德JS未就绪，' + (4-n) + '/3 次重试中…';
          dbg.style.display = 'block';
          const s = document.createElement('script');
          s.src = 'https://webapi.amap.com/maps?v=2.0&key=' + '\(key)' + '&t=' + Date.now();
          s.onload = () => setTimeout(() => tryLoad(0), 300);
          s.onerror = () => { setTimeout(() => tryLoad(n-1), 2000); };
          document.head.appendChild(s);
        }
        if (typeof AMap !== 'undefined') { startMap(); }
        else { setTimeout(() => tryLoad(3), 1500); }   // 给首次静态加载留 1.5s 余地再探
        </script></body></html>
        """
    }
}
