#import "KioskRCTHostAdapter.h"

#import <React/RCTFabricSurface.h>
#import <ReactCommon/RCTHost.h>

@interface KioskRetiringHostReaper ()
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSMutableArray<id> *retiringHosts;
@property (nonatomic, strong) dispatch_queue_t reaperQueue;
@end

@implementation KioskRetiringHostReaper

+ (instancetype)sharedReaper {
    static KioskRetiringHostReaper *sharedInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedInstance = [[KioskRetiringHostReaper alloc] init];
    });
    return sharedInstance;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = [[NSLock alloc] init];
        _retiringHosts = [NSMutableArray array];
        _reaperQueue = dispatch_queue_create("com.internal.kioskhost.retiring-host-reaper", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)reapHost:(id)retiringHost forSessionId:(NSString *)sessionId {
    if (retiringHost == nil) {
        return;
    }
    (void)sessionId;

    [self.lock lock];
    [self.retiringHosts addObject:retiringHost];
    [self.lock unlock];

    // Release asynchronously off the main thread after a brief settle window so Bridgeless
    // TurboModule / JSI callbacks drain safely without ever blocking the next pre-boot.
    __weak KioskRetiringHostReaper *weakSelf = self;
    dispatch_time_t settleDelay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC));
    dispatch_after(settleDelay, self.reaperQueue, ^{
        KioskRetiringHostReaper *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        [strongSelf.lock lock];
        [strongSelf.retiringHosts removeObject:retiringHost];
        [strongSelf.lock unlock];
    });
}

- (NSUInteger)pendingReapCount {
    [self.lock lock];
    NSUInteger count = self.retiringHosts.count;
    [self.lock unlock];
    return count;
}

@end

@interface KioskRCTHostAdapter () <RCTHostDelegate>
@property (nonatomic, copy) NSString *sessionId;
@property (nonatomic, copy) NSString *moduleName;
@property (nonatomic, copy, nullable) NSURL *bundleURL;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, id> *launchOptions;
@property (nonatomic, strong, nullable) RCTHost *host;
@property (nonatomic, strong, nullable) RCTFabricSurface *surface;
@property (nonatomic, strong, nullable) UIView *surfaceView;
@property (nonatomic, assign) BOOL isStarted;
@property (nonatomic, assign) BOOL isRetired;
@end

@implementation KioskRCTHostAdapter

- (instancetype)initWithSessionId:(NSString *)sessionId
                       moduleName:(NSString *)moduleName
                        bundleURL:(nullable NSURL *)bundleURL
                    launchOptions:(nullable NSDictionary<NSString *, id> *)launchOptions {
    self = [super init];
    if (self != nil) {
        _sessionId = [sessionId copy];
        _moduleName = [moduleName copy];
        _bundleURL = [bundleURL copy];
        _launchOptions = [launchOptions copy];
        _isStarted = NO;
        _isRetired = NO;
    }
    return self;
}

- (nullable UIView *)startPrebootSurface {
    if (self.isRetired) {
        return nil;
    }
    if (self.isStarted && self.surfaceView != nil) {
        return self.surfaceView;
    }

    NSURL *capturedBundleURL = self.bundleURL;
    RCTHost *host = [[RCTHost alloc] initWithBundleURLProvider:^NSURL * _Nullable {
        return capturedBundleURL;
    }
                                                  hostDelegate:self
                                   turboModuleRegistryDelegate:nil
                                              jsEngineProvider:nil
                                                 launchOptions:self.launchOptions];
    [host start];

    NSDictionary<NSString *, id> *initialProps = @{
        @"kioskSessionId": self.sessionId,
        @"initialRoute": @"AttractScreen"
    };
    RCTFabricSurface *surface = [host createSurfaceWithModuleName:self.moduleName
                                                initialProperties:initialProps];
    [surface start];

    self.host = host;
    self.surface = surface;
    self.surfaceView = surface.view;
    self.isStarted = YES;
    return self.surfaceView;
}

- (void)stopSurfaceOnMainThread {
    RCTFabricSurface *surface = self.surface;
    UIView *view = self.surfaceView;

    if (view != nil) {
        [view endEditing:YES];
        [view removeFromSuperview];
    }
    if (surface != nil) {
        [surface stop];
    }

    self.surface = nil;
    self.surfaceView = nil;
}

- (void)retireNonBlocking {
    if (self.isRetired) {
        return;
    }
    self.isRetired = YES;

    if (self.surface != nil || self.surfaceView != nil) {
        if ([NSThread isMainThread]) {
            [self stopSurfaceOnMainThread];
        } else {
            RCTFabricSurface *surface = self.surface;
            UIView *view = self.surfaceView;
            self.surface = nil;
            self.surfaceView = nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                [view endEditing:YES];
                [view removeFromSuperview];
                [surface stop];
            });
        }
    }

    RCTHost *retiringHost = self.host;
    self.host = nil;
    if (retiringHost != nil) {
        [[KioskRetiringHostReaper sharedReaper] reapHost:retiringHost forSessionId:self.sessionId];
    }
}

@end
