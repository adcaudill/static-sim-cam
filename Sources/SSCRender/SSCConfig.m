#import "SSCRender.h"

const NSInteger SSCConfigSchemaVersion = 1;
NSString *const SSCConfigPathEnvironmentKey = @"STATIC_SIM_CAM_CONFIG";
NSErrorDomain const SSCErrorDomain = @"StaticSimCam";

static const NSInteger kDefaultWidth = 1920;
static const NSInteger kDefaultHeight = 1440;
static const NSInteger kMaxDimension = 4096;

static NSError *SSCError(NSString *message) {
    return [NSError errorWithDomain:SSCErrorDomain code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSString *SSCString(NSDictionary *d, NSString *key) {
    id v = d[key];
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

@interface SSCSource ()
@property (nonatomic, readwrite) SSCSourceType type;
@property (nonatomic, readwrite, copy, nullable) NSString *pattern;
@property (nonatomic, readwrite, copy, nullable) NSString *color;
@property (nonatomic, readwrite, copy, nullable) NSString *path;
@property (nonatomic, readwrite, copy, nullable) NSString *fit;
@property (nonatomic, readwrite, copy, nullable) NSString *symbology;
@property (nonatomic, readwrite, copy, nullable) NSString *payload;
@end

@implementation SSCSource

+ (instancetype)defaultSource {
    SSCSource *s = [SSCSource new];
    s.type = SSCSourceTypePattern;
    s.pattern = @"grid";
    return s;
}

+ (nullable instancetype)sourceWithDictionary:(NSDictionary *)d error:(NSError **)error {
    SSCSource *s = [SSCSource new];
    NSString *type = SSCString(d, @"type");
    if ([type isEqualToString:@"pattern"]) {
        s.type = SSCSourceTypePattern;
        s.pattern = SSCString(d, @"pattern");
        if (![@[@"bars", @"grid"] containsObject:s.pattern ?: @""]) {
            if (error) *error = SSCError([NSString stringWithFormat:@"unknown pattern '%@'", s.pattern]);
            return nil;
        }
    } else if ([type isEqualToString:@"solid"]) {
        s.type = SSCSourceTypeSolid;
        s.color = SSCString(d, @"color");
        if (!s.color) {
            if (error) *error = SSCError(@"solid source requires 'color'");
            return nil;
        }
    } else if ([type isEqualToString:@"image"]) {
        s.type = SSCSourceTypeImage;
        s.path = SSCString(d, @"path");
        s.fit = SSCString(d, @"fit") ?: @"fill";
        if (!s.path || ![@[@"fill", @"fit"] containsObject:s.fit]) {
            if (error) *error = SSCError(@"image source requires 'path' and fit of 'fill' or 'fit'");
            return nil;
        }
    } else if ([type isEqualToString:@"code"]) {
        s.type = SSCSourceTypeCode;
        s.symbology = SSCString(d, @"symbology");
        s.payload = SSCString(d, @"payload");
        if (![@[@"qr", @"code128", @"pdf417", @"aztec"] containsObject:s.symbology ?: @""] || !s.payload) {
            if (error) *error = SSCError(@"code source requires 'payload' and symbology of qr|code128|pdf417|aztec");
            return nil;
        }
    } else {
        if (error) *error = SSCError([NSString stringWithFormat:@"unknown source type '%@'", type]);
        return nil;
    }
    return s;
}

@end

@interface SSCConfig ()
@property (nonatomic, readwrite) NSInteger width;
@property (nonatomic, readwrite) NSInteger height;
@property (nonatomic, readwrite, copy) NSArray<NSString *> *lenses;
@property (nonatomic, readwrite, copy) NSString *photoMetadataProfile;
@property (nonatomic, readwrite, copy, nullable) NSDictionary<NSString *, id> *photoMetadataProperties;
@property (nonatomic, copy) NSDictionary<NSString *, SSCSource *> *sources;
@end

@implementation SSCConfig

+ (instancetype)defaultConfig {
    SSCConfig *c = [SSCConfig new];
    c.width = kDefaultWidth;
    c.height = kDefaultHeight;
    c.sources = @{};
    c.lenses = @[@"wide"];
    c.photoMetadataProfile = @"minimal";
    return c;
}

+ (nullable instancetype)configWithContentsOfFile:(NSString *)path error:(NSError **)error {
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:error];
    return data ? [self configWithJSONData:data error:error] : nil;
}

+ (nullable instancetype)configWithJSONData:(NSData *)data error:(NSError **)error {
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if (![root isKindOfClass:[NSDictionary class]]) {
        if (error && !*error) *error = SSCError(@"config root must be an object");
        return nil;
    }
    NSDictionary *d = root;
    id version = d[@"schemaVersion"];
    if (![version isKindOfClass:[NSNumber class]] || [version integerValue] != SSCConfigSchemaVersion) {
        if (error) *error = SSCError([NSString stringWithFormat:@"unsupported schemaVersion %@ (expected %ld)",
                                      version, (long)SSCConfigSchemaVersion]);
        return nil;
    }

    SSCConfig *c = [SSCConfig defaultConfig];
    if ([d[@"width"] isKindOfClass:[NSNumber class]]) c.width = [d[@"width"] integerValue];
    if ([d[@"height"] isKindOfClass:[NSNumber class]]) c.height = [d[@"height"] integerValue];
    if (c.width < 16 || c.height < 16 || c.width > kMaxDimension || c.height > kMaxDimension) {
        if (error) *error = SSCError([NSString stringWithFormat:@"frame size must be 16...%ld per side",
                                      (long)kMaxDimension]);
        return nil;
    }

    NSMutableDictionary *sources = [NSMutableDictionary dictionary];
    NSDictionary *rawSources = [d[@"sources"] isKindOfClass:[NSDictionary class]] ? d[@"sources"] : @{};
    for (NSString *position in @[@"back", @"front"]) {
        NSDictionary *raw = rawSources[position];
        if (!raw) continue;
        if (![raw isKindOfClass:[NSDictionary class]]) {
            if (error) *error = SSCError([NSString stringWithFormat:@"sources.%@ must be an object", position]);
            return nil;
        }
        SSCSource *s = [SSCSource sourceWithDictionary:raw error:error];
        if (!s) return nil;
        sources[position] = s;
    }
    c.sources = sources;

    id lenses = d[@"lenses"];
    if (lenses) {
        NSArray *known = @[@"ultrawide", @"wide", @"tele"];
        NSMutableArray *ordered = [NSMutableArray array];
        BOOL valid = [lenses isKindOfClass:[NSArray class]];
        for (id lens in valid ? lenses : @[]) {
            if (![lens isKindOfClass:[NSString class]] || ![known containsObject:lens]) valid = NO;
        }
        for (NSString *lens in known) if (valid && [lenses containsObject:lens]) [ordered addObject:lens];
        if (!valid || ![ordered containsObject:@"wide"]) {
            if (error) *error = SSCError(@"lenses must be a list of ultrawide|wide|tele that includes wide");
            return nil;
        }
        c.lenses = ordered;  // canonical order: widest first
    }

    id metadata = d[@"photoMetadata"];
    if (metadata) {
        NSString *profile = [metadata isKindOfClass:[NSDictionary class]] ? SSCString(metadata, @"profile") : nil;
        id properties = [metadata isKindOfClass:[NSDictionary class]] ? metadata[@"properties"] : nil;
        if (![@[@"minimal", @"iphone", @"iphone-location"] containsObject:profile ?: @""]
            || (properties && ![properties isKindOfClass:[NSDictionary class]])) {
            if (error) *error = SSCError(@"photoMetadata needs a profile of minimal|iphone|iphone-location and "
                                         @"optional object 'properties'");
            return nil;
        }
        c.photoMetadataProfile = profile;
        c.photoMetadataProperties = properties;
    }
    return c;
}

- (SSCSource *)sourceForPosition:(NSString *)position {
    return self.sources[position] ?: self.sources[@"back"] ?: [SSCSource defaultSource];
}

@end
