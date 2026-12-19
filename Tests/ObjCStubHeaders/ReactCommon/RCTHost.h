#ifndef KIOSK_STUB_RCT_HOST_H
#define KIOSK_STUB_RCT_HOST_H

#import <Foundation/Foundation.h>
#import <React/RCTFabricSurface.h>

NS_ASSUME_NONNULL_BEGIN

typedef NSURL * _Nullable (^RCTHostBundleURLProvider)(void);

@protocol RCTHostDelegate <NSObject>
@optional
- (void)hostDidStart:(id)host;
@end

@interface RCTHost : NSObject
- (instancetype)initWithBundleURLProvider:(RCTHostBundleURLProvider)provider
                             hostDelegate:(nullable id<RCTHostDelegate>)hostDelegate
              turboModuleRegistryDelegate:(nullable id)turboModuleRegistryDelegate
                         jsEngineProvider:(nullable id (^)(void))jsEngineProvider
                            launchOptions:(nullable NSDictionary *)launchOptions;
- (void)start;
- (RCTFabricSurface *)createSurfaceWithModuleName:(NSString *)moduleName
                                initialProperties:(nullable NSDictionary<NSString *, id> *)initialProperties;
@end

NS_ASSUME_NONNULL_END

#endif /* KIOSK_STUB_RCT_HOST_H */
