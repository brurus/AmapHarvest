import SwiftUI
import Foundation
import CoreLocation
import UIKit

struct WorkoutDetailView: View {
    let workout: WorkoutSummary
    /// v31 修正53（Boss：改用官方系统 sheet）：详情改为系统 .sheet 呈现，由 UIKit 原生
    /// handle「内容滚动 vs 下拉关闭」——内容未到顶时下拉只滚内容、到顶才下拉关闭，
    /// 彻底根治六轮自绘手势「滑到底停顿再回拉触发关闭 / 不能回拉」竞争问题。
    /// 因此不再需要 listAtTop / scrollLocked / scrolledThisDrag 三件套（那是自绘覆盖层时代产物）。

    /// v31 修正57（Boss：两页深色模式不统一）：读系统配色方案，给 hero 压暗做深浅自适应。
    @Environment(\.colorScheme) private var colorScheme

    /// v31 修正57：hero 底部压暗的不透明度——现在是**跟随配色方案**的，不再写死 0.55。
    /// 原写法是固定 Color.black.opacity(0.55)：浅色下这是正常压暗（亮地图上白字需要它才够
    /// 对比度，删了字就糊）；但**深色下 MKMapView 会随 trait collection 自动切到深色版地图**
    /// （WWDC19 session 236：MKMapView 自动适配所在视图层级的 userInterfaceStyle）——深色底图
    /// 上再叠 0.55 的黑就是黑叠黑，底部 120pt 整块糊成纯黑，白字浮在纯黑里，
    /// 与历史页那种「深灰卡片浮在近黑页底上」的层次完全不是同一种黑 → 两页深色观感不统一。
    /// 深色下压暗降到 0.35：底图本身已够暗，白字对比度天然够，保留一点压暗只为过渡自然。
    private var heroScrimOpacity: Double {
        colorScheme == .dark ? 0.35 : 0.55
    }

    /// 详情页异步数据（步数 / 卡路里 / 心率 / 天气 / 位置），由 DetailDataLoader 加载
    @StateObject private var loader = DetailDataLoader()

    var body: some View {
        // 详情改底部 sheet 弹出（Boss：高度 75%，由 .sheet 的 presentationDetents 控制）。
        // 不再走 NavigationLink push，也无需自绘覆盖层手势——sheet 原生提供滚动/下拉关闭。
        VStack(spacing: 0) {
            // 隐藏右侧滚动条——详情页内容超出 75% sheet 高度时 ScrollView 自带的竖向
            // 指示器会露在右侧，与卡片化观感冲突（Boss：滑动时右边有滚动条，也去掉）。
            // showsIndicators 是 iOS 13+ 初始化参数，无需 #available 守卫。
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    heroSection
                    metricsGrid
                    stepsRow
                    heartRateSection
                    weatherLocationRow
                }
                // v31 修正56：卡片区四周统一 16 内缩——这个值同时就是
                // ContainerRelativeShape 的同心偏移量：外容器 36 − 16 = 内卡 20，
                // 5 张卡全部由 API 推导，源码里不再出现手算半径。
                // 底部再补 8（合计 24，与原底部留白一致）。
                .padding(CornerMetrics.inset)
                .padding(.bottom, 8)
            }
        }
        // v31 修正56：外容器形状在此单点声明，内层 5 张卡的圆角全部由
        // ContainerRelativeShape 推导。挂在外层 VStack 上（16 内缩在它里面那层），
        // 容器边界 = 整页宽高，卡片才量得出 16 的偏移量 → 内半径 = 36 − 16 = 20。
        .containerShape(RoundedRectangle(cornerRadius: CornerMetrics.container, style: .continuous))
        // 根治「灰变白」：背景铺满到屏幕真底，与历史列表底色同色
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        // 移除强制 .preferredColorScheme(.dark)——它沿呈现链把整个 app 拖入深色。
        // 详情页改为跟随系统配色：卡片/文字/分隔线全部语义色自动适配；
        // hero 地图底部深色渐变保证白字两模式均可读。
        .onAppear { Task { await loader.load(workout) } }
    }

    // MARK: - Hero（沉浸式地图）

    private var heroSection: some View {
        ZStack(alignment: .topTrailing) {
            ZStack(alignment: .bottomLeading) {
                // interactive: false——地图纯展示，禁用户平移/缩放；地图区域滑动手势
                // 穿透给外层 ScrollView 滚卡片（Boss：不是地图钉死，是地图显示内容无法手滑移动）。
                RouteMapView(coordinates: workout.route.map(\.coordinate), interactive: false, recenterNonce: .constant(0))
                    .frame(height: 260)
                    .frame(maxWidth: .infinity)

                // 底部渐变遮罩，保证运动名可读（Fitness 沉浸式）。
                // 只遮地图底部 120pt——上半张全透出（Boss：地图显示有点暗；删强制深色后
                // 浅色模式下黑渐变尤其明显）。ZStack 为 bottomLeading 对齐，120pt 高遮罩天然贴底。
                // v31 修正57：末端透明度改读 heroScrimOpacity（深色 0.35 / 浅色 0.55），
                // 不再写死 0.55——深色模式下深色地图再叠 0.55 的黑会整块糊成纯黑。
                LinearGradient(colors: [.clear, Color.black.opacity(heroScrimOpacity)],
                              startPoint: .top, endPoint: .bottom)
                    .frame(height: 120)
                    .allowsHitTesting(false)

                VStack(alignment: .leading, spacing: 3) {
                    Text(workout.activityType.displayName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(dateText)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.leading, 16)
                .padding(.bottom, 16)
            }

        }
        // 地图卡片化——四边留页底色过渡 + 四角圆角，消除「上贴 sheet 顶边 / 下硬接指标卡」的硬切感。
        // 左右 16 边距由滚动内容 VStack 统一控制（与下方卡片对齐）。
        // v31c54（Boss：详情页地图上面的圆角不对）：**先 clipShape 裁圆角、后 padding 加留白**。
        // 旧顺序 padding 在前会先把视图撑高 16pt，20pt 的圆角弧整个落进那 16pt 透明区——
        // 地图内容只剩 4pt 弧（实测弧偏移仅 0.4pt）≈ 直角，而底部是完整 20 圆角 → 上下不对称。
        // 调换后圆角直接裁在地图内容上，四角一致 20。
        // v31 修正56：半径改由 ContainerRelativeShape 推导（36 − 16 = 20），本卡不再写半径。
        // 顶部 16 留白上移到滚动内容 VStack 统一给——各卡同心偏移量必须一致，
        // 否则本卡会多算一层 16 内缩，被推出 4。
        .clipShape(ContainerRelativeShape())
    }

    // MARK: - 指标卡

    private var metricsGrid: some View {
        // 行间距 16，与卡片区间距统一（Boss：卡片信息错位看着不舒服）。
        VStack(spacing: 16) {
            HStack(spacing: 0) {
                metricCell("时长", durationText)
                divider
                metricCell("距离", String(format: "%.2f km", workout.effectiveDistance / 1000))
                divider
                metricCell("卡路里", String(format: "%.0f kcal", loader.calories))
            }
            .padding(16)
            .background(glassBackground)
            .clipShape(ContainerRelativeShape())

            HStack(spacing: 0) {
                metricCell("平均心率", "\(avgHeartRate) bpm", accent: .pink)
                divider
                metricCell("爬升", String(format: "%.0f m", workout.elevationGain))
                divider
                metricCell("配速", paceText)
            }
            .padding(16)
            .background(glassBackground)
            .clipShape(ContainerRelativeShape())
        }
    }

    private var divider: some View {
        // 高 44，与单元格内容（label 14 + 间距 4 + value 24 ≈ 42）等高，视觉居中不突兀。
        Divider()
            .frame(height: 44)
            .foregroundStyle(Color(.separator))
            .padding(.horizontal, 12)
    }

    private func metricCell(_ label: String, _ value: String, accent: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(accent ?? .primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 步数

    private var stepsRow: some View {
        HStack(spacing: 8) {
            Label("步数", systemImage: "shoeprints.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(loader.stepCount) 步")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .padding(16)
        .background(glassBackground)
        .clipShape(ContainerRelativeShape())
    }

    // MARK: - 心率图

    private var heartRateSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("心率")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer()
                Text("平均 \(avgHeartRate) · 峰值 \(maxHeartRate)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            if loader.heartRateSamples.isEmpty {
                Text("无心率数据")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(height: 90)
            } else {
                HeartRateChartView(samples: loader.heartRateSamples)
                    .frame(height: 90)
            }
        }
        .padding(16)
        .background(glassBackground)
        .clipShape(ContainerRelativeShape())
    }

    private var avgHeartRate: Int {
        guard !loader.heartRateSamples.isEmpty else { return 0 }
        let sum = loader.heartRateSamples.reduce(0.0) { $0 + $1.1 }
        return Int(sum / Double(loader.heartRateSamples.count))
    }

    private var maxHeartRate: Int {
        guard !loader.heartRateSamples.isEmpty else { return 0 }
        return Int(loader.heartRateSamples.map { $0.1 }.max() ?? 0)
    }

    // MARK: - 天气 + 位置

    private var weatherLocationRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "sun.max.fill")
                .foregroundStyle(.yellow)
            Text(loader.weatherText)
            Text("·")
                .foregroundStyle(.tertiary)
            Text(loader.locationText)
            Spacer()
        }
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
    }

    // MARK: - 辅助

    /// 卡片底色改为语义色——浅色模式下为白卡、深色模式下为深灰卡，与历史列表观感统一。
    private var glassBackground: some View {
        Color(.secondarySystemGroupedBackground)
    }

    private var dateText: String {
        let f = DateFormatter()
        f.dateFormat = "M月d日 EEE HH:mm"
        f.locale = Locale(identifier: "zh_CN")
        return f.string(from: workout.startDate)
    }

    private var durationText: String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: workout.duration) ?? "--"
    }

    private var paceText: String {
        guard workout.paceMinutesPerKM > 0 else { return "--" }
        let minutes = Int(workout.paceMinutesPerKM)
        let seconds = Int((workout.paceMinutesPerKM - Double(minutes)) * 60)
        return String(format: "%d'%02\"", minutes, seconds)
    }
}

// MARK: - 心率曲线（Path 绘制，含半透明填充）

private struct HeartRateChartView: View {
    let samples: [(Date, Double)]

    var body: some View {
        GeometryReader { geo in
            let values = samples.map { $0.1 }
            let n = max(values.count, 1)
            let minV = values.min() ?? 0
            let maxV = values.max() ?? 1
            let range = max(maxV - minV, 1)
            let slot = geo.size.width / CGFloat(n)
            let barW = max(slot * 0.62, 1.5)
            let gap = slot * 0.38
            let usableH = geo.size.height - 12

            ZStack {
                // 两条纵向参考网格（三分位）
                Path { path in
                    let top = CGFloat(6)
                    let bottom = geo.size.height - 2
                    for f in [1.0 / 3.0, 2.0 / 3.0] {
                        let x = geo.size.width * CGFloat(f)
                        path.move(to: CGPoint(x: x, y: top))
                        path.addLine(to: CGPoint(x: x, y: bottom))
                    }
                }
                .stroke(Color(.separator), lineWidth: 0.5)
                .opacity(0.5)

                // 圆头柱状（systemRed）
                HStack(alignment: .bottom, spacing: gap) {
                    ForEach(0..<n, id: \.self) { i in
                        let h = max((CGFloat(values[i] - minV) / CGFloat(range)) * usableH + 4, 4)
                        Capsule()
                            .fill(Color.red)
                            .frame(width: barW, height: h)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

                // 底部基线
                Rectangle()
                    .fill(Color(.separator))
                    .frame(height: 0.5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
    }
}

// MARK: - 详情页数据加载器（步数 / 卡路里 / 心率 / 天气 / 位置）

/// Swift 6：@MainActor + async；HealthKit / 反地理编码 / 天气请求全部 async 化
@MainActor
final class DetailDataLoader: ObservableObject {
    @Published var stepCount: Int = 0
    @Published var calories: Double = 0
    @Published var heartRateSamples: [(Date, Double)] = []
    @Published var weatherText: String = "--°C"
    @Published var locationText: String = "定位中…"
    private var didLoad = false

    nonisolated init() {}

    func load(_ workout: WorkoutSummary) async {
        guard !didLoad else { return }
        didLoad = true

        // 步数 + 卡路里 + 心率（HealthKit 单条查询）
        let details = await HealthKitManager.shared.fetchWorkoutDetails(for: workout)
        stepCount = details.steps
        calories = details.calories
        heartRateSamples = details.heartRate

        guard let loc = workout.route.first else { return }
        let coordinate = loc.coordinate

        // 位置：CLGeocoder 反地理编码（取城市/地名）
        locationText = await Self.reverseGeocode(loc)

        // 天气：Open-Meteo 免费接口（无需 key）
        var comp = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        comp.queryItems = [
            URLQueryItem(name: "latitude", value: "\(coordinate.latitude)"),
            URLQueryItem(name: "longitude", value: "\(coordinate.longitude)"),
            URLQueryItem(name: "current", value: "temperature_2m")
        ]
        guard let url = comp.url else { return }
        if let (data, _) = try? await URLSession.shared.data(from: url),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let current = json["current"] as? [String: Any],
           let temp = current["temperature_2m"] as? Double {
            weatherText = String(format: "%.0f°C", temp)
        }
    }

    /// 反地理编码收口为 async（continuation，结果回 MainActor）
    nonisolated private static func reverseGeocode(_ loc: CLLocation) async -> String {
        await withCheckedContinuation { cont in
            CLGeocoder().reverseGeocodeLocation(loc) { placemarks, _ in
                let name = placemarks?.first.map { $0.locality ?? $0.name ?? "未知位置" } ?? "未知位置"
                cont.resume(returning: name)
            }
        }
    }
}

#Preview {
    // 预览：无 NavigationView 包裹，直接验证 grouped 背景与 Fitness 布局。
    // 注意：详情现由系统 .sheet 呈现，此处直接预览内容本体即可（无需 listAtTop 等绑定）。
    WorkoutDetailView(
        workout: WorkoutSummary(
            id: UUID(),
            activityType: .running,
            startDate: Date(),
            duration: 1800,
            distance: 5200,
            route: []
        )
    )
}
