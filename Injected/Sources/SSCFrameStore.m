#import "SSCFrameStore.h"
#import "SSCLog.h"
#import "SSCRender.h"
#import <sys/stat.h>

NSNotificationName const SSCFrameStoreDidChangeNotification = @"SSCFrameStoreDidChange";

/// Config changes are detected by polling mtime. Cheap, and unlike a vnode
/// watch it survives the CLI's atomic rename and a config that does not exist
/// yet at launch.
static const NSTimeInterval kPollInterval = 0.5;

static CVPixelBufferRef SSCCreatePixelBuffer(CGImageRef image) {
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
    };
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess) {
        return NULL;
    }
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

@implementation SSCFrameStore {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    NSString *_configPath;
    struct timespec _lastMtime;
    BOOL _lastExisted;
    NSMutableDictionary<NSString *, id> *_buffers;  // position → CVPixelBufferRef, owned via ARC bridge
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
        _buffers = [NSMutableDictionary dictionary];
        _configPath = NSProcessInfo.processInfo.environment[SSCConfigPathEnvironmentKey];
    }
    return self;
}

- (size_t)width { __block size_t v; dispatch_sync(_queue, ^{ v = self->_width; }); return v; }
- (size_t)height { __block size_t v; dispatch_sync(_queue, ^{ v = self->_height; }); return v; }

- (void)start {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_sync(self->_queue, ^{ [self reloadLocked]; });
        self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        dispatch_source_set_timer(self->_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPollInterval * NSEC_PER_SEC)),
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

    [_buffers removeAllObjects];  // ARC owns the bridged buffers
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
        CVPixelBufferRef pb = image ? SSCCreatePixelBuffer(image) : NULL;
        if (image) CGImageRelease(image);
        if (pb) _buffers[position] = (__bridge_transfer id)pb;  // +1 handed to ARC
    }
    SSCLog(@"frames ready %zux%zu", _width, _height);

    NSString *dump = NSProcessInfo.processInfo.environment[@"STATIC_SIM_CAM_DUMP_FRAME"];
    if (dump.length && _buffers[@"back"]) [self dumpBuffer:(__bridge CVPixelBufferRef)_buffers[@"back"] to:dump];
}

/// Debug/e2e aid: writes the back frame as PNG so tests can prove the dylib
/// loaded and read the config, independently of any AVFoundation hook.
- (void)dumpBuffer:(CVPixelBufferRef)pb to:(NSString *)path {
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetWidth(pb),
                                             CVPixelBufferGetHeight(pb), 8, CVPixelBufferGetBytesPerRow(pb), cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    NSError *error = nil;
    if (![SSCRenderer writePNG:image toPath:path error:&error]) SSCLogError(@"dump failed: %@", error);
    CGImageRelease(image);
}

- (CVPixelBufferRef)copyPixelBufferForPosition:(NSString *)position {
    __block CVPixelBufferRef pb = NULL;
    dispatch_sync(_queue, ^{
        id obj = self->_buffers[position] ?: self->_buffers[@"back"];
        pb = (__bridge CVPixelBufferRef)obj;
        if (pb) CVPixelBufferRetain(pb);
    });
    return pb;
}

@end
