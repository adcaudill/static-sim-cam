// SSCPhotoOutput — AVCapturePhotoOutput still capture from the static frame.
//
// capturePhotoWithSettings:delegate: on a virtual session runs the full
// delegate sequence a real capture does (willBegin → willCapture →
// didCapture → didFinishProcessingPhoto → didFinishCapture) with a fake
// AVCapturePhoto holding a JPEG of the current frame. Configuration setters
// that would validate against the (absent) capture hardware are accepted and
// recorded instead.
//
// Orientation follows the hardware convention: when the photo connection has
// a videoRotationAngle (e.g. 90° for portrait), the pixels are stored in
// sensor orientation (the frame rotated back by that angle) and the EXIF
// orientation tag says how to rotate them for display. Anything that honours
// EXIF shows exactly the configured frame; libraries that work on raw pixels
// (expo-camera crops them) see what a real camera would give them. With no
// rotation set, pixels are upright and tagged 1.

#import "SSCCaptureInternal.h"
#import "SSCFrameStore.h"
#import "SSCLog.h"
#import "SSCSwizzle.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>

static CMVideoDimensions SSCPhotoDimensions(void) {
    SSCFrameStore *store = [SSCFrameStore shared];
    return (CMVideoDimensions){(int32_t)store.width, (int32_t)store.height};
}

/// EXIF orientation that displays pixels stored `angle` degrees counter-
/// clockwise from upright: 0 → 1 (Up), 90 → 6 (Right), 180 → 3 (Down),
/// 270 → 8 (Left).
static int SSCExifOrientation(int angle) {
    switch (angle) {
        case 90: return kCGImagePropertyOrientationRight;
        case 180: return kCGImagePropertyOrientationDown;
        case 270: return kCGImagePropertyOrientationLeft;
        default: return kCGImagePropertyOrientationUp;
    }
}

/// `image` rotated `angle` degrees counter-clockwise (0/90/180/270), +1.
static CGImageRef SSCCreateRotatedImage(CGImageRef image, int angle) CF_RETURNS_RETAINED {
    if (angle == 0) return CGImageRetain(image);
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    BOOL quarter = angle == 90 || angle == 270;
    size_t ow = quarter ? h : w, oh = quarter ? w : h;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, ow, oh, 8, 0, cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;
    // CoreGraphics is y-up, so a positive rotation is counter-clockwise; the
    // translation brings the rotated image back into the positive quadrant.
    switch (angle) {
        case 90: CGContextTranslateCTM(ctx, ow, 0); break;
        case 180: CGContextTranslateCTM(ctx, ow, oh); break;
        case 270: CGContextTranslateCTM(ctx, 0, oh); break;
    }
    CGContextRotateCTM(ctx, angle * M_PI / 180.0);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
    CGImageRef rotated = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return rotated;
}

/// The photo connection's rotation, normalised to 0/90/180/270.
static int SSCPhotoRotation(AVCapturePhotoOutput *output) {
    AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
    int angle = (int)lround(connection.videoRotationAngle) % 360;
    if (angle < 0) angle += 360;
    return (angle % 90 == 0) ? angle : 0;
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
    @public AVCaptureDeviceType _sourceDeviceType;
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
- (AVCaptureDeviceType)sourceDeviceType { return _sourceDeviceType ?: AVCaptureDeviceTypeBuiltInWideAngleCamera; }
- (AVDepthData *)depthData { return nil; }
- (AVPortraitEffectsMatte *)portraitEffectsMatte { return nil; }
- (AVCameraCalibrationData *)cameraCalibrationData { return nil; }
- (AVSemanticSegmentationMatte *)semanticSegmentationMatteForType:(AVSemanticSegmentationMatteType)t { return nil; }
- (AVCaptureBracketedStillImageSettings *)bracketSettings { return nil; }
- (NSInteger)sequenceCount { return 1; }
- (AVCaptureLensStabilizationStatus)lensStabilizationStatus { return AVCaptureLensStabilizationStatusUnsupported; }
- (NSString *)description { return [NSString stringWithFormat:@"<SSCPhoto %@>", _resolved]; }
@end

#pragma mark - Metadata

/// Recursively merges `overrides` into `base` (dictionaries merge, anything else replaces).
static NSDictionary *SSCMergedProperties(NSDictionary *base, NSDictionary *overrides) {
    NSMutableDictionary *merged = [base mutableCopy];
    [overrides enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        if ([value isKindOfClass:[NSDictionary class]] && [merged[key] isKindOfClass:[NSDictionary class]]) {
            merged[key] = SSCMergedProperties(merged[key], value);
        } else {
            merged[key] = value;
        }
    }];
    return merged;
}

/// What an iPhone writes: capture time, camera and lens, exposure, an Apple
/// MakerNote and (with location) GPS. Values are representative, not measured.
static NSDictionary *SSCIPhoneMetadata(SSCDevice *device, int exifOrientation, BOOL location) {
    NSDate *now = [NSDate date];
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyy:MM:dd HH:mm:ss";
    NSString *timestamp = [f stringFromDate:now];
    f.dateFormat = @"xxx";
    NSString *offset = [f stringFromDate:now];
    NSString *subsec = [NSString stringWithFormat:@"%03d",
                                 (int)(fmod(now.timeIntervalSince1970, 1.0) * 1000)];

    NSString *model = NSProcessInfo.processInfo.environment[@"SIMULATOR_DEVICE_NAME"] ?: @"iPhone";
    NSString *software = [UIDevice currentDevice].systemVersion;
    NSString *lens = device.activeLens;
    SSCOptics optics = SSCOpticsForLens(lens);
    double aperture = round(optics.aperture * 100) / 100, focal = round(optics.focalLength * 1000) / 1000;
    int focal35 = optics.focal35mm;
    NSDictionary *cameraNames = @{@"triple": @"back triple camera", @"dualWide": @"back dual wide camera",
                                  @"dual": @"back dual camera"};
    NSString *camera = [lens isEqualToString:@"front"] ? @"front camera"
        : (cameraNames[device.lens] ?: @"back camera");
    NSString *lensModel = [NSString stringWithFormat:@"%@ %@ %gmm f/%g", model, camera, focal, aperture];

    NSMutableDictionary *metadata = [@{
        (id)kCGImagePropertyTIFFDictionary: @{
            (id)kCGImagePropertyTIFFMake: @"Apple",
            (id)kCGImagePropertyTIFFModel: model,
            (id)kCGImagePropertyTIFFSoftware: software,
            (id)kCGImagePropertyTIFFHostComputer: model,
            (id)kCGImagePropertyTIFFDateTime: timestamp,
            (id)kCGImagePropertyTIFFOrientation: @(exifOrientation),
            (id)kCGImagePropertyTIFFXResolution: @72,
            (id)kCGImagePropertyTIFFYResolution: @72,
            (id)kCGImagePropertyTIFFResolutionUnit: @2,
        },
        (id)kCGImagePropertyExifDictionary: @{
            (id)kCGImagePropertyExifDateTimeOriginal: timestamp,
            (id)kCGImagePropertyExifDateTimeDigitized: timestamp,
            (id)kCGImagePropertyExifOffsetTime: offset,
            (id)kCGImagePropertyExifOffsetTimeOriginal: offset,
            (id)kCGImagePropertyExifOffsetTimeDigitized: offset,
            (id)kCGImagePropertyExifSubsecTimeOriginal: subsec,
            (id)kCGImagePropertyExifSubsecTimeDigitized: subsec,
            (id)kCGImagePropertyExifExposureTime: @(1.0 / 60),
            (id)kCGImagePropertyExifShutterSpeedValue: @(log2(60.0)),
            (id)kCGImagePropertyExifFNumber: @(aperture),
            (id)kCGImagePropertyExifApertureValue: @(2 * log2(aperture)),
            (id)kCGImagePropertyExifExposureProgram: @2,
            (id)kCGImagePropertyExifISOSpeedRatings: @[@100],
            (id)kCGImagePropertyExifBrightnessValue: @4.5,
            (id)kCGImagePropertyExifExposureBiasValue: @0,
            (id)kCGImagePropertyExifMeteringMode: @5,
            (id)kCGImagePropertyExifFlash: @16,  // off, did not fire
            (id)kCGImagePropertyExifFocalLength: @(focal),
            (id)kCGImagePropertyExifFocalLenIn35mmFilm: @(focal35),
            (id)kCGImagePropertyExifColorSpace: @1,
            (id)kCGImagePropertyExifSensingMethod: @2,
            (id)kCGImagePropertyExifSceneType: @1,
            (id)kCGImagePropertyExifExposureMode: @0,
            (id)kCGImagePropertyExifWhiteBalance: @0,
            (id)kCGImagePropertyExifLensMake: @"Apple",
            (id)kCGImagePropertyExifLensModel: lensModel,
        },
        // A small Apple MakerNote: version, acceleration vector, content identifier.
        (id)kCGImagePropertyMakerAppleDictionary: @{
            @"1": @14,
            @"8": @[@0.0, @-0.98, @-0.12],
            @"17": NSUUID.UUID.UUIDString,
        },
    } mutableCopy];

    if (location) {
        NSDateFormatter *utc = [NSDateFormatter new];
        utc.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        utc.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        utc.dateFormat = @"yyyy:MM:dd";
        NSString *date = [utc stringFromDate:now];
        utc.dateFormat = @"HH:mm:ss.SS";
        metadata[(id)kCGImagePropertyGPSDictionary] = @{
            // Apple Park; fixed so tests can assert on it.
            (id)kCGImagePropertyGPSLatitude: @37.3349,
            (id)kCGImagePropertyGPSLatitudeRef: @"N",
            (id)kCGImagePropertyGPSLongitude: @122.0090,
            (id)kCGImagePropertyGPSLongitudeRef: @"W",
            (id)kCGImagePropertyGPSAltitude: @30,
            (id)kCGImagePropertyGPSAltitudeRef: @0,
            (id)kCGImagePropertyGPSHPositioningError: @5,
            (id)kCGImagePropertyGPSSpeed: @0,
            (id)kCGImagePropertyGPSSpeedRef: @"K",
            (id)kCGImagePropertyGPSImgDirection: @0,
            (id)kCGImagePropertyGPSImgDirectionRef: @"T",
            (id)kCGImagePropertyGPSDateStamp: date,
            (id)kCGImagePropertyGPSTimeStamp: [utc stringFromDate:now],
        };
    }
    return metadata;
}

/// The photo's metadata for the configured profile, with any overrides merged in.
static NSDictionary *SSCPhotoMetadata(CMVideoDimensions d, int exifOrientation, SSCDevice *device) {
    SSCConfig *config = [SSCFrameStore shared].config;
    NSDictionary *base = @{
        (id)kCGImagePropertyOrientation: @(exifOrientation),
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
    NSString *profile = config.photoMetadataProfile;
    if ([profile hasPrefix:@"iphone"]) {
        base = SSCMergedProperties(base, SSCIPhoneMetadata(device, exifOrientation,
                                                           [profile isEqualToString:@"iphone-location"]));
    }
    if (config.photoMetadataProperties) base = SSCMergedProperties(base, config.photoMetadataProperties);
    return base;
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

    // Like hardware, photoDimensions are those of the stored (sensor) pixels.
    int rotation = SSCPhotoRotation(self);
    CMVideoDimensions frame = SSCPhotoDimensions();
    CMVideoDimensions dims = (rotation == 90 || rotation == 270)
        ? (CMVideoDimensions){frame.height, frame.width} : frame;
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

            CGImageRef upright = [[SSCFrameStore shared] copyImageForPosition:position];
            CGImageRef image = upright ? SSCCreateRotatedImage(upright, rotation) : NULL;
            if (upright) CGImageRelease(upright);
            SSCPhoto *photo = [SSCPhoto alloc];
            photo->_image = (__bridge_transfer id)image;
            photo->_timestamp = CMClockGetTime(CMClockGetHostTimeClock());
            photo->_resolved = resolved;
            photo->_metadata = SSCPhotoMetadata(dims, SSCExifOrientation(rotation), device);
            photo->_sourceDeviceType = [device.activeLens isEqualToString:@"front"]
                ? AVCaptureDeviceTypeBuiltInWideAngleCamera : SSCDeviceForLens(device.activeLens).deviceType;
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
            SSCLog(@"photo %lld delivered (%dx%d, rotation %d, EXIF %d, %lu bytes)", resolved->_uniqueID,
                   dims.width, dims.height, rotation, SSCExifOrientation(rotation),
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
