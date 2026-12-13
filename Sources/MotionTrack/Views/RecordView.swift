import SwiftUI
import Foundation
import CoreLocation
import HealthKit

// MARK: - Liquid Glass 扩展（iOS 26+ API，双层守卫）
//
// 为什么必须两层守卫（v6 失败的教训）：
//   1. `#if compiler(>=6.2)` 是**编译期**门禁，等价于「Xcode 26+ SDK」。
//      Xcode 16.4 的 Swift 是 6.1.2、SDK 是 iOS 18.5——里面根本没有
//      glassEffect / GlassEffectContainer / .glass 这些符号。
//      `#available` 只是运行期守卫，管不了「SDK 里没这个符号」，
//      所以 v6 只用 #available 必然报 "has no member 'glassEffect'"。
//   2. `#available(iOS 26.0, *)` 是**运行期**门禁：即使用 Xcode 26 SDK
//      编译出来，在 iOS 15~25 的机器上也要走 else 分支。
// 两扇门缺一不可：缺 1 → Xcode 16.4 编译挂；缺 2 → 老系统上崩。

extension View {
    /// Liquid Glass 卡片背景：iOS 26+ 玻璃材质，更低版本保持原样（无背景）
    @ViewBuilder
    func liquidGlassCard(cornerRadius: CGFloat = 12) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Liquid Glass 按钮样式：prominent = 主按钮（玻璃突出款），否则次按钮（普通玻璃款）
    /// 低版本回退：prominent → borderedProminent，否则默认样式
    @ViewBuilder
    func liquidGlassButton(prominent: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if prominent {
                self.buttonStyle(.glassProminent)
            } else {
                self.buttonStyle(.glass)
            }
        } else if prominent {
            self.buttonStyle(.borderedProminent)
        } else {
            self
        }
        #else
        if prominent {
            self.buttonStyle(.borderedProminent)
        } else {
            self
        }
        #endif
    }
}

struct RecordView: View {
    @StateObject private var tracker = LocationTracker()
    /// 主页地图叠加的历史轨迹（橙色，WGS-84，外层=每次运动）
    @State private var historyRoutes: [[CLLocationCoordinate2D]] = []
    /// 历史轨迹只加载一次（保存成功后强制刷新）
    @State private var historyLoaded = false
    /// HealthKit 查询进行中（防重入；与 historyLoaded 分开：historyLoaded
    /// 表示「数据已到位」而非「已发起」）
    @State private var historyLoading = false
    /// v31c90：简化版定位按钮触发信号（来自 ContentView，点击 +1 → 地图回当前位置）
    @Binding var recenterNonce: Int

    var body: some View {
        // v31：本页不再包 NavigationView。v29 后 RecordView 无导航栏、无任何 push
        // 子页面，而 NavigationView（UINavigationController）会把内容排版锚死在
        // 安全区内、拦截外层 ignoresSafeArea——地图底边停在安全区上沿，悬浮栏
        // 下方露出窗口底色白带（真机三次实测的根因）。拆掉后地图由 ContentView 的
        // Group ignoresSafeArea 直接铺满到屏幕真底边。
        GeometryReader { geo in
            // v29：主页只保留地图，向下铺满到 Tab 栏。
            // 移除类型选择 / 指标卡 / 状态提示 / 记录按钮等全部展示信息与选项，
            // 让地图占据整屏（记录由 watchOS 端或后续流程触发，iPhone 端专注展示）。
            //
            // v31 修正 5（Boss 真机五次反馈白带后的确定性方案）：
            // ignoresSafeArea 只清零安全区内缩、不改变父容器给地图的提议尺寸，
            // GeometryReader 的 geo.size.height 仍是「屏高 - 底部安全区」，地图底边
            // 永远差一截，悬浮栏下方露白。改用 max(geo, 屏幕物理尺寸) 兜底：
            // 无论安全区怎么传播，地图 frame 都不小于整屏，确定性地铺满到真底边；
            // 悬浮栏浮于地图之上，栏本身位置不动。
            let screen = UIScreen.main.bounds
            // 主页无记录功能（v29 起无记录按钮），不传任何当前轨迹，地图只显示蓝点 + 历史橙线
            RouteMapView(coordinates: [],
                         userLocation: tracker.currentLocation,
                         historyRoutes: historyRoutes,
                         historyLoaded: historyLoaded,
                         recenterNonce: $recenterNonce)
                .frame(width: max(geo.size.width, screen.width),
                       height: max(geo.size.height, screen.height))
                .ignoresSafeArea(edges: [.top, .bottom])
        }
        .onAppear {
            tracker.requestPermission()
            tracker.startLiveUpdates()   // 进入页面即启动常驻定位，地图显示实时蓝点
            HealthKitManager.shared.requestAuthorization { _ in
                // 权限回调后加载全部历史轨迹，叠加到主页地图（橙色）
                loadHistoryRoutes()
            }
        }
        .onDisappear {
            // v31 修正 10 起 RecordView 常驻（ContentView 用 opacity 切页，不再
            // switch 销毁），切到历史 tab 不会触发本回调；仅当整个 ContentView
            // 被移除（如退出到根视图被销毁）时才停常驻定位。
            tracker.stopLiveUpdates()    // 离开页面停止常驻定位
        }
    }

    /// 加载全部历史轨迹叠加到主页地图（橙色）
    /// - Parameter force: true = 忽略已加载标记强制重读（保存成功后刷新用）
    private func loadHistoryRoutes(force: Bool = false) {
        guard force || (!historyLoaded && !historyLoading) else { return }
        historyLoading = true
        HealthKitManager.shared.fetchWorkouts(limit: HKObjectQueryNoLimit) { list in
            historyRoutes = list.compactMap { workout in
                workout.route.isEmpty ? nil : workout.route.map(\.coordinate)
            }
            // 数据真正到位后才置位（v23）：提前置位会让主页地图在查询进行中误判
            // 「无历史」而先跟随蓝点，历史到达后再 fit，造成两段跳变卡顿
            historyLoaded = true
            historyLoading = false
        }
    }
}

#Preview {
    RecordView(recenterNonce: .constant(0))
}
