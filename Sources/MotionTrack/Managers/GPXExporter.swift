import Foundation
import CoreLocation

/// 把轨迹导出为 GPX 文件，可导入 Keep / Strava / 两步路等
enum GPXExporter {
    static func gpx(from route: [CLLocation], name: String) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="MotionTrack" xmlns="http://www.topografix.com/GPX/1/1">
          <trk>
            <name>\(name.xmlEscaped)</name>
            <trkseg>

        """
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        for location in route {
            xml += """
                <trkpt lat="\(location.coordinate.latitude)" lon="\(location.coordinate.longitude)">
                  <ele>\(location.altitude)</ele>
                  <time>\(formatter.string(from: location.timestamp))</time>
                </trkpt>

            """
        }
        xml += """
            </trkseg>
          </trk>
        </gpx>
        """
        return xml
    }
}

private extension String {
    var xmlEscaped: String {
        replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
