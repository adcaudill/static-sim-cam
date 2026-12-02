// SSCRender — config parsing and frame rendering shared by the macOS CLI and
// the iOS-Simulator dylib. Everything here is pure CoreGraphics / CoreImage /
// ImageIO: it must never touch AVFoundation, CoreMediaIO or any capture API.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Version of the on-disk JSON config contract between CLI and dylib.
/// Bump on any incompatible change; the dylib refuses unknown versions.
extern const NSInteger SSCConfigSchemaVersion;

/// Environment variable the CLI sets (alongside DYLD_INSERT_LIBRARIES) to
/// point the dylib at the simulator's config file.
extern NSString *const SSCConfigPathEnvironmentKey;

extern NSErrorDomain const SSCErrorDomain;

typedef NS_ENUM(NSInteger, SSCSourceType) {
    SSCSourceTypePattern = 0,  // built-in test pattern (`pattern`)
    SSCSourceTypeSolid,        // solid colour (`color`)
    SSCSourceTypeImage,        // still image file (`path`, `fit`)
    SSCSourceTypeCode,         // generated barcode (`symbology`, `payload`)
};

@interface SSCSource : NSObject
@property (nonatomic, readonly) SSCSourceType type;
/// `bars` | `grid` (pattern sources).
@property (nonatomic, readonly, copy, nullable) NSString *pattern;
/// `#RRGGBB` (solid sources).
@property (nonatomic, readonly, copy, nullable) NSString *color;
/// Absolute path (image sources).
@property (nonatomic, readonly, copy, nullable) NSString *path;
/// `fill` (crop to cover, default) | `fit` (letterbox).
@property (nonatomic, readonly, copy, nullable) NSString *fit;
/// `qr` | `code128` | `pdf417` | `aztec` (code sources).
@property (nonatomic, readonly, copy, nullable) NSString *symbology;
@property (nonatomic, readonly, copy, nullable) NSString *payload;

+ (nullable instancetype)sourceWithDictionary:(NSDictionary *)dictionary
                                        error:(NSError **)error;
/// The source shown when no config exists: the orientation grid.
+ (instancetype)defaultSource;
@end

@interface SSCConfig : NSObject
@property (nonatomic, readonly) NSInteger width;
@property (nonatomic, readonly) NSInteger height;
/// Back-camera lenses: a subset of `ultrawide`, `wide`, `tele` that always
/// includes `wide` (the default, `[wide]`, is a single wide-angle camera).
/// More than one lens also exposes the matching virtual multi-lens device.
@property (nonatomic, readonly, copy) NSArray<NSString *> *lenses;
/// Photo metadata profile: `minimal` (default) or `iphone`, `iphone-location`.
@property (nonatomic, readonly, copy) NSString *photoMetadataProfile;
/// ImageIO properties merged over the profile (e.g. {"{Exif}": {...}}), if any.
@property (nonatomic, readonly, copy, nullable) NSDictionary<NSString *, id> *photoMetadataProperties;

+ (nullable instancetype)configWithJSONData:(NSData *)data error:(NSError **)error;
+ (nullable instancetype)configWithContentsOfFile:(NSString *)path error:(NSError **)error;
+ (instancetype)defaultConfig;

/// `back` or `front`. Front falls back to back when not configured.
- (SSCSource *)sourceForPosition:(NSString *)position;
@end

@interface SSCRenderer : NSObject
/// Renders `source` to a `width`×`height` sRGB BGRA image.
+ (nullable CGImageRef)copyImageForSource:(SSCSource *)source
                                    width:(NSInteger)width
                                   height:(NSInteger)height
                                    error:(NSError **)error CF_RETURNS_RETAINED;

/// Where a code source's barcode sits in the frame: normalised 0...1,
/// origin top-left (AVFoundation metadata convention). CGRectNull for
/// non-code sources or if generation fails.
+ (CGRect)codeRectForSource:(SSCSource *)source width:(NSInteger)width height:(NSInteger)height;

/// Writes `image` as PNG. Used by `static-sim-cam render`.
+ (BOOL)writePNG:(CGImageRef)image toPath:(NSString *)path error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
