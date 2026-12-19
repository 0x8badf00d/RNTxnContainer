#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Installs React Native's custom `NSURLSessionConfiguration` provider once at boot so all
/// RN networking falls back to `KioskNetworkingSessionProvider`'s ephemeral `NO_COOKIES` +
/// `KioskURLProtocol` configuration without ever calling global `NSURLProtocol` registration.
@interface KioskNetworkHook : NSObject

/// Idempotently registers `RCTSetCustomNSURLSessionConfigurationProvider`.
+ (void)install;

@end

NS_ASSUME_NONNULL_END
