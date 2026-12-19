#import "RCTKioskSession.h"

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
@interface RCTKioskSession () <NativeKioskSessionSpec>
@end
#endif

@implementation RCTKioskSession {
    NSString *_boundSessionId;
}

RCT_EXPORT_MODULE(KioskSession)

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

- (NSDictionary<NSString *, id> *)getConstants {
    return @{ @"sessionId": _boundSessionId };
}

- (NSDictionary<NSString *, id> *)constantsToExport {
    return [self getConstants];
}

RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(getSessionId) {
    return _boundSessionId;
}

RCT_EXPORT_METHOD(endSession:(NSString *)reason) {
    NSString *normalizedReason = reason.length > 0 ? reason : @"COMPLETED";
    [KioskHostBridge.shared endSessionWithReason:normalizedReason boundSessionId:_boundSessionId];
}

RCT_EXPORT_METHOD(setHoldTeardown:(BOOL)active) {
    [KioskHostBridge.shared setHoldTeardown:active boundSessionId:_boundSessionId];
}

RCT_EXPORT_METHOD(notifyActivity) {
    [KioskHostBridge.shared notifyActivityWithBoundSessionId:_boundSessionId];
}

RCT_EXPORT_METHOD(reportFatalError:(NSString *)message isFatal:(BOOL)isFatal) {
    if (!isFatal) {
        return;
    }
    NSString *reason = message.length > 0 ? message : @"js_fatal_error";
    [KioskHostBridge.shared reportRuntimeCrashWithReason:reason boundSessionId:_boundSessionId];
}

#ifdef RCT_NEW_ARCH_ENABLED
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params {
    return std::make_shared<facebook::react::NativeKioskSessionSpecJSI>(params);
}
#endif

@end
