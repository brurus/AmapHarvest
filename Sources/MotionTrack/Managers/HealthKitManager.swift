import Foundation
import HealthKit
import CoreLocation

/// iPhone 端：HealthKit 权限 + 读取运动记录与轨迹 + 详情页单条查询
final class HealthKitManager: ObservableObject {
    static let shared = HealthKitManager()

    private let store = HKHealthStore()

    var isHealthDataAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    // MARK: - v31 修正38：记录列表缓存（让历史页「一打开列表就在位」）

    /// 已取过的记录列表；**nil = 从没取过**（区分「没取过」与「取过但是空的」）。
    private(set) var cachedWorkouts: [WorkoutSummary]?

    /// v31 修正38：开屏预热——把列表提前取好，让**第一次**打开历史页列表也已在位。
    func prefetchWorkouts() {
        guard cachedWorkouts == nil else { return }
        requestAuthorization { ok in
            guard ok else { return }
            self.fetchWorkouts { _ in }
        }
    }

    // MARK: - 权限

    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        guard isHealthDataAvailable else {
            completion(false)
            return
        }
        guard let heartRate = HKObjectType.quantityType(forIdentifier: .heartRate) else {
            completion(false)
            return
        }

        // v31 详情页新增：步数 + 活动能量消耗读权限（心率图/卡路里/步数指标需要）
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

        store.requestAuthorization(toShare: shareTypes, read: readTypes) { success, _ in
            DispatchQueue.main.async {
                completion(success)
            }
        }
    }

    // MARK: - 读取运动记录列表

    func fetchWorkouts(limit: Int = 50, completion: @escaping ([WorkoutSummary]) -> Void) {
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        let query = HKSampleQuery(sampleType: HKObjectType.workoutType(),
                                  predicate: nil,
                                  limit: limit,
                                  sortDescriptors: [sort]) { [weak self] _, samples, error in
            guard error == nil,
                  let workouts = samples as? [HKWorkout],
                  let self = self else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            self.loadRoutes(for: workouts, completion: completion)
        }
        store.execute(query)
    }

    private func loadRoutes(for workouts: [HKWorkout], completion: @escaping ([WorkoutSummary]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var results: [WorkoutSummary?] = Array(repeating: nil, count: workouts.count)

        for (index, workout) in workouts.enumerated() {
            group.enter()
            fetchRoute(for: workout) { locations in
                lock.lock()
                results[index] = WorkoutSummary(
                    id: workout.uuid,
                    activityType: workout.workoutActivityType,
                    startDate: workout.startDate,
                    duration: workout.duration,
                    distance: workout.totalDistance?.doubleValue(for: .meter()) ?? 0,
                    route: locations
                )
                lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let list = results.compactMap { $0 }
            self.cachedWorkouts = list
            completion(list)
        }
    }

    // MARK: - 读取单条运动的 GPS 轨迹

    func fetchRoute(for workout: HKWorkout, completion: @escaping ([CLLocation]) -> Void) {
        let predicate = HKQuery.predicateForObjects(from: workout)
        let query = HKSampleQuery(sampleType: HKSeriesType.workoutRoute(),
                                  predicate: predicate,
                                  limit: HKObjectQueryNoLimit,
                                  sortDescriptors: nil) { [weak self] _, samples, error in
            guard error == nil, let route = samples?.first as? HKWorkoutRoute else {
                completion([])
                return
            }
            var locations: [CLLocation] = []
            let routeQuery = HKWorkoutRouteQuery(route: route) { _, newLocations, done, _ in
                if let newLocations = newLocations {
                    locations.append(contentsOf: newLocations)
                }
                if done {
                    completion(locations)
                }
            }
            self?.store.execute(routeQuery)
        }
        store.execute(query)
    }

    // MARK: - 详情页单条查询（步数 / 卡路里 / 心率时序）

    /// 按该条运动起止时间范围并行查询：步数累计、活动能量消耗、心率时序样本。
    /// 列表阶段不查这三项（保持历史列表加载快），仅在详情页打开时对单条运动查询。
    func fetchWorkoutDetails(for workout: WorkoutSummary,
                             completion: @escaping (Int, Double, [(Date, Double)]) -> Void) {
        let start = workout.startDate
        let end = workout.startDate.addingTimeInterval(workout.duration)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end,
                                                    options: [.strictStartDate])

        let group = DispatchGroup()
        var steps = 0
        var calories = 0.0
        var hrSamples: [(Date, Double)] = []

        if let stepType = HKObjectType.quantityType(forIdentifier: .stepCount) {
            group.enter()
            let q = HKStatisticsQuery(quantityType: stepType,
                                     quantitySamplePredicate: predicate,
                                     options: .cumulativeSum) { _, result, _ in
                if let sum = result?.sumQuantity() {
                    steps = Int(sum.doubleValue(for: .count()))
                }
                group.leave()
            }
            store.execute(q)
        }

        if let energyType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) {
            group.enter()
            let q = HKStatisticsQuery(quantityType: energyType,
                                     quantitySamplePredicate: predicate,
                                     options: .cumulativeSum) { _, result, _ in
                if let sum = result?.sumQuantity() {
                    calories = sum.doubleValue(for: .kilocalorie())
                }
                group.leave()
            }
            store.execute(q)
        }

        if let hrType = HKObjectType.quantityType(forIdentifier: .heartRate) {
            group.enter()
            let q = HKSampleQuery(sampleType: hrType, predicate: predicate,
                                  limit: HKObjectQueryNoLimit,
                                  sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate,
                                                                   ascending: true)]) { _, samples, _ in
                if let raw = samples as? [HKQuantitySample] {
                    let pairs = raw.map {
                        ($0.startDate, $0.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())))
                    }
                    hrSamples = HealthKitManager.downsample(pairs, maxCount: 120)
                }
                group.leave()
            }
            store.execute(q)
        }

        group.notify(queue: .main) {
            completion(steps, calories, hrSamples)
        }
    }

    /// 等间隔降采样，避免心率样本过密（30 分钟约 1800 点）导致绘制/动画压力。
    private static func downsample(_ pairs: [(Date, Double)], maxCount: Int) -> [(Date, Double)] {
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

    /// v31 修正：从轨迹海拔累加爬升（正增量求和），避免依赖 iOS 版本受限的 HKWorkout.totalAscended。
    /// 注意：不加 private——本函数被 Models/WorkoutSummary.swift 的 computed property 跨文件调用（private 只限类型体内可见）。
    static func elevationGain(from locations: [CLLocation]) -> Double {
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
