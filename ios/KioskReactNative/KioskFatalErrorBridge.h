#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Installs React Native's `RCTSetFatalHandler` and `RCTSetFatalExceptionHandler` once at boot,
/// routing fatal JS/native runtime exceptions into `KioskLifecycleController` crash recording
/// (feeding the reboot-safe 3-in-30s `CrashCircuitBreaker`) without terminating the process.
@interface KioskFatalErrorBridge : NSObject

/// Idempotently installs both `RCTSetFatalHandler` and `RCTSetFatalExceptionHandler`.
+ (void)install;

@end

NS_ASSUME_NONNULL_END
