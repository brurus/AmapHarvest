#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 尝试创建 HKHealthStore 探测 HealthKit entitlement。
/// 无 entitlement 时系统抛 NSInternalInconsistencyException
/// （"HKHealthStore can only be used with HealthKit entitlement"）——
/// Swift 无法捕获 NSException，只能由 ObjC @try 兜住。
/// 返回 YES = 可用；NO = 当前签名无 HealthKit 权限，调用方应整体降级。
BOOL ZDHealthKitEntitlementAvailable(void);

NS_ASSUME_NONNULL_END
