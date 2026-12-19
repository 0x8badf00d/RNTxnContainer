#import <Foundation/Foundation.h>
#import <React/RCTBridgeModule.h>

NS_ASSUME_NONNULL_BEGIN

/// Synchronous TurboModule exposing immutable kiosk device configuration
/// (`storeId`, `kioskId`, `terminalId`, `environment`) (PRD §6 `KioskConfig`).
@interface RCTKioskConfig : NSObject <RCTBridgeModule>

- (NSDictionary<NSString *, id> *)getDeviceConfig;

@end

NS_ASSUME_NONNULL_END
