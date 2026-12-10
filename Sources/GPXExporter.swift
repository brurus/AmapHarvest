import Foundation

enum GPXExporter {
    static func iso(_ t: Int) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(t)))
    }

    /// tracks: Walk.trackInfos 返回的字典数组（每个含 point2ds/pointTickTimes/pointSpeeds）
    static func build(name: String, date: String, meta: String, tracks: [[String: Any]]) -> String {
        var s = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="AmapHarvest" xmlns="http://www.topografix.com/GPX/1/1">
        <trk><name>\(esc(name))</name>
        <desc>\(esc("\(date) \(meta)"))</desc>
        <trkseg>

        """
        for track in tracks {
            let pts = (track["point2ds"] as? [Any])?.compactMap { $0 as? String } ?? []
            let times = (track["pointTickTimes"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
            let speeds = (track["pointSpeeds"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
            for (i, p) in pts.enumerated() {
                let c = p.split(separator: ",")
                guard c.count == 2, let lon = Double(c[0]), let lat = Double(c[1]) else { continue }
                var attrs = "lat=\"\(String(format: "%.6f", lat))\" lon=\"\(String(format: "%.6f", lon))\""
                var body = ""
                if i < times.count { body += "<time>\(iso(times[i]))</time>" }
                if i < speeds.count { body += "<speed>\(String(format: "%.3f", Double(speeds[i]) / 3.6))</speed>" }
                s += body.isEmpty ? "<trkpt \(attrs)/>\n" : "<trkpt \(attrs)>\(body)</trkpt>\n"
                attrs = ""
            }
        }
        s += "</trkseg></trk></gpx>\n"
        return s
    }

    private static func esc(_ x: String) -> String {
        x.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
}
