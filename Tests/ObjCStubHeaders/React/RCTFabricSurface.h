#ifndef KIOSK_STUB_RCT_FABRIC_SURFACE_H
#define KIOSK_STUB_RCT_FABRIC_SURFACE_H

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface RCTFabricSurface : NSObject
@property (nonatomic, readonly, copy) NSString *moduleName;
@property (nonatomic, readonly, copy) NSDictionary<NSString *, id> *properties;
@property (nonatomic, readonly, strong) UIView *view;
- (void)start;
- (void)stop;
@end

NS_ASSUME_NONNULL_END

#endif /* KIOSK_STUB_RCT_FABRIC_SURFACE_H */
