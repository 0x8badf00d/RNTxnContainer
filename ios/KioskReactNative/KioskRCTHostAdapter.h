#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Pure Objective-C adapter wrapping a single ephemeral React Native Bridgeless `RCTHost`
/// and its pre-booted `RCTFabricSurface`.
///
/// Lifecycle invariants (PRD §5.3):
/// - Each customer session receives a dedicated `KioskRCTHostAdapter` bound to an immutable `sessionId`.
/// - `stopSurfaceOnMainThread` MUST be invoked on the main thread before transferring the retiring
///   host to non-blocking background reclamation (`retireNonBlocking`).
/// - Never blocks the main thread waiting for JS/C++ teardown completion.
@interface KioskRCTHostAdapter : NSObject

@property (nonatomic, readonly, copy) NSString *sessionId;
@property (nonatomic, readonly, copy) NSString *moduleName;
@property (nonatomic, readonly, nullable) UIView *surfaceView;
@property (nonatomic, readonly) BOOL isStarted;
@property (nonatomic, readonly) BOOL isRetired;

- (instancetype)initWithSessionId:(NSString *)sessionId
                       moduleName:(NSString *)moduleName
                        bundleURL:(nullable NSURL *)bundleURL
                    launchOptions:(nullable NSDictionary<NSString *, id> *)launchOptions NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/// Boots the Bridgeless `RCTHost` and starts the off-screen `RCTFabricSurface` on `<AttractScreen/>`.
/// Must be called on the main thread.
- (nullable UIView *)startPrebootSurface;

/// Synchronously stops `RCTFabricSurface` on the main thread and detaches the root view from its superview.
/// Must be called on the main thread prior to `retireNonBlocking`.
- (void)stopSurfaceOnMainThread;

/// Transfers the retiring `RCTHost` to the non-blocking `RetiringHostReaper` so deallocation
/// completes asynchronously off the critical path without blocking the next session pre-boot.
- (void)retireNonBlocking;

@end

/// Non-blocking asynchronous reaper for retiring `RCTHost` instances.
@interface KioskRetiringHostReaper : NSObject

+ (instancetype)sharedReaper;

/// Retains a retiring host object briefly while async C++/Hermes teardown drains, then releases it
/// on a serial utility queue without ever blocking the main thread.
- (void)reapHost:(id)retiringHost forSessionId:(NSString *)sessionId;

/// Number of retiring hosts currently awaiting async release (diagnostic/soak telemetry).
- (NSUInteger)pendingReapCount;

@end

NS_ASSUME_NONNULL_END
