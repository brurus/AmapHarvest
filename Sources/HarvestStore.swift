import Foundation

@MainActor
final class HarvestStore: ObservableObject {
    @Published var trips: [TripSummary] = []
    @Published var status: String = "待配置"
    @Published var running = false
    @Published var gpxCount = 0

    private let cfg = AppConfig.shared
    private let fm = FileManager.default
    var docsURL: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    var jsonDir: URL { docsURL.appendingPathComponent("Harvest", isDirectory: true) }
    var gpxDir: URL { docsURL.appendingPathComponent("GPX", isDirectory: true) }

    func ensureDirs() {
        try? fm.createDirectory(at: jsonDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: gpxDir, withIntermediateDirectories: true)
    }

    private func sleep() async throws {
        try await Task.sleep(nanoseconds: UInt64(cfg.requestInterval * 1_000_000_000))
    }

    /// 主流程：翻页拉列表 → 逐个拉详情存 JSON
    func harvest() async {
        guard !running else { return }
        running = true
        ensureDirs()
        trips = []
        let client = AmapClient(cfg: cfg)
        do {
            // 1. 翻页列表
            var seen = Set<String>()
            var page = 0
            while true {
                status = "拉列表 page=\(page)…"
                let url = cfg.listURL
                    .replacingOccurrences(of: "{page}", with: String(page))
                    .replacingOccurrences(of: "{size}", with: String(cfg.pageSize))
                let obj = try await client.get(url)
                let ids = Walk.travelIDs(in: obj)
                let fresh = ids.filter { !seen.contains($0) }
                fresh.forEach { seen.insert($0); trips.append(TripSummary(id: $0)) }
                if fresh.isEmpty { break }           // 空页或全是重复 → 到底
                page += 1
                try await sleep()
            }
            guard !trips.isEmpty else {
                status = "列表为空：检查 listURL / Cookie"
                running = false; return
            }
            // 2. 逐个拉详情
            for (i, t) in trips.enumerated() {
                status = "详情 \(i + 1)/\(trips.count)：\(t.id)"
                let url = cfg.detailURLTemplate
                    .replacingOccurrences(of: "{travel_id}", with: t.id)
                let obj = try await client.get(url)
                let data = try JSONSerialization.data(withJSONObject: obj)
                try data.write(to: jsonDir.appendingPathComponent("trip_\(t.id).json"))
                trips[i].detailFetched = true
                try await sleep()
            }
            status = "完成：\(trips.count) 个 JSON 已存 Documents/Harvest"
        } catch {
            status = "失败：\(error.localizedDescription)"
        }
        running = false
    }

    /// 把 Harvest 目录里全部 JSON 转 GPX
    func exportGPX() {
        ensureDirs()
        var count = 0
        for f in (try? fm.contentsOfDirectory(at: jsonDir, includingPropertiesForKeys: nil)) ?? [] {
            guard let data = try? Data(contentsOf: f),
                  let obj = try? JSONSerialization.jsonObject(with: data) else { continue }
            let tracks = Walk.trackInfos(in: obj)
            let meta = Walk.meta(in: obj)
            let date: String = {
                guard meta.t0 > 0 else { return "nodate" }
                let f = DateFormatter()
                f.dateFormat = "yyyyMMdd_HHmm"
                return f.string(from: Date(timeIntervalSince1970: TimeInterval(meta.t0)))
            }()
            let name = "\(meta.origin)_to_\(meta.dest)"
            let gpx = GPXExporter.build(name: name, date: date,
                                        meta: "里程:\(meta.distance)", tracks: tracks)
            let out = gpxDir.appendingPathComponent("\(date)_\(name.prefix(40)).gpx")
            try? gpx.data(using: .utf8)?.write(to: out)
            count += 1
        }
        gpxCount = count
        status = count > 0 ? "导出 \(count) 个 GPX → Documents/GPX" : "没有可导出的 JSON"
    }
}
