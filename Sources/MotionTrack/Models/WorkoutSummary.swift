import Foundation
@preconcurrency import CoreLocation
import HealthKit

/// 一条运动记录（含轨迹）
struct WorkoutSummary: Identifiable {
    let id: UUID
    let activityType: HKWorkoutActivityType
    let startDate: Date
    let duration: TimeInterval
    let distance: Double          // 米，来自 HealthKit；为 0 时由轨迹推算
    let route: [CLLocation]
    /// 爬升(米)：由轨迹海拔累加（正增量求和），不依赖 iOS 版本受限的 HKWorkout 属性。computed，始终基于 route 实时计算，因此不进 initializer（struct 合成 init 不会包含带默认值的存储属性）。
    var elevationGain: Double { HealthKitManager.elevationGain(from: route) }

    /// HealthKit 未记录距离时，用轨迹点累加
    var effectiveDistance: Double {
        distance > 0 ? distance : WorkoutSummary.routeDistance(route)
    }

    /// 配速：分钟/公里
    var paceMinutesPerKM: Double {
        let km = effectiveDistance / 1000.0
        guard km > 0.01 else { return 0 }
        return (duration / 60.0) / km
    }

    static func routeDistance(_ route: [CLLocation]) -> Double {
        guard route.count > 1 else { return 0 }
        var total = 0.0
        for index in 1..<route.count {
            total += route[index - 1].distance(from: route[index])
        }
        return total
    }
}

extension HKWorkoutActivityType {
    var displayName: String {
        switch self {
        case .running: return "跑步"
        case .walking: return "走路"
        case .hiking: return "徒步"
        case .cycling: return "骑行"
        default: return "运动"
        }
    }
}
