import Foundation

// MARK: - 轨迹文件解析（GPX / KML / 高德JSON / CSV 自动识别）

struct GPXPoint: Sendable {
    var lat: Double = 0
    var lon: Double = 0
    var time: Date?
    var speed: Double?
}

struct GPXTrack: Sendable {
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

// MARK: - GPX 解析（正则直扫为主，XMLParser 为备用诊断）

final class GPXXMLDelegate: NSObject, XMLParserDelegate {
    private(set) var track = GPXTrack()
    private(set) var elementCount = 0
    private var cur = GPXPoint()
    private var inTime = false
    private var inSpeed = false
    private var timeBuf = ""
    private var speedBuf = ""

    func parser(_ p: XMLParser, didStartElement n: String, _: String?, _: String?, attributes a: [String: String]) {
        elementCount += 1
        switch n {
        case "trkpt", "rtept", "wpt":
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

// MARK: - KML 解析（<coordinates> / <gx:coord>）

final class KMLDelegate: NSObject, XMLParserDelegate {
    private(set) var track = GPXTrack()
    private var inCoords = false
    private var inGXCoord = false
    private var buf = ""

    /// 外部设置轨迹名（track 是 private(set)，只能在类内改）
    func setName(_ n: String) { track.name = n }

    func parser(_ p: XMLParser, didStartElement n: String, _: String?, _: String?, attributes _: [String: String]) {
        let tag = (n as NSString).replacingOccurrences(of: "gx:", with: "")  // 去命名空间前缀 gx:coord
        if tag == "coordinates" || tag == "coord" {
            inCoords = tag == "coordinates"; inGXCoord = tag == "coord"; buf = ""
        }
    }
    func parser(_: XMLParser, foundCharacters s: String) {
        if inCoords || inGXCoord { buf += s }
    }
    func parser(_: XMLParser, didEndElement n: String, _: String?, _: String?) {
        let tag = (n as NSString).replacingOccurrences(of: "gx:", with: "")
        guard inCoords || inGXCoord else { return }
        let text = buf.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        // <coordinates>：lon,lat[,alt] lon,lat … ；<gx:coord>：lon,lat[,alt] 单点
        for token in text.split(whereSeparator: { $0 == " " }) {
            let c = token.split(separator: ",")
            if c.count >= 2, let lo = Double(c[0]), let la = Double(c[1]) {
                track.points.append(GPXPoint(lat: la, lon: lo))
            }
        }
        inCoords = false; inGXCoord = false; buf = ""
    }
}

// MARK: - 总入口

enum GPXImporter {
    struct ParseResult {
        var track: GPXTrack?
        var diagnostic: String
    }

    static func parse(url: URL) -> ParseResult {
        let r = parseAll(url: url)
        return ParseResult(track: r.tracks.first, diagnostic: r.diagnostic)
    }

    /// 多轨迹解析：每个 <trk> 一条轨迹（支持 707 条合装的大文件）
    static func parseAll(url: URL) -> (tracks: [GPXTrack], diagnostic: String) {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return ([], "无法读取文件：\(url.lastPathComponent)")
        }
        let fallbackName = url.deletingPathExtension().lastPathComponent
        let bytes = data.count
        guard let text = String(data: data, encoding: .utf8) else {
            return ([], "文件 \(bytes) 字节 · 非 UTF-8 文本")
        }

        // ---- 按 <trk> 块切分 ----
        var tracks: [GPXTrack] = []
        let trkRe = try! NSRegularExpression(pattern: "<trk\\b[^>]*>([\\s\\S]*?)</trk>")
        let ns = text as NSString
        for m in trkRe.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let block = ns.substring(with: m.range(at: 1))
            let pts = scanPoints(block)
            guard !pts.isEmpty else { continue }
            let nm = firstTagContent(block, "name") ?? ""
            tracks.append(GPXTrack(name: nm.isEmpty ? fallbackName : nm, points: pts))
        }
        if !tracks.isEmpty {
            let total = tracks.reduce(0) { $0 + $1.points.count }
            return (tracks, "GPX · \(bytes) 字节 · \(tracks.count) 条轨迹 · 共 \(total) 个点")
        }

        // ---- 兜底：无 <trk> 结构，全文扫点当单轨迹 ----
        let headText = String(data: data.prefix(2048), encoding: .utf8) ?? ""
        let lower = headText.lowercased()
        if lower.contains("<kml") || (url.pathExtension.lowercased() == "kml" && lower.contains("<")) {
            let r = parseKML(data, name: fallbackName, bytes: bytes)
            return (r.track.map { [$0] } ?? [], r.diagnostic)
        }
        let pts = scanPoints(text)
        if !pts.isEmpty {
            let nm = firstTagContent(text, "name") ?? ""
            return ([GPXTrack(name: nm.isEmpty ? fallbackName : nm, points: pts)],
                    "GPX · \(bytes) 字节 · 正则扫出 \(pts.count) 个点（单轨迹）")
        }
        let trimmed = headText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            let r = parseJSONFile(data, name: fallbackName, bytes: bytes)
            return (r.track.map { [$0] } ?? [], r.diagnostic)
        }
        if lower.contains("<html") || lower.contains("<!doctype") {
            return ([], "文件 \(bytes) 字节\n内容是 HTML 网页，不是轨迹文件\n文件头: \(snip(headText))")
        }
        let r = parseCSV(data, name: fallbackName, bytes: bytes)
        return (r.track.map { [$0] } ?? [], r.diagnostic)
    }

    /// 块内扫 trkpt/rtept/wpt（自闭合与带正文混排、属性乱序、time/speed 提取）
    static func scanPoints(_ text: String) -> [GPXPoint] {
        var pts: [GPXPoint] = []
        let tagRe = try! NSRegularExpression(pattern:
            "<(?:trkpt|rtept|wpt)\\b([^>]*?)/>|<(trkpt|rtept|wpt)\\b([^>]*?)>([\\s\\S]*?)</\\2>")
        let ns = text as NSString
        for m in tagRe.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let isSelfClosing = m.range(at: 1).location != NSNotFound
            let attrStr = ns.substring(with: isSelfClosing ? m.range(at: 1) : m.range(at: 3))
            let la = attrNum(attrStr, "lat"), lo = attrNum(attrStr, "lon")
            guard la != 0 || lo != 0 else { continue }
            var pt = GPXPoint(lat: la, lon: lo)
            if !isSelfClosing {
                let body = ns.substring(with: m.range(at: 4))
                if let t = innerTag(body, "time").flatMap(isoDate) { pt.time = t }
                if let s = innerTag(body, "speed").flatMap({ Double($0) }) { pt.speed = s }
            }
            pts.append(pt)
        }
        return pts
    }

    // MARK: GPX
    private static func parseGPX(_ data: Data, name: String, bytes: Int) -> ParseResult {
        guard let text = String(data: data, encoding: .utf8) else {
            return ParseResult(track: nil,
                diagnostic: "GPX · \(bytes) 字节 · 非 UTF-8")
        }
        // ---- 主路：正则直扫（不依赖 XMLParser）----
        // 自闭合在前，防止混排文件里开标签吞掉后续正文
        var pts: [GPXPoint] = []
        let tagRe = try! NSRegularExpression(pattern:
            "<(?:trkpt|rtept|wpt)\\b([^>]*?)/>|<(trkpt|rtept|wpt)\\b([^>]*?)>([\\s\\S]*?)</\\2>")
        let ns = text as NSString
        for m in tagRe.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let isSelfClosing = m.range(at: 1).location != NSNotFound
            let attrStr = ns.substring(with: isSelfClosing ? m.range(at: 1) : m.range(at: 3))
            let la = attrNum(attrStr, "lat"), lo = attrNum(attrStr, "lon")
            guard la != 0 || lo != 0 else { continue }
            var pt = GPXPoint(lat: la, lon: lo)
            if !isSelfClosing {
                let body = ns.substring(with: m.range(at: 4))
                if let t = innerTag(body, "time").flatMap(isoDate) { pt.time = t }
                if let s = innerTag(body, "speed").flatMap({ Double($0) }) { pt.speed = s }
            }
            pts.append(pt)
        }
        let trackName = firstTagContent(text, "name") ?? ""
        if !pts.isEmpty {
            return ParseResult(track: GPXTrack(name: trackName.isEmpty ? name : trackName, points: pts),
                               diagnostic: "GPX · \(bytes) 字节 · 正则扫出 \(pts.count) 个点")
        }

        // ---- 备用：XMLParser + 回调计数诊断 ----
        let p = XMLParser(data: data)
        let d = GPXXMLDelegate()
        p.delegate = d
        _ = p.parse()
        if !d.track.points.isEmpty {
            if d.track.name.isEmpty { d.setName(name) }
            return ParseResult(track: d.track, diagnostic: "GPX · \(bytes) 字节 · XMLParser \(d.track.points.count) 个点")
        }
        var diag = "文件 \(bytes) 字节 · 正则 0 点 · XMLParser 回调 \(d.elementCount) 个元素 · 解析出 \(d.track.points.count) 个点"
        if let e = p.parserError {
            diag += "\nXML错误: \(e.localizedDescription)（行 \(p.lineNumber) 列 \(p.columnNumber)）"
        }
        diag += "\n文件头: \(snip(String(data: data.prefix(200), encoding: .utf8) ?? ""))"
        return ParseResult(track: nil, diagnostic: diag)
    }

    // MARK: 属性/子标签小工具
    private static func attrNum(_ s: String, _ key: String) -> Double {
        let re = try! NSRegularExpression(pattern: "\(key)\\s*=\\s*\"([^\"]+)\"")
        guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return 0 }
        return Double((s as NSString).substring(with: m.range(at: 1))) ?? 0
    }
    private static func innerTag(_ s: String, _ tag: String) -> String? {
        let re = try! NSRegularExpression(pattern: "<\(tag)\\b[^>]*>([\\s\\S]*?)</\(tag)>")
        guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        let v = (s as NSString).substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }
    private static func firstTagContent(_ s: String, _ tag: String) -> String? {
        innerTag(s, tag)
    }
    private static func isoDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f2.date(from: s)
    }

    // MARK: KML（正则直扫 <coordinates> / <gx:coord>）
    private static func parseKML(_ data: Data, name: String, bytes: Int) -> ParseResult {
        guard let text = String(data: data, encoding: .utf8) else {
            return ParseResult(track: nil, diagnostic: "KML · \(bytes) 字节 · 非 UTF-8")
        }
        var pts: [GPXPoint] = []
        let re = try! NSRegularExpression(pattern:
            "<(?:[a-zA-Z]+:)?(coordinates|coord)\\b[^>]*>([\\s\\S]*?)</(?:[a-zA-Z]+:)?\\1>")
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let body = (text as NSString).substring(with: m.range(at: 2))
            for token in body.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
                let c = token.split(separator: ",")
                if c.count >= 2, let lo = Double(c[0]), let la = Double(c[1]) {
                    pts.append(GPXPoint(lat: la, lon: lo))
                }
            }
        }
        pts = valid(pts)
        if !pts.isEmpty {
            return ParseResult(track: GPXTrack(name: name, points: pts),
                               diagnostic: "KML · \(bytes) 字节 · 正则扫出 \(pts.count) 个点")
        }
        return ParseResult(track: nil,
            diagnostic: "KML 但没解析出坐标 · \(bytes) 字节\n文件头: \(snip(String(data: data.prefix(200), encoding: .utf8) ?? ""))")
    }

    // MARK: JSON（高德行程导出：polyline "lng,lat;lng,lat" / 点对象数组）
    private static func parseJSONFile(_ data: Data, name: String, bytes: Int) -> ParseResult {
        var pts: [GPXPoint] = []
        if let obj = try? JSONSerialization.jsonObject(with: data) {
            collect(from: obj, into: &pts)
        }
        pts = valid(pts)
        if !pts.isEmpty {
            return ParseResult(track: GPXTrack(name: name, points: pts),
                               diagnostic: "JSON · \(bytes) 字节 · \(pts.count) 个点")
        }
        return ParseResult(track: nil,
            diagnostic: "JSON · \(bytes) 字节 · 没找到可用的坐标字段\n文件头: \(snip(String(data: data.prefix(200), encoding: .utf8) ?? ""))")
    }

    /// 已在 collect 内显式处理的键，values 递归时跳过（防重复收集）
    private static let handledKeys: Set<String> = [
        "lng", "longitude", "lon", "lat", "latitude",
        "polyline", "line", "coords", "path", "track", "points"
    ]

    /// 递归收集：点对象（lng/lat、longitude/latitude）与 polyline 字符串
    private static func collect(from obj: Any, into pts: inout [GPXPoint]) {
        switch obj {
        case let dict as [String: Any]:
            let lngs = [dict["lng"], dict["longitude"], dict["lon"]].compactMap { $0 }
            let lats = [dict["lat"], dict["latitude"]].compactMap { $0 }
            if let lo = num(lngs.first), let la = num(lats.first) {
                pts.append(GPXPoint(lat: la, lon: lo))
            }
            for k in handledKeys where !["lng", "longitude", "lon", "lat", "latitude"].contains(k) {
                if let s = dict[k] as? String { polyline(s, into: &pts) }
            }
            for (k, v) in dict where !handledKeys.contains(k) {
                collect(from: v, into: &pts)
            }
        case let arr as [Any]:
            for v in arr { collect(from: v, into: &pts) }
        default: break
        }
    }

    private static func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let s = v as? String { return Double(s) }
        return nil
    }

    /// "lng,lat;lng,lat" / "lng,lat lng,lat" / "lng,lat|lng,lat"
    private static func polyline(_ s: String, into pts: inout [GPXPoint]) {
        for pair in s.split(whereSeparator: { ";| \n\r\t".contains($0) }) {
            let c = pair.split(separator: ",")
            if c.count >= 2, let lo = Double(c[0]), let la = Double(c[1]) {
                pts.append(GPXPoint(lat: la, lon: lo))
            }
        }
    }

    // MARK: CSV / 纯文本（每行 lng,lat 或 lat,lng 自动判向）
    private static func parseCSV(_ data: Data, name: String, bytes: Int) -> ParseResult {
        guard let text = String(data: data, encoding: .utf8) else {
            return ParseResult(track: nil,
                diagnostic: "文件 \(bytes) 字节 · 非 UTF-8 文本，格式未识别\n文件头(hex): \(data.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " "))")
        }
        var pts: [GPXPoint] = []
        var sawLngFirst = 0, sawLatFirst = 0
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let c = line.split(whereSeparator: { ",;\t ".contains($0) })
            guard c.count >= 2, let a = Double(c[0]), let b = Double(c[1]) else { continue }
            // 经度绝对值通常大于纬度（中国 73~135 vs 3~54）
            if abs(a) > abs(b) { sawLngFirst += 1; pts.append(GPXPoint(lat: b, lon: a)) }
            else { sawLatFirst += 1; pts.append(GPXPoint(lat: a, lon: b)) }
        }
        // 若判定列序与多数行相反，重排
        if sawLatFirst > sawLngFirst * 3 {
            pts = pts.map { GPXPoint(lat: $0.lon, lon: $0.lat) }
        }
        pts = valid(pts)
        if !pts.isEmpty {
            return ParseResult(track: GPXTrack(name: name, points: pts),
                               diagnostic: "CSV · \(bytes) 字节 · \(pts.count) 个点")
        }
        return ParseResult(track: nil,
            diagnostic: "文件 \(bytes) 字节 · 识别不出任何轨迹格式（GPX/KML/JSON/CSV 都试过了）\n文件头: \(snip(text))")
    }

    // MARK: 公共
    /// 剔除明显非法坐标（0,0 / 超范围）
    private static func valid(_ pts: [GPXPoint]) -> [GPXPoint] {
        pts.filter { p in
            p.lat != 0 && p.lon != 0 && abs(p.lat) <= 90 && abs(p.lon) <= 180
        }
    }

    /// 文件头诊断摘要：压平换行、截 160 字符
    private static func snip(_ s: String) -> String {
        let flat = s
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ⏎ ")
            .trimmingCharacters(in: .whitespaces)
        return String(flat.prefix(160))
    }

    static func haversine(_ la1: Double, _ lo1: Double, _ la2: Double, _ lo2: Double) -> Double {
        let R = 6371000.0, r = Double.pi / 180
        let dla = (la2 - la1) * r, dlo = (lo2 - lo1) * r
        let x = pow(sin(dla/2), 2) + cos(la1*r) * cos(la2*r) * pow(sin(dlo/2), 2)
        return 2 * R * asin(sqrt(x))
    }
}
