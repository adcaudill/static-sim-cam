#import "SSCFrameStore.h"
#import "SSCLog.h"
#import "SSCRender.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>  // NSValue CGPoint/CGRect helpers
#import <CoreImage/CoreImage.h>
#import <Vision/Vision.h>
#import <CoreML/CoreML.h>
#import <Accelerate/Accelerate.h>
#import <sys/stat.h>

NSNotificationName const SSCFrameStoreDidChangeNotification = @"SSCFrameStoreDidChange";

/// Config changes are detected by polling mtime. Cheap, and unlike a vnode
/// watch it survives the CLI's atomic rename and a config that does not exist
/// yet at launch.
static const NSTimeInterval kPollInterval = 0.5;

@implementation SSCDetectedCode
@end

#pragma mark - Pixel buffers

static CVPixelBufferRef SSCCreateEmptyBuffer(size_t w, size_t h, OSType format) {
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
    };
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, format, (__bridge CFDictionaryRef)attrs, &pb)
        != kCVReturnSuccess) {
        return NULL;
    }
    return pb;
}

static CVPixelBufferRef SSCCreateBGRABuffer(CGImageRef image) {
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    CVPixelBufferRef pb = SSCCreateEmptyBuffer(w, h, kCVPixelFormatType_32BGRA);
    if (!pb) return NULL;
    CVPixelBufferLockBaseAddress(pb, 0);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), w, h, 8,
                                             CVPixelBufferGetBytesPerRow(pb), cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}

/// One-off conversion to bi-planar YCbCr (what real iPhone cameras deliver by
/// default). Static frames make this a once-per-config-change cost.
static CVPixelBufferRef SSCCreateYCbCrBuffer(CVPixelBufferRef bgra, OSType format) {
    size_t w = CVPixelBufferGetWidth(bgra), h = CVPixelBufferGetHeight(bgra);
    CVPixelBufferRef out = SSCCreateEmptyBuffer(w, h, format);
    if (!out) return NULL;
    CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);

    // A plain Rec.709 matrix on the gamma-encoded values, no colour
    // management: that is what decoders assume, so RGB round-trips.
    BOOL full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    vImage_YpCbCrPixelRange range = full
        ? (vImage_YpCbCrPixelRange){0, 128, 255, 255, 255, 1, 255, 0}
        : (vImage_YpCbCrPixelRange){16, 128, 235, 240, 255, 0, 255, 1};
    vImage_ARGBToYpCbCr info;
    if (vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2, &range, &info,
                                                      kvImageARGB8888, kvImage420Yp8_CbCr8,
                                                      kvImageNoFlags) != kvImageNoError) {
        CVPixelBufferRelease(out);
        return NULL;
    }

    CVPixelBufferLockBaseAddress(bgra, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(out, 0);
    vImage_Buffer src = {CVPixelBufferGetBaseAddress(bgra), h, w, CVPixelBufferGetBytesPerRow(bgra)};
    vImage_Buffer yp = {CVPixelBufferGetBaseAddressOfPlane(out, 0), h, w, CVPixelBufferGetBytesPerRowOfPlane(out, 0)};
    vImage_Buffer cbcr = {CVPixelBufferGetBaseAddressOfPlane(out, 1), h / 2, w / 2,
                          CVPixelBufferGetBytesPerRowOfPlane(out, 1)};
    const uint8_t bgraToARGB[4] = {3, 2, 1, 0};
    vImage_Error err = vImageConvert_ARGB8888To420Yp8_CbCr8(&src, &yp, &cbcr, &info, bgraToARGB, kvImageNoFlags);
    CVPixelBufferUnlockBaseAddress(out, 0);
    CVPixelBufferUnlockBaseAddress(bgra, kCVPixelBufferLock_ReadOnly);
    if (err != kvImageNoError) {
        SSCLogError(@"YCbCr conversion failed: %ld", (long)err);
        CVPixelBufferRelease(out);
        return NULL;
    }
    return out;
}

static BOOL SSCIsSupportedFormat(OSType f) {
    return f == kCVPixelFormatType_32BGRA ||
           f == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
           f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
}

#pragma mark - Barcode detection

static NSString *SSCMetadataTypeForSymbology(NSString *symbology) {
    return @{
        @"qr": AVMetadataObjectTypeQRCode,
        @"code128": AVMetadataObjectTypeCode128Code,
        @"pdf417": AVMetadataObjectTypePDF417Code,
        @"aztec": AVMetadataObjectTypeAztecCode,
    }[symbology];
}

static NSString *SSCMetadataTypeForVision(VNBarcodeSymbology s) {
    static NSDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            VNBarcodeSymbologyQR: AVMetadataObjectTypeQRCode,
            VNBarcodeSymbologyMicroQR: AVMetadataObjectTypeMicroQRCode,
            VNBarcodeSymbologyAztec: AVMetadataObjectTypeAztecCode,
            VNBarcodeSymbologyPDF417: AVMetadataObjectTypePDF417Code,
            VNBarcodeSymbologyMicroPDF417: AVMetadataObjectTypeMicroPDF417Code,
            VNBarcodeSymbologyDataMatrix: AVMetadataObjectTypeDataMatrixCode,
            VNBarcodeSymbologyCode128: AVMetadataObjectTypeCode128Code,
            VNBarcodeSymbologyCode39: AVMetadataObjectTypeCode39Code,
            VNBarcodeSymbologyCode39Checksum: AVMetadataObjectTypeCode39Code,
            VNBarcodeSymbologyCode39FullASCII: AVMetadataObjectTypeCode39Code,
            VNBarcodeSymbologyCode39FullASCIIChecksum: AVMetadataObjectTypeCode39Code,
            VNBarcodeSymbologyCode93: AVMetadataObjectTypeCode93Code,
            VNBarcodeSymbologyCode93i: AVMetadataObjectTypeCode93Code,
            VNBarcodeSymbologyEAN8: AVMetadataObjectTypeEAN8Code,
            VNBarcodeSymbologyEAN13: AVMetadataObjectTypeEAN13Code,
            VNBarcodeSymbologyUPCE: AVMetadataObjectTypeUPCECode,
            VNBarcodeSymbologyITF14: AVMetadataObjectTypeITF14Code,
            VNBarcodeSymbologyI2of5: AVMetadataObjectTypeInterleaved2of5Code,
            VNBarcodeSymbologyI2of5Checksum: AVMetadataObjectTypeInterleaved2of5Code,
            VNBarcodeSymbologyCodabar: AVMetadataObjectTypeCodabarCode,
            VNBarcodeSymbologyGS1DataBar: AVMetadataObjectTypeGS1DataBarCode,
            VNBarcodeSymbologyGS1DataBarExpanded: AVMetadataObjectTypeGS1DataBarExpandedCode,
            VNBarcodeSymbologyGS1DataBarLimited: AVMetadataObjectTypeGS1DataBarLimitedCode,
        };
    });
    return map[s];
}

static NSArray<NSValue *> *SSCCornersForRect(CGRect r) {
    return @[
        [NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(r), CGRectGetMinY(r))],
        [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMinY(r))],
        [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))],
        [NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(r), CGRectGetMaxY(r))],
    ];
}

/// Vision points are normalised with the origin bottom-left; flip to top-left.
static NSValue *SSCFlip(CGPoint p) {
    return [NSValue valueWithCGPoint:CGPointMake(p.x, 1.0 - p.y)];
}

/// QR-only fallback for when Vision cannot run (it fails to create an
/// inference context on some simulator runtimes).
static NSArray<SSCDetectedCode *> *SSCDetectQRWithCoreImage(CVPixelBufferRef bgra) {
    CIDetector *detector = [CIDetector detectorOfType:CIDetectorTypeQRCode context:nil
                                              options:@{CIDetectorAccuracy: CIDetectorAccuracyHigh}];
    CGFloat w = CVPixelBufferGetWidth(bgra), h = CVPixelBufferGetHeight(bgra);
    NSMutableArray *codes = [NSMutableArray array];
    for (CIFeature *feature in [detector featuresInImage:[CIImage imageWithCVPixelBuffer:bgra]]) {
        if (![feature isKindOfClass:[CIQRCodeFeature class]]) continue;
        CIQRCodeFeature *qr = (CIQRCodeFeature *)feature;
        if (!qr.messageString) continue;
        // Core Image: pixels, origin bottom-left → normalised, origin top-left.
        NSValue *(^norm)(CGPoint) = ^(CGPoint p) {
            return [NSValue valueWithCGPoint:CGPointMake(p.x / w, 1.0 - p.y / h)];
        };
        SSCDetectedCode *code = [SSCDetectedCode new];
        code.type = AVMetadataObjectTypeQRCode;
        code.value = qr.messageString;
        CGRect b = qr.bounds;
        code.bounds = CGRectMake(b.origin.x / w, 1.0 - (b.origin.y + b.size.height) / h, b.size.width / w,
                                 b.size.height / h);
        code.corners = @[norm(qr.topLeft), norm(qr.topRight), norm(qr.bottomRight), norm(qr.bottomLeft)];
        [codes addObject:code];
    }
    return codes;
}

static NSArray<SSCDetectedCode *> *SSCDetectCodesWithVision(CVPixelBufferRef bgra, NSUInteger revision) {
    VNDetectBarcodesRequest *request = [VNDetectBarcodesRequest new];
    request.revision = revision;
    // The simulator has no Neural Engine inference context; pin to CPU.
    NSDictionary *stages = [request supportedComputeStageDevicesAndReturnError:nil];
    for (id device in stages[VNComputeStageMain]) {
        if ([device isKindOfClass:[MLCPUComputeDevice class]]) {
            [request setComputeDevice:device forComputeStage:VNComputeStageMain];
            break;
        }
    }
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:bgra options:@{}];
    NSError *error = nil;
    if (![handler performRequests:@[request] error:&error]) {
        SSCLogError(@"Vision barcode revision %lu failed: %@", (unsigned long)revision, error.localizedDescription);
        return @[];
    }
    NSMutableArray *codes = [NSMutableArray array];
    for (VNBarcodeObservation *obs in request.results) {
        NSString *type = SSCMetadataTypeForVision(obs.symbology);
        if (!type || !obs.payloadStringValue) continue;
        SSCDetectedCode *code = [SSCDetectedCode new];
        code.type = type;
        code.value = obs.payloadStringValue;
        CGRect b = obs.boundingBox;
        code.bounds = CGRectMake(b.origin.x, 1.0 - b.origin.y - b.size.height, b.size.width, b.size.height);
        code.corners = @[SSCFlip(obs.topLeft), SSCFlip(obs.topRight), SSCFlip(obs.bottomRight),
                         SSCFlip(obs.bottomLeft)];
        [codes addObject:code];
    }
    return codes;
}

/// Finds barcodes in a user-supplied image. On iOS 27 simulators the
/// ML-based Vision revisions (3+) run but silently return nothing, while the
/// classic revisions (1-2) work, so revisions are tried newest first and the
/// first with results wins. Core Image's QR detector is the last resort.
static NSArray<SSCDetectedCode *> *SSCDetectCodes(CVPixelBufferRef bgra) {
    NSIndexSet *revisions = VNDetectBarcodesRequest.supportedRevisions;
    __block NSArray *codes = @[];
    __block NSUInteger used = 0;
    [revisions enumerateIndexesWithOptions:NSEnumerationReverse usingBlock:^(NSUInteger rev, BOOL *stop) {
        codes = SSCDetectCodesWithVision(bgra, rev);
        if (codes.count) { used = rev; *stop = YES; }
    }];
    if (codes.count) {
        SSCLog(@"Vision revision %lu found %lu code(s)", (unsigned long)used, (unsigned long)codes.count);
        return codes;
    }
    codes = SSCDetectQRWithCoreImage(bgra);
    SSCLog(@"Vision found no codes; Core Image QR detector found %lu", (unsigned long)codes.count);
    return codes;
}

#pragma mark - Store

@implementation SSCFrameStore {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    NSString *_configPath;
    struct timespec _lastMtime;
    BOOL _lastExisted;
    SSCConfig *_config;
    // All CF objects below are owned via ARC bridging.
    NSMutableDictionary<NSString *, id> *_images;    // position → CGImageRef
    NSMutableDictionary<NSString *, id> *_buffers;   // "position/format" → CVPixelBufferRef
    NSMutableDictionary<NSString *, NSArray *> *_codes;
    size_t _width, _height;
}

+ (instancetype)shared {
    static SSCFrameStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ store = [SSCFrameStore new]; });
    return store;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("static-sim-cam.frames", DISPATCH_QUEUE_SERIAL);
        _images = [NSMutableDictionary dictionary];
        _buffers = [NSMutableDictionary dictionary];
        _codes = [NSMutableDictionary dictionary];
        _configPath = NSProcessInfo.processInfo.environment[SSCConfigPathEnvironmentKey];
        _config = [SSCConfig defaultConfig];
    }
    return self;
}

- (SSCConfig *)config { __block SSCConfig *c; dispatch_sync(_queue, ^{ c = self->_config; }); return c; }
- (size_t)width { __block size_t v; dispatch_sync(_queue, ^{ v = self->_width; }); return v; }
- (size_t)height { __block size_t v; dispatch_sync(_queue, ^{ v = self->_height; }); return v; }

- (void)start {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_sync(self->_queue, ^{ [self reloadLocked]; });
        self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        dispatch_source_set_timer(self->_timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPollInterval * NSEC_PER_SEC)),
                                  (uint64_t)(kPollInterval * NSEC_PER_SEC), (uint64_t)(0.1 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(self->_timer, ^{ [self pollLocked]; });
        dispatch_resume(self->_timer);
    });
}

- (void)pollLocked {
    if (!_configPath) return;
    struct stat st;
    BOOL exists = stat(_configPath.fileSystemRepresentation, &st) == 0;
    if (exists == _lastExisted && (!exists || (st.st_mtimespec.tv_sec == _lastMtime.tv_sec &&
                                               st.st_mtimespec.tv_nsec == _lastMtime.tv_nsec))) {
        return;
    }
    [self reloadLocked];
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SSCFrameStoreDidChangeNotification object:self];
    });
}

- (void)reloadLocked {
    SSCConfig *config = [SSCConfig defaultConfig];
    NSError *error = nil;
    struct stat st;
    _lastExisted = _configPath && stat(_configPath.fileSystemRepresentation, &st) == 0;
    if (_lastExisted) {
        _lastMtime = st.st_mtimespec;
        SSCConfig *loaded = [SSCConfig configWithContentsOfFile:_configPath error:&error];
        if (loaded) config = loaded;
        else SSCLogError(@"invalid config %@: %@", _configPath, error.localizedDescription);
    } else if (!_configPath) {
        SSCLog(@"%@ not set; using the default grid pattern", SSCConfigPathEnvironmentKey);
    }

    _config = config;
    [_images removeAllObjects];
    [_buffers removeAllObjects];
    [_codes removeAllObjects];
    _width = (size_t)config.width;
    _height = (size_t)config.height;

    for (NSString *position in @[@"back", @"front"]) {
        SSCSource *source = [config sourceForPosition:position];
        NSError *renderError = nil;
        CGImageRef image = [SSCRenderer copyImageForSource:source width:config.width height:config.height
                                                     error:&renderError];
        if (!image) {
            // Render failures (e.g. a deleted image) show as solid magenta.
            SSCLogError(@"%@ render failed: %@", position, renderError.localizedDescription);
            SSCSource *magenta = [SSCSource sourceWithDictionary:@{@"type": @"solid", @"color": @"#FF00FF"}
                                                           error:nil];
            image = [SSCRenderer copyImageForSource:magenta width:config.width height:config.height error:nil];
        }
        if (!image) continue;
        _images[position] = (__bridge_transfer id)image;
        CVPixelBufferRef pb = SSCCreateBGRABuffer(image);
        if (pb) _buffers[[self keyFor:position format:kCVPixelFormatType_32BGRA]] = (__bridge_transfer id)pb;
    }
    SSCLog(@"frames ready %zux%zu", _width, _height);

    NSString *dump = NSProcessInfo.processInfo.environment[@"STATIC_SIM_CAM_DUMP_FRAME"];
    id back = _images[@"back"];
    if (dump.length && back) {
        NSError *dumpError = nil;
        if (![SSCRenderer writePNG:(__bridge CGImageRef)back toPath:dump error:&dumpError]) {
            SSCLogError(@"dump failed: %@", dumpError.localizedDescription);
        }
    }
}

- (NSString *)keyFor:(NSString *)position format:(OSType)format {
    return [NSString stringWithFormat:@"%@/%u", position, (unsigned)format];
}

- (NSString *)normalisedPosition:(NSString *)position {
    return [position isEqualToString:@"front"] ? @"front" : @"back";
}

- (CVPixelBufferRef)copyPixelBufferForPosition:(NSString *)position pixelFormat:(OSType)pixelFormat {
    NSString *pos = [self normalisedPosition:position];
    OSType format = SSCIsSupportedFormat(pixelFormat) ? pixelFormat : kCVPixelFormatType_32BGRA;
    __block CVPixelBufferRef pb = NULL;
    dispatch_sync(_queue, ^{
        NSString *key = [self keyFor:pos format:format];
        id cached = self->_buffers[key];
        if (!cached && format != kCVPixelFormatType_32BGRA) {
            id bgra = self->_buffers[[self keyFor:pos format:kCVPixelFormatType_32BGRA]];
            CVPixelBufferRef converted = bgra ? SSCCreateYCbCrBuffer((__bridge CVPixelBufferRef)bgra, format) : NULL;
            if (converted) {
                cached = (__bridge_transfer id)converted;
                self->_buffers[key] = cached;
            } else {
                cached = bgra;  // conversion failed: BGRA beats no frame
            }
        }
        pb = (__bridge CVPixelBufferRef)cached;
        if (pb) CVPixelBufferRetain(pb);
    });
    return pb;
}

- (CGImageRef)copyImageForPosition:(NSString *)position {
    NSString *pos = [self normalisedPosition:position];
    __block CGImageRef image = NULL;
    dispatch_sync(_queue, ^{
        image = (__bridge CGImageRef)self->_images[pos];
        if (image) CGImageRetain(image);
    });
    return image;
}

- (NSArray<SSCDetectedCode *> *)codesForPosition:(NSString *)position {
    NSString *pos = [self normalisedPosition:position];
    __block NSArray *codes;
    dispatch_sync(_queue, ^{
        codes = self->_codes[pos];
        if (codes) return;
        SSCSource *source = [self->_config sourceForPosition:pos];
        if (source.type == SSCSourceTypeCode) {
            // Generated code: the payload and placement are known exactly.
            CGRect rect = [SSCRenderer codeRectForSource:source width:self->_config.width
                                                  height:self->_config.height];
            NSString *type = SSCMetadataTypeForSymbology(source.symbology);
            if (!CGRectIsNull(rect) && type) {
                SSCDetectedCode *code = [SSCDetectedCode new];
                code.type = type;
                code.value = source.payload;
                code.bounds = rect;
                code.corners = SSCCornersForRect(rect);
                codes = @[code];
            }
        } else if (source.type == SSCSourceTypeImage) {
            id bgra = self->_buffers[[self keyFor:pos format:kCVPixelFormatType_32BGRA]];
            if (bgra) codes = SSCDetectCodes((__bridge CVPixelBufferRef)bgra);
            SSCLog(@"%@: detected %lu code(s) in image", pos, (unsigned long)codes.count);
        }
        codes = codes ?: @[];
        self->_codes[pos] = codes;
    });
    return codes;
}

@end
