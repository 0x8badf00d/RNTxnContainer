#import "KioskNetworkHook.h"

#import <React/RCTHTTPRequestHandler.h>

#if __has_include(<KioskHost/KioskHost-Swift.h>)
#import <KioskHost/KioskHost-Swift.h>
#elif __has_include("KioskHost-Swift.h")
#import "KioskHost-Swift.h"
#endif

@implementation KioskNetworkHook

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        RCTSetCustomNSURLSessionConfigurationProvider(^NSURLSessionConfiguration * _Nonnull {
            return [KioskHostBridge.shared makeReactNativeSessionConfiguration];
        });
    });
}

@end
