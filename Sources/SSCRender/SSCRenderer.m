#import "SSCRender.h"
#import <CoreImage/CoreImage.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>

static NSError *SSCRenderError(NSString *message) {
    return [NSError errorWithDomain:SSCErrorDomain code:2
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

/// BGRA (little-endian premultiplied-first), sRGB. Matches the
/// kCVPixelFormatType_32BGRA buffers the dylib hands to AVFoundation.
static CGContextRef SSCCreateContext(NSInteger width, NSInteger height) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, (size_t)width, (size_t)height, 8, 0, cs,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    return ctx;
}

static BOOL SSCParseHex(NSString *hex, CGFloat rgb[3]) {
    NSString *s = [hex hasPrefix:@"#"] ? [hex substringFromIndex:1] : hex;
    if (s.length != 6) return NO;
    unsigned int v = 0;
    NSScanner *scanner = [NSScanner scannerWithString:s];
    if (![scanner scanHexInt:&v] || !scanner.isAtEnd) return NO;
    rgb[0] = ((v >> 16) & 0xFF) / 255.0;
    rgb[1] = ((v >> 8) & 0xFF) / 255.0;
    rgb[2] = (v & 0xFF) / 255.0;
    return YES;
}

static void SSCFill(CGContextRef ctx, CGFloat r, CGFloat g, CGFloat b, CGRect rect) {
    CGContextSetRGBFillColor(ctx, r, g, b, 1.0);
    CGContextFillRect(ctx, rect);
}

static void SSCDrawText(CGContextRef ctx, NSString *text, CGFloat fontSize, CGPoint center) {
    CTFontRef font = CTFontCreateWithName(CFSTR("Helvetica-Bold"), fontSize, NULL);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGFloat white[4] = {1, 1, 1, 1};
    CGColorRef color = CGColorCreate(cs, white);
    NSDictionary *attrs = @{
        (__bridge id)kCTFontAttributeName: (__bridge id)font,
        (__bridge id)kCTForegroundColorAttributeName: (__bridge id)color,
    };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:text attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    CGRect bounds = CTLineGetImageBounds(line, ctx);
    CGContextSetTextPosition(ctx, center.x - bounds.size.width / 2 - bounds.origin.x,
                                  center.y - bounds.size.height / 2 - bounds.origin.y);
    CTLineDraw(line, ctx);
    CFRelease(line);
    CGColorRelease(color);
    CGColorSpaceRelease(cs);
    CFRelease(font);
}

#pragma mark - Patterns

/// 75% SMPTE-style colour bars: white, yellow, cyan, green, magenta, red, blue.
static void SSCDrawBars(CGContextRef ctx, CGFloat w, CGFloat h) {
    static const CGFloat bars[7][3] = {
        {0.75, 0.75, 0.75}, {0.75, 0.75, 0.00}, {0.00, 0.75, 0.75}, {0.00, 0.75, 0.00},
        {0.75, 0.00, 0.75}, {0.75, 0.00, 0.00}, {0.00, 0.00, 0.75},
    };
    for (int i = 0; i < 7; i++) {
        CGFloat x0 = round(w * i / 7.0), x1 = round(w * (i + 1) / 7.0);
        SSCFill(ctx, bars[i][0], bars[i][1], bars[i][2], CGRectMake(x0, 0, x1 - x0, h));
    }
}

/// Orientation grid. Corner squares are uniquely coloured so screenshot
/// assertions can detect rotation and mirroring:
///   top-left = red, top-right = green, bottom-left = blue, bottom-right = yellow.
/// (CoreGraphics origin is bottom-left, so "top" is high y.)
static void SSCDrawGrid(CGContextRef ctx, CGFloat w, CGFloat h) {
    SSCFill(ctx, 0.15, 0.15, 0.15, CGRectMake(0, 0, w, h));

    CGContextSetRGBStrokeColor(ctx, 0.6, 0.6, 0.6, 1);
    CGContextSetLineWidth(ctx, MAX(1, round(MIN(w, h) / 360)));
    for (int i = 1; i < 8; i++) {
        CGFloat x = round(w * i / 8.0), y = round(h * i / 8.0);
        CGContextStrokeLineSegments(ctx, (CGPoint[]){{x, 0}, {x, h}}, 2);
        CGContextStrokeLineSegments(ctx, (CGPoint[]){{0, y}, {w, y}}, 2);
    }

    CGFloat s = round(MIN(w, h) / 8.0);
    SSCFill(ctx, 1, 0, 0, CGRectMake(0, h - s, s, s));      // top-left
    SSCFill(ctx, 0, 1, 0, CGRectMake(w - s, h - s, s, s));  // top-right
    SSCFill(ctx, 0, 0, 1, CGRectMake(0, 0, s, s));          // bottom-left
    SSCFill(ctx, 1, 1, 0, CGRectMake(w - s, 0, s, s));      // bottom-right

    SSCDrawText(ctx, @"TOP", s * 0.6, CGPointMake(w / 2, h - s / 2));
}

#pragma mark - Codes

static NSString *SSCFilterName(NSString *symbology) {
    return @{
        @"qr": @"CIQRCodeGenerator",
        @"code128": @"CICode128BarcodeGenerator",
        @"pdf417": @"CIPDF417BarcodeGenerator",
        @"aztec": @"CIAztecCodeGenerator",
    }[symbology];
}

/// Rasterises the code at module resolution and computes where it sits in a
/// w×h frame (CoreGraphics coordinates, origin bottom-left). Drawing and the
/// metadata the dylib reports both come from here, so they cannot disagree.
static CGImageRef SSCCreateCodeImage(SSCSource *source, CGFloat w, CGFloat h, CGRect *outRect,
                                     NSError **error) CF_RETURNS_RETAINED {
    BOOL isCode128 = [source.symbology isEqualToString:@"code128"];
    NSData *message = [source.payload dataUsingEncoding:isCode128 ? NSASCIIStringEncoding
                                                                  : NSUTF8StringEncoding];
    CIFilter *filter = [CIFilter filterWithName:SSCFilterName(source.symbology)];
    if (!filter || !message) {
        if (error) *error = SSCRenderError(isCode128 ? @"code128 payload must be ASCII"
                                                     : @"barcode generator unavailable");
        return NULL;
    }
    [filter setValue:message forKey:@"inputMessage"];
    CIImage *output = filter.outputImage;
    if (!output) {
        if (error) *error = SSCRenderError(@"barcode generator rejected the payload");
        return NULL;
    }

    CIContext *ci = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @NO}];
    CGImageRef code = [ci createCGImage:output fromRect:output.extent];
    if (!code) {
        if (error) *error = SSCRenderError(@"failed to rasterise barcode");
        return NULL;
    }

    // Integer upscale with no interpolation keeps modules crisp for decoders.
    CGFloat cw = CGImageGetWidth(code), ch = CGImageGetHeight(code);
    CGFloat scale = floor(MIN(w * 0.7 / cw, h * 0.7 / ch));
    if (scale < 1) scale = MIN(w * 0.9 / cw, h * 0.9 / ch);
    *outRect = CGRectMake(round((w - cw * scale) / 2), round((h - ch * scale) / 2),
                          cw * scale, ch * scale);
    return code;
}

static BOOL SSCDrawCode(CGContextRef ctx, SSCSource *source, CGFloat w, CGFloat h, NSError **error) {
    SSCFill(ctx, 1, 1, 1, CGRectMake(0, 0, w, h));
    CGRect rect;
    CGImageRef code = SSCCreateCodeImage(source, w, h, &rect, error);
    if (!code) return NO;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
    CGContextDrawImage(ctx, rect, code);
    CGImageRelease(code);
    return YES;
}

#pragma mark - Images

static BOOL SSCDrawImage(CGContextRef ctx, SSCSource *source, CGFloat w, CGFloat h, NSError **error) {
    NSURL *url = [NSURL fileURLWithPath:source.path];
    CGImageSourceRef isrc = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!isrc) {
        if (error) *error = SSCRenderError([NSString stringWithFormat:@"cannot read image %@", source.path]);
        return NO;
    }
    // A "thumbnail" at full size with the transform flag applies EXIF orientation.
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(8192),
    };
    CGImageRef img = CGImageSourceCreateThumbnailAtIndex(isrc, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(isrc);
    if (!img) {
        if (error) *error = SSCRenderError([NSString stringWithFormat:@"cannot decode image %@", source.path]);
        return NO;
    }

    SSCFill(ctx, 0, 0, 0, CGRectMake(0, 0, w, h));
    CGFloat iw = CGImageGetWidth(img), ih = CGImageGetHeight(img);
    BOOL fill = ![source.fit isEqualToString:@"fit"];
    CGFloat scale = fill ? MAX(w / iw, h / ih) : MIN(w / iw, h / ih);
    CGRect rect = CGRectMake((w - iw * scale) / 2, (h - ih * scale) / 2, iw * scale, ih * scale);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, rect, img);
    CGImageRelease(img);
    return YES;
}

#pragma mark - Public

@implementation SSCRenderer

+ (nullable CGImageRef)copyImageForSource:(SSCSource *)source
                                    width:(NSInteger)width
                                   height:(NSInteger)height
                                    error:(NSError **)error {
    CGContextRef ctx = SSCCreateContext(width, height);
    if (!ctx) {
        if (error) *error = SSCRenderError(@"cannot create bitmap context");
        return NULL;
    }
    CGFloat w = width, h = height;
    BOOL ok = YES;
    switch (source.type) {
        case SSCSourceTypePattern:
            if ([source.pattern isEqualToString:@"bars"]) SSCDrawBars(ctx, w, h);
            else SSCDrawGrid(ctx, w, h);
            break;
        case SSCSourceTypeSolid: {
            CGFloat rgb[3];
            if (!SSCParseHex(source.color, rgb)) {
                if (error) *error = SSCRenderError([NSString stringWithFormat:@"invalid colour '%@'", source.color]);
                ok = NO;
                break;
            }
            SSCFill(ctx, rgb[0], rgb[1], rgb[2], CGRectMake(0, 0, w, h));
            break;
        }
        case SSCSourceTypeImage:
            ok = SSCDrawImage(ctx, source, w, h, error);
            break;
        case SSCSourceTypeCode:
            ok = SSCDrawCode(ctx, source, w, h, error);
            break;
    }
    CGImageRef image = ok ? CGBitmapContextCreateImage(ctx) : NULL;
    CGContextRelease(ctx);
    return image;
}

+ (CGRect)codeRectForSource:(SSCSource *)source width:(NSInteger)width height:(NSInteger)height {
    if (source.type != SSCSourceTypeCode) return CGRectNull;
    CGRect rect;
    CGImageRef code = SSCCreateCodeImage(source, width, height, &rect, NULL);
    if (!code) return CGRectNull;
    CGImageRelease(code);
    // CoreGraphics (origin bottom-left, pixels) → normalised, origin top-left.
    return CGRectMake(rect.origin.x / width, 1.0 - (rect.origin.y + rect.size.height) / height,
                      rect.size.width / width, rect.size.height / height);
}

+ (BOOL)writePNG:(CGImageRef)image toPath:(NSString *)path error:(NSError **)error {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
                                                                 CFSTR("public.png"), 1, NULL);
    if (!dest) {
        if (error) *error = SSCRenderError([NSString stringWithFormat:@"cannot write %@", path]);
        return NO;
    }
    CGImageDestinationAddImage(dest, image, NULL);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    if (!ok && error) *error = SSCRenderError([NSString stringWithFormat:@"failed to encode %@", path]);
    return ok;
}

@end
