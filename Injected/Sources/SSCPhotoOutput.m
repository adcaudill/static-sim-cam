// SSCPhotoOutput — AVCapturePhotoOutput still capture from the static frame.
//
// capturePhotoWithSettings:delegate: on a virtual session runs the full
// delegate sequence a real capture does (willBegin → willCapture →
// didCapture → didFinishProcessingPhoto → didFinishCapture) with a fake
// AVCapturePhoto holding a JPEG of the current frame. Configuration setters
// that would validate against the (absent) capture hardware are accepted and
// recorded instead.

#import "SSCCaptureInternal.h"
#import "SSCFrameStore.h"
#import "SSCLog.h"
#import "SSCSwizzle.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>

static CMVideoDimensions SSCPhotoDimensions(void) {
    SSCFrameStore *store = [SSCFrameStore shared];
    return (CMVideoDimensions){(int32_t)store.width, (int32_t)store.height};
}

#pragma mark - Fakes

@interface SSCResolvedPhotoSettings : AVCaptureResolvedPhotoSettings
@end

@implementation SSCResolvedPhotoSettings {
    @public int64_t _uniqueID;
    @public CMVideoDimensions _dimensions;
}
static const CMVideoDimensions kNoDimensions = {0, 0};
- (int64_t)uniqueID { return _uniqueID; }
- (CMVideoDimensions)photoDimensions { return _dimensions; }
- (CMVideoDimensions)rawPhotoDimensions { return kNoDimensions; }
- (CMVideoDimensions)previewDimensions { return kNoDimensions; }
- (CMVideoDimensions)embeddedThumbnailDimensions { return kNoDimensions; }
- (CMVideoDimensions)rawEmbeddedThumbnailDimensions { return kNoDimensions; }
- (CMVideoDimensions)portraitEffectsMatteDimensions { return kNoDimensions; }
- (CMVideoDimensions)livePhotoMovieDimensions { return kNoDimensions; }
- (CMVideoDimensions)deferredPhotoProxyDimensions { return kNoDimensions; }
- (CMVideoDimensions)dimensionsForSemanticSegmentationMatteOfType:(AVSemanticSegmentationMatteType)t {
    return kNoDimensions;
}
- (BOOL)isFlashEnabled { return NO; }
- (BOOL)isRedEyeReductionEnabled { return NO; }
- (BOOL)isStillImageStabilizationEnabled { return NO; }
- (BOOL)isVirtualDeviceFusionEnabled { return NO; }
- (BOOL)isDualCameraFusionEnabled { return NO; }
- (BOOL)isContentAwareDistortionCorrectionEnabled { return NO; }
- (BOOL)isFastCapturePrioritizationEnabled { return NO; }
- (NSUInteger)expectedPhotoCount { return 1; }
- (CMTimeRange)photoProcessingTimeRange { return CMTimeRangeMake(kCMTimeZero, CMTimeMake(1, 30)); }
- (NSString *)description {
    return [NSString stringWithFormat:@"<SSCResolvedPhotoSettings %lld %dx%d>", _uniqueID, _dimensions.width,
                                      _dimensions.height];
}
@end

@interface SSCPhoto : AVCapturePhoto
@end

@implementation SSCPhoto {
    @public id _image;  // CGImageRef, owned via ARC bridging
    @public NSData *_jpeg;
    @public CMTime _timestamp;
    @public SSCResolvedPhotoSettings *_resolved;
    @public NSDictionary *_metadata;
}
- (CMTime)timestamp { return _timestamp; }
- (BOOL)isRawPhoto { return NO; }
- (CVPixelBufferRef)pixelBuffer { return NULL; }
- (CVPixelBufferRef)previewPixelBuffer { return NULL; }
- (NSDictionary<NSString *, id> *)embeddedThumbnailPhotoFormat { return nil; }
- (NSDictionary<NSString *, id> *)metadata { return _metadata; }
- (NSData *)fileDataRepresentation { return _jpeg; }
- (NSData *)fileDataRepresentationWithCustomizer:(id)customizer { return _jpeg; }
- (CGImageRef)CGImageRepresentation { return (__bridge CGImageRef)_image; }
- (CGImageRef)previewCGImageRepresentation { return (__bridge CGImageRef)_image; }
- (AVCaptureResolvedPhotoSettings *)resolvedSettings { return _resolved; }
- (NSInteger)photoCount { return 1; }
- (AVCaptureDeviceType)sourceDeviceType { return AVCaptureDeviceTypeBuiltInWideAngleCamera; }
- (AVDepthData *)depthData { return nil; }
- (AVPortraitEffectsMatte *)portraitEffectsMatte { return nil; }
- (AVCameraCalibrationData *)cameraCalibrationData { return nil; }
- (AVSemanticSegmentationMatte *)semanticSegmentationMatteForType:(AVSemanticSegmentationMatteType)t { return nil; }
- (AVCaptureBracketedStillImageSettings *)bracketSettings { return nil; }
- (NSInteger)sequenceCount { return 1; }
- (AVCaptureLensStabilizationStatus)lensStabilizationStatus { return AVCaptureLensStabilizationStatusUnsupported; }
- (NSString *)description { return [NSString stringWithFormat:@"<SSCPhoto %@>", _resolved]; }
@end

static NSDictionary *SSCPhotoMetadata(CMVideoDimensions d) {
    return @{
        (id)kCGImagePropertyOrientation: @1,
        (id)kCGImagePropertyPixelWidth: @(d.width),
        (id)kCGImagePropertyPixelHeight: @(d.height),
        (id)kCGImagePropertyTIFFDictionary: @{
            (id)kCGImagePropertyTIFFMake: @"static-sim-cam",
            (id)kCGImagePropertyTIFFModel: @"Static Sim Cam",
        },
        (id)kCGImagePropertyExifDictionary: @{
            (id)kCGImagePropertyExifPixelXDimension: @(d.width),
            (id)kCGImagePropertyExifPixelYDimension: @(d.height),
        },
    };
}

static NSData *SSCJPEGData(CGImageRef image, NSDictionary *metadata) {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
                                                                  CFSTR("public.jpeg"), 1, NULL);
    if (!dest) return nil;
    NSMutableDictionary *props = [metadata mutableCopy];
    props[(id)kCGImageDestinationLossyCompressionQuality] = @0.95;
    CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)props);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok ? data : nil;
}

#pragma mark - Hooks

static IMP o_capturePhoto;
static const void *kQualityKey = &kQualityKey;

static dispatch_queue_t SSCPhotoQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("static-sim-cam.photo", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static void ssc_capturePhoto(AVCapturePhotoOutput *self, SEL _cmd, AVCapturePhotoSettings *settings,
                             id<AVCapturePhotoCaptureDelegate> delegate) {
    AVCaptureSession *session = SSCOwnerSession(self);
    if (!session) {  // not attached to a (virtual) session: let AVFoundation report it
        ((void (*)(id, SEL, id, id))o_capturePhoto)(self, _cmd, settings, delegate);
        return;
    }
    SSCDevice *device = SSCSessionDevice(session);
    if (!settings || !delegate) {
        [NSException raise:NSInvalidArgumentException
                    format:@"-[AVCapturePhotoOutput capturePhotoWithSettings:delegate:] settings and delegate must be non-nil"];
    }
    if (!device || !SSCSessionIsRunning(session)) {
        // Same failure a real capture has without a running camera.
        [NSException raise:NSInvalidArgumentException
                    format:@"-[AVCapturePhotoOutput capturePhotoWithSettings:delegate:] No active and enabled video connection"];
    }

    CMVideoDimensions dims = SSCPhotoDimensions();
    SSCResolvedPhotoSettings *resolved = [SSCResolvedPhotoSettings alloc];
    resolved->_uniqueID = settings.uniqueID;
    resolved->_dimensions = dims;
    NSString *position = device.storePosition;

    dispatch_async(SSCPhotoQueue(), ^{
        @autoreleasepool {
            if ([delegate respondsToSelector:@selector(captureOutput:willBeginCaptureForResolvedSettings:)]) {
                [delegate captureOutput:self willBeginCaptureForResolvedSettings:resolved];
            }
            if ([delegate respondsToSelector:@selector(captureOutput:willCapturePhotoForResolvedSettings:)]) {
                [delegate captureOutput:self willCapturePhotoForResolvedSettings:resolved];
            }
            if ([delegate respondsToSelector:@selector(captureOutput:didCapturePhotoForResolvedSettings:)]) {
                [delegate captureOutput:self didCapturePhotoForResolvedSettings:resolved];
            }

            CGImageRef image = [[SSCFrameStore shared] copyImageForPosition:position];
            SSCPhoto *photo = [SSCPhoto alloc];
            photo->_image = (__bridge_transfer id)image;
            photo->_timestamp = CMClockGetTime(CMClockGetHostTimeClock());
            photo->_resolved = resolved;
            photo->_metadata = SSCPhotoMetadata(dims);
            photo->_jpeg = image ? SSCJPEGData(image, photo->_metadata) : nil;
            NSError *error = photo->_jpeg ? nil
                : [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorUnknown
                                  userInfo:@{NSLocalizedDescriptionKey: @"static-sim-cam could not encode the frame"}];
            if ([delegate respondsToSelector:@selector(captureOutput:didFinishProcessingPhoto:error:)]) {
                [delegate captureOutput:self didFinishProcessingPhoto:photo error:error];
            }
            if ([delegate respondsToSelector:@selector(captureOutput:didFinishCaptureForResolvedSettings:error:)]) {
                [delegate captureOutput:self didFinishCaptureForResolvedSettings:resolved error:error];
            }
            SSCLog(@"photo %lld delivered (%dx%d, %lu bytes)", resolved->_uniqueID, dims.width, dims.height,
                   (unsigned long)photo->_jpeg.length);
        }
    });
}

static NSArray *ssc_codecTypes(id self, SEL _cmd) { return @[AVVideoCodecTypeJPEG]; }
static NSArray *ssc_fileTypes(id self, SEL _cmd) { return @[AVFileTypeJPEG]; }
static NSArray *ssc_pixelFormats(id self, SEL _cmd) { return @[@(kCVPixelFormatType_32BGRA)]; }
static NSArray *ssc_flashModes(id self, SEL _cmd) { return @[@(AVCaptureFlashModeOff)]; }
static NSArray *ssc_emptyArray(id self, SEL _cmd) { return @[]; }
static BOOL ssc_no(id self, SEL _cmd) { return NO; }
static void ssc_ignoreBool(id self, SEL _cmd, BOOL v) {}
static void ssc_ignoreDimensions(id self, SEL _cmd, CMVideoDimensions d) {}
static CMVideoDimensions ssc_maxDimensions(id self, SEL _cmd) { return SSCPhotoDimensions(); }

static void ssc_setQuality(id self, SEL _cmd, AVCapturePhotoQualityPrioritization q) {
    objc_setAssociatedObject(self, kQualityKey, @(q), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static AVCapturePhotoQualityPrioritization ssc_quality(id self, SEL _cmd) {
    NSNumber *q = objc_getAssociatedObject(self, kQualityKey);
    return q ? q.integerValue : AVCapturePhotoQualityPrioritizationBalanced;
}

static void ssc_setPrepared(id self, SEL _cmd, NSArray *settings, void (^completion)(BOOL, NSError *)) {
    if (completion) dispatch_async(SSCPhotoQueue(), ^{ completion(YES, nil); });
}

/// Hooks a selector only if this SDK's AVCapturePhotoOutput has it.
static void SSCHookIfPresent(Class cls, NSString *name, IMP imp) {
    SEL sel = NSSelectorFromString(name);
    if ([cls instancesRespondToSelector:sel]) SSCSwizzleInstance(cls, sel, imp, NULL);
}

void SSCInstallPhotoHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SSCUseNSObjectDealloc([SSCPhoto class]);
        SSCUseNSObjectDealloc([SSCResolvedPhotoSettings class]);

        Class P = [AVCapturePhotoOutput class];
        SSCSwizzleInstance(P, @selector(capturePhotoWithSettings:delegate:), (IMP)ssc_capturePhoto, &o_capturePhoto);

        SSCHookIfPresent(P, @"availablePhotoCodecTypes", (IMP)ssc_codecTypes);
        SSCHookIfPresent(P, @"availablePhotoFileTypes", (IMP)ssc_fileTypes);
        SSCHookIfPresent(P, @"availablePhotoPixelFormatTypes", (IMP)ssc_pixelFormats);
        SSCHookIfPresent(P, @"availableRawPhotoPixelFormatTypes", (IMP)ssc_emptyArray);
        SSCHookIfPresent(P, @"availableRawPhotoFileTypes", (IMP)ssc_emptyArray);
        SSCHookIfPresent(P, @"supportedFlashModes", (IMP)ssc_flashModes);
        SSCHookIfPresent(P, @"maxPhotoDimensions", (IMP)ssc_maxDimensions);
        SSCHookIfPresent(P, @"setMaxPhotoDimensions:", (IMP)ssc_ignoreDimensions);
        SSCHookIfPresent(P, @"maxPhotoQualityPrioritization", (IMP)ssc_quality);
        SSCHookIfPresent(P, @"setMaxPhotoQualityPrioritization:", (IMP)ssc_setQuality);
        SSCHookIfPresent(P, @"setPreparedPhotoSettingsArray:completionHandler:", (IMP)ssc_setPrepared);
        for (NSString *name in @[@"isLivePhotoCaptureSupported", @"isDepthDataDeliverySupported",
                                 @"isPortraitEffectsMatteDeliverySupported", @"isResponsiveCaptureSupported",
                                 @"isFastCapturePrioritizationSupported", @"isZeroShutterLagSupported",
                                 @"isAutoDeferredPhotoDeliverySupported", @"isConstantColorSupported",
                                 @"isVirtualDeviceFusionSupported", @"isCameraCalibrationDataDeliverySupported",
                                 @"isStillImageStabilizationSupported", @"isDualCameraFusionSupported"]) {
            SSCHookIfPresent(P, name, (IMP)ssc_no);
        }
        // Setters AVFoundation validates against the capture hardware.
        for (NSString *name in @[@"setHighResolutionCaptureEnabled:", @"setLivePhotoCaptureEnabled:",
                                 @"setDepthDataDeliveryEnabled:", @"setPortraitEffectsMatteDeliveryEnabled:",
                                 @"setResponsiveCaptureEnabled:", @"setFastCapturePrioritizationEnabled:",
                                 @"setZeroShutterLagEnabled:", @"setAutoDeferredPhotoDeliveryEnabled:",
                                 @"setVirtualDeviceConstituentPhotoDeliveryEnabled:"]) {
            SSCHookIfPresent(P, name, (IMP)ssc_ignoreBool);
        }
    });
}
