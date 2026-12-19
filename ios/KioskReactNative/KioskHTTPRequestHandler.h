#import <Foundation/Foundation.h>
#import <React/RCTURLRequestHandler.h>

NS_ASSUME_NONNULL_BEGIN

/// High-priority `RCTURLRequestHandler` (priority 10 > stock `RCTHTTPRequestHandler` priority 0)
/// that intercepts React Native `fetch`/XHR and `<Image>` requests BEFORE `URLSession` converts
/// `HTTPBody` into `HTTPBodyStream`.
///
/// Enforces via `KioskHostBridge` / `CustomerNetworkPolicyEngine`:
/// - Exact-host allowlist (`allowedInternalDomains` vs `allowedPublicAssetDomains`)
/// - `NO_COOKIES` and `Cache-Control: no-store` on internal APIs
/// - Scoped Bearer + `X-Kiosk-Associate-State` injection, 3xx cross-host auth strip, single-flight 401
/// - Accurate `isOneShotBody` classification and pre-queue `SessionTag` cancellation.
@interface KioskHTTPRequestHandler : NSObject <RCTURLRequestHandler>

@property (nonatomic, readonly, copy) NSString *boundSessionId;

@end

NS_ASSUME_NONNULL_END
