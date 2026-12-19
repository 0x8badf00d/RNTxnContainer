#ifndef KIOSK_STUB_RCT_URL_REQUEST_HANDLER_H
#define KIOSK_STUB_RCT_URL_REQUEST_HANDLER_H

#import <Foundation/Foundation.h>
#import <React/RCTBridgeModule.h>

NS_ASSUME_NONNULL_BEGIN

@protocol RCTURLRequestDelegate <NSObject>
- (void)URLRequest:(id)requestToken didSendDataWithProgress:(int64_t)bytesSent;
- (void)URLRequest:(id)requestToken didReceiveResponse:(NSURLResponse *)response;
- (void)URLRequest:(id)requestToken didReceiveData:(NSData *)data;
- (void)URLRequest:(id)requestToken didCompleteWithError:(nullable NSError *)error;
@end

@protocol RCTURLRequestHandler <RCTBridgeModule>
- (BOOL)canHandleRequest:(NSURLRequest *)request;
- (id)sendRequest:(NSURLRequest *)request withDelegate:(id<RCTURLRequestDelegate>)delegate;
@optional
- (void)cancelRequest:(id)requestToken;
- (float)handlerPriority;
@end

NS_ASSUME_NONNULL_END

#endif /* KIOSK_STUB_RCT_URL_REQUEST_HANDLER_H */
