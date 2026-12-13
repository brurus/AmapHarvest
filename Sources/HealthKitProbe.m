#import "HealthKitProbe.h"
#import <HealthKit/HealthKit.h>

BOOL ZDHealthKitEntitlementAvailable(void) {
    @try {
        HKHealthStore *probe = [[HKHealthStore alloc] init];
        (void)probe;
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}
