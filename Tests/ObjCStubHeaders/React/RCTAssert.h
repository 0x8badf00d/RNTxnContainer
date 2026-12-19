#ifndef KIOSK_STUB_RCT_ASSERT_H
#define KIOSK_STUB_RCT_ASSERT_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^RCTFatalHandler)(NSError *error);
typedef void (^RCTFatalExceptionHandler)(NSException *exception);

FOUNDATION_EXTERN void RCTSetFatalHandler(RCTFatalHandler _Nullable fatalHandler);
FOUNDATION_EXTERN void RCTSetFatalExceptionHandler(RCTFatalExceptionHandler _Nullable fatalExceptionHandler);

NS_ASSUME_NONNULL_END

#endif /* KIOSK_STUB_RCT_ASSERT_H */
