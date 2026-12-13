import SwiftUI
import Foundation
// v31 修正31：到顶判定改读底层 UIScrollView 的 contentOffset（只读），需要 UIKit。
// 仅用于「检测」，不碰 delegate / isScrollEnabled，不改任何滚动行为与视觉。
import UIKit

@MainActor
struct HistoryView: View {
    @StateObject private var health = HealthKitManager.shared
    // v31 修正38：**从单例缓存取初值**——历史卡每次打开都重建本视图，@State 会清零；
    // 不接缓存的话每次都要等 HealthKit 逐条读路线（每条两次查询）跑完列表才出现，
    // 而那时卡片的弹簧动画已经在跑/跑完了，中途插入的列表直接落在最终布局位，
    // 永不参与卡片的过冲与回弹（Boss：列表比页面快、不跟随页面一起弹出回弹）。
    // 接了缓存后列表与卡片同帧插入，作为同一棵子树一起弹。
    @State private var workouts: [WorkoutSummary] = HealthKitManager.shared.cachedWorkouts ?? []
    @State private var didLoad = HealthKitManager.shared.cachedWorkouts != nil
    /// v31 修正21：历史页改自定义覆盖层（ContentView 渲染卡片），关闭走此回调
    /// （系统 sheet 已弃，@Environment(\.dismiss) 不再适用——修正 11 的 dismisser 删除）
    let onClose: () -> Void
    /// v31 修正21：点行回调——详情层提升到 ContentView（与历史卡兄弟层），
    /// 两层各自管手势，根治「详情下拉把历史页一起关走」（修正 20 遗留问题）
    let onSelect: (WorkoutSummary) -> Void
    /// v31 修正28：列表到顶状态回传（首行可见 = 到顶）——ContentView 据此门禁：
    /// 未到顶时下拉只滚列表不关卡（Boss：「向下滑动记录列表，整个页面也会触发关闭」）
    @Binding var listAtTop: Bool
    /// v31 修正29：跟手关闭期间锁列表滚动（iOS 16+ scrollDisabled 消回弹 = 系统 sheet
    /// 效果；iOS 15 回落）。由 ContentView 传 historyDrag > 0
    var scrollLocked: Bool
    /// v31 修正52：本段触摸期间内容是否滚过（离开过顶部）的回传绑定。由本 View 的
    /// onPreferenceChange 每帧维护：minY < -1 置位、minY > 1（顶部橡皮筋 = 新下拉
    /// 交互开始）清零。ContentView 据此实时判定下拉关闭放行——取代修正50/51 的
    /// lastScrollAt 时间戳方案（判定写在 onChanged 里，真机上滚动期间不被调用）。
    @Binding var scrolledThisDrag: Bool

    /// v31 修正34/35：标题字号（真机微调的唯一入口）。
    /// 34 → 17pt（系统导航栏标准值，Boss 嫌小）→ **20pt**：这是底部弹层自定义标题行的
    /// 常用档；17 是「导航栏」标准，弹层标题行比导航栏宽裕，20 才压得住场面
    /// （再往上 22pt 就开始抢列表内容的注意力）。半粗保证不被同行图标压过去。
    /// 图标同步：刷新 15 → 17pt，关闭 14 → 16pt（Boss：图标太小）。
    static let titleSize: CGFloat = 20
    /// v31 修正35：两个图标按钮的最小点击区（图标变大后横向命中范围仍偏窄，补到 32pt）
    static let buttonHitSize: CGFloat = 32
    /// v31 修正37：历史滚动区到顶跟踪用命名坐标系（与 ScrollView 的 coordinateSpace 配对）。
    /// 详情页同款机制（WorkoutDetailView.scrollSpace），两层保持一致。
    static let scrollSpace = "historyScroll"
    /// v31 修正37：自绘 insetGrouped 卡片的内缩（卡外 16pt + 卡内 16pt = 行文字距屏边 32pt，
    /// 与原来 List insetGrouped 的行文字位置一致）。分隔线也按这个值缩头，与文字左边缘对齐。
    static let cardInnerInset: CGFloat = 16

    var body: some View {
        // v31 修正34：**弃用 NavigationView，改自定义标题行**。
        // 原结构在真机上两个问题（Boss 2026-10-16 反馈，同一根因的两面）：
        //   ① 大标题（34pt）在列表上滑时会「塌缩」进导航栏，塌缩后系统把它**居中**显示；
        //   ② 塌缩同时露出系统导航栏自己的背景（systemBackground 白色），与卡片的
        //      grouped 灰底不是同一个颜色 → 列表上方出现一块突兀的白底。
        // 自定义标题行两个问题一起消失：标题固定左侧、不塌缩不变居中；整行底色就是
        // 卡片灰底，列表怎么滑都不会露出第二种底色。外观与 Boss 确认的效果图一致。
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                // v31 修正58：去掉「历史记录」标题（Boss 指令），头部只剩右侧两个白圆按钮，
                // 与详情页右上角关闭键同源；左边缘 16pt 见下方 .padding(.horizontal, 16)。
                Spacer()
                // 顺序不变：刷新 → ✕（✕ 在最右，Boss 修正12 定的）
                // v31 修正58：刷新键改成与详情页关闭键同款白圆——`arrow.clockwise.circle.fill`，
                // 26pt + 白字 + 阴影（Boss：刷新键也要，与关闭键风格统一）。
                Button {
                    load()
                } label: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.45), radius: 2, x: 0, y: 1)
                        .accessibilityLabel("刷新")
                }
                .frame(minWidth: HistoryView.buttonHitSize, minHeight: HistoryView.buttonHitSize)
                // v31 修正58：关闭键改成与详情页同款 `xmark.circle.fill` 白圆（26pt + 白字 + 阴影），
                // 取代原细线 `xmark`（16pt 无填充）。两个白圆浮在灰色卡底上，和详情页白圆浮在
                // 深地图上一样清晰（Boss 预览确认）。
                Button {
                    // v31 修正21：系统 sheet 弃用后改调 onClose 回调关历史覆盖层
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.45), radius: 2, x: 0, y: 1)
                        .accessibilityLabel("关闭")
                }
                .frame(minWidth: HistoryView.buttonHitSize, minHeight: HistoryView.buttonHitSize)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)

            Group {
                if workouts.isEmpty && !didLoad {
                    ProgressView("正在读取 HealthKit…")
                } else if workouts.isEmpty {
                    // v31 修正37：List 换成 ScrollView 后空态要自己给（空 List 自带灰底，
                    // ScrollView 不会），否则已加载但无记录时是一片空白
                    VStack {
                        Spacer(minLength: 0)
                        if HealthKitManager.healthUnavailable {
                            VStack(spacing: 4) {
                                Label("当前签名未含 HealthKit 权限，健康数据不可用", systemImage: "heart.slash")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text("检测详情：\(HealthKitManager.entitlementDiag) · 阶段：\(CrashReporter.lastStage ?? "-")")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        } else {
                            VStack(spacing: 4) {
                                Text("暂无运动记录")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text("检测：\(HealthKitManager.entitlementDiag) · 数据源可用：\(HealthKitManager.shared.isHealthDataAvailable ? "是" : "否") · 阶段：\(CrashReporter.lastStage ?? "-")")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                } else {
                    // v31 修正37（Boss：历史页记录列表不跟随页面一起回弹）：
                    // **List → ScrollView + LazyVStack**。List 是 UIKit 的 UITableView/
                    // UICollectionView 托管视图——它在 SwiftUI 层级里由平台视图渲染，**不吃
                    // 祖先视图的弹簧过冲**：卡片主体行程它跟着走，但过冲/回弹那几像素它停在最终
                    // 布局位不动，看起来就是「列表钉住、卡片在外面弹」。详情页用的就是纯 SwiftUI
                    // ScrollView，所以详情页内容能跟着卡片一起弹（Boss 认定详情页手感是对的）。
                    // 换掉容器后历史页与详情页结构完全一致，回弹同步。
                    ScrollView {
                        // v31 修正39：到顶跟踪改用 content 内显式子视图（下方 GeometryReader）。
                        // 修正37 把它放在白卡 clip 链后的 .background 上，.clipShape 把该链锁成固定
                        // 尺寸的 content 框，background 读到的 minY 恒 ≈ 0 → listAtTop 永远 true →
                        // 下拉关闭门禁失效（未到顶下拉也关整页）。移到未裁剪的 content 顶部子视图
                        // 后，它随内容一起滚动，minY 滚到顶 ≈ 0、滚下变负，门禁恢复生效。
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: HistoryScrollOffsetPreferenceKey.self,
                                value: geo.frame(in: .named(HistoryView.scrollSpace)).minY
                            )
                        }
                        .frame(height: 0)
                        LazyVStack(spacing: 0) {
                            // v31 修正76（Boss：按原生做）：**分割线不再画在这里** ——
                            // 原生 insetGrouped 的 separator 是 cell 的子视图，画在 cell 底边**内**；
                            // 我们原来把它当 LazyVStack 的独立子视图放在**行外面**，于是按下时
                            // 行内容右移 3pt 而线原地不动，线头与文字错开。现已移进 historyRow（Button 兄弟视图，按压只缩内容、不缩分隔线）。
                            // 末行判定同时改索引：不再靠「id 与 last 比」（那依赖 id 唯一）。
                            ForEach(workouts.indices, id: \.self) { index in
                                // v31 修正32：行视图抽出为独立方法（见 historyRow），
                                // 避免容器闭包内巨型表达式触发类型检查超时
                                historyRow(
                                    workouts[index],
                                    isLast: index == workouts.count - 1
                                )
                            }
                        }
                        // 自绘 insetGrouped 观感：灰底之上浮一张白卡（四周内缩 16pt）
                        // v31 修正56（Boss：圆角一律优先用系统同心 / 容器相对 API，禁止手算）：
                        // 白卡不再写半径——ContainerRelativeShape 自动继承 ContentView 上
                        // .containerShape 声明的外容器形状，按本卡四周内缩 16 推出
                        // 内半径 = 36 − 16 = 20，与详情页 5 张卡同一套推导。
                        // 内缩顺带由「横 16 / 竖 8」统一成四周 16：不对称内缩会被 API
                        // 按最小边当偏移量（8 → 推出 28），两页内半径就对不上了。
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(ContainerRelativeShape())
                        .padding(CornerMetrics.inset)
                    }
                    .coordinateSpace(name: HistoryView.scrollSpace)
                    .onPreferenceChange(HistoryScrollOffsetPreferenceKey.self) { minY in
                        // 内容顶边回到滚动区顶边（±1pt 容差）= 到顶；同详情页判定
                        listAtTop = minY >= -1
                        // v31 修正52：「本段滚过」权威信号——内容离开顶部（minY < -1）
                        // 即置位；顶部橡皮筋（minY > 1）= 新下拉交互开始 → 清零（防
                        // 上一段残留挡掉合法关闭）。滚动驱动、每帧必跑，与手势竞争无关。
                        if minY < -1 {
                            scrolledThisDrag = true
                        } else if minY > 1 {
                            scrolledThisDrag = false
                        }
                    }
                    // v31 修正29：跟手关闭期间锁列表滚动（iOS 16+ scrollDisabled 消回弹，
                    // 对齐系统 sheet 的零回弹效果；iOS 15 回落原状）。scrollLocked = historyDrag > 0
                    .scrollDisabledIfAvailable(scrollLocked)
                    // v31 修正 11：历史页改弹层后不再需要列表内部 80pt 避让
                    // （弹层自身处理底部安全区，悬浮栏也盖不到这里）；修正 9 的
                    // safeAreaInset 在此形态下属多余空间，移除。
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(.systemGroupedBackground))
        // v31 修正38：改成**每次出现都拉一次**——有了缓存后列表开局就在位，
        // 这次拉取是无感后台刷新（不挡动画、不显示转圈）；首次（缓存为空）才走转圈。
        .onAppear { load() }
    }

    /// v31 修正32：行视图单独抽出——整段塞进 List 闭包会让 body 表达式过于复杂，
    /// CI（run 38764356111）报「compiler is unable to type-check this expression in
    /// reasonable time」。拆成独立方法后每个表达式各自求解，类型检查可完成。
    /// v31 修正63：记录行改 Button + 自定义按压样式，给明确的「点击效果」——松手触发 onSelect 打开详情。
    /// v31 修正74/79：按压反馈由「整行缩放」(c63) →「内容微移+压暗」(c74 方案D) → **「内容内缩」(c79 S2)**。
    /// 方案D「右移 3pt + 压暗 0.62」偏「滑出」感、缺回弹生命感；S2 改成只对行内容做
    /// `scaleEffect(0.98)` 轻微陷下 + 极淡底，更现代克制，像轻轻按进去。
    /// 分隔线**移出** Button label 当兄弟视图（见下方结构）：按压只缩内容、不缩分隔线，
    /// 否则 2% 缩放会让 hairline 两端各缩约 7pt 露断口（c63 同款「缩水露缝」）。
    /// 末行不画线由 `isLast` 决定。之前只有 .onTapGesture 无视觉反馈，点击像「没反应」；
    /// ButtonStyle 的 isPressed 是系统级按压态（与滚动竞争无关），稳定可靠。
    private func historyRow(_ workout: WorkoutSummary, isLast: Bool) -> some View {
        VStack(spacing: 0) {
            Button {
                onSelect(workout)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(workout.activityType.displayName)
                            .font(.headline)
                        Text("\(workout.startDate.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(String(format: "%.2f km", workout.effectiveDistance / 1000))
                            .monospacedDigit()
                        Text("\(workout.route.count) 个轨迹点")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                // v31 修正 15（Boss：64pt 行高有点高，稍低舒服点）：64 → 56
                // HStack 默认垂直居中，内容不变形
                .frame(height: 56)
                // v31 修正37：换成自绘卡片后，行内缩要自己给（原来由 List insetGrouped 提供），
                // 否则文字会贴到白卡左边缘
                .padding(.horizontal, HistoryView.cardInnerInset)
            }
            .buttonStyle(HistoryRowPressStyle())
            .contentShape(Rectangle())
            // v31 修正79（S2 内容内缩）：分隔线从 Button label **移出**为兄弟视图 ——
            // 按压只对「行内容」做 scaleEffect 0.98，分隔线不参与缩放；
            // 若留在 label 内，2% 缩放会让 hairline 两端各缩约 7pt、露出断口（c63 同款「缩水露缝」）。
            // 分隔线留原地、内容轻微陷下，正是 S2「轻轻陷进去」的克制手感；末行由 isLast 决定不画。
            if !isLast {
                rowSeparator
                    .padding(.horizontal, HistoryView.cardInnerInset)
            }
        }
    }

    /// v31 修正76：行分割线 —— 按**原生 hairline** 粗细自绘（1 ÷ 屏幕 scale：2x 屏 0.5pt / 3x 屏 0.33pt）。
    /// SwiftUI 的 `Divider()` 在普通容器里是 1pt 量级的实线，比系统 List 的 separator 粗约 3 倍，
    /// 放到我们这张自绘白卡上观感偏重；改自绘后粗细与原生一致。
    /// 颜色仍走语义色 `Color(.separator)`（深浅模式自动跟随）；缩头 16pt 由调用点给
    /// （与行文字左边缘咬齐），右端顶到卡片边缘 —— 与原生 `separatorInset`（左 16 / 右 0）同款。
    private var rowSeparator: some View {
        Rectangle()
            .fill(Color(.separator))
            .frame(height: 1 / UIScreen.main.scale)
    }

    private func load() {
        Task {
            guard await health.requestAuthorization() else {
                didLoad = true
                return
            }
            workouts = await health.fetchWorkouts()
            didLoad = true
        }
    }
}

// MARK: - v31 修正37：历史滚动区到顶偏好键（详情页同款机制）

/// 到顶判定：内容顶边在命名坐标系里的 minY（到顶 ≈ 0，向下滚 S 则为 -S）。
/// 详情页 ScrollOffsetPreferenceKey 的同款实现——历史页 List 换 ScrollView 后，
/// 到顶信号不再需要「KVO 底层 UIScrollView」那套（修正31 的 ListTopSensor /
/// ScrollTopObserver 随之退役：ScrollView + LazyVStack 无 cell 复用，也不必再兜底）。
/// 不能标 private：同文件内被 HistoryView.body 的 .preference / .onPreferenceChange 引用；
/// 且命名前缀 History 表明其归属（修正32 教训：文件作用域 private 类型会牵连访问控制编译错）。
struct HistoryScrollOffsetPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - v31 修正63/74/79：历史记录行按压样式

/// 整行点击反馈（修正79 改 **S2 内容内缩**）：
/// 按下时**行内容**做 `scaleEffect(0.98)` 轻微陷下 + 一层极淡底（primary 5%），松手回弹。
/// 演进：c63 整行缩放(露缝) → c74 方案D 微移右移3pt+压暗0.62(偏滑出、缺生命感) → c79 S2 内容内缩。
/// S2 只缩**行内容**（HStack 文字），不缩卡片边框、也不缩分隔线（分隔线已移出 label，见 historyRow）：
/// 既有「轻轻按进去」的陷下感，又不会重蹈 c63「整行缩水露缝」的覆辙。
/// 节奏沿用 c75 两段式：按下**瞬时**（传 nil，抗 ScrollView 触摸延迟）、松手 0.22s easeOut 弹回。
/// 仍用 ButtonStyle 而非 onTapGesture——按压态由系统权威给出，不与列表滚动手势打架，长按/拖动不误触发。
struct HistoryRowPressStyle: ButtonStyle {
    /// 按下时行内容缩放到的比例（S2 内容内缩：0.98 = 轻微陷下；卡片边框/分隔线不缩，不露缝）
    private static let pressScale: CGFloat = 0.98
    /// 按下时背景底的浓度（极淡，只让行有一点点回应）
    private static let pressBackgroundOpacity: Double = 0.05

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        return configuration.label
            .scaleEffect(pressed ? Self.pressScale : 1.0)
            // 背景挂在 scale 之后：背景按原始（未缩）尺寸铺，内容在其上轻微陷下，
            // 形成「极淡底 + 内容微缩」的克制按下感（5% 几乎不可见，只做回应）。
            .background(
                pressed
                    ? Color.primary.opacity(Self.pressBackgroundOpacity)
                    : Color.clear
            )
            // 两段式节奏（c75/c79）：按下**瞬时**到位（传 nil = 该次变化不动画），松手 0.22s 弹回。
            // 按下为什么必须瞬时：历史页是 ScrollView，UIKit 有约 150ms 触摸判定延迟，
            // 轻点（60~100ms）时 isPressed 往往只生效极短时间、甚至只有一帧——
            // 若按下还带动画，内容刚起步就被松手打断，只走了行程的一小部分，肉眼等于没有；
            // 改瞬时后，只要 isPressed 哪怕只渲染一帧，内容也是**满值** 0.98，
            // 随后的 0.22s 松手弹回一定会完整播出来（iOS 原生列表即「按下瞬时、松手才动画」）。
            .animation(
                pressed
                    ? nil
                    : Animation.easeOut(duration: 0.22),
                value: pressed
            )
    }
}

#Preview {
    // v31 修正21：预览补回调参数（覆盖层形态无 sheet 依赖）
    // v31 修正28/29：补到顶回传 binding 与 scrollLocked
    // v31 修正50：补滚动时间戳 binding
    HistoryView(onClose: {}, onSelect: { _ in }, listAtTop: .constant(true), scrollLocked: false, scrolledThisDrag: .constant(false))
}

