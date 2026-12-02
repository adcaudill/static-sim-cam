// SSCFrameStore — the dylib's single source of frames.
//
// Loads the config named by $STATIC_SIM_CAM_CONFIG, renders each camera
// position once, and re-renders when the config file changes. Because
// sources are static there is no frame pump: hooks fetch the current
// (immutable) buffer and re-stamp timing themselves. Derived forms (other
// pixel formats, detected barcodes) are computed lazily and cached until
// the next config change.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import "SSCRender.h"

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const SSCFrameStoreDidChangeNotification;

/// A barcode visible in the frame. Geometry is normalised 0...1 with the
/// origin top-left, as AVCaptureMetadataOutput reports it.
@interface SSCDetectedCode : NSObject
@property (nonatomic, copy) NSString *type;   // AVMetadataObjectType
@property (nonatomic, copy) NSString *value;
@property (nonatomic) CGRect bounds;
/// topLeft, topRight, bottomRight, bottomLeft — as CGPoint NSValues.
@property (nonatomic, copy) NSArray<NSValue *> *corners;
@end

@interface SSCFrameStore : NSObject

+ (instancetype)shared;

/// Starts watching the config file. Idempotent.
- (void)start;

/// Current frame for `back`/`front` in `pixelFormat` (BGRA, 420v or 420f;
/// anything else falls back to BGRA). +1 retained. Never NULL once started:
/// a missing/invalid config yields the default grid, a failed render magenta.
- (CVPixelBufferRef)copyPixelBufferForPosition:(NSString *)position
                                   pixelFormat:(OSType)pixelFormat CF_RETURNS_RETAINED;

/// Current frame as a CGImage (for preview-layer contents). +1 retained.
- (nullable CGImageRef)copyImageForPosition:(NSString *)position CF_RETURNS_RETAINED;

/// Barcodes visible in the current frame for `position`.
- (NSArray<SSCDetectedCode *> *)codesForPosition:(NSString *)position;

/// The current config (immutable; replaced on reload).
@property (nonatomic, readonly) SSCConfig *config;

@property (nonatomic, readonly) size_t width;
@property (nonatomic, readonly) size_t height;

@end

NS_ASSUME_NONNULL_END
