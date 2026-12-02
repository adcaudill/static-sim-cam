// SSCRotation — AVCaptureDevice.RotationCoordinator for the fake cameras.
//
// The real coordinator reads the device's physical sensor orientation and
// reports 0° for a fake. Here it follows the simulator instead, as hardware
// follows gravity:
//   - capture angle: from the device orientation (the simulator's rotation),
//     falling back to the interface orientation when that's unknown;
//   - preview angle: from the interface orientation of the preview layer's
//     window, or 0 when there is no layer or it isn't in a window (as
//     documented for the real class).
// Angles use the built-in cameras' convention: portrait 90°, landscape with
// the home button / Dynamic Island on the right 0°, on the left 180°, upside
// down 270°. Changes are KVO-observable and delivered on the main queue.

#import "SSCCaptureInternal.h"
#import "SSCFakes.h"
#import "SSCLog.h"
#import "SSCSwizzle.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

static CGFloat SSCAngleForDeviceOrientation(UIDeviceOrientation o) {
    switch (o) {
        case UIDeviceOrientationLandscapeLeft: return 0;    // top of the device to the left
        case UIDeviceOrientationLandscapeRight: return 180;
        case UIDeviceOrientationPortraitUpsideDown: return 270;
        default: return 90;
    }
}

/// Interface orientations are named for where the home button would be,
/// device orientations for where it is; landscape left/right swap.
static UIDeviceOrientation SSCDeviceOrientationForInterface(UIInterfaceOrientation o) {
    switch (o) {
        case UIInterfaceOrientationLandscapeLeft: return UIDeviceOrientationLandscapeRight;
        case UIInterfaceOrientationLandscapeRight: return UIDeviceOrientationLandscapeLeft;
        case UIInterfaceOrientationPortraitUpsideDown: return UIDeviceOrientationPortraitUpsideDown;
        default: return UIDeviceOrientationPortrait;
    }
}

static UIInterfaceOrientation SSCSceneOrientation(UIWindowScene *scene) {
    return scene.effectiveGeometry.interfaceOrientation;
}

/// The app's foreground interface orientation, or Unknown. Main thread.
static UIInterfaceOrientation SSCAppInterfaceOrientation(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]] && scene.activationState != UISceneActivationStateBackground) {
            return SSCSceneOrientation((UIWindowScene *)scene);
        }
    }
    return UIInterfaceOrientationUnknown;
}

/// The window scene showing `layer`, found through the nearest layer backed by a view. Main thread.
static UIWindowScene *SSCSceneForLayer(CALayer *layer) {
    for (CALayer *l = layer; l; l = l.superlayer) {
        if ([l.delegate isKindOfClass:[UIView class]]) return ((UIView *)l.delegate).window.windowScene;
    }
    return nil;
}

#pragma mark - Fake coordinator

/// Removes its notification observers when the coordinator goes away.
@interface SSCRotationObservation : NSObject
@property (nonatomic, strong) NSArray<id> *tokens;
@end
@implementation SSCRotationObservation
- (void)dealloc {
    for (id token in self.tokens) [NSNotificationCenter.defaultCenter removeObserver:token];
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIDevice.currentDevice endGeneratingDeviceOrientationNotifications];
    });
}
@end

@interface SSCRotationCoordinator : AVCaptureDeviceRotationCoordinator
@end

@implementation SSCRotationCoordinator {
    @public __weak AVCaptureDevice *_device;
    @public __weak CALayer *_layer;
    @public BOOL _hasLayer;
    CGFloat _preview;
    @public CGFloat _capture;
    @public SSCRotationObservation *_observation;
}

static NSString *const kPreviewKey = @"videoRotationAngleForHorizonLevelPreview";
static NSString *const kCaptureKey = @"videoRotationAngleForHorizonLevelCapture";

+ (BOOL)automaticallyNotifiesObserversForKey:(NSString *)key {
    if ([key isEqualToString:kPreviewKey] || [key isEqualToString:kCaptureKey]) return NO;
    return [super automaticallyNotifiesObserversForKey:key];
}

- (AVCaptureDevice *)device { return _device; }
- (CALayer *)previewLayer { return _layer; }
- (CGFloat)videoRotationAngleForHorizonLevelPreview { @synchronized (self) { return _preview; } }
- (CGFloat)videoRotationAngleForHorizonLevelCapture { @synchronized (self) { return _capture; } }

- (CGFloat)videoRotationAngleRelativeToDeviceOrientation:(AVCaptureVideoOrientation)orientation {
    switch (orientation) {
        case AVCaptureVideoOrientationLandscapeRight: return 0;    // home button on the right
        case AVCaptureVideoOrientationLandscapeLeft: return 180;
        case AVCaptureVideoOrientationPortraitUpsideDown: return 270;
        default: return 90;
    }
}

/// Recomputes both angles and posts KVO for the ones that changed. Main thread.
- (void)refresh {
    UIDeviceOrientation deviceOrientation = UIDevice.currentDevice.orientation;
    UIInterfaceOrientation appOrientation = SSCAppInterfaceOrientation();
    if (!UIDeviceOrientationIsValidInterfaceOrientation(deviceOrientation)) {
        deviceOrientation = SSCDeviceOrientationForInterface(appOrientation);
    }
    CGFloat capture = SSCAngleForDeviceOrientation(deviceOrientation);

    CGFloat preview = 0;
    CALayer *layer = _layer;
    UIWindowScene *scene = layer ? SSCSceneForLayer(layer) : nil;
    if (scene) preview = SSCAngleForDeviceOrientation(SSCDeviceOrientationForInterface(SSCSceneOrientation(scene)));

    CGFloat oldPreview, oldCapture;
    @synchronized (self) { oldPreview = _preview; oldCapture = _capture; }
    if (preview != oldPreview) {
        [self willChangeValueForKey:kPreviewKey];
        @synchronized (self) { _preview = preview; }
        [self didChangeValueForKey:kPreviewKey];
    }
    if (capture != oldCapture) {
        [self willChangeValueForKey:kCaptureKey];
        @synchronized (self) { _capture = capture; }
        [self didChangeValueForKey:kCaptureKey];
    }
}

- (void)startObserving {
    __weak SSCRotationCoordinator *weakSelf = self;
    void (^refreshSoon)(NSNotification *) = ^(NSNotification *n) {
        [weakSelf refresh];
        // The interface rotates after the device does; pick that up too.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf refresh];
        });
    };
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    SSCRotationObservation *observation = [SSCRotationObservation new];
    observation.tokens = @[
        [center addObserverForName:UIDeviceOrientationDidChangeNotification object:nil
                             queue:NSOperationQueue.mainQueue usingBlock:refreshSoon],
        [center addObserverForName:UISceneDidActivateNotification object:nil
                             queue:NSOperationQueue.mainQueue usingBlock:refreshSoon],
    ];
    _observation = observation;
    [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
    [self refresh];
    // A layer often joins its window after the coordinator is created.
    if (_hasLayer) {
        refreshSoon(nil);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [weakSelf refresh];
        });
    }
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<SSCRotationCoordinator %@ preview %g capture %g>", _device.localizedName,
                                      self.videoRotationAngleForHorizonLevelPreview,
                                      self.videoRotationAngleForHorizonLevelCapture];
}
@end

#pragma mark - Hook

static IMP o_coordinatorInit;

static SSC_INIT_RESULT ssc_coordinatorInit(SSC_INIT_SELF self, SEL _cmd, AVCaptureDevice *device, CALayer *layer) {
    if (![device isKindOfClass:[SSCDevice class]]) {
        return ((id (*)(id, SEL, id, id))o_coordinatorInit)(self, _cmd, device, layer);
    }
    SSCDiscardUninitialized(self);
    SSCRotationCoordinator *coordinator = [SSCRotationCoordinator alloc];
    coordinator->_device = device;
    coordinator->_layer = layer;
    coordinator->_hasLayer = layer != nil;
    if (NSThread.isMainThread) {
        [coordinator startObserving];
    } else {
        // Until the main thread computes them: portrait, as the simulator starts.
        coordinator->_capture = 90;
        __weak SSCRotationCoordinator *weak = coordinator;
        dispatch_async(dispatch_get_main_queue(), ^{ [weak startObserving]; });
    }
    return coordinator;
}

void SSCInstallRotationHooks(void) {
    Class cls = NSClassFromString(@"AVCaptureDeviceRotationCoordinator");
    if (!cls) return;
    SSCUseNSObjectDealloc([SSCRotationCoordinator class]);
    SSCSwizzleInstance(cls, @selector(initWithDevice:previewLayer:), (IMP)ssc_coordinatorInit, &o_coordinatorInit);
}
