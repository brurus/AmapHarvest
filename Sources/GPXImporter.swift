import Foundation

// MARK: - GPX 解析（XMLParser，支持多 trkseg / time / speed）

struct GPXPoint {
    var lat: Double = 0
    var lon: Double = 0
    var time: Date?
    var speed: Double?
}

struct GPXTrack {
    var name: String = ""
    var points: [GPXPoint] = []
    var distance: Double {   // 球面距离累加，米
        var d = 0.0
        for i in 1..<max(points.count, 1) {
            d += GPXImporter.haversine(points[i-1].lat, points[i-1].lon,
                                       points[i].lat, points[i].lon)
        }
        return d
    }
}

final class GPXXMLDelegate: NSObject, XMLParserDelegate {
    private(set) var track = GPXTrack()
    private var cur = GPXPoint()
    private var inTime = false
    private var inSpeed = false
    private var timeBuf = ""
    private var speedBuf = ""

    func parser(_ p: XMLParser, didStartElement n: String, _: String?, _: String?, attributes a: [String: String]) {
        switch n {
        case "trkpt":
            // 关键：自闭合 <trkpt .../> 只触发 didStartElement、不触发 didEndElement，
            // 所以点必须在 start 处就入列；time/speed 结束时回写最后一个点
            cur = GPXPoint()
            cur.lat = Double(a["lat"] ?? "") ?? 0
            cur.lon = Double(a["lon"] ?? "") ?? 0
            if cur.lat != 0 || cur.lon != 0 { track.points.append(cur) }
        case "time": inTime = true; timeBuf = ""
        case "speed": inSpeed = true; speedBuf = ""
        case "name":
            if !inTrackName { inTrackName = true; nameBuf = "" }
        default: break
        }
    }
    private var inTrackName = false
    private var nameBuf = ""

    func parser(_: XMLParser, foundCharacters s: String) {
        if inTime { timeBuf += s }
        if inSpeed { speedBuf += s }
        if inTrackName { nameBuf += s }
    }

    func parser(_: XMLParser, didEndElement n: String, _: String?, _: String?) {
        switch n {
        case "time":
            inTime = false
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            let t = f.date(from: timeBuf.trimmingCharacters(in: .whitespaces))
            if !track.points.isEmpty { track.points[track.points.count - 1].time = t }
        case "speed":
            inSpeed = false
            let v = Double(speedBuf.trimmingCharacters(in: .whitespaces))
            if !track.points.isEmpty { track.points[track.points.count - 1].speed = v }
        case "name":
            if inTrackName {
                track.name = nameBuf.trimmingCharacters(in: .whitespaces)
                inTrackName = false
            }
        default: break
        }
    }

    /// 外部设置轨迹名（track 是 private(set)，只能在类内改）
    func setName(_ n: String) { track.name = n }
}

enum GPXImporter {
    struct ParseResult {
        var track: GPXTrack?
        var diagnostic: String
    }

    static func parse(url: URL) -> ParseResult {
        guard let data = try? Data(contentsOf: url) else {
            return ParseResult(track: nil, diagnostic: "无法读取文件：\(url.lastPathComponent)")
        }
        let p = XMLParser(data: data)
        let d = GPXXMLDelegate()
        p.delegate = d
        _ = p.parse()   // 非致命错误不放弃：只要收到点就算成功

        var diag = "文件 \(data.count) 字节 · 解析出 \(d.track.points.count) 个点"
        if let e = p.parserError {
            diag += "\nXML错误: \(e.localizedDescription)（行 \(p.lineNumber) 列 \(p.columnNumber)）"
        }
        guard !d.track.points.isEmpty else {
            return ParseResult(track: nil, diagnostic: diag + "\n0 个点，文件里没有 trkpt 坐标")
        }
        if d.track.name.isEmpty { d.setName(url.deletingPathExtension().lastPathComponent) }
        return ParseResult(track: d.track, diagnostic: diag)
    }

    static func haversine(_ la1: Double, _ lo1: Double, _ la2: Double, _ lo2: Double) -> Double {
        let R = 6371000.0, r = Double.pi / 180
        let dla = (la2 - la1) * r, dlo = (lo2 - lo1) * r
        let x = pow(sin(dla/2), 2) + cos(la1*r) * cos(la2*r) * pow(sin(dlo/2), 2)
        return 2 * R * asin(sqrt(x))
    }
}
