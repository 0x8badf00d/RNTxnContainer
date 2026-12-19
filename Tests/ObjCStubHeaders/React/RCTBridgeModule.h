#ifndef KIOSK_STUB_RCT_BRIDGE_MODULE_H
#define KIOSK_STUB_RCT_BRIDGE_MODULE_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^RCTPromiseResolveBlock)(id _Nullable result);
typedef void (^RCTPromiseRejectBlock)(NSString *code, NSString *message, NSError * _Nullable error);

@protocol RCTBridgeModule <NSObject>
+ (NSString *)moduleName;
@optional
+ (BOOL)requiresMainQueueSetup;
- (nullable NSDictionary *)constantsToExport;
@end

#define RCT_EXTERN_MODULE(objc_name, objc_supername)
#define RCT_EXPORT_MODULE(js_name) \
  + (NSString *)moduleName { return @#js_name; }
#define RCT_EXPORT_METHOD(method) - (void)method
#define RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(method) - (id)method

NS_ASSUME_NONNULL_END

#endif /* KIOSK_STUB_RCT_BRIDGE_MODULE_H */
