// SSCCaptureHooks — fakes the AVFoundation capture graph at the public API
// boundary.
//
// iOS 26+ simulators expose no AVCaptureDevice at all, and the native graph
// cannot run without a source: adding outputs to a real session makes it
// block for seconds waiting on a graph that never starts. So every
// AVCaptureSession in an injected process is virtual: inputs, outputs and
// running state live in an SSCSessionState, the native graph is never built,
// and frames come from SSCFrameStore on a 30 fps timer.
//
// Frames are static and immutable, so each tick hands out the same pixel
// buffer with a fresh timestamp. Nothing here reads a real camera.

#import "SSCCaptureHooks.h"
#import "SSCCaptureInternal.h"
#import "SSCFakes.h"
#import "SSCFrameStore.h"
#import "SSCLog.h"
#import "SSCSwizzle.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>  // NSValue CGPoint/CGRect helpers
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>

static const int32_t kFPS = 30;
static const int kMetadataEveryNTicks = 3;  // ~10 Hz metadata callbacks

#pragma mark - Session state

@interface SSCSessionState : NSObject
@property (nonatomic, strong) NSMutableArray<AVCaptureInput *> *inputs;
@property (nonatomic, strong) NSMutableArray<AVCaptureOutput *> *outputs;
@property (nonatomic) BOOL running;
@property (nonatomic, copy) AVCaptureSessionPreset preset;
@end
@implementation SSCSessionState
- (instancetype)init {
    if ((self = [super init])) {
        _inputs = [NSMutableArray array];
        _outputs = [NSMutableArray array];
        _preset = AVCaptureSessionPresetHigh;
    }
    return self;
}
@end

/// Weak back-reference holder for associated objects.
@interface SSCWeakBox : NSObject
@property (nonatomic, weak) id object;
@end
@implementation SSCWeakBox
@end

/// Per-video-output delivery bookkeeping.
@interface SSCDeliveryState : NSObject {
    @public atomic_bool _inFlight;
}
@end
@implementation SSCDeliveryState
@end

static const void *kStateKey = &kStateKey;                 // session → SSCSessionState
static const void *kOwnerSessionKey = &kOwnerSessionKey;   // output/layer → SSCWeakBox(session)
static const void *kConnectionKey = &kConnectionKey;       // output/layer → SSCConnection
static const void *kVideoSettingsKey = &kVideoSettingsKey; // video output → NSDictionary
static const void *kDeliveryKey = &kDeliveryKey;           // video output → SSCDeliveryState
static const void *kMetaTypesKey = &kMetaTypesKey;         // metadata output → NSArray
static const void *kRectKey = &kRectKey;                   // metadata output → NSValue(CGRect)
static const void *kLayerSessionKey = &kLayerSessionKey;   // preview layer → AVCaptureSession (strong)
static const void *kDiscoveryKey = &kDiscoveryKey;         // discovery session → NSDictionary

static NSLock *gLock;              // guards session states and gRunning
static NSHashTable *gRunning;      // running sessions (weak)
static NSHashTable *gLayers;       // preview layers (weak); main thread only

static SSCSessionState *SSCState(AVCaptureSession *session) {
    [gLock lock];
    SSCSessionState *state = objc_getAssociatedObject(session, kStateKey);
    if (!state) {
        state = [SSCSessionState new];
        objc_setAssociatedObject(session, kStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [gLock unlock];
    return state;
}

AVCaptureSession *SSCOwnerSession(id object) {
    return ((SSCWeakBox *)objc_getAssociatedObject(object, kOwnerSessionKey)).object;
}

static void SSCSetOwnerSession(id object, AVCaptureSession *session) {
    SSCWeakBox *box = nil;
    if (session) { box = [SSCWeakBox new]; box.object = session; }
    objc_setAssociatedObject(object, kOwnerSessionKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/// The fake camera feeding `session`, if it has one as an input.
SSCDevice *SSCSessionDevice(AVCaptureSession *session) {
    if (!session) return nil;
    SSCSessionState *state = SSCState(session);
    [gLock lock];
    SSCDevice *device = nil;
    for (AVCaptureInput *input in state.inputs) {
        if ([input isKindOfClass:[SSCDeviceInput class]]) {
            device = (SSCDevice *)((SSCDeviceInput *)input).device;
            break;
        }
    }
    [gLock unlock];
    return device;
}

BOOL SSCSessionIsRunning(AVCaptureSession *session) {
    if (!session) return NO;
    SSCSessionState *state = SSCState(session);
    [gLock lock];
    BOOL running = state.running;
    [gLock unlock];
    return running;
}

static SSCConnection *SSCConnectionFor(id outputOrLayer) {
    return objc_getAssociatedObject(outputOrLayer, kConnectionKey);
}

static SSCConnection *SSCAttachConnection(id outputOrLayer, AVCaptureSession *session) {
    BOOL isLayer = [outputOrLayer isKindOfClass:[AVCaptureVideoPreviewLayer class]];
    AVMediaType mediaType = [outputOrLayer isKindOfClass:[AVCaptureMetadataOutput class]]
        ? AVMediaTypeMetadataObject : AVMediaTypeVideo;
    SSCConnection *c = SSCMakeConnection(mediaType, isLayer ? nil : outputOrLayer,
                                         isLayer ? outputOrLayer : nil);
    __weak AVCaptureSession *weakSession = session;
    c.deviceProvider = ^SSCDevice *{ return SSCSessionDevice(weakSession); };
    c.portsProvider = ^NSArray<AVCaptureInputPort *> *{
        AVCaptureSession *strong = weakSession;
        for (AVCaptureInput *input in strong.inputs) {
            SSCInputPort *port = SSCPortForInput(input, mediaType);
            if (port) return @[port];
        }
        return @[];
    };
    objc_setAssociatedObject(outputOrLayer, kConnectionKey, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return c;
}

#pragma mark - Preview layers

static CALayerContentsGravity SSCContentsGravity(AVLayerVideoGravity g) {
    if ([g isEqualToString:AVLayerVideoGravityResizeAspectFill]) return kCAGravityResizeAspectFill;
    if ([g isEqualToString:AVLayerVideoGravityResize]) return kCAGravityResize;
    return kCAGravityResizeAspect;
}

/// Shows the current frame while the layer's session runs with a fake camera;
/// clears it otherwise (as a stopped real preview would). Main thread only.
static void SSCRefreshLayer(AVCaptureVideoPreviewLayer *layer) {
    AVCaptureSession *session = objc_getAssociatedObject(layer, kLayerSessionKey);
    SSCDevice *device = SSCSessionIsRunning(session) ? SSCSessionDevice(session) : nil;
    CGImageRef image = device ? [[SSCFrameStore shared] copyImageForPosition:device.storePosition] : NULL;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.contentsGravity = SSCContentsGravity(layer.videoGravity);
    layer.contents = (__bridge id)image;
    [CATransaction commit];
    if (image) CGImageRelease(image);
}

static void SSCRefreshLayers(AVCaptureSession *onlySession) {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (AVCaptureVideoPreviewLayer *layer in gLayers.allObjects) {
            if (!onlySession || objc_getAssociatedObject(layer, kLayerSessionKey) == onlySession) {
                SSCRefreshLayer(layer);
            }
        }
    });
}

/// Where the frame is drawn inside the layer, honouring videoGravity.
static CGRect SSCDisplayedFrameRect(AVCaptureVideoPreviewLayer *layer) {
    CGRect b = layer.bounds;
    SSCFrameStore *store = [SSCFrameStore shared];
    CGFloat iw = store.width, ih = store.height;
    AVLayerVideoGravity g = layer.videoGravity;
    if ([g isEqualToString:AVLayerVideoGravityResize] || iw <= 0 || ih <= 0) return b;
    BOOL fill = [g isEqualToString:AVLayerVideoGravityResizeAspectFill];
    CGFloat scale = fill ? MAX(b.size.width / iw, b.size.height / ih) : MIN(b.size.width / iw, b.size.height / ih);
    CGFloat w = iw * scale, h = ih * scale;
    return CGRectMake(b.origin.x + (b.size.width - w) / 2, b.origin.y + (b.size.height - h) / 2, w, h);
}

static CGPoint SSCNormalisedToLayer(CGPoint p, CGRect r) {
    return CGPointMake(r.origin.x + p.x * r.size.width, r.origin.y + p.y * r.size.height);
}

static CGPoint SSCLayerToNormalised(CGPoint p, CGRect r) {
    return CGPointMake((p.x - r.origin.x) / r.size.width, (p.y - r.origin.y) / r.size.height);
}

#pragma mark - Frame delivery

static CMSampleBufferRef SSCCreateSampleBuffer(CVPixelBufferRef pb, CMTime pts) {
    CMVideoFormatDescriptionRef fmt = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &fmt) != noErr) return NULL;
    CMSampleTimingInfo timing = {CMTimeMake(1, kFPS), pts, kCMTimeInvalid};
    CMSampleBufferRef sb = NULL;
    CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pb, fmt, &timing, &sb);
    CFRelease(fmt);
    return sb;
}

static OSType SSCRequestedPixelFormat(AVCaptureVideoDataOutput *output) {
    NSDictionary *settings = objc_getAssociatedObject(output, kVideoSettingsKey);
    NSNumber *format = settings[(id)kCVPixelBufferPixelFormatTypeKey];
    // Unset matches real hardware's default: bi-planar 4:2:0 full range.
    return format ? (OSType)format.unsignedIntValue : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
}

static void SSCDeliverVideo(AVCaptureVideoDataOutput *output, SSCDevice *device, CMTime pts) {
    id<AVCaptureVideoDataOutputSampleBufferDelegate> delegate = output.sampleBufferDelegate;
    dispatch_queue_t queue = output.sampleBufferCallbackQueue;
    SSCConnection *connection = SSCConnectionFor(output);
    if (!delegate || !queue || !connection.isEnabled) return;
    if (![delegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) return;

    SSCDeliveryState *delivery = objc_getAssociatedObject(output, kDeliveryKey);
    if (!delivery) {
        delivery = [SSCDeliveryState new];
        objc_setAssociatedObject(output, kDeliveryKey, delivery, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // alwaysDiscardsLateVideoFrames (the default): never queue behind a slow delegate.
    if (output.alwaysDiscardsLateVideoFrames && atomic_load(&delivery->_inFlight)) return;

    CVPixelBufferRef pb = [[SSCFrameStore shared] copyPixelBufferForPosition:device.storePosition
                                                                 pixelFormat:SSCRequestedPixelFormat(output)];
    CMSampleBufferRef sb = pb ? SSCCreateSampleBuffer(pb, pts) : NULL;
    if (pb) CVPixelBufferRelease(pb);
    if (!sb) return;

    atomic_store(&delivery->_inFlight, true);
    dispatch_async(queue, ^{
        @autoreleasepool {
            [delegate captureOutput:output didOutputSampleBuffer:sb fromConnection:connection];
        }
        CFRelease(sb);
        atomic_store(&delivery->_inFlight, false);
    });
}

static void SSCDeliverMetadata(AVCaptureMetadataOutput *output, SSCDevice *device, CMTime pts) {
    id<AVCaptureMetadataOutputObjectsDelegate> delegate = output.metadataObjectsDelegate;
    dispatch_queue_t queue = output.metadataObjectsCallbackQueue;
    NSArray *wanted = objc_getAssociatedObject(output, kMetaTypesKey);
    SSCConnection *connection = SSCConnectionFor(output);
    if (!delegate || !queue || wanted.count == 0 || !connection.isEnabled) return;
    if (![delegate respondsToSelector:@selector(captureOutput:didOutputMetadataObjects:fromConnection:)]) return;

    NSValue *roiValue = objc_getAssociatedObject(output, kRectKey);
    CGRect roi = roiValue ? roiValue.CGRectValue : CGRectMake(0, 0, 1, 1);
    NSMutableArray *objects = [NSMutableArray array];
    for (SSCDetectedCode *code in [[SSCFrameStore shared] codesForPosition:device.storePosition]) {
        if (![wanted containsObject:code.type]) continue;
        if (!CGRectContainsPoint(roi, CGPointMake(CGRectGetMidX(code.bounds), CGRectGetMidY(code.bounds)))) continue;
        [objects addObject:SSCMakeCodeObject(code.type, code.value, code.bounds, code.corners, pts)];
    }
    if (objects.count == 0) return;
    dispatch_async(queue, ^{
        [delegate captureOutput:output didOutputMetadataObjects:objects fromConnection:connection];
    });
}

static uint64_t gTick;

static void SSCTick(void) {
    @autoreleasepool {
        [gLock lock];
        NSArray<AVCaptureSession *> *sessions = gRunning.allObjects;
        [gLock unlock];
        if (sessions.count == 0) return;

        BOOL metadataTick = (++gTick % kMetadataEveryNTicks) == 0;
        CMTime pts = CMClockGetTime(CMClockGetHostTimeClock());
        for (AVCaptureSession *session in sessions) {
            SSCDevice *device = SSCSessionDevice(session);
            if (!device) continue;  // no camera input: a real session would deliver nothing either
            SSCSessionState *state = SSCState(session);
            [gLock lock];
            NSArray *outputs = [state.outputs copy];
            [gLock unlock];
            for (AVCaptureOutput *output in outputs) {
                if ([output isKindOfClass:[AVCaptureVideoDataOutput class]]) {
                    SSCDeliverVideo((AVCaptureVideoDataOutput *)output, device, pts);
                } else if (metadataTick && [output isKindOfClass:[AVCaptureMetadataOutput class]]) {
                    SSCDeliverMetadata((AVCaptureMetadataOutput *)output, device, pts);
                }
            }
        }
    }
}

static void SSCEnsureTimer(void) {
    static dispatch_source_t timer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_t q = dispatch_queue_create("static-sim-cam.delivery", DISPATCH_QUEUE_SERIAL);
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / kFPS, NSEC_PER_SEC / 200);
        dispatch_source_set_event_handler(timer, ^{ SSCTick(); });
        dispatch_resume(timer);
        SSCLog(@"frame delivery started (%d fps)", kFPS);
    });
}

#pragma mark - AVCaptureDevice discovery

static IMP o_defaultDevice, o_defaultDeviceTyped, o_devicesWithMediaType, o_devices, o_deviceWithUniqueID;
static IMP o_discoveryFactory, o_discoveryDevices;

static BOOL SSCIsVideo(AVMediaType t) { return t == nil || [t isEqualToString:AVMediaTypeVideo]; }

static AVCaptureDevice *ssc_defaultDevice(id self, SEL _cmd, AVMediaType type) {
    if ([type isEqualToString:AVMediaTypeVideo]) return SSCDeviceForPosition(AVCaptureDevicePositionBack);
    return ((id (*)(id, SEL, id))o_defaultDevice)(self, _cmd, type);
}

static AVCaptureDevice *ssc_defaultDeviceTyped(id self, SEL _cmd, AVCaptureDeviceType deviceType,
                                               AVMediaType type, AVCaptureDevicePosition position) {
    if (SSCIsVideo(type)) {
        SSCDevice *device = SSCDeviceWithType(deviceType, position);
        // Unspecified position prefers the back camera, as on hardware.
        if (!device && position == AVCaptureDevicePositionUnspecified) device = SSCDeviceWithType(deviceType, AVCaptureDevicePositionBack);
        if (device || [type isEqualToString:AVMediaTypeVideo]) return device;  // other types don't exist here
    }
    return ((id (*)(id, SEL, id, id, NSInteger))o_defaultDeviceTyped)(self, _cmd, deviceType, type, position);
}

static NSArray *ssc_devicesWithMediaType(id self, SEL _cmd, AVMediaType type) {
    if ([type isEqualToString:AVMediaTypeVideo]) return SSCAllDevices();
    return ((id (*)(id, SEL, id))o_devicesWithMediaType)(self, _cmd, type);
}

static NSArray *ssc_devices(id self, SEL _cmd) {
    NSArray *real = ((id (*)(id, SEL))o_devices)(self, _cmd) ?: @[];
    return [SSCAllDevices() arrayByAddingObjectsFromArray:real];
}

static AVCaptureDevice *ssc_deviceWithUniqueID(id self, SEL _cmd, NSString *uid) {
    for (SSCDevice *d in SSCAllDevices()) if ([d.uniqueID isEqualToString:uid]) return d;
    return ((id (*)(id, SEL, id))o_deviceWithUniqueID)(self, _cmd, uid);
}

static AVCaptureDevice *ssc_preferredCamera(id self, SEL _cmd) {
    return SSCDeviceForPosition(AVCaptureDevicePositionBack);
}

static id ssc_discoveryFactory(id self, SEL _cmd, NSArray *types, AVMediaType mediaType,
                               AVCaptureDevicePosition position) {
    id session = ((id (*)(id, SEL, id, id, NSInteger))o_discoveryFactory)(self, _cmd, types, mediaType, position);
    if (session) {
        objc_setAssociatedObject(session, kDiscoveryKey,
                                 @{@"types": types ?: @[], @"media": mediaType ?: @"", @"position": @(position)},
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return session;
}

static NSArray *ssc_discoveryDevices(id self, SEL _cmd) {
    NSDictionary *params = objc_getAssociatedObject(self, kDiscoveryKey);
    if (!params) return ((id (*)(id, SEL))o_discoveryDevices)(self, _cmd);
    NSString *media = params[@"media"];
    if (media.length && ![media isEqualToString:AVMediaTypeVideo]) {
        return ((id (*)(id, SEL))o_discoveryDevices)(self, _cmd);
    }
    // Ordered by the requested device types, as AVFoundation documents.
    AVCaptureDevicePosition position = [params[@"position"] integerValue];
    NSMutableArray *result = [NSMutableArray array];
    for (AVCaptureDeviceType type in params[@"types"]) {
        for (SSCDevice *d in SSCAllDevices()) {
            if (![d.deviceType isEqualToString:type]) continue;
            if (position == AVCaptureDevicePositionUnspecified || d.position == position) [result addObject:d];
        }
    }
    return result;
}

#pragma mark - AVCaptureDeviceInput

typedef SSC_INIT_RESULT (*SSCInitDeviceIMP)(SSC_INIT_SELF, SEL, id, NSError **);
static IMP o_inputInit, o_inputFactory;

static SSC_INIT_RESULT ssc_inputInit(SSC_INIT_SELF self, SEL _cmd, AVCaptureDevice *device, NSError **error) {
    if ([device isKindOfClass:[SSCDevice class]]) {
        if (error) *error = nil;
        SSCDiscardUninitialized(self);  // never run the native initialiser (or its -dealloc)
        return SSCMakeDeviceInput((SSCDevice *)device);
    }
    return ((SSCInitDeviceIMP)o_inputInit)(self, _cmd, device, error);
}

static id ssc_inputFactory(id self, SEL _cmd, AVCaptureDevice *device, NSError **error) {
    if ([device isKindOfClass:[SSCDevice class]]) {
        if (error) *error = nil;
        return SSCMakeDeviceInput((SSCDevice *)device);
    }
    return ((id (*)(id, SEL, id, NSError **))o_inputFactory)(self, _cmd, device, error);
}

#pragma mark - AVCaptureSession

static BOOL ssc_canAddInput(AVCaptureSession *self, SEL _cmd, AVCaptureInput *input) {
    if (!input) return NO;
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    BOOL ok = ![state.inputs containsObject:input];
    [gLock unlock];
    return ok;
}

static void ssc_addInput(AVCaptureSession *self, SEL _cmd, AVCaptureInput *input) {
    if (!ssc_canAddInput(self, _cmd, input)) {
        [NSException raise:NSInvalidArgumentException format:@"Cannot add input %@ to session", input];
    }
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    [state.inputs addObject:input];
    [gLock unlock];
    if (state.running) SSCRefreshLayers(self);
}

static void ssc_removeInput(AVCaptureSession *self, SEL _cmd, AVCaptureInput *input) {
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    [state.inputs removeObject:input];
    [gLock unlock];
    SSCRefreshLayers(self);
}

static NSArray *ssc_inputs(AVCaptureSession *self, SEL _cmd) {
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    NSArray *inputs = [state.inputs copy];
    [gLock unlock];
    return inputs;
}

static BOOL ssc_canAddOutput(AVCaptureSession *self, SEL _cmd, AVCaptureOutput *output) {
    if (!output || SSCOwnerSession(output)) return NO;
    return YES;
}

static void ssc_addOutput(AVCaptureSession *self, SEL _cmd, AVCaptureOutput *output) {
    if (!ssc_canAddOutput(self, _cmd, output)) {
        [NSException raise:NSInvalidArgumentException format:@"Cannot add output %@ to session", output];
    }
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    [state.outputs addObject:output];
    [gLock unlock];
    SSCSetOwnerSession(output, self);
    SSCAttachConnection(output, self);
}

/// addOutputWithNoConnections: — the app will wire it with addConnection:.
static void ssc_addOutputNoConn(AVCaptureSession *self, SEL _cmd, AVCaptureOutput *output) {
    if (!ssc_canAddOutput(self, _cmd, output)) {
        [NSException raise:NSInvalidArgumentException format:@"Cannot add output %@ to session", output];
    }
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    [state.outputs addObject:output];
    [gLock unlock];
    SSCSetOwnerSession(output, self);
}

static void ssc_removeOutput(AVCaptureSession *self, SEL _cmd, AVCaptureOutput *output) {
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    [state.outputs removeObject:output];
    [gLock unlock];
    SSCSetOwnerSession(output, nil);
    objc_setAssociatedObject(output, kConnectionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSArray *ssc_outputs(AVCaptureSession *self, SEL _cmd) {
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    NSArray *outputs = [state.outputs copy];
    [gLock unlock];
    return outputs;
}

static NSArray *ssc_sessionConnections(AVCaptureSession *self, SEL _cmd) {
    NSMutableArray *connections = [NSMutableArray array];
    for (AVCaptureOutput *output in ssc_outputs(self, _cmd)) {
        SSCConnection *c = SSCConnectionFor(output);
        if (c) [connections addObject:c];
    }
    return connections;
}

#pragma mark - Manually built connections

static void SSCLayerAttach(AVCaptureVideoPreviewLayer *layer, AVCaptureSession *session, BOOL autoConnect);

/// AVCaptureConnection(inputPorts:output:) / (inputPort:videoPreviewLayer:)
/// with our ports would reach AVFoundation's native initialiser with a port
/// it never created. Return a fake connection carrying those ports instead.
typedef SSC_INIT_RESULT (*SSCInitPortsOutputIMP)(SSC_INIT_SELF, SEL, id, id);
static IMP o_connInitPortsOutput, o_connInitPortLayer, o_connFactoryPortsOutput, o_connFactoryPortLayer;

static SSCDevice *SSCDeviceForPorts(NSArray<AVCaptureInputPort *> *ports) {
    for (AVCaptureInputPort *port in ports) {
        if ([port isKindOfClass:[SSCInputPort class]]) {
            return (SSCDevice *)((AVCaptureDeviceInput *)port.input).device;
        }
    }
    return nil;
}

static SSCConnection *SSCMakeManualConnection(NSArray<AVCaptureInputPort *> *ports, AVCaptureOutput *output,
                                              AVCaptureVideoPreviewLayer *layer) {
    SSCDevice *device = SSCDeviceForPorts(ports);
    SSCConnection *c = SSCMakeConnection(ports.firstObject.mediaType ?: AVMediaTypeVideo, output, layer);
    c.ports = ports;
    c.deviceProvider = ^SSCDevice *{ return device; };
    return c;
}

static SSC_INIT_RESULT ssc_connInitPortsOutput(SSC_INIT_SELF self, SEL _cmd, NSArray *ports, AVCaptureOutput *output) {
    if (SSCDeviceForPorts(ports)) {
        SSCDiscardUninitialized(self);
        return SSCMakeManualConnection(ports, output, nil);
    }
    return ((SSCInitPortsOutputIMP)o_connInitPortsOutput)(self, _cmd, ports, output);
}

static SSC_INIT_RESULT ssc_connInitPortLayer(SSC_INIT_SELF self, SEL _cmd, AVCaptureInputPort *port,
                                             AVCaptureVideoPreviewLayer *layer) {
    if (port && SSCDeviceForPorts(@[port])) {
        SSCDiscardUninitialized(self);
        return SSCMakeManualConnection(@[port], nil, layer);
    }
    return ((SSCInitPortsOutputIMP)o_connInitPortLayer)(self, _cmd, port, layer);
}

static id ssc_connFactoryPortsOutput(id self, SEL _cmd, NSArray *ports, AVCaptureOutput *output) {
    if (SSCDeviceForPorts(ports)) return SSCMakeManualConnection(ports, output, nil);
    return ((id (*)(id, SEL, id, id))o_connFactoryPortsOutput)(self, _cmd, ports, output);
}

static id ssc_connFactoryPortLayer(id self, SEL _cmd, AVCaptureInputPort *port, AVCaptureVideoPreviewLayer *layer) {
    if (port && SSCDeviceForPorts(@[port])) return SSCMakeManualConnection(@[port], nil, layer);
    return ((id (*)(id, SEL, id, id))o_connFactoryPortLayer)(self, _cmd, port, layer);
}

static BOOL ssc_canAddConnection(AVCaptureSession *self, SEL _cmd, AVCaptureConnection *connection) {
    if (![connection isKindOfClass:[SSCConnection class]]) return NO;  // no native graph to connect into
    SSCConnection *c = (SSCConnection *)connection;
    if (c.output) return SSCOwnerSession(c.output) == self && SSCConnectionFor(c.output) == nil;
    return c.layer != nil;
}

static void ssc_addConnection(AVCaptureSession *self, SEL _cmd, AVCaptureConnection *connection) {
    if (!ssc_canAddConnection(self, _cmd, connection)) {
        [NSException raise:NSInvalidArgumentException format:@"Cannot add connection %@ to session", connection];
    }
    SSCConnection *c = (SSCConnection *)connection;
    if (c.output) {
        objc_setAssociatedObject(c.output, kConnectionKey, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        AVCaptureVideoPreviewLayer *layer = c.layer;
        objc_setAssociatedObject(layer, kConnectionKey, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!objc_getAssociatedObject(layer, kLayerSessionKey)) SSCLayerAttach(layer, self, NO);
        SSCRefreshLayers(self);
    }
}

static void ssc_removeConnection(AVCaptureSession *self, SEL _cmd, AVCaptureConnection *connection) {
    if (![connection isKindOfClass:[SSCConnection class]]) return;
    SSCConnection *c = (SSCConnection *)connection;
    id owner = c.output ?: c.layer;
    if (owner && SSCConnectionFor(owner) == c) {
        objc_setAssociatedObject(owner, kConnectionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (c.layer) SSCRefreshLayers(self);
}

/// Flips running state the way AVFoundation reports it: KVO on `running`
/// and the DidStart/DidStopRunning notification (delivered asynchronously,
/// as the real one is). Many apps only treat the camera as ready on these.
static void SSCSetRunning(AVCaptureSession *session, BOOL running) {
    SSCSessionState *state = SSCState(session);
    [gLock lock];
    BOOL was = state.running;
    [gLock unlock];
    if (was == running) return;

    [session willChangeValueForKey:@"running"];
    [gLock lock];
    state.running = running;
    if (running) [gRunning addObject:session]; else [gRunning removeObject:session];
    [gLock unlock];
    NSNotificationName name = running ? AVCaptureSessionDidStartRunningNotification
                                      : AVCaptureSessionDidStopRunningNotification;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:name object:session];
    });
    [session didChangeValueForKey:@"running"];

    if (running) SSCEnsureTimer();
    SSCRefreshLayers(session);
    SSCLog(@"session %p %@ (camera: %@)", session, running ? @"started" : @"stopped",
           SSCSessionDevice(session).localizedName ?: @"none");
}

static void ssc_startRunning(AVCaptureSession *self, SEL _cmd) { SSCSetRunning(self, YES); }
static void ssc_stopRunning(AVCaptureSession *self, SEL _cmd) { SSCSetRunning(self, NO); }
static BOOL ssc_isRunning(AVCaptureSession *self, SEL _cmd) { return SSCSessionIsRunning(self); }
static BOOL ssc_isInterrupted(AVCaptureSession *self, SEL _cmd) { return NO; }
static void ssc_noop(AVCaptureSession *self, SEL _cmd) {}  // begin/commitConfiguration
static BOOL ssc_canSetPreset(AVCaptureSession *self, SEL _cmd, AVCaptureSessionPreset p) { return YES; }

static void ssc_setPreset(AVCaptureSession *self, SEL _cmd, AVCaptureSessionPreset preset) {
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    state.preset = preset;
    [gLock unlock];
}

static AVCaptureSessionPreset ssc_preset(AVCaptureSession *self, SEL _cmd) {
    SSCSessionState *state = SSCState(self);
    [gLock lock];
    AVCaptureSessionPreset preset = state.preset;
    [gLock unlock];
    return preset;
}

#pragma mark - Outputs

static IMP o_outputConnections, o_outputConnectionWithMediaType;

static NSArray *ssc_outputConnections(AVCaptureOutput *self, SEL _cmd) {
    SSCConnection *c = SSCConnectionFor(self);
    return c ? @[c] : ((id (*)(id, SEL))o_outputConnections)(self, _cmd);
}

static AVCaptureConnection *ssc_outputConnectionWithMediaType(AVCaptureOutput *self, SEL _cmd, AVMediaType type) {
    SSCConnection *c = SSCConnectionFor(self);
    if (c) return [type isEqualToString:c.mediaType] ? c : nil;
    return ((id (*)(id, SEL, id))o_outputConnectionWithMediaType)(self, _cmd, type);
}

static NSArray<NSNumber *> *ssc_availablePixelFormats(id self, SEL _cmd) {
    return @[@(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
             @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
             @(kCVPixelFormatType_32BGRA)];
}

static void ssc_setVideoSettings(AVCaptureVideoDataOutput *self, SEL _cmd, NSDictionary *settings) {
    NSNumber *format = settings[(id)kCVPixelBufferPixelFormatTypeKey];
    if (format && ![ssc_availablePixelFormats(self, _cmd) containsObject:format]) {
        SSCLogError(@"unsupported pixel format %@ requested; delivering BGRA", format);
    }
    objc_setAssociatedObject(self, kVideoSettingsKey, [settings copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSDictionary *ssc_videoSettings(AVCaptureVideoDataOutput *self, SEL _cmd) {
    NSDictionary *settings = objc_getAssociatedObject(self, kVideoSettingsKey);
    if (settings) return settings;
    SSCFrameStore *store = [SSCFrameStore shared];
    return @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
             (id)kCVPixelBufferWidthKey: @(store.width),
             (id)kCVPixelBufferHeightKey: @(store.height)};
}

static NSDictionary *ssc_recommendedVideoSettings(AVCaptureVideoDataOutput *self, SEL _cmd, AVFileType type) {
    SSCFrameStore *store = [SSCFrameStore shared];
    return @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(store.width),
             AVVideoHeightKey: @(store.height)};
}

static NSArray *ssc_availableMetadataTypes(AVCaptureMetadataOutput *self, SEL _cmd) {
    return @[AVMetadataObjectTypeQRCode, AVMetadataObjectTypeMicroQRCode, AVMetadataObjectTypeAztecCode,
             AVMetadataObjectTypePDF417Code, AVMetadataObjectTypeMicroPDF417Code,
             AVMetadataObjectTypeDataMatrixCode, AVMetadataObjectTypeCode128Code,
             AVMetadataObjectTypeCode39Code, AVMetadataObjectTypeCode93Code, AVMetadataObjectTypeEAN8Code,
             AVMetadataObjectTypeEAN13Code, AVMetadataObjectTypeUPCECode, AVMetadataObjectTypeITF14Code,
             AVMetadataObjectTypeInterleaved2of5Code, AVMetadataObjectTypeCodabarCode,
             AVMetadataObjectTypeGS1DataBarCode, AVMetadataObjectTypeGS1DataBarExpandedCode,
             AVMetadataObjectTypeGS1DataBarLimitedCode];
}

static void ssc_setMetadataTypes(AVCaptureMetadataOutput *self, SEL _cmd, NSArray *types) {
    NSArray *available = ssc_availableMetadataTypes(self, _cmd);
    for (NSString *type in types) {
        if (![available containsObject:type]) {
            SSCLogError(@"metadata type %@ is not produced by static-sim-cam; ignoring it", type);
        }
    }
    objc_setAssociatedObject(self, kMetaTypesKey, [types copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSArray *ssc_metadataTypes(AVCaptureMetadataOutput *self, SEL _cmd) {
    return objc_getAssociatedObject(self, kMetaTypesKey) ?: @[];
}

static void ssc_setRectOfInterest(AVCaptureMetadataOutput *self, SEL _cmd, CGRect rect) {
    objc_setAssociatedObject(self, kRectKey, [NSValue valueWithCGRect:rect], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static CGRect ssc_rectOfInterest(AVCaptureMetadataOutput *self, SEL _cmd) {
    NSValue *v = objc_getAssociatedObject(self, kRectKey);
    return v ? v.CGRectValue : CGRectMake(0, 0, 1, 1);
}

#pragma mark - AVCaptureVideoPreviewLayer

typedef SSC_INIT_RESULT (*SSCInitSessionIMP)(SSC_INIT_SELF, SEL, id);
static IMP o_layerInitSession, o_layerInitNoConn, o_layerSetGravity, o_layerTransform;

/// Attaches `session` without the native setter, which would try to build a
/// preview graph from a source-less session.
static void SSCLayerAttach(AVCaptureVideoPreviewLayer *layer, AVCaptureSession *session, BOOL autoConnect) {
    objc_setAssociatedObject(layer, kLayerSessionKey, session, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (session && autoConnect) SSCAttachConnection(layer, session);
    else if (!session) objc_setAssociatedObject(layer, kConnectionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async(dispatch_get_main_queue(), ^{
        [gLayers addObject:layer];
        SSCRefreshLayer(layer);
    });
}

static void SSCLayerSetSession(AVCaptureVideoPreviewLayer *layer, AVCaptureSession *session) {
    SSCLayerAttach(layer, session, YES);
}

static SSC_INIT_RESULT ssc_layerInitSession(SSC_INIT_SELF self, SEL _cmd, AVCaptureSession *session) {
    AVCaptureVideoPreviewLayer *layer = ((SSCInitSessionIMP)o_layerInitSession)(self, _cmd, nil);
    if (layer && session) SSCLayerSetSession(layer, session);
    return layer;
}

static SSC_INIT_RESULT ssc_layerInitNoConn(SSC_INIT_SELF self, SEL _cmd, AVCaptureSession *session) {
    AVCaptureVideoPreviewLayer *layer = ((SSCInitSessionIMP)o_layerInitNoConn)(self, _cmd, nil);
    if (layer && session) SSCLayerAttach(layer, session, NO);  // app adds the connection itself
    return layer;
}

static void ssc_layerSetSessionNoConn(AVCaptureVideoPreviewLayer *self, SEL _cmd, AVCaptureSession *session) {
    SSCLayerAttach(self, session, NO);
}

static void ssc_layerSetSession(AVCaptureVideoPreviewLayer *self, SEL _cmd, AVCaptureSession *session) {
    SSCLayerSetSession(self, session);
}

static AVCaptureSession *ssc_layerSession(AVCaptureVideoPreviewLayer *self, SEL _cmd) {
    return objc_getAssociatedObject(self, kLayerSessionKey);
}

static AVCaptureConnection *ssc_layerConnection(AVCaptureVideoPreviewLayer *self, SEL _cmd) {
    return SSCConnectionFor(self);
}

static BOOL ssc_layerIsPreviewing(AVCaptureVideoPreviewLayer *self, SEL _cmd) {
    return SSCSessionIsRunning(objc_getAssociatedObject(self, kLayerSessionKey));
}

static void ssc_layerSetGravity(AVCaptureVideoPreviewLayer *self, SEL _cmd, AVLayerVideoGravity gravity) {
    ((void (*)(id, SEL, id))o_layerSetGravity)(self, _cmd, gravity);
    if (NSThread.isMainThread) SSCRefreshLayer(self);
    else dispatch_async(dispatch_get_main_queue(), ^{ SSCRefreshLayer(self); });
}

static AVMetadataObject *ssc_layerTransform(AVCaptureVideoPreviewLayer *self, SEL _cmd, AVMetadataObject *object) {
    if (![object isKindOfClass:[SSCCodeObject class]]) {
        return ((id (*)(id, SEL, id))o_layerTransform)(self, _cmd, object);
    }
    AVMetadataMachineReadableCodeObject *code = (AVMetadataMachineReadableCodeObject *)object;
    CGRect r = SSCDisplayedFrameRect(self);
    CGRect b = code.bounds;
    CGPoint origin = SSCNormalisedToLayer(b.origin, r);
    CGRect bounds = CGRectMake(origin.x, origin.y, b.size.width * r.size.width, b.size.height * r.size.height);
    NSMutableArray *corners = [NSMutableArray array];
    for (NSDictionary *d in code.corners) {
        CGPoint p;
        CGPointMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d, &p);
        [corners addObject:[NSValue valueWithCGPoint:SSCNormalisedToLayer(p, r)]];
    }
    return SSCMakeCodeObject(code.type, code.stringValue, bounds, corners, code.time);
}

static CGRect ssc_layerMetadataRectForRect(AVCaptureVideoPreviewLayer *self, SEL _cmd, CGRect rect) {
    CGRect r = SSCDisplayedFrameRect(self);
    CGPoint o = SSCLayerToNormalised(rect.origin, r);
    return CGRectMake(o.x, o.y, rect.size.width / r.size.width, rect.size.height / r.size.height);
}

static CGRect ssc_layerRectForMetadataRect(AVCaptureVideoPreviewLayer *self, SEL _cmd, CGRect rect) {
    CGRect r = SSCDisplayedFrameRect(self);
    CGPoint o = SSCNormalisedToLayer(rect.origin, r);
    return CGRectMake(o.x, o.y, rect.size.width * r.size.width, rect.size.height * r.size.height);
}

static CGPoint ssc_layerDevicePointForPoint(AVCaptureVideoPreviewLayer *self, SEL _cmd, CGPoint p) {
    return SSCLayerToNormalised(p, SSCDisplayedFrameRect(self));
}

static CGPoint ssc_layerPointForDevicePoint(AVCaptureVideoPreviewLayer *self, SEL _cmd, CGPoint p) {
    return SSCNormalisedToLayer(p, SSCDisplayedFrameRect(self));
}

#pragma mark - Install

void SSCInstallCaptureHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLock = [NSLock new];
        gRunning = [NSHashTable weakObjectsHashTable];
        gLayers = [NSHashTable weakObjectsHashTable];
        SSCInstallFakeDealloc();

        Class D = [AVCaptureDevice class];
        SSCSwizzleClass(D, @selector(defaultDeviceWithMediaType:), (IMP)ssc_defaultDevice, &o_defaultDevice);
        SSCSwizzleClass(D, @selector(defaultDeviceWithDeviceType:mediaType:position:),
                        (IMP)ssc_defaultDeviceTyped, &o_defaultDeviceTyped);
        SSCSwizzleClass(D, NSSelectorFromString(@"devicesWithMediaType:"), (IMP)ssc_devicesWithMediaType,
                        &o_devicesWithMediaType);
        SSCSwizzleClass(D, NSSelectorFromString(@"devices"), (IMP)ssc_devices, &o_devices);
        SSCSwizzleClass(D, @selector(deviceWithUniqueID:), (IMP)ssc_deviceWithUniqueID, &o_deviceWithUniqueID);
        if ([D respondsToSelector:NSSelectorFromString(@"systemPreferredCamera")]) {
            SSCSwizzleClass(D, NSSelectorFromString(@"systemPreferredCamera"), (IMP)ssc_preferredCamera, NULL);
        }
        if ([D respondsToSelector:NSSelectorFromString(@"userPreferredCamera")]) {
            SSCSwizzleClass(D, NSSelectorFromString(@"userPreferredCamera"), (IMP)ssc_preferredCamera, NULL);
        }

        Class DS = [AVCaptureDeviceDiscoverySession class];
        SSCSwizzleClass(DS, @selector(discoverySessionWithDeviceTypes:mediaType:position:),
                        (IMP)ssc_discoveryFactory, &o_discoveryFactory);
        SSCSwizzleInstance(DS, @selector(devices), (IMP)ssc_discoveryDevices, &o_discoveryDevices);

        Class I = [AVCaptureDeviceInput class];
        SSCSwizzleInstance(I, @selector(initWithDevice:error:), (IMP)ssc_inputInit, &o_inputInit);
        SSCSwizzleClass(I, @selector(deviceInputWithDevice:error:), (IMP)ssc_inputFactory, &o_inputFactory);

        Class S = [AVCaptureSession class];
        SSCSwizzleInstance(S, @selector(canAddInput:), (IMP)ssc_canAddInput, NULL);
        SSCSwizzleInstance(S, @selector(addInput:), (IMP)ssc_addInput, NULL);
        SSCSwizzleInstance(S, @selector(addInputWithNoConnections:), (IMP)ssc_addInput, NULL);
        SSCSwizzleInstance(S, @selector(removeInput:), (IMP)ssc_removeInput, NULL);
        SSCSwizzleInstance(S, @selector(inputs), (IMP)ssc_inputs, NULL);
        SSCSwizzleInstance(S, @selector(canAddOutput:), (IMP)ssc_canAddOutput, NULL);
        SSCSwizzleInstance(S, @selector(addOutput:), (IMP)ssc_addOutput, NULL);
        SSCSwizzleInstance(S, @selector(addOutputWithNoConnections:), (IMP)ssc_addOutputNoConn, NULL);
        SSCSwizzleInstance(S, @selector(canAddConnection:), (IMP)ssc_canAddConnection, NULL);
        SSCSwizzleInstance(S, @selector(addConnection:), (IMP)ssc_addConnection, NULL);
        SSCSwizzleInstance(S, @selector(removeConnection:), (IMP)ssc_removeConnection, NULL);

        Class C = [AVCaptureConnection class];
        SSCSwizzleInstance(C, @selector(initWithInputPorts:output:), (IMP)ssc_connInitPortsOutput,
                           &o_connInitPortsOutput);
        SSCSwizzleInstance(C, @selector(initWithInputPort:videoPreviewLayer:), (IMP)ssc_connInitPortLayer,
                           &o_connInitPortLayer);
        SSCSwizzleClass(C, @selector(connectionWithInputPorts:output:), (IMP)ssc_connFactoryPortsOutput,
                        &o_connFactoryPortsOutput);
        SSCSwizzleClass(C, @selector(connectionWithInputPort:videoPreviewLayer:), (IMP)ssc_connFactoryPortLayer,
                        &o_connFactoryPortLayer);
        SSCSwizzleInstance(S, @selector(removeOutput:), (IMP)ssc_removeOutput, NULL);
        SSCSwizzleInstance(S, @selector(outputs), (IMP)ssc_outputs, NULL);
        SSCSwizzleInstance(S, @selector(connections), (IMP)ssc_sessionConnections, NULL);
        SSCSwizzleInstance(S, @selector(startRunning), (IMP)ssc_startRunning, NULL);
        SSCSwizzleInstance(S, @selector(stopRunning), (IMP)ssc_stopRunning, NULL);
        SSCSwizzleInstance(S, @selector(isRunning), (IMP)ssc_isRunning, NULL);
        SSCSwizzleInstance(S, @selector(isInterrupted), (IMP)ssc_isInterrupted, NULL);
        SSCSwizzleInstance(S, @selector(beginConfiguration), (IMP)ssc_noop, NULL);
        SSCSwizzleInstance(S, @selector(commitConfiguration), (IMP)ssc_noop, NULL);
        SSCSwizzleInstance(S, @selector(canSetSessionPreset:), (IMP)ssc_canSetPreset, NULL);
        SSCSwizzleInstance(S, @selector(setSessionPreset:), (IMP)ssc_setPreset, NULL);
        SSCSwizzleInstance(S, @selector(sessionPreset), (IMP)ssc_preset, NULL);

        Class O = [AVCaptureOutput class];
        SSCSwizzleInstance(O, @selector(connections), (IMP)ssc_outputConnections, &o_outputConnections);
        SSCSwizzleInstance(O, @selector(connectionWithMediaType:), (IMP)ssc_outputConnectionWithMediaType,
                           &o_outputConnectionWithMediaType);

        Class V = [AVCaptureVideoDataOutput class];
        SSCSwizzleInstance(V, @selector(availableVideoCVPixelFormatTypes), (IMP)ssc_availablePixelFormats, NULL);
        SSCSwizzleInstance(V, @selector(setVideoSettings:), (IMP)ssc_setVideoSettings, NULL);
        SSCSwizzleInstance(V, @selector(videoSettings), (IMP)ssc_videoSettings, NULL);
        SSCSwizzleInstance(V, @selector(recommendedVideoSettingsForAssetWriterWithOutputFileType:),
                           (IMP)ssc_recommendedVideoSettings, NULL);

        Class M = [AVCaptureMetadataOutput class];
        SSCSwizzleInstance(M, @selector(availableMetadataObjectTypes), (IMP)ssc_availableMetadataTypes, NULL);
        SSCSwizzleInstance(M, @selector(setMetadataObjectTypes:), (IMP)ssc_setMetadataTypes, NULL);
        SSCSwizzleInstance(M, @selector(metadataObjectTypes), (IMP)ssc_metadataTypes, NULL);
        SSCSwizzleInstance(M, @selector(setRectOfInterest:), (IMP)ssc_setRectOfInterest, NULL);
        SSCSwizzleInstance(M, @selector(rectOfInterest), (IMP)ssc_rectOfInterest, NULL);

        Class L = [AVCaptureVideoPreviewLayer class];
        SSCSwizzleInstance(L, @selector(initWithSession:), (IMP)ssc_layerInitSession, &o_layerInitSession);
        SSCSwizzleInstance(L, @selector(initWithSessionWithNoConnection:), (IMP)ssc_layerInitNoConn,
                           &o_layerInitNoConn);
        SSCSwizzleInstance(L, @selector(setSession:), (IMP)ssc_layerSetSession, NULL);
        SSCSwizzleInstance(L, @selector(setSessionWithNoConnection:), (IMP)ssc_layerSetSessionNoConn, NULL);
        SSCSwizzleInstance(L, @selector(session), (IMP)ssc_layerSession, NULL);
        SSCSwizzleInstance(L, @selector(connection), (IMP)ssc_layerConnection, NULL);
        SSCSwizzleInstance(L, @selector(isPreviewing), (IMP)ssc_layerIsPreviewing, NULL);
        SSCSwizzleInstance(L, @selector(setVideoGravity:), (IMP)ssc_layerSetGravity, &o_layerSetGravity);
        SSCSwizzleInstance(L, @selector(transformedMetadataObjectForMetadataObject:), (IMP)ssc_layerTransform,
                           &o_layerTransform);
        SSCSwizzleInstance(L, @selector(metadataOutputRectOfInterestForRect:),
                           (IMP)ssc_layerMetadataRectForRect, NULL);
        SSCSwizzleInstance(L, @selector(rectForMetadataOutputRectOfInterest:),
                           (IMP)ssc_layerRectForMetadataRect, NULL);
        SSCSwizzleInstance(L, @selector(captureDevicePointOfInterestForPoint:),
                           (IMP)ssc_layerDevicePointForPoint, NULL);
        SSCSwizzleInstance(L, @selector(pointForCaptureDevicePointOfInterest:),
                           (IMP)ssc_layerPointForDevicePoint, NULL);

        SSCInstallPhotoHooks();
        SSCInstallRotationHooks();

        [NSNotificationCenter.defaultCenter addObserverForName:SSCFrameStoreDidChangeNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) { SSCRefreshLayers(nil); }];
        SSCLog(@"capture hooks installed");
    });
}
