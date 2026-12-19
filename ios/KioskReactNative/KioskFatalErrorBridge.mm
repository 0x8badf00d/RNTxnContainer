#import "KioskFatalErrorBridge.h"

#import <React/RCTAssert.h>

#if __has_include(<KioskHost/KioskHost-Swift.h>)
#import <KioskHost/KioskHost-Swift.h>
#elif __has_include("KioskHost-Swift.h")
#import "KioskHost-Swift.h"
#endif

@implementation KioskFatalErrorBridge

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        RCTSetFatalHandler(^(NSError *error) {
            NSString *reason = error.localizedDescription.length > 0
                ? error.localizedDescription
                : @"rn_fatal_error";
            [KioskHostBridge.shared reportRuntimeCrashWithReason:reason boundSessionId:nil];
        });

        RCTSetFatalExceptionHandler(^(NSException *exception) {
            NSString *name = exception.name.length > 0 ? exception.name : @"NSException";
            NSString *detail = exception.reason.length > 0 ? exception.reason : @"rn_fatal_exception";
            NSString *reason = [NSString stringWithFormat:@"%@: %@", name, detail];
            [KioskHostBridge.shared reportRuntimeCrashWithReason:reason boundSessionId:nil];
        });
    });
}

@end
