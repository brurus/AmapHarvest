import SwiftUI
import UIKit

// MARK: - 运动记录页外壳（原 MotionTrack ContentView，并入 AmapHarvest 后更名 RecordScreen）
//
// 结构：全屏实时地图（RecordView）+ 右侧浮动按钮组（定位 / 历史）+
// 历史覆盖层（80% 高卡片，自绘下拉关闭）+ 详情系统 sheet。
// 布局要点：
// - 按钮锚定在「安全区底边」上方（ZStack 布局区不含 Home Indicator 区域，
//   .padding(.bottom, 72) = 安全区底边再上移 72pt，落在偏下拇指热区）；
// - 地图由 RecordView 用 max(geo, 屏幕物理尺寸) 兜底铺满整屏，
//   按钮后方/下方都是地图，不露窗口底色；
// - 详情页走系统 .sheet（presentationDetents），由 UIKit 原生 handle
//   「内容滚动 vs 下拉关闭」，无手势竞争。
enum CornerMetrics {
    /// 外容器（详情 sheet / 历史卡）上圆角
    static let container: CGFloat = 36
    /// 卡片四周内缩，同时是同心推导用的偏移量
    static let inset: CGFloat = 16
}

/// iOS 16+ 关滚动消回弹（系统 sheet 效果），低版本回落原状
extension View {
    @ViewBuilder func scrollDisabledIfAvailable(_ disabled: Bool) -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDisabled(disabled)
        } else {
            self
        }
    }
}

/// 详情页系统 sheet：75% 高 + 抓手 + 同心圆角（16.4+）
extension View {
    @ViewBuilder func detailSheetPresentation() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationDetents([.fraction(0.75)])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(CornerMetrics.container)
        } else if #available(iOS 16.0, *) {
            self.presentationDetents([.fraction(0.75)])
                .presentationDragIndicator(.visible)
        } else {
            self
        }
    }
}

struct RecordScreen: View {
    @State private var showHistory = false
    /// 定位按钮触发信号：点击 +1，RouteMapView 收到后回当前定位位置
    @State private var recenterNonce = 0
    /// 详情页当前运动记录（历史页内点行置值），仅驱动 .sheet 的 item
    @State private var detailWorkout: WorkoutSummary?
    /// 历史覆盖层下拉关闭的实时位移（同时驱动暗区淡出）
    @State private var historyDrag: CGFloat = 0
    /// 可取消的关闭任务（滑出动画跑完后再移除节点）
    @State private var historyCloseItem: DispatchWorkItem?
    /// 历史列表是否滚到顶——未到顶时下拉只滚列表、不关卡
    @State private var historyListAtTop = true
    /// 本段触摸期间历史列表是否**滚过**（内容离开过顶部）
    @State private var historyScrolledThisDrag = false

    /// 轻微欠阻尼弹簧（r=0.38/z=0.85，过冲≈0.5% 无感，到位≈260ms，对齐官方 sheet 观感）
    private static let sheetAnimation = Animation.spring(response: 0.38, dampingFraction: 0.85)
    /// 曲线到位约 0.26s，延时留余量；动画未走完节点就被移除会瞬间消失
    private static let sheetAnimationDuration: Double = 0.35

    var body: some View {
        ZStack(alignment: .bottom) {
            RecordView(recenterNonce: $recenterNonce)
                .ignoresSafeArea(.all, edges: .bottom)

            // 右侧浮动按钮组：上 = 定位（回当前位置），下 = 历史
            VStack(alignment: .trailing, spacing: 14) {
                LocateFloatingButton { recenterNonce += 1 }
                HistoryFloatingButton { openHistory() }
            }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, HistoryFloatingButton.margin)
                .padding(.bottom, HistoryFloatingButton.marginBottom)

            // 历史覆盖层（80% 全屏高 + 抓手 + 下拉/暗区关闭）
            if showHistory {
                Color.black
                    .opacity(0.35 * (1 - min(Double(historyDrag) / 300, 1)))
                    .ignoresSafeArea()
                    .onTapGesture { closeHistory() }
                    .transition(.opacity)

                historyCard
            }
        }
        // 开屏预热记录列表（写进单例缓存），第一次打开历史页列表已在位
        .onAppear { HealthKitManager.shared.prefetchWorkouts() }
        // 详情页 = 系统 .sheet：滚到顶才关、未到顶只滚内容
        .sheet(item: $detailWorkout) { workout in
            WorkoutDetailView(workout: workout)
                .detailSheetPresentation()
        }
    }

    /// 历史覆盖层卡片——80% 全屏高，bottom 对齐贴屏幕底
    private var historyCard: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color(.separator))
                .frame(width: 36, height: 5)
                .padding(.top, 8)

            HistoryView(
                onClose: { closeHistory() },
                onSelect: { workout in detailWorkout = workout },
                listAtTop: $historyListAtTop,
                scrollLocked: historyDrag > 0,
                scrolledThisDrag: $historyScrolledThisDrag
            )
        }
        .frame(height: UIScreen.main.bounds.height * 0.8)
        .background(Color(.systemGroupedBackground))
        .containerShape(RoundedRectangle(cornerRadius: CornerMetrics.container, style: .continuous))
        .clipShape(TopRoundedRectangle(radius: CornerMetrics.container))
        // 补底部一段背景层延伸到真底填安全区缝；方条只落在方形底角区，不影响上圆角
        .background(
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Color(.systemGroupedBackground)
                    .frame(height: 60)
            }
            .ignoresSafeArea(edges: .bottom)
        )
        .offset(y: historyDrag)
        .disabled(detailWorkout != nil)
        // simultaneousGesture：历史内容区照常滚、向下拖跟手关闭。
        // 列表未到顶时下拉只滚列表（historyDrag 归零不跟手），到顶才跟手关闭；
        // 到顶跟手时 scrollLocked 关列表滚动消回弹（iOS 16+ scrollDisabled）。
        .simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    let allowed = historyListAtTop && !historyScrolledThisDrag
                    if allowed && value.translation.height > 0 {
                        historyDrag = value.translation.height
                    } else if !allowed {
                        historyDrag = 0
                    }
                }
                .onEnded { value in
                    let allowed = historyListAtTop && !historyScrolledThisDrag
                    historyScrolledThisDrag = false
                    if allowed && value.translation.height > 120 {
                        closeHistory()
                    } else {
                        withAnimation(RecordScreen.sheetAnimation) { historyDrag = 0 }
                    }
                }
        )
        .transition(.move(edge: .bottom))
    }

    private func openHistory() {
        historyCloseItem?.cancel()
        historyDrag = 0
        withAnimation(RecordScreen.sheetAnimation) {
            showHistory = true
        }
    }

    /// 先确定性滑出、后移除节点——位移弹簧动画到整屏高，跑完后才置回 false
    private func closeHistory() {
        historyCloseItem?.cancel()
        withAnimation(RecordScreen.sheetAnimation) {
            historyDrag = UIScreen.main.bounds.height
        }
        let item = DispatchWorkItem {
            showHistory = false
            historyDrag = 0
        }
        historyCloseItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + RecordScreen.sheetAnimationDuration, execute: item)
    }
}

/// 官方范式浮动按钮：圆形材质底 + 按压收敛 + 阴影
struct HistoryFloatingButton: View {
    var action: () -> Void

    static let diameter: CGFloat = 48
    static let margin: CGFloat = 16
    static let marginBottom: CGFloat = 72
    static let iconSize: CGFloat = LocateFloatingButton.iconSize

    var body: some View {
        Button(action: action) {
            RectangleListIcon()
                .foregroundStyle(Color.primary)
                .frame(width: Self.iconSize, height: Self.iconSize)
                .frame(width: Self.diameter, height: Self.diameter)
                .background(.regularMaterial, in: Circle())
        }
        .buttonStyle(PressScaleButtonStyle())
        .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
        .accessibilityLabel("历史")
        .accessibilityHint("显示全部运动记录")
    }
}

/// 简化版定位按钮：只回当前位置、不旋转/不带方向标识
struct LocateFloatingButton: View {
    var action: () -> Void

    static let diameter: CGFloat = HistoryFloatingButton.diameter
    static let iconSize: CGFloat = 34

    var body: some View {
        Button(action: action) {
            LocationArrowShape()
                .foregroundStyle(Color.primary)
                .frame(width: Self.iconSize, height: Self.iconSize)
                .frame(width: Self.diameter, height: Self.diameter)
                .background(.regularMaterial, in: Circle())
        }
        .buttonStyle(PressScaleButtonStyle())
        .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
        .accessibilityLabel("回到我的位置")
        .accessibilityHint("将地图移动到当前定位位置")
    }
}

/// 定位图标：FontAwesome `location-arrow` 矢量原版 SVG path 归一化移植。
/// 来源：Font Awesome 6.7 Free (solid/location-arrow)，License CC BY 4.0。
private struct LocationArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        // 「墨迹归一化」几何：以图标真实墨迹包围盒为准缩放居中（targetInkHeight=20pt），
        // 两按钮图标自然等高、视觉等大，不受 FA viewBox 留白差异影响。
        let margin = rect.width * 0.10
        let avail = rect.width - 2 * margin
        let targetInkHeight: CGFloat = 20
        let inkMinX: CGFloat = 16.6, inkMaxX: CGFloat = 429.6
        let inkMinY: CGFloat = 50.4, inkMaxY: CGFloat = 463.4
        let inkW = inkMaxX - inkMinX
        let inkH = inkMaxY - inkMinY
        let inkCx = (inkMinX + inkMaxX) / 2
        let inkCy = (inkMinY + inkMaxY) / 2
        let scale = min(targetInkHeight / inkH, avail / inkW)
        let tx = rect.midX - inkCx * scale
        let ty = rect.midY - inkCy * scale
        let f: (CGFloat, CGFloat) -> CGPoint = { x, y in
            CGPoint(x: x * scale + tx, y: y * scale + ty)
        }
        var p = Path()
        p.move(to: f(429.6, 92.1))
        p.addCurve(to: f(422.6, 57.4),
                   control1: f(434.5, 80.2), control2: f(431.7, 66.5))
        p.addCurve(to: f(387.9, 50.4),
                   control1: f(413.5, 48.3), control2: f(399.8, 45.5))
        p.addLine(to: f(35.9, 194.4))
        p.addCurve(to: f(16.6, 230.2),
                   control1: f(21.7, 200.2), control2: f(13.7, 215.2))
        p.addCurve(to: f(48.0, 256.0),
                   control1: f(19.5, 245.2), control2: f(32.7, 256.0))
        p.addLine(to: f(224.0, 256.0))
        p.addLine(to: f(224.0, 432.0))
        p.addCurve(to: f(249.8, 463.4),
                   control1: f(224.0, 447.3), control2: f(234.8, 460.4))
        p.addCurve(to: f(285.6, 444.1),
                   control1: f(264.8, 466.4), control2: f(279.8, 458.3))
        p.addLine(to: f(429.6, 92.1))
        p.closeSubpath()
        return p
    }
}

/// 历史图标：细线框 + 细横线轻量风格（Canvas 绘制，iOS 15 兼容）
private struct RectangleListIcon: View {
    var body: some View {
        Canvas { context, size in
            let margin = size.width * 0.10
            let avail = size.width - 2 * margin
            let targetInkHeight: CGFloat = 20
            let inkMinX: CGFloat = 0, inkMaxX: CGFloat = 576
            let inkMinY: CGFloat = 32, inkMaxY: CGFloat = 480
            let inkW = inkMaxX - inkMinX
            let inkH = inkMaxY - inkMinY
            let inkCx = (inkMinX + inkMaxX) / 2
            let inkCy = (inkMinY + inkMaxY) / 2
            let scale = min(targetInkHeight / inkH, avail / inkW)
            let tx = size.width / 2 - inkCx * scale
            let ty = size.height / 2 - inkCy * scale
            let f: (CGFloat, CGFloat) -> CGPoint = { x, y in
                CGPoint(x: x * scale + tx, y: y * scale + ty)
            }
            let lineW: CGFloat = 2.0
            var framePath = Path()
            let frameMin = f(0, 32)
            let frameMax = f(576, 480)
            framePath.addRoundedRect(in: CGRect(x: frameMin.x, y: frameMin.y,
                                                width: frameMax.x - frameMin.x,
                                                height: frameMax.y - frameMin.y),
                                     cornerSize: CGSize(width: 64 * scale, height: 64 * scale))
            context.stroke(framePath, with: .color(Color.primary), lineWidth: lineW)
            // 右侧三条横线：实际仅约 2.1pt 厚，必须直接填充——描边会糊成实心粗条
            var barPath = Path()
            let lineCorner = 24 * scale
            for cy in [160.0, 256.0, 352.0] {
                let top = f(200, cy - 24)
                let bot = f(472, cy + 24)
                barPath.addRoundedRect(in: CGRect(x: top.x, y: top.y,
                                                  width: bot.x - top.x, height: bot.y - top.y),
                                       cornerSize: CGSize(width: lineCorner, height: lineCorner))
            }
            context.fill(barPath, with: .color(Color.primary))
            var dotPath = Path()
            let dotR = 32 * scale
            for cy in [160.0, 256.0, 352.0] {
                let c = f(128, cy)
                dotPath.addEllipse(in: CGRect(x: c.x - dotR, y: c.y - dotR,
                                              width: dotR * 2, height: dotR * 2))
            }
            context.fill(dotPath, with: .color(Color.primary))
        }
    }
}

/// 官方按压反馈：按下收敛到 0.90、松手回弹（easeOut 0.15s）
private struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.90 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// 仅上圆角矩形（底部上弹页官方风格——上圆下方贴屏幕底）
struct TopRoundedRectangle: Shape {
    var radius: CGFloat
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = min(radius, rect.width / 2, rect.height / 2)
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY),
                       control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r),
                       control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

#Preview {
    RecordScreen()
}
