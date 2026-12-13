import SwiftUI
import MapKit
import CoreLocation
import QuartzCore

/// WGS-84（GPS 原始坐标）→ GCJ-02（中国火星坐标）转换
///
/// 为什么需要：CLLocationManager 输出的是 WGS-84；MKMapView 中国大陆底图是
/// GCJ-02（数据源高德，国测局强制加密）。把 WGS-84 坐标直接画上去，蓝点和
/// 轨迹会整体平移几十到几百米（固定偏移、不随 GPS 精度变化）。
/// 只转中国境内坐标，境外原样返回（Apple 国际图源是 WGS-84）。
/// 存储层与 GPX 导出保持 WGS-84 国际标准不变，只在地图渲染前转换。
enum CoordinateConverter {
    private static let a: Double = 6378245.0
    private static let ee: Double = 0.00669342162296594323

    static func wgs84ToGcj02(_ coord: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard !outOfChina(coord) else { return coord }
        let adjustLat = transformLat(x: coord.longitude - 105.0, y: coord.latitude - 35.0)
        let adjustLon = transformLon(x: coord.longitude - 105.0, y: coord.latitude - 35.0)
        let radLat = coord.latitude / 180.0 * Double.pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        let lat = coord.latitude + (adjustLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * Double.pi)
        let lon = coord.longitude + (adjustLon * 180.0) / (a / sqrtMagic * cos(radLat) * Double.pi)
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// 带海拔/精度的整体转换（实时蓝点用）
    static func convert(_ location: CLLocation) -> CLLocation {
        CLLocation(coordinate: wgs84ToGcj02(location.coordinate),
                   altitude: location.altitude,
                   horizontalAccuracy: location.horizontalAccuracy,
                   verticalAccuracy: location.verticalAccuracy,
                   timestamp: location.timestamp)
    }

    /// 中国大致范围（矩形近似）：境外坐标不转换
    private static func outOfChina(_ coord: CLLocationCoordinate2D) -> Bool {
        !(coord.longitude > 73.66 && coord.longitude < 135.05
          && coord.latitude > 3.86 && coord.latitude < 53.55)
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * Double.pi) + 40.0 * sin(y / 3.0 * Double.pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * Double.pi) + 320.0 * sin(y * Double.pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * Double.pi) + 40.0 * sin(x / 3.0 * Double.pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * Double.pi) + 300.0 * sin(x / 30.0 * Double.pi)) * 2.0 / 3.0
        return ret
    }
}

/// 地图：实时轨迹 + 系统原生定位蓝点（showsUserLocation，带朝向箭头），背景叠加历史轨迹（historyRoutes）
///
/// 四种视野模式：
/// - 有轨迹（记录中 / 详情页查看历史）：视野覆盖整条轨迹，随点数变化 fit
/// - 单点：居中显示
/// - 未记录 + 历史已加载到位：有历史则定位就绪后一次性 fit 蓝点 + 最近
///   recentFitCount 次轨迹（蓝点居中，span = 2×蓝点到最远轨迹点距离×余量，
///   clamp 到 [recentFitFallbackMeters(1200), recentFitMeterLimit(2000)]：下限
///   与 makeUIView 初始视野对齐避免缩小跳变，上限封顶不放大到全城——v24）；
///   didRecentFit 守卫只 fit 一次，之后地图完全交给用户自由浏览（第四分支同步加
///   !didRecentFit 守卫，fit 后任何定位更新都不抢回——v22 修复「fit 完被缩回 800m」）
/// - 未记录 + 历史已加载到位 + 无历史轨迹（全新用户）：地图跟随蓝点
///   （每秒定位更新只做小幅跟随，不抖动；lastFollowCenter 由 makeUIView 用
///   最后已知位置初始化，没怎么动时零跳变）
/// - 历史加载中（historyLoaded = false）：视野段什么都不做，地图停 makeUIView
///   的初始 region（最后已知位置 800m，无则世界视图），数据齐了一次性到位。
///   v23：v22 及以前加载中无守卫，定位先到会先把地图摆到 800m，历史到达后再
///   fit——「世界视图 → 800m → fit」两段跳变就是 Boss 反馈的「显示不完全，
///   卡顿一下才完全显示」的根因
/// historyRoutes 非空时（主页）：历史轨迹橙色叠加为背景
///
/// 渲染时序约定（v18 修复「打开软件轨迹不显示」后确立，改动前必读）：
/// - updateUIView 内**先设置 region、后 add overlay**：异步数据（HealthKit 历史轨迹）
///   到达时 region 已稳定，折线才能在正确的可见区域上被绘制
/// - region 一步到位：center 与首次 fit 均 `animated: false`。动画的提交帧不会重新
///   布局动画期间 add 的 overlay（其绘制矩形停留在添加时刻的可见区域）——这正是
///   v8~v17 主页打开轨迹空白、手动滑一下才出现的根因；持续 fit（记录中轨迹生长）
///   保持 animated: true 做平滑扩展，偶发丢帧会被下一秒的重画补救
struct RouteMapView: UIViewRepresentable {
    /// 主页历史轨迹配色：低饱和柔和色板（6 色循环，按时间顺序取色），
    /// 任意条数都分得清且整体不刺眼；alpha 仍由 historyFadeProgress 控。避开 systemBlue（实时轨迹用）。
    private static let historySoftPalette: [UIColor] = [
        UIColor(hue: 0.98, saturation: 0.35, brightness: 0.90, alpha: 1), // 柔红
        UIColor(hue: 0.07, saturation: 0.40, brightness: 0.91, alpha: 1), // 柔橙
        UIColor(hue: 0.15, saturation: 0.34, brightness: 0.90, alpha: 1), // 柔黄
        UIColor(hue: 0.33, saturation: 0.30, brightness: 0.86, alpha: 1), // 柔绿
        UIColor(hue: 0.52, saturation: 0.30, brightness: 0.86, alpha: 1), // 柔青
        UIColor(hue: 0.62, saturation: 0.32, brightness: 0.88, alpha: 1), // 柔蓝
    ]

    /// 主页 fit 的最大跨度（米）：最近 N 次轨迹包围盒超过此值即「地图太大」，
    /// 触发分级降级（见 fitRecentRoutes）。1500m ≈ 日常活动范围上限（v26 收紧：
    /// v24 用 2000m 时初始 1200m → fit 最大 1.67x 跳变，在 MapKit 瓦片异步加载下
    /// 仍显突兀；收到 1500m 后最大跳变 ≤ 1.25x，几乎无感）。
    /// v21 新增：Boss 反馈 v20「打开地图放得很大」——跨区运动时 3 次轨迹
    /// 包围盒横跨全城，直接 fit 会 zoom out 过度（与 v14 全览被否同根）。
    private static let recentFitMeterLimit: Double = 1500

    /// 主页 fit 边缘余量系数：span = 2 × 蓝点到最远轨迹点距离 × 此系数（1.1 = 10% 余量）
    private static let recentFitEdgeInset: Double = 1.1

    /// 降级兜底的固定视野（米）：以蓝点为中心的固定视野
    private static let recentFitFallbackMeters: Double = 1200

    /// 收拢/渐显时长（秒）：c67 起首开 fit 改为自定义逐帧动画（CADisplayLink 每帧
    /// setRegion(animated:false) 视野插值 + 同步推进 history 渐显），时长由
    /// Coordinator.collapseAnimDuration 控制（0.4s）。原 collapseFadeDuration 常量已移除。

    let coordinates: [CLLocationCoordinate2D]
    /// 实时定位（nil = 尚无定位，蓝点与精度圈隐藏）
    var userLocation: CLLocation?
    /// 历史轨迹（主页叠加）：多条 WGS-84 轨迹（外层=每次运动，内层=轨迹点），橙色背景显示
    var historyRoutes: [[CLLocationCoordinate2D]] = []
    /// 历史轨迹是否已加载到位（RecordView 的 historyLoaded；false = HealthKit 查询进行中）。
    /// v23：加载中时视野段什么都不做，等数据齐了一次性 fit/跟随——v22 及以前加载中
    /// 无守卫，定位先到先把地图摆到 800m，历史到达后再 fit，两段跳变即 Boss 反馈的
    /// 「显示不完全，卡顿一下才完全显示」。默认 true 保持详情页等调用点行为不变。
    var historyLoaded: Bool = true
    /// v31 修正47：是否允许用户手势操作地图（平移/缩放）。默认 true（主页实时浏览不变）。
    /// 详情页传 false：地图纯展示——Boss「把地图显示内容修改成无法手滑移动」：地图区域
    /// 的滑动手势直接穿透给外层 ScrollView 滚卡片，地图内容本身不动。
    var interactive: Bool = true
    /// v31c90：简化版定位按钮触发信号。ContentView 每次点击 +1，updateUIView 比对
    /// Coordinator.lastRecenterNonce，只在变化时执行一次「回当前定位位置」
    /// （不旋转、不持续跟随方向，纯回中）。
    @Binding var recenterNonce: Int

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.mapType = .standard
        // v31 修正60：去掉自绘蓝圈，改用系统原生定位蓝点（showsUserLocation）。
        // 方向标识用系统 userTrackingMode = .followWithHeading（原生蓝点带朝向箭头并自动
        // 跟随/旋转到朝向），updateUIView 里按 interactive 设一次。
        // v31 修正：定位蓝点显示随 interactive——主页 interactive=true 显示系统蓝点定位；
        // 详情页 interactive=false 仅用于展示地图轨迹，Boss 要求不显示定位蓝点。
        mapView.showsUserLocation = interactive
        // v31 修正47：interactive = false（详情页）时禁掉用户平移/缩放手势——地图纯
        // 展示，地图区域的滑动手势穿透给外层 ScrollView 滚卡片（Boss：地图显示内容
        // 无法手滑移动）。主页默认 true，实时自由浏览行为不变。
        mapView.isScrollEnabled = interactive
        mapView.isZoomEnabled = interactive
        // v23：初始 region 用上次最后已知位置居中，消灭打开时的世界视图。
        // v24：初始量级从 800m 提到 recentFitFallbackMeters(1200m)，与 fit 分支的
        // span 下限对齐——这样数据齐后 fit 的跳变幅度 ≤ 1.67x（1200→最多 2000），
        // 瓦片高度重叠、已缓存，消除「卡一下才显示完整」的观感（v23 初始 800m 与
        // fit 1500~2000m 差距大，跳变明显）。
        // 跟随中心初始化为该位置：老用户没怎么动时跟随分支因 30m 防抖直接跳过，零跳变。
        if let last = LocationTracker.lastKnownLocation {
            let gc = CoordinateConverter.wgs84ToGcj02(last)
            mapView.setRegion(MKCoordinateRegion(center: gc,
                                                 latitudinalMeters: RouteMapView.recentFitFallbackMeters,
                                                 longitudinalMeters: RouteMapView.recentFitFallbackMeters),
                              animated: false)
            context.coordinator.lastFollowCenter = last
        }
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        let coordinator = context.coordinator

        // 坐标系转换：入参是 WGS-84（定位原始坐标），喂给 MapKit 前统一转 GCJ-02
        // （境内转换、境外原样）。防抖距离判断仍用 WGS-84 真实位移。
        let gcCoordinates = coordinates.map(CoordinateConverter.wgs84ToGcj02)

        // ---- 视野（必须先于 overlay：region 一步到位后再 add 折线，
        //      异步到达的历史轨迹才能在稳定的可见区域上被正确绘制）----
        // v31 修正60：主页（interactive）相机交给系统 userTrackingMode 跟随 + 朝向，
        // 相机完全交给下方自绘 fit（首开收拢 + 历史橙线渐显）；方向标识已在 c63 去掉，
        // 不再用 followWithHeading（它会立即接管相机、覆盖 fit 收拢动画）。
        // 主页（interactive，coordinates 恒空）与详情页（!interactive）均走下方自绘 fit。
        if !interactive || coordinates.isEmpty {
        if coordinates.count > 1 {
            // 有轨迹：视野覆盖整条轨迹。
            // - 记录中：随轨迹生长持续 fit（点数变化才执行）
            // - 详情页查看历史（无实时定位传入）：fit 一次后不再抢回，
            //   用户可自由平移缩放（v8 曾把此路径漏掉，导致详情页地图停在世界视图看不见轨迹）
            if coordinates.count != coordinator.lastFittedRouteCount {
                let polyline = MKPolyline(coordinates: gcCoordinates, count: gcCoordinates.count)
                // 首次 fit 一步到位（animated: false）：v8~v17「打开软件轨迹不显示、
                // 手动滑一下才出现」的根因就是 region 动画与异步 addOverlay 的跨帧竞争
                // （动画提交帧不重新布局动画期间 add 的 overlay）。持续 fit（记录中生长）
                // 保持 animated: true，视野平滑扩展，偶发丢帧被下一秒重画补救。
                let isFirstFit = coordinator.lastFittedRouteCount < 0
                mapView.setVisibleMapRect(polyline.boundingMapRect,
                                          edgePadding: UIEdgeInsets(top: 60, left: 60, bottom: 60, right: 60),
                                          animated: !isFirstFit)
                coordinator.lastFittedRouteCount = coordinates.count
            }
        } else if let single = coordinates.first {
            // 只有 1 个轨迹点：无包围盒可 fit，直接居中（转 GCJ-02 后）
            center(on: CoordinateConverter.wgs84ToGcj02(single), mapView: mapView)
        } else if historyLoaded, !coordinator.didRecentFit {
            // 历史数据已到位 + 未 fit 过（v23 重构）：
            // - 有历史：fit 蓝点 + 最近 recentFitCount 次轨迹；定位未就绪时
            //   fitRecentRoutes 返回 false，不置 didRecentFit，等下次 updateUIView
            //   （定位回调驱动）数据齐了一次性到位
            // - 无历史（真全新用户）：800m 蓝点跟随，移动超 30 米才平移（防抖）；
            //   lastFollowCenter 已由 makeUIView 用最后已知位置初始化，常见零跳变
            // !historyLoaded（查询进行中）：不进任何视野分支，地图停初始 region
            //   ——v23 修复「世界视图 → 800m → fit」两段跳变（Boss 反馈「显示不完全，
            //   卡顿一下才完全显示」根因：v22 加载中无守卫，定位先到先摆 800m）
            // !didRecentFit 守卫（v22）：fit 过就彻底不跟随，地图交给用户。
            let recent = historyRoutes.filter { $0.count > 1 }
            if recent.isEmpty {
                // v31c85：实时定位未就绪时用上次已知位置兜底居中（与 fit 分支一致），
                // 避免全新用户首开也死等定位导致视野停在初始 region。
                let effectiveLoc = userLocation ?? LocationTracker.lastKnownLocation.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
                if let loc = effectiveLoc {
                    let gcCenter = CoordinateConverter.wgs84ToGcj02(loc.coordinate)
                    if let last = coordinator.lastFollowCenter {
                        if loc.distance(from: CLLocation(latitude: last.latitude, longitude: last.longitude)) > 30 {
                            center(on: gcCenter, mapView: mapView)
                            coordinator.lastFollowCenter = loc.coordinate
                        }
                    } else {
                        center(on: gcCenter, mapView: mapView)
                        coordinator.lastFollowCenter = loc.coordinate
                    }
                }
            } else if fitRecentRoutes(on: mapView, recent: Array(recent), userLocation: userLocation?.coordinate) {
                coordinator.didRecentFit = true
                coordinator.lastFollowCenter = nil
            }
        }
        }

        // ---- 当前轨迹折线：仅在点数变化时重画，避免每秒重建闪烁 ----
        // （removeOverlays 按 title 精确移除 live，不会误删 history 总览折线）
        if coordinates.count != coordinator.lastRouteCount {
            mapView.removeOverlays(mapView.overlays.filter { ($0 as? MKPolyline)?.title == "live" })
            coordinator.lastRouteCount = coordinates.count
            if gcCoordinates.count > 1 {
                let polyline = MKPolyline(coordinates: gcCoordinates, count: gcCoordinates.count)
                polyline.title = "live"
                mapView.addOverlay(polyline, level: .aboveRoads)
            }
        }

        // ---- 历史轨迹（主页叠加）：全部 historyRoutes 叠加（Boss 要求全量显示，c82）。
        //      数据签名变化才重画。注意：历史记录很多时一次性 addOverlay 有 v24 曾有的
        //      卡顿风险（几十次轨迹同帧渲染），若实测卡顿再回落到最近 N 条或分级抽稀。
        let recentForOverlay = historyRoutes
        let historySignature = recentForOverlay.count * 1_000_000
            + recentForOverlay.reduce(0) { $0 + $1.count }
        if historySignature != coordinator.lastHistorySignature {
            mapView.removeOverlays(mapView.overlays.filter { ($0 as? MKPolyline)?.title == "history" })
            coordinator.lastHistorySignature = historySignature
            for (i, route) in recentForOverlay.enumerated() where route.count > 1 {
                let gcRoute = route.map(CoordinateConverter.wgs84ToGcj02)
                let polyline = MKPolyline(coordinates: gcRoute, count: gcRoute.count)
                polyline.title = "history"
                polyline.subtitle = String(i)
                mapView.addOverlay(polyline, level: .aboveRoads)
            }
        }

        // v31 修正60：蓝点改系统原生（showsUserLocation），不再手绘 annotation/精度圈，
        // 故此处不再调用 updateLiveAnnotation / removeLiveAnnotation。

        // v31 修正60：系统原生定位 + 方向标识。等地图入视图层级后设一次 userTrackingMode：
        // interactive（主页）用 followWithHeading（原生蓝点带朝向箭头并自动跟随/旋转）；
        // 方向标识已去掉：主页/详情页均 .none，相机完全交给上方自绘 fit（首开收拢 + 橙线渐显），
        // 不再用 followWithHeading 抢相机（c63：followWithHeading 与 fit 动画互斥，会覆盖收拢动画）。
        if !coordinator.didSetupTracking {
            coordinator.didSetupTracking = true
            mapView.setUserTrackingMode(.none, animated: false)
        }

        // v31c90：简化版定位按钮——点一下回到当前定位位置（不旋转、不持续跟随方向）。
        // nonce 触发：每次点击 +1，与 Coordinator.lastRecenterNonce 比对，只在变化时
        // 执行一次，避免 SwiftUI 任意刷新重复把地图拽回定位点。
        if recenterNonce != coordinator.lastRecenterNonce {
            coordinator.lastRecenterNonce = recenterNonce
            recenterToUser(mapView: mapView)
        }
    }

    private func center(on coordinate: CLLocationCoordinate2D, mapView: MKMapView) {
        let region = MKCoordinateRegion(center: coordinate,
                                        latitudinalMeters: RouteMapView.recentFitFallbackMeters,
                                        longitudinalMeters: RouteMapView.recentFitFallbackMeters)
        // animated: false 一步到位：region 动画的提交帧不会重新布局动画期间 add 的
        // overlay，这是 v8~v17「打开软件轨迹不显示、手动滑一下才出现」的根因之一。
        // 蓝点跟随每秒最多触发一次，无动画不影响观感。
        mapView.setRegion(region, animated: false)
    }

    /// v31c90：简化版定位——回到当前定位位置（不旋转、不持续跟随方向）。
    /// 取最后已知位置（WGS-84）转 GCJ-02 对齐底图（与 makeUIView 首屏一致），
    /// 无则退回 mapView.userLocation。setRegion(animated:) 平滑回中，不抢相机动画。
    private func recenterToUser(mapView: MKMapView) {
        var wgs: CLLocationCoordinate2D? = LocationTracker.lastKnownLocation
        if wgs == nil { wgs = mapView.userLocation.location?.coordinate }
        guard let wgs else { return }
        let gc = CoordinateConverter.wgs84ToGcj02(wgs)
        let region = MKCoordinateRegion(
            center: gc,
            latitudinalMeters: RouteMapView.recentFitFallbackMeters,
            longitudinalMeters: RouteMapView.recentFitFallbackMeters)
        mapView.setRegion(region, animated: true)
    }

    /// 主页打开 fit：蓝点居中 + 最近轨迹，地图保持「正常比例」（v22/v24）。
    /// 与 v21 的差别：① 一律以蓝点为中心（span 覆盖「蓝点到最近 N 次全部轨迹点
    /// 的最大距离」× 2 × 余量系数），Boss 反馈 v21「不是以定位为中心显示」；
        /// ② 定位未就绪时用上次已知位置兜底 fit（返回 false 仅当两者皆空，等定位和历史都齐了
        /// 一次性到位，避免「800m 停留 → fit」两段跳变卡顿）。v31c85：弃用「实时定位没到就死等」，
        /// 根治首开第一次滑动才 fit / 跳回定位的卡顿。
    /// v24：span 下限锁 recentFitFallbackMeters(1200m)（与 makeUIView 初始视野对齐，
    /// 避免 fit 比初始更小导致「缩小跳变」），上限锁 recentFitMeterLimit(2000m)
    /// （封顶不放大到全城，v21 教训）；最终落在区间 [1200, 2000]，跳变幅度 ≤ 1.67x、
    /// 瓦片高度重叠，消除「卡一下才显示完整」。超限（单次极长轨迹）直接取上限，
    /// 不再「先 N 次后 1 次」分级——因为下限已保证不缩小，阶梯降级反而引入额外跳变。
    private func fitRecentRoutes(on mapView: MKMapView,
                                 recent: [[CLLocationCoordinate2D]],
                                 userLocation: CLLocationCoordinate2D?) -> Bool {
        // v31c85：首开 fit 原「无实时定位就不 fit（等定位回调）」，但实时定位常拖到用户
        // 首次滑动才返回，导致 didRecentFit 首滑才置位、收拢动画首滑才跑（表现=第一次滑动
        // 卡顿并跳回定位位置）。改用「实时定位 ?? 上次已知位置」兜底：老用户 lastKnownLocation
        // 早已就绪，历史到位即 fit，根治回跳；真正首次授权（两者皆空）才等定位回调。
        let loc = userLocation ?? LocationTracker.lastKnownLocation
        guard let loc else { return false }
        let gcLoc = CoordinateConverter.wgs84ToGcj02(loc)
        let locPoint = MKMapPoint(gcLoc)
        // recent 已是「最近 recentFitCount 次且点数 > 1」的筛选结果（updateUIView 传入前过滤）
        let points = recent.flatMap { $0 }
        guard points.count > 1 else { return false }
        let gcPoints = points.map(CoordinateConverter.wgs84ToGcj02)
        // span = 2 × 蓝点到全部轨迹点的最大距离（×1.1 边缘余量）：蓝点居中，最近 N 次全显
        var maxDist: CLLocationDistance = 0
        for p in gcPoints {
            maxDist = max(maxDist, locPoint.distance(to: MKMapPoint(p)))
        }
        let rawSpan = maxDist * 2 * RouteMapView.recentFitEdgeInset
        // v24：clamp 到 [下限=初始视野, 上限=不放大到全城]，跳变最小（单行避免歧义）
        let spanMeters = min(max(rawSpan, RouteMapView.recentFitFallbackMeters), RouteMapView.recentFitMeterLimit)
        // v28：开页 fit 改为 animated（顺滑放大收拢到轨迹），替代 v24 的硬切。
        // 跳变本就 ≤1.25x（1200→最多1500）、瓦片基本已缓存，动画仅 ~0.35s；
        // 且历史折线有逐帧 setNeedsDisplay 的 alpha 渐显兜底，不会触发 v18「轨迹不显示」回归。
        // c67：改自定义逐帧收拢动画（替代 animated:true）。animated:true 期间 MapKit 不重绘
        // overlay，历史橙线渐显会被吞掉；逐帧 setRegion(animated:false) 每帧重绘，渐显与收拢同步。
        let targetRegion = MKCoordinateRegion(center: gcLoc,
                                             latitudinalMeters: spanMeters,
                                             longitudinalMeters: spanMeters)
        if let coordinator = mapView.delegate as? Coordinator {
            coordinator.startCollapseAnimation(to: targetRegion, mapView: mapView)
        }
        return true
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lastRouteCount = -1
        var lastHistorySignature = -1
        var lastFittedRouteCount = -1
        /// 主页「打开 fit 最近 N 次轨迹」是否已执行（一次生命周期只做一次，之后地图交给用户）
        var didRecentFit = false
        var lastFollowCenter: CLLocationCoordinate2D?
        // v31 修正60：自绘蓝点与精度圈已移除，改用系统 showsUserLocation 原生蓝点。
        /// c63：system userTrackingMode 只在视图就绪后设一次（保证地图入视图层级后
        /// 才生效）；主页/详情页均设 .none，相机交给自绘 fit，方向标识已去掉。
        var didSetupTracking = false
        /// v31c90：定位按钮 nonce 上一次已处理的取值，防止 SwiftUI 任意刷新重复回中。
        var lastRecenterNonce = -1

        // c67：首开 fit 自定义逐帧收拢 + 历史橙线渐显同步（替代 c64/c65 的 renderer.alpha+Timer，
        // 后者撞 MapKit 在 setRegion(animated:true) 期间不重绘 overlay 的硬约束，真机不可见）。
        // 默认 historyFadeProgress=1（已 fit 过的再次 add 直接全显）；动画期间由 tick 从 0→1。
        var historyFadeProgress: CGFloat = 1
        weak var animMapView: MKMapView?
        var animFromRegion: MKCoordinateRegion?
        var animToRegion: MKCoordinateRegion?
        var animStart: CFTimeInterval = 0
        var displayLink: CADisplayLink?
        let collapseAnimDuration: Double = 0.4
        /// 轨迹渐显独立时长：与相机收拢解耦，故意比收拢慢，使打开时能看到线条逐段浮现的过程（c84）。
        let historyFadeDuration: Double = 1.2


        // c67：首开 fit 逐帧收拢 + 历史橙线渐显（替代 v27 的 renderer.alpha+Timer）。
        // CADisplayLink（target/selector 形式，block 初始化器本 SDK 不可用）每帧驱动：
        // ① 仅相机收拢进行中（p<1，约 0.4s）setRegion(animated:false) 做视野插值；收拢一到位
        //    即停手把相机交还用户（c86 修复：不再为渐显续跑 0.8s 持续拽回 fit 位置）；
        // ② 推进 historyFadeProgress(0→1) 并改写 history 各 renderer 的 strokeColor alpha
        //    + setNeedsDisplay（渐显全程跑到 pf>=1，只改 alpha 不动相机）。渐显与「收拢」每帧
        //    同步、肉眼可见（不再被 MK 动画冻结吞掉）。
        func startCollapseAnimation(to target: MKCoordinateRegion, mapView: MKMapView) {
            animMapView = mapView
            animFromRegion = mapView.region
            animToRegion = target
            historyFadeProgress = 0
            animStart = CACurrentMediaTime()
            if displayLink == nil {
                displayLink = CADisplayLink(target: self, selector: #selector(tickCollapse(_:)))
                displayLink?.add(to: .main, forMode: .common)
            }
        }

        @objc private func tickCollapse(_ link: CADisplayLink) {
            guard let from = animFromRegion,
                  let to = animToRegion else { return }
            // animMapView 持弱引用：地图在动画中途消失时它变 nil，此时立即停掉 link，
            // 否则 CADisplayLink(target:) 强持有 Coordinator 会造成 retain cycle + 空转泄漏。
            guard let mapView = animMapView else {
                displayLink?.invalidate()
                displayLink = nil
                return
            }
            let elapsed = CACurrentMediaTime() - animStart
            // 相机收拢进度（仅 collapseAnimDuration=0.4s）：到顶即停——c86 修复：收拢完成后
            // 不再每帧 setRegion，否则 displayLink 为渐显续跑的 0.8s 内会一直把地图拽回 fit
            // 位置、与用户首滑抢相机，表现=「第一次移动被拉回刚加载的位置」（c84 把停止条件从
            // p>=1 改成 pf>=1 时漏了这道守卫，相机锁定时长被从 0.4s 拉到 1.2s，回归放大）。
            let p = min(1.0, elapsed / collapseAnimDuration)
            let eased = 1 - pow(1 - p, 2.0)  // easeOutQuad：起步快、收尾缓，贴合收拢观感
            // c84：轨迹渐显与相机收拢解耦，用独立时长（更长），让打开时能看到线条浮现过程
            let pf = min(1.0, elapsed / historyFadeDuration)
            let easedFade = 1 - pow(1 - pf, 2.0)
            // 仅相机收拢进行中（p<1）才 setRegion 抢占相机；收拢一到位（p>=1）即停手，
            // 把地图交还用户自由浏览。渐显此时仍在后台跑到 pf>=1，但只改 overlay alpha、不动相机。
            if p < 1 {
                let center = CLLocationCoordinate2D(
                    latitude: from.center.latitude + (to.center.latitude - from.center.latitude) * eased,
                    longitude: from.center.longitude + (to.center.longitude - from.center.longitude) * eased)
                let span = MKCoordinateSpan(
                    latitudeDelta: from.span.latitudeDelta + (to.span.latitudeDelta - from.span.latitudeDelta) * eased,
                    longitudeDelta: from.span.longitudeDelta + (to.span.longitudeDelta - from.span.longitudeDelta) * eased)
                mapView.setRegion(MKCoordinateRegion(center: center, span: span), animated: false)
            }
            historyFadeProgress = CGFloat(easedFade)
            applyHistoryStrokeAlpha(mapView: mapView)
            if pf >= 1 {   // 渐显最后结束，以它为准停掉 displayLink（相机早已交还用户）
                displayLink?.invalidate()
                displayLink = nil
                historyFadeProgress = 1
                applyHistoryStrokeAlpha(mapView: mapView)
            }
        }

        private func applyHistoryStrokeAlpha(mapView: MKMapView) {
            for ov in mapView.overlays where (ov as? MKPolyline)?.title == "history" {
                if let poly = ov as? MKPolyline,
                   let r = mapView.renderer(for: ov) as? MKPolylineRenderer {
                    // c83：按 polyline.subtitle 索引取低饱和柔和色板（与 rendererFor 同款），保留逐帧 alpha 渐显。
                    let idx = Int(poly.subtitle ?? "0") ?? 0
                    let color = RouteMapView.historySoftPalette[idx % RouteMapView.historySoftPalette.count]
                    r.strokeColor = color.withAlphaComponent(0.85 * historyFadeProgress)
                    // 用 MKOverlayRenderer.setNeedsDisplay(_: MKMapRect) 强制该 overlay 重绘：
                    // 每帧改完 strokeColor 后调用，确保 MK 用新的 alpha 重画这条历史折线。
                    // （MKMapView 没有 setNeedsDisplayInMapRect，也无「传 MKMapRect」的 setNeedsDisplay 重载；
                    //  强制重绘接口在 renderer 上：MKOverlayRenderer.setNeedsDisplay(_: MKMapRect) 自 iOS 4 起稳定存在。）
                    r.setNeedsDisplay(ov.boundingMapRect)
                }
            }
        }

        // MARK: - MKMapViewDelegate


        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        // 轨迹折线（title 区分：live=当前记录·蓝 / history=历史总览·橙）
        guard let polyline = overlay as? MKPolyline else {
            return MKOverlayRenderer(overlay: overlay)
        }
        let renderer = MKPolylineRenderer(polyline: polyline)
        if polyline.title == "history" {
            // c83：按时间顺序索引取低饱和柔和色板（最近=柔红 → 6 色循环），整体不刺眼。
            // alpha 仍乘 historyFadeProgress 保留首开渐显动画。
            let idx = Int(polyline.subtitle ?? "0") ?? 0
            let color = RouteMapView.historySoftPalette[idx % RouteMapView.historySoftPalette.count]
            renderer.strokeColor = color.withAlphaComponent(0.85 * historyFadeProgress)
            renderer.lineWidth = 4
        } else {
            // live 折线在记录中每次点数变化都会 remove+add 重建，若也渐显会每加一个点
            // 重新闪一下，故保持无过渡（alpha 默认 1，直接显示）。
            renderer.strokeColor = UIColor.systemBlue
            renderer.lineWidth = 5
        }
        renderer.lineCap = .round
        return renderer
        }
    }
}

