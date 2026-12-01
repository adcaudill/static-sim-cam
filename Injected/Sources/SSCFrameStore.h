// SSCFrameStore — the dylib's single source of frames.
//
// Loads the config named by $STATIC_SIM_CAM_CONFIG, renders each camera
// position once into a BGRA CVPixelBuffer, and re-renders when the config
// file changes. Because sources are static there is no frame pump: hooks
// fetch the current buffer and re-stamp timing themselves.

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const SSCFrameStoreDidChangeNotification;

@interface SSCFrameStore : NSObject

+ (instancetype)shared;

/// Starts watching the config file. Idempotent.
- (void)start;

/// Current frame for `back` or `front`, +1 retained. Never NULL once started:
/// if the config is missing or invalid, an error-coloured frame is returned
/// so the failure is visible on screen rather than a black preview.
- (CVPixelBufferRef)copyPixelBufferForPosition:(NSString *)position CF_RETURNS_RETAINED;

@property (nonatomic, readonly) size_t width;
@property (nonatomic, readonly) size_t height;

@end

NS_ASSUME_NONNULL_END
