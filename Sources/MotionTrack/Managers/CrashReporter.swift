import Foundation

/// 崩溃自证：未捕获 NSException 记录到 UserDefaults + HealthKit 链路阶段标记。
/// 下次启动从历史页诊断行读出「上次崩在哪一步、什么异常」——
/// HealthKit 内部崩溃（缺权限/类型不允许等）几乎都是 NSException，NSSetUncaughtExceptionHandler 兜得住；
/// Swift 陷阱类（continuation 复用等）兜不住，但阶段标记仍能定位到崩溃前的最后一步。
enum CrashReporter {
    private static let crashKey = "zd_last_crash"
    private static let stageKey = "zd_hk_stage"

    /// App 启动时调用一次（AmapHarvestApp.init）
    /// 注意：C 函数指针闭包不能捕获任何上下文——key 必须用字面量
    static func install() {
        NSSetUncaughtExceptionHandler { ex in
            let stack = ex.callStackSymbols.prefix(30).joined(separator: "\n")
            let report = "[\(ex.name.rawValue)] \(ex.reason ?? "-")\n\(stack)"
            UserDefaults.standard.set(String(report.prefix(4000)), forKey: "zd_last_crash")
        }
    }

    /// 上次崩溃报告（本次运行没崩则保留上次的内容）
    static var lastCrash: String? {
        UserDefaults.standard.string(forKey: crashKey)
    }

    /// 阶段标记：崩溃前最后写下的一个就是崩点
    static func mark(_ stage: String) {
        UserDefaults.standard.set(stage, forKey: stageKey)
    }

    static var lastStage: String? {
        UserDefaults.standard.string(forKey: stageKey)
    }
}
