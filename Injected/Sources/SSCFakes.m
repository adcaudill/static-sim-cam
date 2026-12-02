#import "SSCFakes.h"
#import "SSCFrameStore.h"
#import <objc/message.h>
#import <UIKit/UIKit.h>  // NSValue CGPoint helpers
#import <objc/runtime.h>

static const int32_t kFPS = 30;

#pragma mark - Format

/// The format's dimensions track the configured frame size. Descriptions are
/// cached per size; superseded ones are intentionally kept alive because a
/// caller may still hold the unretained pointer a getter returned.
static CMVideoFormatDescriptionRef SSCFormatDescription(void) {
    static NSMutableDictionary<NSString *, id> *cache;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; lock = [NSLock new]; });
    SSCFrameStore *store = [SSCFrameStore shared];
    int32_t w = (int32_t)store.width, h = (int32_t)store.height;
    NSString *key = [NSString stringWithFormat:@"%dx%d", w, h];
    [lock lock];
    id desc = cache[key];
    if (!desc) {
        CMVideoFormatDescriptionRef fd = NULL;
        CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                       w, h, NULL, &fd);
        if (fd) { desc = (__bridge_transfer id)fd; cache[key] = desc; }
    }
    [lock unlock];
    return (__bridge CMVideoFormatDescriptionRef)desc;
}

static CMVideoDimensions SSCDimensions(void) {
    SSCFrameStore *store = [SSCFrameStore shared];
    return (CMVideoDimensions){(int32_t)store.width, (int32_t)store.height};
}

@implementation SSCFrameRateRange
- (Float64)minFrameRate { return 1; }
- (Float64)maxFrameRate { return kFPS; }
- (CMTime)minFrameDuration { return CMTimeMake(1, kFPS); }
- (CMTime)maxFrameDuration { return CMTimeMake(1, 1); }
- (NSString *)description { return [NSString stringWithFormat:@"<SSCFrameRateRange 1-%d>", kFPS]; }
@end

@implementation SSCDeviceFormat
- (AVMediaType)mediaType { return AVMediaTypeVideo; }
- (CMFormatDescriptionRef)formatDescription { return SSCFormatDescription(); }
- (NSArray<AVFrameRateRange *> *)videoSupportedFrameRateRanges {
    static SSCFrameRateRange *range;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ range = [SSCFrameRateRange alloc]; });
    return @[range];
}
- (float)videoFieldOfView { return 70.0f; }
- (BOOL)isVideoBinned { return NO; }
- (BOOL)isVideoStabilizationModeSupported:(AVCaptureVideoStabilizationMode)m {
    return m == AVCaptureVideoStabilizationModeOff;
}
- (CGFloat)videoMaxZoomFactor { return 32; }  // covers every device's maxAvailableVideoZoomFactor
- (CGFloat)videoZoomFactorUpscaleThreshold { return 1; }
- (CMTime)minExposureDuration { return CMTimeMake(1, 8000); }
- (CMTime)maxExposureDuration { return CMTimeMake(1, kFPS); }
- (float)minISO { return 25; }
- (float)maxISO { return 1600; }
- (BOOL)isVideoHDRSupported { return NO; }
- (CMVideoDimensions)highResolutionStillImageDimensions { return SSCDimensions(); }
- (NSArray<NSValue *> *)supportedMaxPhotoDimensions {
    CMVideoDimensions d = SSCDimensions();
    return @[[NSValue valueWithBytes:&d objCType:@encode(CMVideoDimensions)]];
}
- (AVCaptureAutoFocusSystem)autoFocusSystem { return AVCaptureAutoFocusSystemContrastDetection; }
- (NSArray<NSNumber *> *)supportedColorSpaces { return @[@(AVCaptureColorSpace_sRGB)]; }
- (BOOL)isMultiCamSupported { return NO; }
- (BOOL)isHighestPhotoQualitySupported { return NO; }
- (BOOL)isHighPhotoQualitySupported { return NO; }
- (NSArray *)supportedDepthDataFormats { return @[]; }
- (NSArray *)unsupportedCaptureOutputClasses { return @[]; }
- (NSArray *)videoSupportedFrameRateRangesForDepthDataFormat:(id)f { return @[]; }
- (BOOL)isPortraitEffectsMatteStillImageDeliverySupported { return NO; }
- (BOOL)isGlobalToneMappingSupported { return NO; }
- (BOOL)isCenterStageSupported { return NO; }
- (BOOL)isPortraitEffectSupported { return NO; }
- (BOOL)isStudioLightSupported { return NO; }
- (BOOL)isBackgroundReplacementSupported { return NO; }
- (NSArray<NSNumber *> *)secondaryNativeResolutionZoomFactors { return @[]; }
/// Private: AVCaptureDeviceInput / AVCapturePhotoOutput dereference the
/// FigCaptureSource format behind this. There is none.
- (void *)figCaptureSourceVideoFormat { return NULL; }
- (NSString *)description {
    CMVideoDimensions d = SSCDimensions();
    return [NSString stringWithFormat:@"<SSCDeviceFormat %dx%d @%dfps>", d.width, d.height, kFPS];
}
@end

#pragma mark - Device

SSCOptics SSCOpticsForLens(NSString *lens) {
    if ([lens isEqualToString:@"front"]) return (SSCOptics){1.9f, 2.69f, 23};
    if ([lens isEqualToString:@"ultrawide"]) return (SSCOptics){2.2f, 2.22f, 13};
    if ([lens isEqualToString:@"tele"]) return (SSCOptics){2.8f, 9.0f, 77};
    return (SSCOptics){1.78f, 6.765f, 24};
}

/// Zoom range: 1 up to 16× the wide camera's field of view. A virtual device
/// whose widest lens is the ultra wide starts at 0.5× (zoom factor 1), so its
/// factors are doubled.
static const CGFloat kMaxZoomOverWide = 16;

@implementation SSCDevice {
    AVCaptureDevicePosition _position;
    NSString *_lens;  // wide | ultrawide | tele | triple | dualWide | dual
    CGFloat _zoom;
    CGFloat _rampTarget;
    float _rampRate;
    dispatch_source_t _rampTimer;
}

static SSCDeviceFormat *SSCSharedFormat(void) {
    static SSCDeviceFormat *format;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ format = [SSCDeviceFormat alloc]; });
    return format;
}

+ (BOOL)automaticallyNotifiesObserversForKey:(NSString *)key {
    // Posted manually from the setters below.
    if ([key isEqualToString:@"videoZoomFactor"] || [key isEqualToString:@"rampingVideoZoom"]) return NO;
    return [super automaticallyNotifiesObserversForKey:key];
}

- (NSString *)storePosition { return _position == AVCaptureDevicePositionFront ? @"front" : @"back"; }
- (BOOL)isFront { return _position == AVCaptureDevicePositionFront; }
- (NSString *)lens { return _lens; }
- (BOOL)isVirtualDevice { return [@[@"triple", @"dualWide", @"dual"] containsObject:_lens]; }

- (NSString *)uniqueID {
    if (self.isFront) return @"static-sim-cam.front";
    return [_lens isEqualToString:@"wide"] ? @"static-sim-cam.back" : [@"static-sim-cam.back." stringByAppendingString:_lens];
}
- (NSString *)modelID { return @"StaticSimCam"; }
- (NSString *)localizedName {
    if (self.isFront) return @"Static Sim Cam (Front)";
    NSDictionary *names = @{@"wide": @"Back", @"ultrawide": @"Back Ultra Wide", @"tele": @"Back Telephoto",
                            @"triple": @"Back Triple", @"dualWide": @"Back Dual Wide", @"dual": @"Back Dual"};
    return [NSString stringWithFormat:@"Static Sim Cam (%@)", names[_lens]];
}
- (NSString *)manufacturer { return @"static-sim-cam"; }
- (AVCaptureDevicePosition)position { return _position; }
- (AVCaptureDeviceType)deviceType {
    NSDictionary *types = @{@"wide": AVCaptureDeviceTypeBuiltInWideAngleCamera,
                            @"ultrawide": AVCaptureDeviceTypeBuiltInUltraWideCamera,
                            @"tele": AVCaptureDeviceTypeBuiltInTelephotoCamera,
                            @"triple": AVCaptureDeviceTypeBuiltInTripleCamera,
                            @"dualWide": AVCaptureDeviceTypeBuiltInDualWideCamera,
                            @"dual": AVCaptureDeviceTypeBuiltInDualCamera};
    return types[_lens];
}
- (BOOL)hasMediaType:(AVMediaType)t { return [t isEqualToString:AVMediaTypeVideo]; }
- (BOOL)isConnected { return YES; }
- (BOOL)isSuspended { return NO; }
- (BOOL)isInUseByAnotherApplication { return NO; }
- (BOOL)supportsAVCaptureSessionPreset:(AVCaptureSessionPreset)p { return YES; }

#pragma mark Virtual devices

/// Physical lenses behind a virtual device, widest first.
- (NSArray<NSString *> *)constituentLenses {
    if ([_lens isEqualToString:@"triple"]) return @[@"ultrawide", @"wide", @"tele"];
    if ([_lens isEqualToString:@"dualWide"]) return @[@"ultrawide", @"wide"];
    if ([_lens isEqualToString:@"dual"]) return @[@"wide", @"tele"];
    return @[];
}
- (NSArray<AVCaptureDevice *> *)constituentDevices {
    NSMutableArray *devices = [NSMutableArray array];
    for (NSString *lens in self.constituentLenses) [devices addObject:SSCDeviceForLens(lens)];
    return devices;
}
/// Zoom factors at which the next lens takes over: ultra wide → wide at 2
/// (1× in UI terms), wide → tele (3×) at 3× the wide's factor.
- (NSArray<NSNumber *> *)virtualDeviceSwitchOverVideoZoomFactors {
    if ([_lens isEqualToString:@"triple"]) return @[@2, @6];
    if ([_lens isEqualToString:@"dualWide"]) return @[@2];
    if ([_lens isEqualToString:@"dual"]) return @[@3];
    return @[];
}
/// The lens a capture comes from at the current zoom (the device itself if physical).
- (NSString *)activeLens {
    NSArray<NSString *> *lenses = self.constituentLenses;
    if (lenses.count == 0) return self.isFront ? @"front" : _lens;
    NSArray<NSNumber *> *switchOver = self.virtualDeviceSwitchOverVideoZoomFactors;
    CGFloat zoom = self.videoZoomFactor;
    NSUInteger i = 0;
    while (i < switchOver.count && zoom >= switchOver[i].doubleValue) i++;
    return lenses[i];
}
- (AVCaptureDeviceType)activePrimaryConstituentDeviceType {
    return self.isVirtualDevice ? SSCDeviceForLens(self.activeLens).deviceType : self.deviceType;
}
- (AVCaptureDevice *)activePrimaryConstituentDevice {
    return self.isVirtualDevice ? SSCDeviceForLens(self.activeLens) : nil;
}
- (float)lensAperture { return SSCOpticsForLens(self.activeLens).aperture; }

#pragma mark Formats

- (NSArray<AVCaptureDeviceFormat *> *)formats { return @[SSCSharedFormat()]; }
- (AVCaptureDeviceFormat *)activeFormat { return SSCSharedFormat(); }
- (void)setActiveFormat:(AVCaptureDeviceFormat *)f {}
- (CMTime)activeVideoMinFrameDuration { return CMTimeMake(1, kFPS); }
- (void)setActiveVideoMinFrameDuration:(CMTime)t {}
- (CMTime)activeVideoMaxFrameDuration { return CMTimeMake(1, kFPS); }
- (void)setActiveVideoMaxFrameDuration:(CMTime)t {}
- (AVCaptureColorSpace)activeColorSpace { return AVCaptureColorSpace_sRGB; }
- (void)setActiveColorSpace:(AVCaptureColorSpace)c {}
- (BOOL)lockForConfiguration:(NSError **)e { if (e) *e = nil; return YES; }
- (void)unlockForConfiguration {}

- (BOOL)hasTorch { return NO; }
- (BOOL)hasFlash { return NO; }
- (BOOL)isTorchAvailable { return NO; }
- (BOOL)isTorchActive { return NO; }
- (BOOL)isFlashAvailable { return NO; }
- (float)torchLevel { return 0; }
- (BOOL)isTorchModeSupported:(AVCaptureTorchMode)m { return m == AVCaptureTorchModeOff; }
- (AVCaptureTorchMode)torchMode { return AVCaptureTorchModeOff; }
- (void)setTorchMode:(AVCaptureTorchMode)m {}

- (BOOL)isFocusModeSupported:(AVCaptureFocusMode)m { return YES; }
- (AVCaptureFocusMode)focusMode { return AVCaptureFocusModeContinuousAutoFocus; }
- (void)setFocusMode:(AVCaptureFocusMode)m {}
- (BOOL)isFocusPointOfInterestSupported { return YES; }
- (CGPoint)focusPointOfInterest { return CGPointMake(0.5, 0.5); }
- (void)setFocusPointOfInterest:(CGPoint)p {}
- (BOOL)isAdjustingFocus { return NO; }
- (BOOL)isAutoFocusRangeRestrictionSupported { return NO; }
- (BOOL)isSmoothAutoFocusSupported { return NO; }
- (BOOL)isLockingFocusWithCustomLensPositionSupported { return NO; }
- (float)lensPosition { return 0.5f; }
- (NSInteger)minimumFocusDistance { return 100; }

- (BOOL)isExposureModeSupported:(AVCaptureExposureMode)m { return YES; }
- (AVCaptureExposureMode)exposureMode { return AVCaptureExposureModeContinuousAutoExposure; }
- (void)setExposureMode:(AVCaptureExposureMode)m {}
- (BOOL)isExposurePointOfInterestSupported { return YES; }
- (CGPoint)exposurePointOfInterest { return CGPointMake(0.5, 0.5); }
- (void)setExposurePointOfInterest:(CGPoint)p {}
- (BOOL)isAdjustingExposure { return NO; }
- (CMTime)exposureDuration { return CMTimeMake(1, 60); }
- (float)ISO { return 100; }
- (float)exposureTargetBias { return 0; }
- (float)minExposureTargetBias { return -8; }
- (float)maxExposureTargetBias { return 8; }
- (float)exposureTargetOffset { return 0; }
- (void)setExposureTargetBias:(float)bias completionHandler:(void (^)(CMTime))handler {
    if (handler) dispatch_async(dispatch_get_main_queue(), ^{ handler(kCMTimeInvalid); });
}

- (BOOL)isWhiteBalanceModeSupported:(AVCaptureWhiteBalanceMode)m { return YES; }
- (AVCaptureWhiteBalanceMode)whiteBalanceMode { return AVCaptureWhiteBalanceModeContinuousAutoWhiteBalance; }
- (void)setWhiteBalanceMode:(AVCaptureWhiteBalanceMode)m {}
- (BOOL)isAdjustingWhiteBalance { return NO; }

#pragma mark Zoom

// The zoom factor is stored and reported back (and selects the active lens of
// a virtual device). Frames are not cropped: they stay exactly as configured.

- (CGFloat)minAvailableVideoZoomFactor { return 1; }
- (CGFloat)maxAvailableVideoZoomFactor {
    BOOL startsUltraWide = [@[@"triple", @"dualWide"] containsObject:_lens];
    return kMaxZoomOverWide * (startsUltraWide ? 2 : 1);
}
- (CGFloat)displayVideoZoomFactorMultiplier {
    return [@[@"triple", @"dualWide"] containsObject:_lens] ? 0.5 : 1;
}
- (CGFloat)videoZoomFactor { @synchronized (self) { return _zoom > 0 ? _zoom : 1; } }

- (void)storeZoom:(CGFloat)factor {
    factor = MIN(MAX(factor, self.minAvailableVideoZoomFactor), self.maxAvailableVideoZoomFactor);
    @synchronized (self) { if (factor == (_zoom > 0 ? _zoom : 1)) return; }
    [self willChangeValueForKey:@"videoZoomFactor"];
    @synchronized (self) { _zoom = factor; }
    [self didChangeValueForKey:@"videoZoomFactor"];
}

- (void)setRamping:(BOOL)ramping {
    if (ramping == self.isRampingVideoZoom) return;
    [self willChangeValueForKey:@"rampingVideoZoom"];
    @synchronized (self) {
        if (!ramping && _rampTimer) { dispatch_source_cancel(_rampTimer); _rampTimer = nil; }
    }
    [self didChangeValueForKey:@"rampingVideoZoom"];
}

- (void)setVideoZoomFactor:(CGFloat)factor {
    [self setRamping:NO];
    [self storeZoom:factor];
}

- (BOOL)isRampingVideoZoom { @synchronized (self) { return _rampTimer != nil; } }
- (void)cancelVideoZoomRamp { [self setRamping:NO]; }

/// `rate` is in powers of two per second, as in AVFoundation.
- (void)rampToVideoZoomFactor:(CGFloat)factor withRate:(float)rate {
    factor = MIN(MAX(factor, self.minAvailableVideoZoomFactor), self.maxAvailableVideoZoomFactor);
    if (rate <= 0) { [self setVideoZoomFactor:factor]; return; }
    [self setRamping:NO];
    [self willChangeValueForKey:@"rampingVideoZoom"];
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    @synchronized (self) {
        _rampTarget = factor;
        _rampRate = rate;
        _rampTimer = timer;
    }
    [self didChangeValueForKey:@"rampingVideoZoom"];
    const double tick = 1.0 / 60;
    __weak SSCDevice *weakSelf = self;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(tick * NSEC_PER_SEC)),
                              (uint64_t)(tick * NSEC_PER_SEC), NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        SSCDevice *device = weakSelf;
        if (!device) return;
        CGFloat target, current = device.videoZoomFactor;
        float r;
        @synchronized (device) { target = device->_rampTarget; r = device->_rampRate; }
        CGFloat step = pow(2.0, r * tick);
        CGFloat next = target > current ? MIN(current * step, target) : MAX(current / step, target);
        [device storeZoom:next];
        if (next == target) [device setRamping:NO];
    });
    dispatch_resume(timer);
}

- (BOOL)isSubjectAreaChangeMonitoringEnabled { return NO; }
- (void)setSubjectAreaChangeMonitoringEnabled:(BOOL)e {}
- (BOOL)isLowLightBoostSupported { return NO; }
- (BOOL)isLowLightBoostEnabled { return NO; }
- (BOOL)automaticallyEnablesLowLightBoostWhenAvailable { return NO; }
- (void)setAutomaticallyEnablesLowLightBoostWhenAvailable:(BOOL)e {}
- (BOOL)isVideoHDREnabled { return NO; }
- (void)setVideoHDREnabled:(BOOL)e {}
- (BOOL)automaticallyAdjustsVideoHDREnabled { return NO; }
- (void)setAutomaticallyAdjustsVideoHDREnabled:(BOOL)e {}
- (BOOL)isGeometricDistortionCorrectionSupported { return NO; }
- (BOOL)isGeometricDistortionCorrectionEnabled { return NO; }
- (void)setGeometricDistortionCorrectionEnabled:(BOOL)e {}
- (BOOL)isGlobalToneMappingEnabled { return NO; }
- (void)setGlobalToneMappingEnabled:(BOOL)e {}
- (BOOL)isCenterStageActive { return NO; }
- (BOOL)isPortraitEffectActive { return NO; }
- (BOOL)isStudioLightActive { return NO; }

- (NSString *)description {
    return [NSString stringWithFormat:@"<SSCDevice %@ (static-sim-cam)>", self.localizedName];
}

static SSCDevice *SSCCreateDevice(AVCaptureDevicePosition position, NSString *lens) {
    SSCDevice *d = [SSCDevice alloc];
    d->_position = position;
    d->_lens = lens;
    d->_zoom = 1;
    return d;
}
@end

/// Every fake device that can exist, created once so identities are stable.
/// Which ones are visible depends on the config's lenses (SSCAllDevices).
static NSDictionary<NSString *, SSCDevice *> *SSCDeviceRegistry(void) {
    static NSDictionary *registry;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *r = [NSMutableDictionary dictionary];
        r[@"front"] = SSCCreateDevice(AVCaptureDevicePositionFront, @"wide");
        for (NSString *lens in @[@"wide", @"ultrawide", @"tele", @"triple", @"dualWide", @"dual"]) {
            r[lens] = SSCCreateDevice(AVCaptureDevicePositionBack, lens);
        }
        registry = r;
    });
    return registry;
}

SSCDevice *SSCDeviceForLens(NSString *lens) { return SSCDeviceRegistry()[lens]; }

SSCDevice *SSCDeviceForPosition(AVCaptureDevicePosition position) {
    return SSCDeviceRegistry()[position == AVCaptureDevicePositionFront ? @"front" : @"wide"];
}

NSArray<SSCDevice *> *SSCAllDevices(void) {
    NSArray<NSString *> *lenses = [SSCFrameStore shared].config.lenses;
    NSMutableArray *devices = [NSMutableArray array];
    // Virtual device first: it's what an app asking for the best back camera gets.
    NSString *virtual = nil;
    if (lenses.count == 3) virtual = @"triple";
    else if ([lenses containsObject:@"ultrawide"] && lenses.count == 2) virtual = @"dualWide";
    else if ([lenses containsObject:@"tele"] && lenses.count == 2) virtual = @"dual";
    if (virtual) [devices addObject:SSCDeviceForLens(virtual)];
    for (NSString *lens in lenses) [devices addObject:SSCDeviceForLens(lens)];
    [devices addObject:SSCDeviceForPosition(AVCaptureDevicePositionFront)];
    // Keep the back wide camera first among physical devices for callers that take .first.
    [devices removeObject:SSCDeviceForPosition(AVCaptureDevicePositionBack)];
    [devices insertObject:SSCDeviceForPosition(AVCaptureDevicePositionBack) atIndex:0];
    return devices;
}

SSCDevice *SSCDeviceWithType(AVCaptureDeviceType type, AVCaptureDevicePosition position) {
    for (SSCDevice *d in SSCAllDevices()) {
        if (![d.deviceType isEqualToString:type]) continue;
        if (position == AVCaptureDevicePositionUnspecified || d.position == position) return d;
    }
    return nil;
}

#pragma mark - Input

@implementation SSCInputPort {
    @public __weak SSCDeviceInput *_input;
    @public AVMediaType _mediaType;
    BOOL _enabled;
}
- (AVCaptureInput *)input { return _input; }
- (AVMediaType)mediaType { return _mediaType; }
- (CMFormatDescriptionRef)formatDescription { return SSCFormatDescription(); }
- (BOOL)isEnabled { return _enabled; }
- (void)setEnabled:(BOOL)e { _enabled = e; }
- (CMClockRef)clock { return CMClockGetHostTimeClock(); }
- (AVCaptureDeviceType)sourceDeviceType { return _input.device.deviceType; }
- (AVCaptureDevicePosition)sourceDevicePosition { return _input.device.position; }
- (NSString *)description { return [NSString stringWithFormat:@"<SSCInputPort %@ %@>", _mediaType, _input]; }
@end

/// A camera input exposes a video port and a metadata-object port (which
/// AVCaptureMetadataOutput connects to), like a real one.
@implementation SSCDeviceInput {
    @public SSCDevice *_sscDevice;
    NSArray<SSCInputPort *> *_ports;
}
- (AVCaptureDevice *)device { return _sscDevice; }
- (NSArray<AVCaptureInputPort *> *)ports {
    @synchronized (self) {
        if (!_ports) {
            NSMutableArray *ports = [NSMutableArray array];
            for (AVMediaType type in @[AVMediaTypeVideo, AVMediaTypeMetadataObject]) {
                SSCInputPort *port = [SSCInputPort alloc];
                port->_input = self;
                port->_mediaType = type;
                [port setEnabled:YES];
                [ports addObject:port];
            }
            _ports = ports;
        }
        return _ports;
    }
}
- (SSCInputPort *)portForMediaType:(AVMediaType)type {
    for (SSCInputPort *port in self.ports) if ([port.mediaType isEqualToString:type]) return port;
    return nil;
}
- (NSArray<AVCaptureInputPort *> *)portsWithMediaType:(AVMediaType)t sourceDeviceType:(AVCaptureDeviceType)d
                                   sourceDevicePosition:(AVCaptureDevicePosition)p {
    if (!t) return self.ports;
    SSCInputPort *port = [self portForMediaType:t];
    return port ? @[port] : @[];
}
- (BOOL)unifiedAutoExposureDefaultsEnabled { return NO; }
- (void)setUnifiedAutoExposureDefaultsEnabled:(BOOL)e {}
- (CMTime)videoMinFrameDurationOverride { return kCMTimeInvalid; }
- (void)setVideoMinFrameDurationOverride:(CMTime)t {}
- (NSString *)description { return [NSString stringWithFormat:@"<SSCDeviceInput %@>", _sscDevice.localizedName]; }
@end

SSCInputPort *SSCPortForInput(AVCaptureInput *input, AVMediaType mediaType) {
    return [input isKindOfClass:[SSCDeviceInput class]] ? [(SSCDeviceInput *)input portForMediaType:mediaType] : nil;
}

SSCDeviceInput *SSCMakeDeviceInput(SSCDevice *device) {
    SSCDeviceInput *input = [SSCDeviceInput alloc];
    input->_sscDevice = device;
    return input;
}

#pragma mark - Connection

/// Video frames and preview are delivered exactly as configured (upright).
/// Rotation is recorded and reported back; photos encode it the hardware way
/// (sensor-orientation pixels + EXIF, see SSCPhotoOutput.m). Mirroring is
/// recorded but not applied.
@implementation SSCConnection {
    @public AVMediaType _mediaType;
    @public __weak AVCaptureOutput *_output;
    @public __weak AVCaptureVideoPreviewLayer *_layer;
    BOOL _enabled;
    BOOL _mirrored;
    BOOL _autoMirror;
    CGFloat _rotation;  // degrees; the single source of truth for orientation
    AVCaptureVideoStabilizationMode _stabilization;
}
- (NSArray<AVCaptureInputPort *> *)inputPorts {
    if (self.ports) return self.ports;
    return self.portsProvider ? self.portsProvider() : @[];
}
- (AVCaptureVideoPreviewLayer *)layer { return _layer; }
- (AVCaptureOutput *)output { return _output; }
- (AVCaptureVideoPreviewLayer *)videoPreviewLayer { return _layer; }
- (AVMediaType)mediaType { return _mediaType; }  // private; read by AVFoundation internals
- (AVCaptureDevice *)sourceDevice { return self.deviceProvider ? self.deviceProvider() : nil; }  // private
- (BOOL)isEnabled { return _enabled; }
- (void)setEnabled:(BOOL)e { _enabled = e; }
- (BOOL)isActive { return YES; }
- (NSArray *)audioChannels { return @[]; }

- (BOOL)isVideoOrientationSupported { return YES; }
// The deprecated videoOrientation is a view onto videoRotationAngle, as in
// AVFoundation: landscapeRight is the sensor's native 0°.
- (AVCaptureVideoOrientation)videoOrientation {
    switch ((int)_rotation) {
        case 90: return AVCaptureVideoOrientationPortrait;
        case 180: return AVCaptureVideoOrientationLandscapeLeft;
        case 270: return AVCaptureVideoOrientationPortraitUpsideDown;
        default: return AVCaptureVideoOrientationLandscapeRight;
    }
}
- (void)setVideoOrientation:(AVCaptureVideoOrientation)o {
    switch (o) {
        case AVCaptureVideoOrientationPortrait: _rotation = 90; break;
        case AVCaptureVideoOrientationLandscapeLeft: _rotation = 180; break;
        case AVCaptureVideoOrientationPortraitUpsideDown: _rotation = 270; break;
        default: _rotation = 0; break;
    }
}
- (BOOL)isVideoRotationAngleSupported:(CGFloat)a { return fmod(a, 90.0) == 0; }
- (CGFloat)videoRotationAngle { return _rotation; }
- (void)setVideoRotationAngle:(CGFloat)a {
    if (fmod(a, 90.0) != 0) {
        [NSException raise:NSInvalidArgumentException format:@"Unsupported videoRotationAngle %g", a];
    }
    _rotation = fmod(fmod(a, 360.0) + 360.0, 360.0);
}

- (BOOL)isVideoMirroringSupported { return YES; }
- (BOOL)isVideoMirrored { return _mirrored; }
- (void)setVideoMirrored:(BOOL)m { _mirrored = m; }
- (BOOL)automaticallyAdjustsVideoMirroring { return _autoMirror; }
- (void)setAutomaticallyAdjustsVideoMirroring:(BOOL)a { _autoMirror = a; }

- (BOOL)isVideoStabilizationSupported { return NO; }
- (AVCaptureVideoStabilizationMode)preferredVideoStabilizationMode { return _stabilization; }
- (void)setPreferredVideoStabilizationMode:(AVCaptureVideoStabilizationMode)m { _stabilization = m; }
- (AVCaptureVideoStabilizationMode)activeVideoStabilizationMode { return AVCaptureVideoStabilizationModeOff; }
- (BOOL)isCameraIntrinsicMatrixDeliverySupported { return NO; }
- (BOOL)isCameraIntrinsicMatrixDeliveryEnabled { return NO; }
- (void)setCameraIntrinsicMatrixDeliveryEnabled:(BOOL)e {}
- (CMTime)videoMinFrameDuration { return CMTimeMake(1, kFPS); }
- (void)setVideoMinFrameDuration:(CMTime)t {}
- (CMTime)videoMaxFrameDuration { return CMTimeMake(1, kFPS); }
- (void)setVideoMaxFrameDuration:(CMTime)t {}
- (CGFloat)videoMaxScaleAndCropFactor { return 1; }
- (CGFloat)videoScaleAndCropFactor { return 1; }
- (void)setVideoScaleAndCropFactor:(CGFloat)f {}
- (NSString *)description { return [NSString stringWithFormat:@"<SSCConnection %@>", _mediaType]; }
@end

SSCConnection *SSCMakeConnection(AVMediaType mediaType, AVCaptureOutput *output, AVCaptureVideoPreviewLayer *layer) {
    SSCConnection *c = [SSCConnection alloc];
    c->_mediaType = [mediaType copy];
    c->_output = output;
    c->_layer = layer;
    c->_enabled = YES;
    return c;
}

#pragma mark - Metadata objects

@implementation SSCCodeObject {
    @public NSString *_type;
    @public NSString *_value;
    @public CGRect _bounds;
    @public NSArray<NSDictionary *> *_corners;
    @public CMTime _time;
}
- (AVMetadataObjectType)type { return _type; }
- (NSString *)stringValue { return _value; }
- (CGRect)bounds { return _bounds; }
- (NSArray<NSDictionary *> *)corners { return _corners; }
- (CMTime)time { return _time; }
- (CMTime)duration { return CMTimeMake(1, kFPS); }
- (CIBarcodeDescriptor *)descriptor { return nil; }
- (NSInteger)groupID { return 0; }
- (NSInteger)objectID { return 0; }
- (NSString *)description { return [NSString stringWithFormat:@"<SSCCodeObject %@ %@>", _type, _value]; }
@end

SSCCodeObject *SSCMakeCodeObject(NSString *type, NSString *value, CGRect bounds, NSArray<NSValue *> *corners,
                                 CMTime time) {
    SSCCodeObject *o = [SSCCodeObject alloc];
    o->_type = [type copy];
    o->_value = [value copy];
    o->_bounds = bounds;
    o->_time = time;
    NSMutableArray *dicts = [NSMutableArray arrayWithCapacity:corners.count];
    for (NSValue *v in corners) {
        [dicts addObject:(__bridge_transfer NSDictionary *)CGPointCreateDictionaryRepresentation(v.CGPointValue)];
    }
    o->_corners = dicts;
    return o;
}

#pragma mark - Dealloc

/// The fakes never ran AVFoundation's -init, so AVFoundation's -dealloc would
/// tear down internals that were never built (it crashes for connections).
/// NSObject's -dealloc still runs .cxx_destruct (our ARC ivars) and removes
/// associated objects.
static void SSCFakeDealloc(__unsafe_unretained id self, SEL _cmd) {
    struct objc_super sup = {self, [NSObject class]};
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, _cmd);
}

void SSCUseNSObjectDealloc(Class cls) {
    // ARC forbids @selector(dealloc).
    class_replaceMethod(cls, sel_registerName("dealloc"), (IMP)SSCFakeDealloc, "v@:");
}

void SSCDiscardUninitialized(id obj) {
    if (!obj) return;
    static NSMutableDictionary<NSString *, Class> *cache;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; lock = [NSLock new]; });
    Class original = object_getClass(obj);
    NSString *name = [NSString stringWithFormat:@"SSCDiscarded_%s", class_getName(original)];
    [lock lock];
    Class discarded = cache[name];
    if (!discarded) {
        discarded = objc_allocateClassPair(original, name.UTF8String, 0);  // adds no ivars
        if (discarded) {
            objc_registerClassPair(discarded);
            SSCUseNSObjectDealloc(discarded);
            cache[name] = discarded;
        }
    }
    [lock unlock];
    if (discarded) object_setClass(obj, discarded);
}

void SSCInstallFakeDealloc(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (Class cls in @[[SSCDevice class], [SSCDeviceFormat class], [SSCFrameRateRange class],
                            [SSCDeviceInput class], [SSCInputPort class], [SSCConnection class],
                            [SSCCodeObject class]]) {
            SSCUseNSObjectDealloc(cls);
        }
    });
}
