#import <Foundation/Foundation.h>
#import <React/RCTBridgeModule.h>

NS_ASSUME_NONNULL_BEGIN

/// Customer-session TurboModule (PRD §6 `KioskSession`).
///
/// Captures an immutable `boundSessionId` on initialization so retiring `RCTHost` instances
/// are strictly fenced and cannot end, hold, or report activity on the next customer's session.
@interface RCTKioskSession : NSObject <RCTBridgeModule>

@property (nonatomic, readonly, copy) NSString *boundSessionId;

- (NSDictionary<NSString *, id> *)getConstants;
- (NSDictionary<NSString *, id> *)constantsToExport;
- (NSString *)getSessionId;
- (void)endSession:(NSString *)reason;
- (void)setHoldTeardown:(BOOL)active;
- (void)notifyActivity;
- (void)reportFatalError:(NSString *)message isFatal:(BOOL)isFatal;

@end

NS_ASSUME_NONNULL_END
