import Foundation

// 已停用：iPhone 端独立「开始记录」（HealthKit 写入）功能于 v31c62 移除——
// 主页自 v29 起已无记录按钮，整条写入链为死代码。保留空壳类仅为避免
// .xcodeproj 文件引用断裂（手动改 pbxproj 无法本地验证，留待 Xcode 环境清理）。
@MainActor
final class WorkoutSaver {
    static let shared = WorkoutSaver()
}
