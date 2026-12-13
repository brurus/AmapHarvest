import Foundation
import CoreLocation

/// iPhone 端主页实时定位：进入页面即常驻定位，地图显示实时蓝点。
/// 不再包含「开始记录」模式——主页自 v29 起已无记录按钮，
/// 记录由 watchOS 端或后续流程触发，iPhone 端专注展示（蓝点 + 历史轨迹）。
final class LocationTracker: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var authorizationDenied = false
    /// 常驻实时位置（驱动地图蓝点）
    @Published var currentLocation: CLLocation?
    /// iOS 14+ 模糊定位（用户在设置里关了「精确位置」）时为 true
    @Published var accuracyReduced = false

    // MARK: - 最后已知位置持久化（v23）

    private static let lastKnownLatKey = "MotionTrack.lastKnownLat"
    private static let lastKnownLonKey = "MotionTrack.lastKnownLon"
    /// 节流用：上次写入 UserDefaults 的位置（WGS-84）
    private var lastPersistedCoordinate: CLLocationCoordinate2D?

    /// 上次退捕前的最后已知位置（WGS-84，UserDefaults 持久化）。
    /// 冷启动时地图先以该位置居中，避免打开软件地图停在世界视图。
    static var lastKnownLocation: CLLocationCoordinate2D? {
        guard UserDefaults.standard.object(forKey: lastKnownLatKey) != nil,
              UserDefaults.standard.object(forKey: lastKnownLonKey) != nil else { return nil }
        let lat = UserDefaults.standard.double(forKey: lastKnownLatKey)
        let lon = UserDefaults.standard.double(forKey: lastKnownLonKey)
        // 排除从未写入过的默认值 0/0（赤道几内亚湾，无意义）
        guard lat != 0 || lon != 0 else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// 位置变化超过 200 米才写一次（节流：定位每秒回调，不能每秒刷 UserDefaults）
    private func persistLocationIfNeeded(_ coord: CLLocationCoordinate2D) {
        if let last = lastPersistedCoordinate {
            let prev = CLLocation(latitude: last.latitude, longitude: last.longitude)
            let now = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
            if now.distance(from: prev) < 200 { return }
        }
        lastPersistedCoordinate = coord
        UserDefaults.standard.set(coord.latitude, forKey: Self.lastKnownLatKey)
        UserDefaults.standard.set(coord.longitude, forKey: Self.lastKnownLonKey)
    }

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        applyLiveConfig()
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
    }

    func requestPermission() {
        // 常驻实时定位需要「始终」权限（后台也能持续更新蓝点）
        manager.requestAlwaysAuthorization()
        refreshAccuracyAuthorization()
    }

    /// 读取当前是否处于「模糊定位」（iOS 14+，用户在设置里关了精确位置时置 true）
    func refreshAccuracyAuthorization() {
        accuracyReduced = (manager.accuracyAuthorization == .reducedAccuracy)
    }

    // MARK: - 常驻定位（进入页面即显示实时位置）

    /// 进入页面即启动：只更新实时位置，不记录轨迹
    func startLiveUpdates() {
        applyLiveConfig()
        manager.startUpdatingLocation()
    }

    /// 离开页面停止常驻定位
    func stopLiveUpdates() {
        manager.stopUpdatingLocation()
    }

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 常驻实时位置：取最新有效点，更新蓝点 + 持久化最后已知位置
        if let live = locations.last(where: { $0.horizontalAccuracy >= 0 }) {
            currentLocation = live
            persistLocationIfNeeded(live.coordinate)   // v23：供冷启动初始 region 用
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationDenied = (manager.authorizationStatus == .denied
                               || manager.authorizationStatus == .restricted)
        accuracyReduced = (manager.accuracyAuthorization == .reducedAccuracy)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("定位失败: \(error.localizedDescription)")
    }

    // MARK: - Private

    /// 常驻定位配置：10 米档 + fitness 传感器融合（实时蓝点也要精准，v9 从 HundredMeters 提升）
    private func applyLiveConfig() {
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .fitness
    }
}
