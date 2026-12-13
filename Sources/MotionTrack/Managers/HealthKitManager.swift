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

    /// 运行时检测当前签名是否真的带 HealthKit entitlement。
    /// 免费证书 / 重签剥掉 entitlement 的包，调 HKHealthStore() 会直接 abort（启动闪退）——
    /// 这里读 embedded.mobileprovision 预判。注意 profile 是 CMS 结构、内含二进制 DER
    /// 证书数据，整体转 String 必然失败（上一版正是栽在这里恒判 false 导致全量误降级），
    /// 必须用 Data 字节级搜索。
    nonisolated private static let entitlementOK: Bool = {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let raw = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return false }
        return raw.range(of: Data("com.apple.developer.healthkit".utf8)) != nil
    }()
    /// 历史页/记录页用于显示「健康数据不可用」提示
    nonisolated static var healthUnavailable: Bool { !entitlementOK }

    private let store: HKHealthStore?

    init() {
        store = Self.entitlementOK ? HKHealthStore() : nil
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
            store.requestAuthorization(toShare: shareTypes, read: readTypes) { success, _ in
                cont.resume(returning: success)
            }
        }
    }

    // MARK: - 读取运动记录列表（含全部 GPS 轨迹）

    func fetchWorkouts(limit: Int = 50) async -> [WorkoutSummary] {
        guard let store else { cachedWorkouts = []; return [] }
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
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
        // 并发拉取每条轨迹（TaskGroup 并行，完成后按原索引归位）
        let st = store   // 实例属性显式捕获进并发闭包
        var slots = [WorkoutSummary?](repeating: nil, count: workouts.count)
        await withTaskGroup(of: (Int, WorkoutSummary).self) { group in
            for (index, workout) in workouts.enumerated() {
                group.addTask {
                    let route = await HealthKitManager.loadRoute(store: st, workout: workout)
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
