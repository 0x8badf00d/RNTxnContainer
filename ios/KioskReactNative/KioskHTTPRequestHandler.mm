#import "KioskHTTPRequestHandler.h"

#if __has_include(<KioskHost/KioskHost-Swift.h>)
#import <KioskHost/KioskHost-Swift.h>
#elif __has_include("KioskHost-Swift.h")
#import "KioskHost-Swift.h"
#endif

@implementation KioskHTTPRequestHandler {
    NSString *_boundSessionId;
}

RCT_EXPORT_MODULE(KioskHTTPRequestHandler)

+ (BOOL)requiresMainQueueSetup {
    return NO;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        NSString *activeSessionId = [KioskHostBridge.shared currentCustomerSessionId];
        _boundSessionId = activeSessionId.length > 0
            ? [activeSessionId copy]
            : [[NSUUID UUID].UUIDString copy];
    }
    return self;
}

- (NSString *)boundSessionId {
    return _boundSessionId;
}

- (float)handlerPriority {
    return 10.0f;
}

- (BOOL)canHandleRequest:(NSURLRequest *)request {
    NSString *scheme = request.URL.scheme.lowercaseString;
    return [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"];
}

- (id)sendRequest:(NSURLRequest *)request withDelegate:(id<RCTURLRequestDelegate>)delegate {
    // Capture streaming one-shot body classification BEFORE URLSession mutates HTTPBody into HTTPBodyStream.
    BOOL isOneShotBody = (request.HTTPBody == nil && request.HTTPBodyStream != nil);

    KioskBridgeCancellable *token = [KioskHostBridge.shared
        executeCustomerRequest:request
                 isOneShotBody:isOneShotBody
                     sessionId:_boundSessionId
                    completion:^(KioskBridgeCancellable *requestToken,
                                 NSHTTPURLResponse * _Nullable response,
                                 NSData * _Nullable body,
                                 NSError * _Nullable error) {
                        if (error != nil) {
                            [delegate URLRequest:requestToken didCompleteWithError:error];
                            return;
                        }
                        if (response != nil) {
                            [delegate URLRequest:requestToken didReceiveResponse:response];
                        }
                        if (body != nil && body.length > 0) {
                            [delegate URLRequest:requestToken didReceiveData:body];
                        }
                        [delegate URLRequest:requestToken didCompleteWithError:nil];
                    }];

    return token;
}

- (void)cancelRequest:(id)requestToken {
    if ([requestToken isKindOfClass:[KioskBridgeCancellable class]]) {
        [(KioskBridgeCancellable *)requestToken cancel];
    }
}

@end
