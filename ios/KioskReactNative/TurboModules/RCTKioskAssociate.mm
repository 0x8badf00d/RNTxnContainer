#import "RCTKioskAssociate.h"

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
@interface RCTKioskAssociate () <NativeKioskAssociateSpec>
@end
#endif

@implementation RCTKioskAssociate {
    NSString *_boundSessionId;
}

RCT_EXPORT_MODULE(KioskAssociate)

+ (BOOL)requiresMainQueueSetup {
    return NO;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        NSString *activeSessionId = [KioskHostBridge.shared currentCustomerSessionId];
        _boundSessionId = activeSessionId.length > 0
            ? [activeSessionId copy]
            : [[NSUUID UUID].UUIDString copy];
    }
    return self;
}

- (NSString *)boundSessionId {
    return _boundSessionId;
}

RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(getAssociateProfile) {
    NSDictionary<NSString *, id> *profile = [KioskHostBridge.shared currentAssociateProfileDictionary];
    if (profile != nil) {
        return profile;
    }
    return @{
        @"associateId": @"",
        @"displayName": @"",
        @"roles": @[],
        @"permissions": @[],
        @"storeId": @""
    };
}

RCT_EXPORT_METHOD(requestAssociateLogout) {
    [KioskHostBridge.shared requestAssociateLogoutWithBoundSessionId:_boundSessionId];
}

#ifdef RCT_NEW_ARCH_ENABLED
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params {
    return std::make_shared<facebook::react::NativeKioskAssociateSpecJSI>(params);
}
#endif

@end
