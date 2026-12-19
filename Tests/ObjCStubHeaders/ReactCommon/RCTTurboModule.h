#ifndef KIOSK_STUB_RCT_TURBO_MODULE_H
#define KIOSK_STUB_RCT_TURBO_MODULE_H

#import <Foundation/Foundation.h>
#import <React/RCTBridgeModule.h>

#ifdef __cplusplus
#include <memory>

namespace facebook {
namespace react {

class TurboModule {
public:
    virtual ~TurboModule() = default;
};

class ObjCTurboModule : public TurboModule {
public:
    struct InitParams {
        id _Nullable instance = nil;
    };

    explicit ObjCTurboModule(const InitParams &params) : instance_(params.instance) {}
    id _Nullable instance() const { return instance_; }

private:
    id _Nullable instance_;
};

} // namespace react
} // namespace facebook
#endif /* __cplusplus */

NS_ASSUME_NONNULL_BEGIN

@protocol RCTTurboModule <NSObject>
@optional
#ifdef __cplusplus
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params;
#endif
@end

NS_ASSUME_NONNULL_END

#endif /* KIOSK_STUB_RCT_TURBO_MODULE_H */
