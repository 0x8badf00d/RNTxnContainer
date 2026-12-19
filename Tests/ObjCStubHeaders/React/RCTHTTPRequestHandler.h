#ifndef KIOSK_STUB_RCT_HTTP_REQUEST_HANDLER_H
#define KIOSK_STUB_RCT_HTTP_REQUEST_HANDLER_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NSURLSessionConfiguration * _Nonnull (^RCTNSURLSessionConfigurationProvider)(void);

FOUNDATION_EXTERN void RCTSetCustomNSURLSessionConfigurationProvider(
    RCTNSURLSessionConfigurationProvider provider
);

NS_ASSUME_NONNULL_END

#endif /* KIOSK_STUB_RCT_HTTP_REQUEST_HANDLER_H */
