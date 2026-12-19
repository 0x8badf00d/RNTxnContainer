#ifndef KIOSK_STUB_KIOSK_HOST_SWIFT_H
#define KIOSK_STUB_KIOSK_HOST_SWIFT_H

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface KioskBridgeCancellable : NSObject
- (void)cancel;
- (void)close;
@end

@interface KioskHostBridge : NSObject
@property (class, nonatomic, readonly, strong) KioskHostBridge *shared;

- (nullable NSDictionary<NSString *, id> *)currentAssociateProfileDictionary;
- (nullable NSDictionary<NSString *, id> *)deviceConfigDictionary;
- (nullable NSString *)currentCustomerSessionId;

- (void)requestAssociateLogout;
- (void)requestAssociateLogoutWithBoundSessionId:(NSString *)boundSessionId;
- (void)endSessionWithReason:(NSString *)reason boundSessionId:(NSString *)boundSessionId;
- (void)setHoldTeardown:(BOOL)active boundSessionId:(NSString *)boundSessionId;
- (void)notifyActivityWithBoundSessionId:(NSString *)boundSessionId;
- (void)reportRuntimeCrashWithReason:(NSString *)reason boundSessionId:(nullable NSString *)boundSessionId;

- (KioskBridgeCancellable *)executeCustomerRequest:(NSURLRequest *)request
                                     isOneShotBody:(BOOL)isOneShotBody
                                         sessionId:(nullable NSString *)sessionId
                                        completion:(void (^)(KioskBridgeCancellable *requestToken,
                                                             NSHTTPURLResponse * _Nullable response,
                                                             NSData * _Nullable body,
                                                             NSError * _Nullable error))completion;

- (NSURLSessionConfiguration *)makeReactNativeSessionConfiguration;
- (void)sanitizeTextInputView:(UIView *)view;

+ (void)notifyActivity;
+ (void)setHoldTeardown:(BOOL)active;
+ (KioskBridgeCancellable *)addTeardownListener:(void (^)(void))listener;
@end

NS_ASSUME_NONNULL_END

#endif /* KIOSK_STUB_KIOSK_HOST_SWIFT_H */
