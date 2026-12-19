#import <Foundation/Foundation.h>
#import <React/RCTBridgeModule.h>

NS_ASSUME_NONNULL_BEGIN

/// Synchronous, token-free TurboModule exposing the active Tier 1 associate profile
/// and associate logout trigger (PRD §6 `KioskAssociate`).
@interface RCTKioskAssociate : NSObject <RCTBridgeModule>

@property (nonatomic, readonly, copy) NSString *boundSessionId;

- (NSDictionary<NSString *, id> *)getAssociateProfile;
- (void)requestAssociateLogout;

@end

NS_ASSUME_NONNULL_END
