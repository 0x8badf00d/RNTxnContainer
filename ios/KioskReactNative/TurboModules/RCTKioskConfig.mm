#import "RCTKioskConfig.h"

#ifdef RCT_NEW_ARCH_ENABLED
#import <KioskHostSpecs/KioskHostSpecs.h>
#import <ReactCommon/RCTTurboModule.h>
#endif

#if __has_include(<KioskHost/KioskHost-Swift.h>)
#import <KioskHost/KioskHost-Swift.h>
#elif __has_include("KioskHost-Swift.h")
#import "KioskHost-Swift.h"
#endif

#ifdef RCT_NEW_ARCH_ENABLED
@interface RCTKioskConfig () <NativeKioskConfigSpec>
@end
#endif

@implementation RCTKioskConfig

RCT_EXPORT_MODULE(KioskConfig)

+ (BOOL)requiresMainQueueSetup {
    return NO;
}

RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(getDeviceConfig) {
    NSDictionary<NSString *, id> *config = [KioskHostBridge.shared deviceConfigDictionary];
    if (config != nil) {
        return config;
    }
    return @{
        @"storeId": @"",
        @"kioskId": @"",
        @"terminalId": @"",
        @"environment": @"prod"
    };
}

#ifdef RCT_NEW_ARCH_ENABLED
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params {
    return std::make_shared<facebook::react::NativeKioskConfigSpecJSI>(params);
}
#endif

@end
