@preconcurrency import Foundation
@preconcurrency import HealthKit
@preconcurrency import CoreLocation

/// iPhone 端：HealthKit 权限 + 读取运动记录与轨迹 + 详情页单条查询。
/// Swift 6 严格并发版：@MainActor 单例，HealthKit 查询全部 async 化——
/// 回调由 continuation 收口，结果回到 MainActor；跨 TaskGroup 传递的类型
/// 依赖 @preconcurrency import 提供 Sendable 桥（HealthKit/CoreLocation 均为
/// 未启用并发的系统模块）。
@MainActor
final class HealthKitManager: ObservableObject {
    static let shared = HealthKitManager()

    /// HealthKit entitlement 双通道检测（零 HealthKit 调用，物理上不可能崩）：
    /// ① SecTask 权威查询——dlsym 调系统 SecTaskCopyValueForEntitlement，直接问内核
    ///    「本进程签名里有没有 com.apple.developer.healthkit」，任何侧载路径下都是真值；
    /// ② Mach-O 签名段解析兜底——LC_CODE_SIGNATURE → CSSLOT_ENTITLEMENTS 槽内搜健康键
    ///    （XML 形态搜字符串 / DER 形态搜 OID 1.2.840.113635.100.6.1.25）。
    /// 两条通道都不实例化 HKHealthStore（无 entitlement 时 init 可能直接 abort，
    /// NSException 都不抛，@try 兜不住——前两版闪退根因）。
    /// entitlementDiag 把判定路径暴露到界面：装上后历史页空态直接显示判成了什么、为什么，
    /// 不再靠猜。
    nonisolated private static let healthScan: (ok: Bool, diag: String) = {
        if let sec = secTaskHealthEntitlement() {
            return sec
                ? (true, "SecTask:签名含HealthKit权限")
                : (false, "SecTask:签名无HealthKit权限")
        }
        // SecTask 查不到（部分 iOS 版本返回 NULL）→ 签名段解析
        guard let path = Bundle.main.executablePath,
              let bin = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return (false, "解析失败:可执行文件不可读")
        }
        func u32le(_ p: Int) -> Int {
            Int(bin[p]) | Int(bin[p+1]) << 8 | Int(bin[p+2]) << 16 | Int(bin[p+3]) << 24
        }
        func u32be(_ p: Int) -> Int {
            Int(bin[p]) << 24 | Int(bin[p+1]) << 16 | Int(bin[p+2]) << 8 | Int(bin[p+3])
        }
        guard bin.count > 64, u32le(0) == 0xFEEDFACF else { return (false, "解析失败:非Mach-O") }   // MH_MAGIC_64
        let ncmds = u32le(16)
        var off = 32
        var sigOff = -1
        for _ in 0..<ncmds {
            let size = u32le(off + 4)
            if u32le(off) == 0x1D {                 // LC_CODE_SIGNATURE
                sigOff = u32le(off + 8)             // dataoff
                break
            }
            guard size > 8 else { break }
            off += size
        }
        guard sigOff > 0, sigOff + 8 <= bin.count,
              u32be(sigOff) == 0xFADE0CC0 else { return (false, "二进制无代码签名段(未重签的裸包?)") }
        let count = u32be(sigOff + 4)
        for i in 0..<count {
            let base = sigOff + 8 + i * 8
            guard base + 8 <= bin.count else { break }
            if u32be(base) == 5 {                   // CSSLOT_ENTITLEMENTS
                let pl = sigOff + u32be(base + 4)
                guard pl + 4 <= bin.count else { return (false, "entitlement槽越界") }
                let length = u32be(pl)
                let start = pl + 4, end = pl + length
                guard start < end, end <= bin.count else { return (false, "entitlement数据越界") }
                let blob = bin.subdata(in: start..<end)
                if blob.range(of: Data("com.apple.developer.healthkit".utf8)) != nil {
                    return (true, "签名段含HealthKit键")
                }
                let derOID = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x06, 0x01, 0x19])
                if blob.range(of: derOID) != nil { return (true, "签名段含HealthKit键(DER)") }
                return (false, "重签未透传HealthKit entitlement")
            }
        }
        return (false, "签名无entitlement槽")
    }()

    /// SecTask 权威查询本进程 entitlement（SPI，dlsym 动态取符号；查不到返回 nil 走签名段解析）。
    /// 返回 false = 系统明确回答「没有健康权限」；nil = 查询通道不可用。
    nonisolated private static func secTaskHealthEntitlement() -> Bool? {
        guard let h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY)
                ?? dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY) else { return nil }
        defer { dlclose(h) }
        guard let cs = dlsym(h, "SecTaskCreateFromSelf"),
              let ks = dlsym(h, "SecTaskCopyValueForEntitlement") else { return nil }
        typealias CreateFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
        typealias CopyFn = @convention(c) (UnsafeMutableRawPointer, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> CFTypeRef?
        let create = unsafeBitCast(cs, to: CreateFn.self)
        let copyFn = unsafeBitCast(ks, to: CopyFn.self)
        guard let task = create(nil) else { return nil }
        // task 是 CF 对象：一次性静态查询，泄漏一个句柄换取免手写 CF 生命周期管理，可接受
        let val = copyFn(task, "com.apple.developer.healthkit" as CFString, nil)
        guard let val else { return false }   // 键不存在 → 系统明确回答无权限
        if CFGetTypeID(val) == CFBooleanGetTypeID() {
            return CFEqual(val, kCFBooleanTrue)
        }
        return false
    }

    /// 判定结果（历史页空态自证显示用）
    nonisolated static var entitlementDiag: String { healthScan.diag }
    /// 历史页/记录页用于显示「健康数据不可用」提示
    nonisolated static var healthUnavailable: Bool { !healthScan.ok }
    /// 总判定：有 HealthKit 权限才创建 HKHealthStore
    nonisolated private static var entitlementOK: Bool { healthScan.ok }

    private let store: HKHealthStore?

    init() {
        CrashReporter.mark("store:creating diag=\(Self.entitlementDiag)")
        store = Self.entitlementOK ? HKHealthStore() : nil
        CrashReporter.mark(store != nil ? "store:created(非nil)" : "store:created(nil降级)")
    }

    var isHealthDataAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    // MARK: - 记录列表缓存（让历史页「一打开列表就在位」）

    /// 已取过的记录列表；**nil = 从没取过**（区分「没取过」与「取过但是空的」）。
    private(set) var cachedWorkouts: [WorkoutSummary]?

    /// 开屏预热——把列表提前取好，让**第一次**打开历史页列表也已在位。
    func prefetchWorkouts() {
        guard cachedWorkouts == nil else { return }
        Task {
            guard await requestAuthorization() else { return }
            _ = await fetchWorkouts(limit: HKObjectQueryNoLimit)
        }
    }

    // MARK: - 权限

    func requestAuthorization() async -> Bool {
        guard Self.entitlementOK, isHealthDataAvailable else { return false }
        guard let store else { return false }
        guard let heartRate = HKObjectType.quantityType(forIdentifier: .heartRate) else { return false }

        // 详情页需要：步数 + 活动能量消耗读权限（心率图/卡路里/步数指标）
        let stepQ = HKObjectType.quantityType(forIdentifier: .stepCount)!
        let energyQ = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned)!

        let readTypes: Set<HKObjectType> = [
            HKObjectType.workoutType(),
            HKSeriesType.workoutRoute(),
            heartRate,
            stepQ,
            energyQ
        ]
        let shareTypes: Set<HKSampleType> = [
            HKObjectType.workoutType(),
            HKSeriesType.workoutRoute(),
            heartRate,
            stepQ,
            energyQ
        ]

        return await withCheckedContinuation { cont in
            CrashReporter.mark("auth:requesting")
            store.requestAuthorization(toShare: shareTypes, read: readTypes) { success, _ in
                CrashReporter.mark("auth:done success=\(success)")
                cont.resume(returning: success)
            }
        }
    }

    // MARK: - 读取运动记录列表（含全部 GPS 轨迹）

    func fetchWorkouts(limit: Int = 50) async -> [WorkoutSummary] {
        guard let store else { cachedWorkouts = []; return [] }
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        CrashReporter.mark("list:querying")
        let workouts: [HKWorkout] = await withCheckedContinuation { cont in
            let query = HKSampleQuery(sampleType: HKObjectType.workoutType(),
                                      predicate: nil,
                                      limit: limit,
                                      sortDescriptors: [sort]) { _, samples, _ in
                cont.resume(returning: (samples as? [HKWorkout]) ?? [])
            }
            store.execute(query)
        }
        guard !workouts.isEmpty else {
            cachedWorkouts = []
            return []
        }
        CrashReporter.mark("list:got \(workouts.count) 条,开始拉轨迹")
        // 并发拉取每条轨迹（TaskGroup 并行，完成后按原索引归位）
        let st = store   // 实例属性显式捕获进并发闭包
        var slots = [WorkoutSummary?](repeating: nil, count: workouts.count)
        await withTaskGroup(of: (Int, WorkoutSummary).self) { group in
            for (index, workout) in workouts.enumerated() {
                group.addTask {
                    let route = await HealthKitManager.loadRoute(store: st, workout: workout)
                    CrashReporter.mark("routes:\(index + 1)/\(workouts.count) 完成 \(route.count) 点")
                    return (index, WorkoutSummary(
                        id: workout.uuid,
                        activityType: workout.workoutActivityType,
                        startDate: workout.startDate,
                        duration: workout.duration,
                        distance: workout.totalDistance?.doubleValue(for: .meter()) ?? 0,
                        route: route
                    ))
                }
            }
            for await (index, summary) in group { slots[index] = summary }
        }
        let list = slots.compactMap { $0 }
        cachedWorkouts = list
        return list
    }

    /// 读取单条运动的 GPS 轨迹（HKWorkoutRouteQuery 分批回调 → 线程安全累加盒收集）
    private static func loadRoute(store: HKHealthStore, workout: HKWorkout) async -> [CLLocation] {
        await withCheckedContinuation { cont in
            let predicate = HKQuery.predicateForObjects(from: workout)
            let query = HKSampleQuery(sampleType: HKSeriesType.workoutRoute(),
                                      predicate: predicate,
                                      limit: HKObjectQueryNoLimit,
                                      sortDescriptors: nil) { _, samples, _ in
                guard let route = samples?.first as? HKWorkoutRoute else {
                    cont.resume(returning: [])
                    return
                }
                let box = LocationAccumulator()
                let routeQuery = HKWorkoutRouteQuery(route: route) { _, newLocations, done, _ in
                    if let newLocations = newLocations {
                        box.append(newLocations)
                    }
                    if done {
                        cont.resume(returning: box.snapshot())
                    }
                }
                store.execute(routeQuery)
            }
            store.execute(query)
        }
    }

    // MARK: - 详情页单条查询（步数 / 卡路里 / 心率时序）

    struct WorkoutDetails: Sendable {
        let steps: Int
        let calories: Double
        let heartRate: [(Date, Double)]
    }

    /// 按该条运动起止时间范围并行查询：步数累计、活动能量消耗、心率时序样本。
    /// 列表阶段不查这三项（保持历史列表加载快），仅在详情页打开时对单条运动查询。
    func fetchWorkoutDetails(for workout: WorkoutSummary) async -> WorkoutDetails {
        let start = workout.startDate
        let end = workout.startDate.addingTimeInterval(workout.duration)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end,
                                                    options: [.strictStartDate])

        async let stepsQ = sumQuantity(
            type: HKObjectType.quantityType(forIdentifier: .stepCount),
            predicate: predicate, unit: .count())
        async let caloriesQ = sumQuantity(
            type: HKObjectType.quantityType(forIdentifier: .activeEnergyBurned),
            predicate: predicate, unit: .kilocalorie())
        async let hrQ = heartRateSamples(predicate: predicate)

        let steps = await stepsQ
        let calories = await caloriesQ
        let hr = await hrQ
        return WorkoutDetails(steps: Int(steps), calories: calories, heartRate: hr)
    }

    /// 累计量查询（步数 / 千卡）——async let 并行三查的通用件
    private func sumQuantity(type: HKQuantityType?, predicate: NSPredicate, unit: HKUnit) async -> Double {
        guard let type, let store else { return 0 }
        return await withCheckedContinuation { cont in
            let q = HKStatisticsQuery(quantityType: type,
                                     quantitySamplePredicate: predicate,
                                     options: .cumulativeSum) { _, result, _ in
                cont.resume(returning: result?.sumQuantity()?.doubleValue(for: unit) ?? 0)
            }
            store.execute(q)
        }
    }

    /// 心率时序查询 + 降采样
    private func heartRateSamples(predicate: NSPredicate) async -> [(Date, Double)] {
        guard let store, let hrType = HKObjectType.quantityType(forIdentifier: .heartRate) else { return [] }
        return await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: hrType, predicate: predicate,
                                  limit: HKObjectQueryNoLimit,
                                  sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate,
                                                                   ascending: true)]) { _, samples, _ in
                guard let raw = samples as? [HKQuantitySample] else {
                    cont.resume(returning: [])
                    return
                }
                let pairs = raw.map {
                    ($0.startDate, $0.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())))
                }
                cont.resume(returning: Self.downsample(pairs, maxCount: 120))
            }
            store.execute(q)
        }
    }

    /// 等间隔降采样，避免心率样本过密（30 分钟约 1800 点）导致绘制/动画压力。
    nonisolated private static func downsample(_ pairs: [(Date, Double)], maxCount: Int) -> [(Date, Double)] {
        guard pairs.count > maxCount else { return pairs }
        let stride = Double(pairs.count) / Double(maxCount)
        var out: [(Date, Double)] = []
        out.reserveCapacity(maxCount)
        for i in 0..<maxCount {
            let idx = min(pairs.count - 1, Int((Double(i) * stride).rounded()))
            out.append(pairs[idx])
        }
        return out
    }

    /// 从轨迹海拔累加爬升（正增量求和），避免依赖 iOS 版本受限的 HKWorkout.totalAscended。
    /// nonisolated：被 Models/WorkoutSummary.swift 的 computed property 跨文件调用。
    nonisolated static func elevationGain(from locations: [CLLocation]) -> Double {
        guard locations.count > 1 else { return 0 }
        var gain = 0.0
        var prev = locations[0].altitude
        for i in 1..<locations.count {
            let alt = locations[i].altitude
            let delta = alt - prev
            if delta > 0 { gain += delta }
            prev = alt
        }
        return gain
    }
}

/// HKWorkoutRouteQuery 分批回调的线程安全累加盒（Swift 6 下跨 @Sendable 闭包收点）
private final class LocationAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [CLLocation] = []
    func append(_ a: [CLLocation]) {
        lock.lock(); items.append(contentsOf: a); lock.unlock()
    }
    func snapshot() -> [CLLocation] {
        lock.lock(); defer { lock.unlock() }; return items
    }
}
