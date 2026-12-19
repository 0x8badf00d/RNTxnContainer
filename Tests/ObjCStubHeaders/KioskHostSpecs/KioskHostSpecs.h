#ifndef KIOSK_STUB_KIOSK_HOST_SPECS_H
#define KIOSK_STUB_KIOSK_HOST_SPECS_H

#import <Foundation/Foundation.h>
#import <React/RCTBridgeModule.h>
#import <ReactCommon/RCTTurboModule.h>

NS_ASSUME_NONNULL_BEGIN

@protocol NativeKioskAssociateSpec <RCTBridgeModule, RCTTurboModule>
- (NSDictionary<NSString *, id> *)getAssociateProfile;
- (void)requestAssociateLogout;
@end

@protocol NativeKioskConfigSpec <RCTBridgeModule, RCTTurboModule>
- (NSDictionary<NSString *, id> *)getDeviceConfig;
@end

@protocol NativeKioskSessionSpec <RCTBridgeModule, RCTTurboModule>
- (NSDictionary<NSString *, id> *)getConstants;
- (NSDictionary<NSString *, id> *)constantsToExport;
- (NSString *)getSessionId;
- (void)endSession:(NSString *)reason;
- (void)setHoldTeardown:(BOOL)active;
- (void)notifyActivity;
- (void)reportFatalError:(NSString *)message isFatal:(BOOL)isFatal;
@end

NS_ASSUME_NONNULL_END

#ifdef __cplusplus
namespace facebook {
namespace react {

class NativeKioskAssociateSpecJSI : public ObjCTurboModule {
public:
    explicit NativeKioskAssociateSpecJSI(const ObjCTurboModule::InitParams &params)
        : ObjCTurboModule(params) {}
};

class NativeKioskConfigSpecJSI : public ObjCTurboModule {
public:
    explicit NativeKioskConfigSpecJSI(const ObjCTurboModule::InitParams &params)
        : ObjCTurboModule(params) {}
};

class NativeKioskSessionSpecJSI : public ObjCTurboModule {
public:
    explicit NativeKioskSessionSpecJSI(const ObjCTurboModule::InitParams &params)
        : ObjCTurboModule(params) {}
};

} // namespace react
} // namespace facebook
#endif /* __cplusplus */

#endif /* KIOSK_STUB_KIOSK_HOST_SPECS_H */
