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
            cur = GPXPoint()
            cur.lat = Double(a["lat"] ?? "") ?? 0
            cur.lon = Double(a["lon"] ?? "") ?? 0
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
            cur.time = f.date(from: timeBuf.trimmingCharacters(in: .whitespaces))
        case "speed":
            inSpeed = false
            cur.speed = Double(speedBuf.trimmingCharacters(in: .whitespaces))
        case "trkpt":
            if cur.lat != 0 || cur.lon != 0 { track.points.append(cur) }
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
    static func parse(url: URL) -> GPXTrack? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let p = XMLParser(data: data)
        let d = GPXXMLDelegate()
        p.delegate = d
        guard p.parse(), !d.track.points.isEmpty else { return nil }
        if d.track.name.isEmpty { d.setName(url.deletingPathExtension().lastPathComponent) }
        return d.track
    }

    static func haversine(_ la1: Double, _ lo1: Double, _ la2: Double, _ lo2: Double) -> Double {
        let R = 6371000.0, r = Double.pi / 180
        let dla = (la2 - la1) * r, dlo = (lo2 - lo1) * r
        let x = pow(sin(dla/2), 2) + cos(la1*r) * cos(la2*r) * pow(sin(dlo/2), 2)
        return 2 * R * asin(sqrt(x))
    }
}
