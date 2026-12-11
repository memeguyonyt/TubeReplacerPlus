// innertube.x
// TubeReplacer - InnerTube bridge for YouTube 2.3.1, 2.9.3, 10.11, 11.19.7 (and any
// version that has the Apiary/InnerTube layer but no legacy GData screens).
//
// These apps talk to YouTube in *protobuf* ("Apiary"): each service builds a request
// message (YTIBrowseRequest, YTISearchRequest, ...), posts its bytes to
// <base>/youtubei/v1/<endpoint> and parses the reply into a response message with a
// parser that knows the response class.  The original servers and the device
// authentication in front of them are gone, so nothing loads.
//
// This file replaces the *transport*, in one place, for every service:
//
//   request bytes --(descriptor-driven decode)--> JSON --> real InnerTube
//   InnerTube JSON --(descriptor-driven encode)--> protobuf bytes --> the app's own parser
//
// InnerTube's JSON is protobuf-JSON of the same schema family the old apps were built
// from, so fields line up by name.  The app's own protobuf runtime exposes complete
// reflection (+descriptor -> fields: name, number, type, repeated, message class,
// enum), identical in every version, so one implementation serves all of them and
// nothing here depends on per-version generated classes or builders.
//
// Field "type" numbers are this runtime's (GPB-style) numbering, read from the binary:
//   0 bool, 1 fixed32, 2 sfixed32, 3 float, 4 fixed64, 5 sfixed64, 6 double,
//   7 int32, 8 int64, 9 sint32, 10 sint64, 11 uint32, 12 uint64, 13 bytes,
//   14 string, 15 message, 16 group, 17 enum.

#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#include <ctype.h>
#include <dlfcn.h>
#include <string.h>
#include "general.h"
#import "common/SABR/TRMuxer.h"
#include "Translators/TRRequestBuilder.h"
#include "Translators/TRJSONUtils.h"
#include "common/YoutubeClientType.h"
#import "base64/NSData+Base64.h"

extern void TRFetchPlayerJSON(NSString *videoID, void (^done)(NSDictionary *json, NSString *failure));
extern BOOL TRHDOnlyMode(void);
extern void TRFetchHDFormatsJSON(NSString *videoID, NSDictionary *primary, void (^done)(NSArray *adaptive, NSString *hls));
extern void TRCacheCaptionTracks(NSString *videoID, NSArray *tracks); // captions.x
extern BOOL TRHasCaptionTracks(NSString *videoID);
extern NSString *TRCaptionBaseURL(NSString *videoID);
extern NSArray *TRCaptionTrackJSON(NSString *videoID, NSArray *origTracks); // captions.x
extern BOOL TRHasTranscript(NSString *videoID);
extern NSArray *TRTXCaptionTracks(NSString *videoID); // playerservice.x

enum { TRT_Bool = 0, TRT_Fixed32, TRT_SFixed32, TRT_Float, TRT_Fixed64, TRT_SFixed64, TRT_Double,
       TRT_Int32, TRT_Int64, TRT_SInt32, TRT_SInt64, TRT_UInt32, TRT_UInt64, TRT_Bytes, TRT_String,
       TRT_Message, TRT_Group, TRT_Enum };

#pragma mark - Schema reflection

@interface TRPBField : NSObject {
@public
    NSString *name;
    int number;
    int type;
    BOOL repeated;
    Class msgClass;
    id enumDesc;
    NSString *jsonName;
}
@end
@implementation TRPBField
- (void)dealloc { [name release]; [jsonName release]; [enumDesc release]; [super dealloc]; }
@end

@interface TRPBSchema : NSObject {
@public
    NSMutableDictionary *byName;   // normalized name -> TRPBField
    NSMutableDictionary *byNumber; // @(number) -> TRPBField
}
@end
@implementation TRPBSchema
- (void)dealloc { [byName release]; [byNumber release]; [super dealloc]; }
@end

// "playabilityStatus" == "playability_status" == "PlayabilityStatus"
static NSString *TRNorm(NSString *s) {
    NSMutableString *m = [NSMutableString stringWithCapacity:[s length]];
    for (NSUInteger i = 0; i < [s length]; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '_' || c == '-') continue;
        if (c >= 'A' && c <= 'Z') c += 32;
        [m appendFormat:@"%C", c];
    }
    return m;
}

// snake_case -> camelCase (JSON name used when decoding requests)
static NSString *TRCamel(NSString *s) {
    if ([s rangeOfString:@"_"].location == NSNotFound) return s;
    NSArray *parts = [s componentsSeparatedByString:@"_"];
    NSMutableString *m = [NSMutableString stringWithString:parts[0]];
    for (NSUInteger i = 1; i < [parts count]; i++) {
        NSString *p = parts[i];
        if ([p length]) [m appendString:[[[p substringToIndex:1] uppercaseString] stringByAppendingString:[p substringFromIndex:1]]];
    }
    return m;
}

static TRPBSchema *TRSchema(Class cls) {
    if (!cls) return nil;
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[NSMutableDictionary alloc] init]; });
    NSString *key = NSStringFromClass(cls);
    @synchronized (cache) {
        TRPBSchema *hit = cache[key];
        if (hit) return hit;
    }
    if (![cls respondsToSelector:@selector(descriptor)]) return nil;
    id desc = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(descriptor));
    NSArray *fields = [desc respondsToSelector:@selector(fields)] ? ((id (*)(id, SEL))objc_msgSend)(desc, @selector(fields)) : nil;
    if (!desc) return nil;
    if (!fields) fields = @[];   // generic wrappers (YTIRenderer) declare no fields of their own, only extensions

    TRPBSchema *schema = [[[TRPBSchema alloc] init] autorelease];
    schema->byName = [[NSMutableDictionary alloc] init];
    schema->byNumber = [[NSMutableDictionary alloc] init];
    for (id f in fields) {
        TRPBField *rec = [[[TRPBField alloc] init] autorelease];
        rec->name = [((id (*)(id, SEL))objc_msgSend)(f, @selector(name)) copy];
        rec->number = ((int (*)(id, SEL))objc_msgSend)(f, @selector(number));
        if ([f respondsToSelector:@selector(dataType)]) {
            // 13.x ships Google's stock protobuf runtime (GPBFieldDescriptor): same type numbering,
            // repeated/map is the fieldType (0 single, 1 repeated, 2 map)
            rec->type = (int)((unsigned char (*)(id, SEL))objc_msgSend)(f, @selector(dataType));
            unsigned char ft = [f respondsToSelector:@selector(fieldType)] ? ((unsigned char (*)(id, SEL))objc_msgSend)(f, @selector(fieldType)) : 0;
            if (ft == 2) continue; // maps are not used by the InnerTube messages we translate
            rec->repeated = (ft == 1);
        } else {
            rec->type = ((int (*)(id, SEL))objc_msgSend)(f, @selector(type));
            rec->repeated = ((BOOL (*)(id, SEL))objc_msgSend)(f, @selector(isRepeated));
        }
        if (rec->type == TRT_Message || rec->type == TRT_Group)
            rec->msgClass = ((Class (*)(id, SEL))objc_msgSend)(f, @selector(msgClass));
        if (rec->type == TRT_Enum)
            rec->enumDesc = [((id (*)(id, SEL))objc_msgSend)(f, @selector(enumDescriptor)) retain];
        if (!rec->name) continue;
        NSString *base = rec->name;
        if ([base hasSuffix:@"Array"] && [base length] > 5) base = [base substringToIndex:[base length] - 5];
        NSString *n0 = TRNorm(rec->name), *n1 = TRNorm(base);
        schema->byName[n0] = rec;
        if (!schema->byName[n1] || rec->repeated) schema->byName[n1] = rec;
        // old protos name repeated fields in the singular ("item"), JSON uses the plural ("items")
        if (rec->repeated) {
            NSString *alt = [n1 hasSuffix:@"s"] ? [n1 substringToIndex:[n1 length] - 1] : [n1 stringByAppendingString:@"s"];
            if (!schema->byName[alt]) schema->byName[alt] = rec;
        }
        schema->byNumber[@(rec->number)] = rec;
        rec->jsonName = [base copy];
    }
    @synchronized (cache) { cache[key] = schema; }
    if ([key hasPrefix:@"YTISlim"] || [key hasPrefix:@"YTITwoColumnBrowse"] || [key hasPrefix:@"YTIChannelList"] || [key hasPrefix:@"YTISectionListSubMenu"] || [key isEqualToString:@"YTISingleColumnBrowseResultsRenderer"] || [key isEqualToString:@"YTIAuthorCommentBadgeRenderer"] || [key isEqualToString:@"YTICreatorHeartRenderer"] || [key isEqualToString:@"YTICommentRenderer"] || [key isEqualToString:@"YTICommentActionButtonsRenderer"] || [key hasPrefix:@"YTITabbedSearch"] || [key hasPrefix:@"YTISearchTab"] || [key isEqualToString:@"YTITabRenderer"] || [key isEqualToString:@"YTISearchResponseSupportedRenderers"] || [key isEqualToString:@"YTIVideoWithContextRenderer"] || [key hasPrefix:@"YTIChannelThumbnail"] || [key hasPrefix:@"YTIFeedFilter"] || [key isEqualToString:@"YTIMobileTopbarRenderer"] || [key isEqualToString:@"YTIMobileTopbarButtonSupportedRenderers"] || [key isEqualToString:@"YTIPlayerOverlayRenderer"] || [key hasPrefix:@"YTINotificationTopbar"] || [key hasPrefix:@"YTIReelWatchEndpoint"] || [key hasPrefix:@"YTIShowCommentReplies"] || [key hasPrefix:@"YTIChipCloud"] || [key isEqualToString:@"YTISectionListHeaderSupportedRenderers"] || [key isEqualToString:@"YTIRenderer"] || [key isEqualToString:@"YTISectionListRenderer"] || [key isEqualToString:@"YTIItemSectionRenderer"]) {
        NSMutableArray *fl = [NSMutableArray array];
        for (NSNumber *n in [[schema->byNumber allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
            TRPBField *r = schema->byNumber[n];
            [fl addObject:[NSString stringWithFormat:@"%@#%d:%d%@%@", r->name, r->number, r->type, r->repeated ? @"[]" : @"", r->msgClass ? [@">" stringByAppendingString:NSStringFromClass(r->msgClass)] : @""]];
        }
        NSLog(@"[TubeReplacer] schema %@: %@", key, [fl componentsJoinedByString:@" "]);
    }
    return schema;
}

// 13 - 15: the channel page takes its colour from the header's colour palette (lightsourceColorPaletteData), which the web
// no longer sends; work it out from the banner the way the app did (a muted, darkened average of the image)
static NSMutableDictionary *gTRBannerPalettes = nil;
static NSDictionary *TRBannerPalette(NSArray *sources) {
    static int want = -1;
    if (want < 0) {
        TRPBSchema *sc = TRSchema(NSClassFromString(@"YTIC4TabbedHeaderRenderer"));
        want = (majorVersion() >= 13 && majorVersion() <= 15 && sc && sc->byName[TRNorm(@"headerColorPalette")]) ? 1 : 0;
    }
    if (!want || ![sources count]) return nil;
    NSString *url = nil; NSInteger best = NSIntegerMax;
    for (NSDictionary *t in sources) {
        if (![t isKindOfClass:[NSDictionary class]] || ![t[@"url"] length]) continue;
        NSInteger w = [t[@"width"] integerValue] ?: 100000;
        if (w < best) { best = w; url = t[@"url"]; }
    }
    if ([url hasPrefix:@"//"]) url = [@"https:" stringByAppendingString:url];
    if (![url length]) return nil;
    @synchronized ([NSProcessInfo processInfo]) { if (gTRBannerPalettes[url]) return gTRBannerPalettes[url]; }
    NSData *d = [NSURLConnection sendSynchronousRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:url] cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:8] returningResponse:nil error:nil];
    UIImage *img = d ? [UIImage imageWithData:d] : nil;
    if (!img.CGImage) return nil;
    unsigned char px[16 * 16 * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, 16, 16, 8, 64, cs, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextDrawImage(ctx, CGRectMake(0, 0, 16, 16), img.CGImage);
    CGContextRelease(ctx);
    // average, weighting colourful pixels more so a grey band does not wash the colour out
    double R = 0, G = 0, B = 0, W = 0;
    for (int i = 0; i < 256; i++) {
        double r = px[i*4] / 255.0, g = px[i*4+1] / 255.0, b = px[i*4+2] / 255.0;
        double mx = MAX(r, MAX(g, b)), mn = MIN(r, MIN(g, b));
        double w = 0.15 + (mx - mn);
        R += r * w; G += g * w; B += b * w; W += w;
    }
    if (W <= 0) return nil;
    UIColor *avg = [UIColor colorWithRed:R / W green:G / W blue:B / W alpha:1];
    CGFloat h = 0, sat = 0, br = 0, a = 1;
    [avg getHue:&h saturation:&sat brightness:&br alpha:&a];
    sat = MIN(sat * 1.15, 0.75); br = MAX(MIN(br * 0.8, 0.5), 0.18);
    UIColor *theme = [UIColor colorWithHue:h saturation:sat brightness:br alpha:1];
    CGFloat r = 0, g = 0, b = 0;
    [theme getRed:&r green:&g blue:&b alpha:&a];
    unsigned int argb = 0xFF000000u | ((unsigned int)lround(r * 255) << 16) | ((unsigned int)lround(g * 255) << 8) | (unsigned int)lround(b * 255);
    NSDictionary *pal = @{ @"lightsourceColorPaletteData": @{ @"section1Color": @(argb), @"section2Color": @(argb), @"section3Color": @(argb), @"section4Color": @(argb),
        @"primaryTitleColor": @(0xFFFFFFFFu), @"secondaryTitleColor": @(0xCCFFFFFFu), @"iconActivatedColor": @(0xFFFFFFFFu), @"iconInactiveColor": @(0xB3FFFFFFu) } };
    NSLog(@"[TubeReplacer] channel colour from banner: #%06X", argb & 0xFFFFFF);
    @synchronized ([NSProcessInfo processInfo]) {
        if (!gTRBannerPalettes) gTRBannerPalettes = [[NSMutableDictionary alloc] init];
        if ([gTRBannerPalettes count] > 100) [gTRBannerPalettes removeAllObjects];
        gTRBannerPalettes[url] = pal;
    }
    return pal;
}


#pragma mark - Encoder: JSON -> protobuf wire bytes

@interface TRStats : NSObject {
@public
    NSUInteger fieldsSet;
    NSMutableDictionary *unknown; // JSON key -> count
}
@end
@implementation TRStats
- (id)init { if ((self = [super init])) unknown = [[NSMutableDictionary alloc] init]; return self; }
- (void)dealloc { [unknown release]; [super dealloc]; }
@end

static void TRPutVarint(NSMutableData *d, uint64_t v) {
    uint8_t buf[10]; int n = 0;
    while (v >= 0x80) { buf[n++] = (uint8_t)((v & 0x7f) | 0x80); v >>= 7; }
    buf[n++] = (uint8_t)v;
    [d appendBytes:buf length:n];
}
static void TRPutTag(NSMutableData *d, int number, int wire) { TRPutVarint(d, ((uint64_t)(uint32_t)number << 3) | (uint64_t)wire); }
static void TRPutFixed32(NSMutableData *d, uint32_t v) { [d appendBytes:&v length:4]; } // little endian on ARM
static void TRPutFixed64(NSMutableData *d, uint64_t v) { [d appendBytes:&v length:8]; }

static BOOL TRTruthy(id v) {
    if ([v isKindOfClass:[NSString class]]) return [v isEqualToString:@"true"] || [v isEqualToString:@"1"];
    return [v boolValue];
}

static void TREncodeMessage(NSDictionary *json, Class cls, NSMutableData *out, TRStats *st, int depth);

static BOOL TREncodeValue(NSMutableData *out, TRPBField *f, id v, TRStats *st, int depth) {
    if (!v || v == [NSNull null]) return NO;
    switch (f->type) {
        case TRT_Bool:
            TRPutTag(out, f->number, 0); TRPutVarint(out, TRTruthy(v) ? 1 : 0); return YES;
        case TRT_Int32: case TRT_Int64:
            TRPutTag(out, f->number, 0); TRPutVarint(out, (uint64_t)(int64_t)[v longLongValue]); return YES;
        case TRT_UInt32: case TRT_UInt64: {
            unsigned long long n = [v isKindOfClass:[NSString class]] ? strtoull([v UTF8String], NULL, 10) : [v unsignedLongLongValue];
            if (f->type == TRT_UInt32) n &= 0xffffffffULL;
            TRPutTag(out, f->number, 0); TRPutVarint(out, n); return YES;
        }
        case TRT_SInt32: case TRT_SInt64: {
            int64_t n = [v longLongValue];
            TRPutTag(out, f->number, 0); TRPutVarint(out, ((uint64_t)n << 1) ^ (uint64_t)(n >> 63)); return YES;
        }
        case TRT_Enum: {
            int64_t n = 0; BOOL ok = NO;
            if ([v isKindOfClass:[NSNumber class]]) { n = [v longLongValue]; ok = YES; }
            else if ([v isKindOfClass:[NSString class]] && f->enumDesc) {
                if ([f->enumDesc respondsToSelector:@selector(getValue:forEnumName:)]) {
                    // GPBEnumDescriptor: names may carry the enum's prefix, so also match on the suffix
                    int out = 0;
                    BOOL found = ((BOOL (*)(id, SEL, int *, id))objc_msgSend)(f->enumDesc, @selector(getValue:forEnumName:), &out, v);
                    if (!found) found = ((BOOL (*)(id, SEL, int *, id))objc_msgSend)(f->enumDesc, @selector(getValue:forEnumName:), &out, [v uppercaseString]);
                    if (!found && [f->enumDesc respondsToSelector:@selector(enumNameCount)]) {
                        unsigned cnt = ((unsigned (*)(id, SEL))objc_msgSend)(f->enumDesc, @selector(enumNameCount));
                        for (unsigned i = 0; i < cnt && !found; i++) {
                            NSString *nm = ((id (*)(id, SEL, unsigned))objc_msgSend)(f->enumDesc, @selector(getEnumNameForIndex:), i);
                            if ([nm isEqualToString:v] || [nm hasSuffix:[@"_" stringByAppendingString:v]]) {
                                found = ((BOOL (*)(id, SEL, int *, id))objc_msgSend)(f->enumDesc, @selector(getValue:forEnumName:), &out, nm);
                            }
                        }
                    }
                    if (!found) {
                        // 11.x - 13.x have no enumNameCount: names are "<EnumName>_<CamelCase>" ("VIDEO" -> "..._Style_Video"), or the
                        // text-format name as in the proto
                        NSMutableString *camel = [NSMutableString string];
                        for (NSString *w in [[v lowercaseString] componentsSeparatedByString:@"_"]) if ([w length]) [camel appendString:[w capitalizedString]];
                        NSString *en = [f->enumDesc respondsToSelector:@selector(name)] ? [f->enumDesc performSelector:@selector(name)] : nil;
                        NSMutableArray *cands = [NSMutableArray arrayWithObjects:camel, [v uppercaseString], v, nil];
                        if ([en length]) { [cands insertObject:[NSString stringWithFormat:@"%@_%@", en, camel] atIndex:0]; }
                        for (NSString *c in cands) {
                            if (found) break;
                            found = ((BOOL (*)(id, SEL, int *, id))objc_msgSend)(f->enumDesc, @selector(getValue:forEnumName:), &out, c);
                            if (!found && [f->enumDesc respondsToSelector:@selector(getValue:forEnumTextFormatName:)])
                                found = ((BOOL (*)(id, SEL, int *, id))objc_msgSend)(f->enumDesc, @selector(getValue:forEnumTextFormatName:), &out, c);
                        }
                    }
                    if (found) { n = out; ok = YES; }
                    else if ([v length] && isdigit([v characterAtIndex:0])) { n = [v longLongValue]; ok = YES; }
                    else {
                        static NSMutableSet *warned; if (!warned) warned = [[NSMutableSet alloc] init];
                        NSString *wk = [NSString stringWithFormat:@"%@:%@", [f->enumDesc respondsToSelector:@selector(name)] ? [f->enumDesc performSelector:@selector(name)] : @"?", v];
                        if (![warned containsObject:wk]) { [warned addObject:wk]; NSLog(@"[TubeReplacer] enum value not mapped: %@", wk); }
                    }
                } else {
                    id ev = ((id (*)(id, SEL, id))objc_msgSend)(f->enumDesc, @selector(enumValueWithName:), v);
                    if (!ev) ev = ((id (*)(id, SEL, id))objc_msgSend)(f->enumDesc, @selector(enumValueWithName:), [v uppercaseString]);
                    if (ev) { n = ((int (*)(id, SEL))objc_msgSend)(ev, @selector(number)); ok = YES; }
                    else if ([v length] && isdigit([v characterAtIndex:0])) { n = [v longLongValue]; ok = YES; }
                }
            }
            if (!ok) return NO;
            TRPutTag(out, f->number, 0); TRPutVarint(out, (uint64_t)n); return YES;
        }
        case TRT_Fixed32: case TRT_SFixed32:
            TRPutTag(out, f->number, 5); TRPutFixed32(out, (uint32_t)[v longLongValue]); return YES;
        case TRT_Fixed64: case TRT_SFixed64:
            TRPutTag(out, f->number, 1); TRPutFixed64(out, (uint64_t)[v longLongValue]); return YES;
        case TRT_Float: {
            float x = [v floatValue]; uint32_t bits; memcpy(&bits, &x, 4);
            TRPutTag(out, f->number, 5); TRPutFixed32(out, bits); return YES;
        }
        case TRT_Double: {
            double x = [v doubleValue]; uint64_t bits; memcpy(&bits, &x, 8);
            TRPutTag(out, f->number, 1); TRPutFixed64(out, bits); return YES;
        }
        case TRT_String: {
            NSString *s = [v isKindOfClass:[NSString class]] ? v : [v description];
            NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
            TRPutTag(out, f->number, 2); TRPutVarint(out, [d length]); [out appendData:d]; return YES;
        }
        case TRT_Bytes: {
            NSData *d = [v isKindOfClass:[NSString class]] ? [NSData dataWithBase64EncodedString:v] : nil;
            if (!d) return NO;
            TRPutTag(out, f->number, 2); TRPutVarint(out, [d length]); [out appendData:d]; return YES;
        }
        case TRT_Message: {
            if (![v isKindOfClass:[NSDictionary class]] || !f->msgClass) return NO;
            NSMutableData *sub = [NSMutableData data];
            TREncodeMessage(v, f->msgClass, sub, st, depth + 1);
            if (f->repeated && [sub length] == 0) return NO; // wrapper whose renderer this app version does not know
            TRPutTag(out, f->number, 2); TRPutVarint(out, [sub length]); [out appendData:sub]; return YES;
        }
        default: return NO; // groups are not used by InnerTube
    }
}

// Newer apps (15.x+) no longer give every extension a "+<name>" accessor on its root class; the descriptor only sits in the
// root's +extensionRegistry (GPBExtensionRegistry: mutableClassMap_ = { containing descriptor -> { field number -> extension } }).
static id TRExtensionFromRegistry(Class cls, NSString *k, NSString *kk) {
    NSMutableArray *cands = [NSMutableArray array];
    for (NSString *nm in @[kk, k]) {
        Class r = NSClassFromString([NSString stringWithFormat:@"YTI%@%@Root", [[nm substringToIndex:1] uppercaseString], [nm substringFromIndex:1]]);
        if (r && ![cands containsObject:r]) [cands addObject:r];
    }
    NSString *suf1 = [@"_" stringByAppendingString:k], *suf2 = [@"_" stringByAppendingString:kk];
    for (Class r in cands) {
        @try {
            if (![r respondsToSelector:@selector(extensionRegistry)]) continue;
            id reg = ((id (*)(id, SEL))objc_msgSend)((id)r, @selector(extensionRegistry));
            Ivar iv = reg ? class_getInstanceVariable([reg class], "mutableClassMap_") : NULL;
            if (!iv) continue;
            CFDictionaryRef map = *(CFDictionaryRef *)((char *)(__bridge void *)reg + ivar_getOffset(iv));
            if (!map) continue;
            CFIndex n = CFDictionaryGetCount(map);
            if (n <= 0 || n > 100000) continue;
            const void **vals = (const void **)malloc(sizeof(void *) * n);
            CFDictionaryGetKeysAndValues(map, NULL, vals);
            id found = nil;
            for (CFIndex i = 0; i < n && !found; i++) {
                CFDictionaryRef inner = (CFDictionaryRef)vals[i];
                if (!inner) continue;
                CFIndex m = CFDictionaryGetCount(inner);
                if (m <= 0 || m > 100000) continue;
                const void **xs = (const void **)malloc(sizeof(void *) * m);
                CFDictionaryGetKeysAndValues(inner, NULL, xs);
                for (CFIndex j = 0; j < m; j++) {
                    id x = (__bridge id)xs[j];
                    if (![x respondsToSelector:@selector(containingMessageClass)] || ![x respondsToSelector:@selector(singletonName)]) continue;
                    Class cc = ((Class (*)(id, SEL))objc_msgSend)(x, @selector(containingMessageClass));
                    if (cc != cls) continue;
                    NSString *sn = ((id (*)(id, SEL))objc_msgSend)(x, @selector(singletonName));
                    if ([sn hasSuffix:suf1] || [sn hasSuffix:suf2]) { found = x; break; }
                }
                free(xs);
            }
            free(vals);
            if (found) { NSLog(@"[TubeReplacer] extension %@ found in %@'s registry", k, NSStringFromClass(r)); return found; }
        } @catch (id e) {}
    }
    return nil;
}

// Endpoints (watchEndpoint, browseEndpoint, ...) are protobuf extensions of YTICommand, not in [descriptor fields].
// The descriptor is a dynamic class method "+<name>" on the generated "YTI<Name>Root" class; look it up lazily per key.
static TRPBField *TRExtensionField(TRPBSchema *schema, Class cls, NSString *key) {
    if (!schema || ![key length]) return nil;
    NSString *k = [[[key substringToIndex:1] lowercaseString] stringByAppendingString:[key substringFromIndex:1]];
    NSString *sym = [NSString stringWithFormat:@"YTI%@%@Root_%@", [[k substringToIndex:1] uppercaseString], [k substringFromIndex:1], k];
    NSString *norm = TRNorm(key);
    @synchronized (schema) {
        static NSMutableSet *miss; if (!miss) miss = [[NSMutableSet alloc] init];
        NSString *mk = [NSStringFromClass(cls) stringByAppendingString:sym];
        if ([miss containsObject:mk]) return nil;
        NSString *kk = k;
        if ([k hasPrefix:@"url"]) kk = [@"URL" stringByAppendingString:[k substringFromIndex:3]]; // urlEndpoint -> YTIURLEndpointRoot / +URLEndpoint
        Class root = NSClassFromString([NSString stringWithFormat:@"YTI%@%@Root", [[kk substringToIndex:1] uppercaseString], [kk substringFromIndex:1]]);
        SEL xs = NSSelectorFromString(kk);
        if (root && ![root respondsToSelector:xs]) xs = NSSelectorFromString(k);
        if (!root || ![root respondsToSelector:xs]) {
            Class own = NSClassFromString([NSString stringWithFormat:@"YTI%@%@", [[kk substringToIndex:1] uppercaseString], [kk substringFromIndex:1]]);
            if (own && [own respondsToSelector:xs]) root = own;
            // 19.x: sectionListContinuation is declared by YTISectionListRenderer itself (+sectionListContinuation), itemSectionContinuation by YTIItemSectionRenderer ...
            if ((!root || ![root respondsToSelector:xs]) && [kk hasSuffix:@"Continuation"] && [kk length] > 12) {
                NSString *base = [kk substringToIndex:[kk length] - 12];
                Class rc = NSClassFromString([NSString stringWithFormat:@"YTI%@%@Renderer", [[base substringToIndex:1] uppercaseString], [base substringFromIndex:1]]);
                if (rc && [rc respondsToSelector:xs]) root = rc;
            }
        }
        if (!root || ![root respondsToSelector:xs]) {
            // the extension may live in another file's root class (slimOwnerRenderer is declared by YTISlimVideoMetadataRendererRoot ...)
            static NSArray *roots = nil;
            if (!roots) {
                NSMutableArray *ra = [NSMutableArray array];
                unsigned cnt = 0; Class *all = objc_copyClassList(&cnt);
                for (unsigned i = 0; i < cnt; i++) { const char *nm = class_getName(all[i]); size_t l = strlen(nm); if (l > 7 && !strncmp(nm, "YTI", 3) && !strcmp(nm + l - 4, "Root")) [ra addObject:all[i]]; }
                free(all); roots = [ra retain];
            }
            root = nil;
            for (Class rc in roots) {
                SEL a = NSSelectorFromString(kk);
                @try {
                    if (![rc respondsToSelector:a]) continue;
                    id xd = ((id (*)(id, SEL))objc_msgSend)((id)rc, a);
                    Class cc2 = [xd respondsToSelector:@selector(containingMessageClass)] ? ((Class (*)(id, SEL))objc_msgSend)(xd, @selector(containingMessageClass)) : nil;
                    if (cc2 == cls) { root = rc; xs = a; break; }
                } @catch (id e) { continue; }
            }
        }
        BOOL dbgK = [k isEqualToString:@"reelWatchEndpoint"] || [k isEqualToString:@"showCommentRepliesEngagementPanelCommand"] || [k isEqualToString:@"continuationCommand"];
        if (dbgK) NSLog(@"[TubeReplacer] extension probe %@ in %@: root=%@ responds=%d", k, NSStringFromClass(cls), root ? NSStringFromClass(root) : @"-", root ? (int)[root respondsToSelector:xs] : 0);
        id xr = nil;
        // only the extensions the bridge needs: attaching others the web sends (entityBatchUpdate ...) makes 15.40 throw
        static NSSet *regOK = nil;
        if (!regOK) regOK = [[NSSet alloc] initWithObjects:@"reelWatchEndpoint", @"continuationCommand", @"showCommentRepliesEngagementPanelCommand", @"showReelsCommentsOverlayCommand", @"sectionReloadCommand", @"reloadContinuationData",
            // live chat (only in watch pages of streams and live_chat/* answers)
            @"liveChatRenderer", @"playerChatOverlayActionRenderer", @"timedContinuationData", @"liveChatReplayContinuationData", @"playerSeekContinuationData",
            @"addChatItemAction", @"replayChatItemAction", @"removeChatItemAction", @"removeChatItemByAuthorAction", @"markChatItemAsDeletedAction", @"markChatItemsByAuthorAsDeletedAction",
            @"addLiveChatTickerItemAction", @"addBannerToLiveChatCommand", @"liveChatTextMessageRenderer", @"liveChatPaidMessageRenderer", @"liveChatMembershipItemRenderer",
            @"liveChatViewerEngagementMessageRenderer", @"liveChatPaidStickerRenderer", @"liveChatMessageInputRenderer", @"liveChatTextInputFieldRenderer",
            @"liveChatRestrictedParticipationRenderer", @"liveChatItemListRenderer", @"liveChatHeaderRenderer", @"liveChatAuthorBadgeRenderer",
            @"liveChatButtonRenderer", @"liveChatIconToggleButtonRenderer", @"liveChatBannerRenderer", @"liveChatBannerHeaderRenderer",
            @"liveChatBannerChatSummaryRenderer", @"liveChatPlaceholderItemRenderer", @"liveChatModeChangeMessageRenderer", @"liveChatSponsorshipsGiftPurchaseAnnouncementRenderer",
            @"changeEngagementPanelVisibilityAction", @"showEngagementPanelEndpoint", @"hideEngagementPanelEndpoint", @"autoplaySwitchButtonRenderer", @"fullscreenEngagementOverlayRenderer", @"fullscreenEngagementActionBarRenderer",
            @"slimMetadataButtonRenderer", @"slimMetadataToggleButtonRenderer", @"commentsHeaderRenderer", @"commentSimpleboxRenderer", @"pivotButtonRenderer", @"channelReelAvatarRenderer", @"simpleSearchFilterGroupRenderer", @"searchMobileHeaderRenderer", nil];
        if ((!root || ![root respondsToSelector:xs]) && ([regOK containsObject:k] || [k hasSuffix:@"Endpoint"] || [k hasSuffix:@"Continuation"])) {
            xr = TRExtensionFromRegistry(cls, k, kk);
            if (!xr) { [miss addObject:mk]; return nil; }
        }
        if (!xr && (!root || ![root respondsToSelector:xs])) { [miss addObject:mk]; return nil; }
        @try {
            id x = xr ?: ((id (*)(id, SEL))objc_msgSend)(root, xs);
            if (!x || [NSStringFromClass([x class]) rangeOfString:@"ExtensionDescriptor"].location == NSNotFound
                || ![x respondsToSelector:@selector(containingMessageClass)]
                || ((uint32_t (*)(id, SEL))objc_msgSend)(x, @selector(fieldNumber)) == 0) { [miss addObject:mk]; return nil; }
            Class cc = [x respondsToSelector:@selector(containingMessageClass)] ? ((Class (*)(id, SEL))objc_msgSend)(x, @selector(containingMessageClass)) : nil;
            if (dbgK) NSLog(@"[TubeReplacer] extension probe %@: descriptor in %@ field %u", k, cc ? NSStringFromClass(cc) : @"-", (unsigned)((uint32_t (*)(id, SEL))objc_msgSend)(x, @selector(fieldNumber)));
            if (cc != cls) { [miss addObject:mk]; return nil; }
            TRPBField *rec = [[[TRPBField alloc] init] autorelease];
            rec->name = [k copy];
            rec->number = (int)((uint32_t (*)(id, SEL))objc_msgSend)(x, @selector(fieldNumber));
            rec->type = (int)((unsigned char (*)(id, SEL))objc_msgSend)(x, @selector(dataType));
            rec->repeated = ((BOOL (*)(id, SEL))objc_msgSend)(x, @selector(isRepeated));
            if (rec->type == TRT_Message || rec->type == TRT_Group)
                rec->msgClass = ((Class (*)(id, SEL))objc_msgSend)(x, @selector(msgClass));
            if (rec->type == TRT_Enum)
                rec->enumDesc = [((id (*)(id, SEL))objc_msgSend)(x, @selector(enumDescriptor)) retain];
            rec->jsonName = [k copy];
            schema->byName[norm] = rec;
            schema->byNumber[@(rec->number)] = rec;
            NSLog(@"[TubeReplacer] extension field %@.%@ = #%d (type %d)", NSStringFromClass(cls), k, rec->number, rec->type);
            return rec;
        } @catch (id e) { [miss addObject:mk]; return nil; }
    }
}

static void TREncodeMessage(NSDictionary *json, Class cls, NSMutableData *out, TRStats *st, int depth) {
    if (depth > 48 || ![json isKindOfClass:[NSDictionary class]]) return;
    TRPBSchema *schema = TRSchema(cls);
    if (!schema) return;
    for (NSString *key in json) {
        TRPBField *f = schema->byName[TRNorm(key)];
        if (!f) { @try { f = TRExtensionField(schema, cls, key); } @catch (id e) { f = nil; } }
        if (!f) {
            if ([key hasPrefix:@"slim"]) NSLog(@"[TubeReplacer] unknown key %@ in %@", key, NSStringFromClass(cls));
            else if ([key isEqualToString:@"reelWatchEndpoint"] || [key isEqualToString:@"showCommentRepliesEngagementPanelCommand"] || [key isEqualToString:@"continuationCommand"]) {
                // which extension holders know this endpoint? (diagnostic: why the app never gets it)
                static NSMutableSet *scanned; if (!scanned) scanned = [[NSMutableSet alloc] init];
                if (![scanned containsObject:key]) {
                    [scanned addObject:key];
                    NSMutableArray *hits = [NSMutableArray array];
                    unsigned n = 0; Class *all = objc_copyClassList(&n);
                    SEL sel = NSSelectorFromString(key), sel2 = NSSelectorFromString([@"has" stringByAppendingString:[[key substringToIndex:1] uppercaseString]]);
                    (void)sel2;
                    for (unsigned i = 0; i < n; i++) {
                        const char *cn = class_getName(all[i]);
                        if (strncmp(cn, "YTI", 3) != 0) continue;
                        if (class_getClassMethod(all[i], sel) || class_getInstanceMethod(all[i], sel)) [hits addObject:[NSString stringWithUTF8String:cn]];
                    }
                    free(all);
                    NSLog(@"[TubeReplacer] extension %@ is declared by: %@", key, hits);
                }
                NSLog(@"[TubeReplacer] unknown key %@ in %@", key, NSStringFromClass(cls));
            }
            else if ([key hasSuffix:@"Endpoint"] || [key hasSuffix:@"Command"]) {
                static NSMutableSet *seenU; if (!seenU) seenU = [[NSMutableSet alloc] init];
                NSString *uk = [NSString stringWithFormat:@"%@.%@", NSStringFromClass(cls), key];
                if (![seenU containsObject:uk] && [seenU count] < 80) { [seenU addObject:uk]; NSLog(@"[TubeReplacer] unknown key %@ in %@", key, NSStringFromClass(cls)); }
            }
            NSNumber *c = st->unknown[key];
            st->unknown[key] = @(c ? [c intValue] + 1 : 1);
            continue;
        }
        id v = json[key];
        NSUInteger mark = [out length];
        @try {
            if (f->repeated) {
                NSArray *items = [v isKindOfClass:[NSArray class]] ? v : (v ? @[v] : @[]);
                for (id item in items) if (TREncodeValue(out, f, item, st, depth)) st->fieldsSet++;
            } else {
                if (TREncodeValue(out, f, v, st, depth)) st->fieldsSet++;
            }
        } @catch (NSException *ex) {
            [out setLength:mark];   // drop what the failed field wrote
            static NSMutableSet *seen; if (!seen) seen = [[NSMutableSet alloc] init];
            NSString *sk = [NSString stringWithFormat:@"%@.%@", NSStringFromClass(cls), key];
            if (![seen containsObject:sk] && [seen count] < 40) {
                [seen addObject:sk];
                NSLog(@"[TubeReplacer] encode %@ threw %@: %@ (field #%d type %d, value %@)", sk, [ex name], [ex reason], f->number, f->type, NSStringFromClass([v class]));
            }
        }
    }
}

#pragma mark - Decoder: protobuf wire bytes -> JSON (used for requests)

static BOOL TRReadVarint(const uint8_t *b, NSUInteger n, NSUInteger *pos, uint64_t *out) {
    uint64_t r = 0; int shift = 0;
    while (*pos < n && shift < 70) {
        uint8_t c = b[(*pos)++];
        r |= (uint64_t)(c & 0x7f) << shift;
        if (!(c & 0x80)) { *out = r; return YES; }
        shift += 7;
    }
    return NO;
}

static id TRScalarJSON(TRPBField *f, uint64_t raw) {
    switch (f->type) {
        case TRT_Bool: return @(raw != 0);
        case TRT_Int32: return @((int32_t)raw);
        case TRT_Int64: return @((int64_t)raw);
        case TRT_UInt32: return @((uint32_t)raw);
        case TRT_UInt64: return @((unsigned long long)raw);
        case TRT_SInt32: case TRT_SInt64: { int64_t n = (int64_t)(raw >> 1) ^ -(int64_t)(raw & 1); return @(n); }
        case TRT_Enum: {
            return @((int)raw);
        }
        default: return @(raw);
    }
}

static NSDictionary *TRDecodeMessage(NSData *data, Class cls, int depth) {
    TRPBSchema *schema = TRSchema(cls);
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if (!schema || depth > 32) return out;
    const uint8_t *b = [data bytes]; NSUInteger n = [data length], pos = 0;
    while (pos < n) {
        uint64_t tag;
        if (!TRReadVarint(b, n, &pos, &tag)) break;
        int number = (int)(tag >> 3), wire = (int)(tag & 7);
        TRPBField *f = schema->byNumber[@(number)];
        id value = nil;
        if (wire == 0) {
            uint64_t v; if (!TRReadVarint(b, n, &pos, &v)) break;
            if (f) value = TRScalarJSON(f, v);
        } else if (wire == 1) {
            if (pos + 8 > n) break;
            uint64_t v; memcpy(&v, b + pos, 8); pos += 8;
            if (f) { if (f->type == TRT_Double) { double x; memcpy(&x, &v, 8); value = @(x); } else value = @((long long)v); }
        } else if (wire == 5) {
            if (pos + 4 > n) break;
            uint32_t v; memcpy(&v, b + pos, 4); pos += 4;
            if (f) { if (f->type == TRT_Float) { float x; memcpy(&x, &v, 4); value = @(x); } else value = @((int32_t)v); }
        } else if (wire == 2) {
            uint64_t len; if (!TRReadVarint(b, n, &pos, &len) || pos + len > n) break;
            NSData *chunk = [NSData dataWithBytes:b + pos length:(NSUInteger)len]; pos += (NSUInteger)len;
            if (f) {
                if (f->type == TRT_Message && f->msgClass) value = TRDecodeMessage(chunk, f->msgClass, depth + 1);
                else if (f->type == TRT_String) value = [[[NSString alloc] initWithData:chunk encoding:NSUTF8StringEncoding] autorelease] ?: @"";
                else if (f->type == TRT_Bytes) value = [chunk base64EncodedString];
                else if (f->repeated) { // packed scalars (proto3 packs every numeric type, fixed-width included)
                    NSMutableArray *packed = [NSMutableArray array];
                    const uint8_t *cb = [chunk bytes]; NSUInteger cn = [chunk length], cp = 0;
                    if (f->type == TRT_Fixed32 || f->type == TRT_SFixed32 || f->type == TRT_Float) {
                        while (cp + 4 <= cn) {
                            uint32_t v; memcpy(&v, cb + cp, 4); cp += 4;
                            if (f->type == TRT_Float) { float x; memcpy(&x, &v, 4); [packed addObject:@(x)]; }
                            else [packed addObject:@((int32_t)v)];
                        }
                    } else if (f->type == TRT_Fixed64 || f->type == TRT_SFixed64 || f->type == TRT_Double) {
                        while (cp + 8 <= cn) {
                            uint64_t v; memcpy(&v, cb + cp, 8); cp += 8;
                            if (f->type == TRT_Double) { double x; memcpy(&x, &v, 8); [packed addObject:@(x)]; }
                            else [packed addObject:@((long long)v)];
                        }
                    } else {
                        while (cp < cn) { uint64_t v; if (!TRReadVarint(cb, cn, &cp, &v)) break; [packed addObject:TRScalarJSON(f, v)]; }
                    }
                    value = packed;
                }
            }
        } else break; // groups / garbage
        if (f && value) {
            NSString *key = TRCamel(f->jsonName ?: f->name);
            if (f->repeated && ![value isKindOfClass:[NSArray class]]) {
                NSMutableArray *arr = out[key]; if (!arr) { arr = [NSMutableArray array]; out[key] = arr; }
                [arr addObject:value];
            } else if (f->repeated) {
                NSMutableArray *arr = out[key]; if (!arr) { arr = [NSMutableArray array]; out[key] = arr; }
                [arr addObjectsFromArray:value];
            } else out[key] = value;
        }
    }
    return out;
}


#pragma mark - Response normalization (today's InnerTube JSON -> the renderers these apps know)

// copy of obj without any frameworkUpdates / entityBatchUpdate blocks (counted in *n); untouched objects are returned as-is
static id TRStripEntityUpdates(id obj, NSUInteger *n, int depth) {
    if (depth > 40) return obj;
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *out = nil;
        for (NSString *k in [obj allKeys]) {
            if ([k isEqual:@"frameworkUpdates"] || [k isEqual:@"entityBatchUpdate"]) {
                if (!out) out = [[obj mutableCopy] autorelease];
                [out removeObjectForKey:k]; (*n)++; continue;
            }
            id v = obj[k], v2 = TRStripEntityUpdates(v, n, depth + 1);
            if (v2 != v) { if (!out) out = [[obj mutableCopy] autorelease]; out[k] = v2; }
        }
        return out ?: obj;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *out = nil; NSUInteger i = 0;
        for (id v in obj) {
            id v2 = TRStripEntityUpdates(v, n, depth + 1);
            if (v2 != v) { if (!out) out = [[obj mutableCopy] autorelease]; out[i] = v2; }
            i++;
        }
        return out ?: obj;
    }
    return obj;
}

static id TRDig(id node, NSArray *path) {
    for (id k in path) {
        if ([k isKindOfClass:[NSNumber class]]) {
            if (![node isKindOfClass:[NSArray class]] || [node count] <= [k unsignedIntegerValue]) return nil;
            node = [node objectAtIndex:[k unsignedIntegerValue]];
        } else {
            if (![node isKindOfClass:[NSDictionary class]]) return nil;
            node = node[k];
        }
    }
    return node;
}

static void TRCollectAll(id n, NSString *key, NSMutableArray *out, int depth);
static NSString *TRFindSubscriberText(id n, int depth);
static NSDictionary *TRSimpleText(NSString *s) { return s ? @{ @"runs": @[ @{ @"text": s } ] } : nil; }
// the reply dialog's "Reply to ..." line: a plain NSString property in the 10.x - 12.x schemas (a text dictionary would be printed as-is into the box)
static id TRReplyToValue(NSString *s) {
    Class c = NSClassFromString(@"YTICommentReplyDialogRenderer");
    objc_property_t pr = c ? class_getProperty(c, "replyToText") : NULL;
    const char *attrs = pr ? property_getAttributes(pr) : NULL;
    if (!attrs || strstr(attrs, "NSString")) return s;
    return TRSimpleText(s);
}


// description text with tappable timestamps (0:42, 1:02:03): runs carrying a watch endpoint that seeks there
static NSDictionary *TRDescriptionRuns(NSString *text, NSString *vid) {
    if (![text length]) return nil;
    if (![vid length] || majorVersion() < 12) return TRSimpleText(text);
    static NSRegularExpression *re = nil;
    if (!re) re = [[NSRegularExpression alloc] initWithPattern:@"(?<![\\d:])(?:(\\d{1,2}):)?(\\d{1,2}):(\\d{2})(?![\\d:])" options:0 error:nil];
    NSMutableArray *runs = [NSMutableArray array];
    __block NSUInteger last = 0;
    [re enumerateMatchesInString:text options:0 range:NSMakeRange(0, [text length]) usingBlock:^(NSTextCheckingResult *m, NSMatchingFlags f, BOOL *stop) {
        NSRange r = m.range;
        int h = [m rangeAtIndex:1].location != NSNotFound ? [[text substringWithRange:[m rangeAtIndex:1]] intValue] : 0;
        int mi = [[text substringWithRange:[m rangeAtIndex:2]] intValue];
        int se = [[text substringWithRange:[m rangeAtIndex:3]] intValue];
        if (se > 59 || mi > 59) return;
        if (r.location > last) [runs addObject:@{ @"text": [text substringWithRange:NSMakeRange(last, r.location - last)] }];
        [runs addObject:@{ @"text": [text substringWithRange:r],
            @"navigationEndpoint": @{ @"watchEndpoint": @{ @"videoId": vid, @"startTimeSeconds": @(h * 3600 + mi * 60 + se) } } }];
        last = r.location + r.length;
    }];
    if (last < [text length]) [runs addObject:@{ @"text": [text substringFromIndex:last] }];
    return [runs count] ? @{ @"runs": runs } : TRSimpleText(text);
}

static id TRFindKey(id n, NSString *key, int depth);
static NSString *TRTextOf(id t) { // {simpleText} | {runs:[{text}]} | {content} | NSString
    if ([t isKindOfClass:[NSString class]]) return t;
    if (![t isKindOfClass:[NSDictionary class]]) return nil;
    if ([t[@"simpleText"] isKindOfClass:[NSString class]]) return t[@"simpleText"];
    if ([t[@"content"] isKindOfClass:[NSString class]]) return t[@"content"];
    NSMutableString *m = [NSMutableString string];
    for (id r in ([t[@"runs"] isKindOfClass:[NSArray class]] ? t[@"runs"] : @[]))
        if ([r[@"text"] isKindOfClass:[NSString class]]) [m appendString:r[@"text"]];
    return [m length] ? m : nil;
}


// v11+ apps draw subscribeButtonRenderer; the web only has buttonRenderer / view-model buttons now

// channels the signed-in user subscribes to (from the guide), so every subscribe button shows the right state
static NSMutableSet *gTRSubs = nil;
static NSTimeInterval gTRSubsAt = 0;
static BOOL gTRSubsBusy = NO;
static void TRPostInnerTube(NSString *endpoint, NSDictionary *body, void (^cb)(NSDictionary *json, NSInteger code, NSError *err));
static void TRCollectKey(id n, NSString *key, NSMutableArray *out, int depth);
static NSString *gTRMyChannel = nil;
BOOL gTRHeaderIsOwn = NO; // the channel page being shown is the signed-in account's own (channelheader.x hides the subscribe switch)
NSString *gTRProfileName = nil, *gTRProfilePhoto = nil, *gTRProfileHandle = nil; // the YouTube (channel) identity, set from the profile request (myprofile.x)
static BOOL TRIsOwnChannel(NSString *cid) {
    return [cid length] && [gTRMyChannel isEqualToString:cid];
}
static BOOL TRIsSubscribed(NSString *cid) {
    if (![cid length]) return NO;
    @synchronized ([NSProcessInfo processInfo]) { return [gTRSubs containsObject:cid]; }
}
static NSString *TRRendererSummary(id n);
static void TRRefreshSubs(void) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (gTRSubsBusy || (gTRSubs && now - gTRSubsAt < 90)) return;
    gTRSubsBusy = YES;
    TRPostInnerTube(@"guide", @{}, ^(NSDictionary *gj, NSInteger gc, NSError *ge) {
        @try {
            if (gj && gc < 400) {
                NSMutableArray *entries = [NSMutableArray array];
                TRCollectKey(gj, @"guideEntryRenderer", entries, 0);
                NSMutableSet *set = [NSMutableSet set];
                for (id en in entries) {
                    NSString *cid = [en isKindOfClass:[NSDictionary class]] ? TRDig(en, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]) : nil;
                    if ([cid hasPrefix:@"UC"]) [set addObject:cid];
                }
                @synchronized ([NSProcessInfo processInfo]) { [gTRSubs release]; gTRSubs = [set retain]; }
                gTRSubsAt = [NSDate timeIntervalSinceReferenceDate];
                NSLog(@"[TubeReplacer] subscriptions known: %lu", (unsigned long)[set count]);
            }
        } @catch (NSException *e) {}
        gTRSubsBusy = NO;
    });
    static NSTimeInterval lastMenu = 0;
    NSTimeInterval nowM = [NSDate timeIntervalSinceReferenceDate];
    BOOL needId = !gTRMyChannel || ![gTRProfileName length] || ![gTRProfilePhoto length];
    if (needId && nowM - lastMenu > 4) { lastMenu = nowM; TRPostInnerTube(@"account/account_menu", @{}, ^(NSDictionary *aj, NSInteger ac, NSError *ae) {
        @try {
            NSMutableArray *links = [NSMutableArray array];
            if (aj && ac < 400) TRCollectKey(aj, @"compactLinkRenderer", links, 0);
            for (id l in links) {
                NSString *cid = [l isKindOfClass:[NSDictionary class]] ? TRDig(l, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]) : nil;
                if ([cid hasPrefix:@"UC"]) { gTRMyChannel = [cid copy]; break; }
            }
            if (!gTRMyChannel && aj && ac < 400) {
                // the current menu keeps the channel link elsewhere: the first channel id in it is the account's own
                NSMutableArray *ids = [NSMutableArray array];
                TRCollectKey(aj, @"browseId", ids, 0);
                for (id i in ids) if ([i isKindOfClass:[NSString class]] && [i hasPrefix:@"UC"] && [i length] > 20) { gTRMyChannel = [i copy]; break; }
            }
            if (aj && ac < 400) {
                // the YouTube identity (channel name + photo) of the signed-in account
                id an = TRFindKey(aj, @"accountName", 0), ap = TRFindKey(aj, @"accountPhoto", 0);
                NSString *nm = TRTextOf(an);
                NSArray *th = [ap isKindOfClass:[NSDictionary class]] ? ap[@"thumbnails"] : nil;
                NSString *pu = [th isKindOfClass:[NSArray class]] && [th count] ? th[0][@"url"] : nil;
                if ([nm length]) gTRProfileName = [nm copy];
                if ([pu length]) gTRProfilePhoto = [pu copy];
                id hh = TRFindKey(aj, @"channelHandle", 0);
                NSString *hs = TRTextOf(hh);
                if ([hs length] && !gTRProfileHandle) gTRProfileHandle = [hs copy];
                NSLog(@"[TubeReplacer] account menu identity: name=%@ photo=%@ handle=%@", nm ?: @"-", [pu length] ? @"yes" : @"no", hs ?: @"-");
                if (![nm length]) {
                    NSLog(@"[TubeReplacer] account menu: no identity in the reply (top keys: %@) renderers: %@", [[aj allKeys] componentsJoinedByString:@","], TRRendererSummary(aj));
                    @try { NSData *jd = [NSJSONSerialization dataWithJSONObject:aj options:0 error:nil]; NSString *js = jd ? [[[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] autorelease] : nil;
                      NSMutableString *t = [NSMutableString stringWithString:js ?: @""]; NSRange vr = [t rangeOfString:@"\"visitorData\":\""]; if (vr.location != NSNotFound) { NSRange e = [t rangeOfString:@"\"" options:0 range:NSMakeRange(NSMaxRange(vr), [t length]-NSMaxRange(vr))]; if (e.location != NSNotFound) [t replaceCharactersInRange:NSMakeRange(NSMaxRange(vr), e.location-NSMaxRange(vr)) withString:@"-"]; }
                      NSLog(@"[TubeReplacer] account menu reply: %@", [t length] > 2500 ? [t substringToIndex:2500] : t); } @catch (NSException *x) {}
                }
            }
            NSLog(@"[TubeReplacer] own channel: %@ (account menu http=%ld)", gTRMyChannel ?: @"unknown", (long)ac);
            { NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
              if ([gTRProfileName length]) [ud setObject:gTRProfileName forKey:@"TRIdName"];
              if ([gTRProfilePhoto length]) [ud setObject:gTRProfilePhoto forKey:@"TRIdPhoto"];
              if ([gTRMyChannel length]) [ud setObject:gTRMyChannel forKey:@"TRIdChannel"]; }
        } @catch (NSException *e) {}
    }); }
}
// myprofile.x hands over the account's YouTube identity (name, @handle, photo); the channel id is resolved from the handle
void TRNoteProfile(NSString *name, NSString *handle, NSString *photo) {
    if ([name length]) gTRProfileName = [name copy];
    if ([photo length]) gTRProfilePhoto = [photo copy];
    if ([handle length]) gTRProfileHandle = [handle copy];
    if (gTRMyChannel || ![handle length] || [handle isEqualToString:@"1"]) return;
    NSString *h = [handle hasPrefix:@"@"] ? handle : [@"@" stringByAppendingString:handle];
    TRPostInnerTube(@"navigation/resolve_url", @{ @"url": [@"https://www.youtube.com/" stringByAppendingString:h] }, ^(NSDictionary *rj, NSInteger rc, NSError *re) {
        NSString *cid = rj ? TRDig(rj, @[@"endpoint", @"browseEndpoint", @"browseId"]) : nil;
        if ([cid hasPrefix:@"UC"]) gTRMyChannel = [cid copy];
        NSLog(@"[TubeReplacer] own channel from handle %@: %@ (http=%ld)", h, gTRMyChannel ?: @"unknown", (long)rc);
    });
}
// Notification bell: the app's subscribe switch draws it from the notification preference button. v12+ has the three-state button
// (subscriptionNotificationToggleButtonRenderer: YTIIcon 270 ringing = all, 269 normal = personalized, 200 muted = none), v10/v11 a two-state toggle.
// The params of the modify-preference calls only come from the web, so remember them per channel as the responses pass by.
// gTRBells: channelId -> @{ @"all": params, @"pers": params, @"none": params, @"cur": @"all"|@"pers"|@"none" }
static NSMutableDictionary *gTRBells = nil;
static void TRRememberBell(NSString *cid, NSString *all, NSString *pers, NSString *none, NSString *cur) {
    if (![cid length] || ![all length] || ![pers length]) return;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithObjectsAndKeys:all, @"all", pers, @"pers", nil];
    if ([none length]) d[@"none"] = none;
    d[@"cur"] = [cur length] ? cur : @"pers";
    @synchronized ([NSNumber class]) { if (!gTRBells) gTRBells = [[NSMutableDictionary alloc] init]; gTRBells[cid] = d; }
}
static NSString *TRBellKindOfIcon(NSString *icon) {
    if ([icon isEqualToString:@"NOTIFICATIONS_ACTIVE"]) return @"all";
    if ([icon isEqualToString:@"NOTIFICATIONS_NONE"]) return @"pers";
    if ([icon isEqualToString:@"NOTIFICATIONS_OFF"]) return @"none";
    return nil;
}
// The toggle button (known to draw on every version) cycles the three states: each state's button points at the next state's
// params; the modify answer (newToggleButton) swaps in the renderer of the state that was just set.
static NSString *TRBellNext(NSString *kind, NSDictionary *bell) {
    if ([kind isEqualToString:@"pers"]) return @"all";
    if ([kind isEqualToString:@"all"]) return [bell[@"none"] length] ? @"none" : @"pers";
    return @"pers";
}
static NSDictionary *TRBellToggleFor(NSDictionary *bell, NSString *kind) {
    int (^icon)(NSString *) = ^int(NSString *k) { return [k isEqualToString:@"all"] ? 126 : ([k isEqualToString:@"none"] ? 223 : 125); };
    NSString *nx = TRBellNext(kind, bell);
    NSDictionary *ep = @{ @"modifyChannelNotificationPreferenceEndpoint": @{ @"params": bell[nx] ?: @"" } };
    return @{ @"toggleButtonRenderer": @{ @"isToggled": @NO, @"isDisabled": @NO,
        @"defaultIcon": @{ @"iconType": @(icon(kind)) }, @"toggledIcon": @{ @"iconType": @(icon(nx)) },
        @"defaultServiceEndpoint": ep, @"toggledServiceEndpoint": ep,
        @"defaultTooltip": @"Notifications", @"toggledTooltip": @"Notifications" } };
}
static NSString *TRVMText(id v);
static void TRScanBells(NSDictionary *j) {
    if (![j isKindOfClass:[NSDictionary class]]) return;
    @try {
        NSMutableArray *sbs = [NSMutableArray array];
        TRCollectKey(j, @"subscribeButtonRenderer", sbs, 0);
        for (id sb in sbs) {
            if (![sb isKindOfClass:[NSDictionary class]]) continue;
            NSString *cid = sb[@"channelId"];
            NSDictionary *tg = TRDig(sb, @[@"notificationPreferenceButton", @"subscriptionNotificationToggleButtonRenderer"]);
            NSArray *states = tg[@"states"];
            {   // the newer form: each state opens a menu (menuPopupRenderer) whose items set All / Personalized / None
                NSMutableArray *mis = [NSMutableArray array];
                TRCollectKey(sb[@"notificationPreferenceButton"] ?: @{}, @"menuServiceItemRenderer", mis, 0);
                NSMutableDictionary *mp = [NSMutableDictionary dictionary];
                for (id mi in mis) {
                    if (![mi isKindOfClass:[NSDictionary class]]) continue;
                    NSString *p = TRDig(mi, @[@"serviceEndpoint", @"modifyChannelNotificationPreferenceEndpoint", @"params"]);
                    NSString *kind = TRBellKindOfIcon(TRDig(mi, @[@"icon", @"iconType"]));
                    if (!kind) { NSString *t = [TRTextOf(mi[@"text"]) lowercaseString]; if ([t hasPrefix:@"all"]) kind = @"all"; else if ([t hasPrefix:@"personal"]) kind = @"pers"; else if ([t hasPrefix:@"none"]) kind = @"none"; }
                    if (kind && [p length]) mp[kind] = p;
                }
                if (mp[@"all"] && mp[@"pers"] && [cid length]) {
                    NSString *cur = nil;
                    if ([states isKindOfClass:[NSArray class]]) for (id st in states) if ([st isKindOfClass:[NSDictionary class]] && [[st[@"stateId"] description] isEqual:[tg[@"currentStateId"] description]])
                        cur = TRBellKindOfIcon(TRDig(st, @[@"state", @"buttonRenderer", @"icon", @"iconType"]));
                    TRRememberBell(cid, mp[@"all"], mp[@"pers"], mp[@"none"], cur);
                    continue;
                }
            }
            if (![states isKindOfClass:[NSArray class]]) continue;
            // every state's button leads to the next state: the params that set state X are on the state whose next id is X
            NSMutableDictionary *byId = [NSMutableDictionary dictionary], *params = [NSMutableDictionary dictionary];
            for (id st in states) if ([st isKindOfClass:[NSDictionary class]] && st[@"stateId"]) byId[[st[@"stateId"] description]] = st;
            for (id st in states) {
                if (![st isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *tgt = byId[[st[@"nextStateId"] description]];
                NSString *kind = TRBellKindOfIcon(TRDig(tgt, @[@"state", @"buttonRenderer", @"icon", @"iconType"]));
                NSString *p = TRDig(st, @[@"state", @"buttonRenderer", @"serviceEndpoint", @"modifyChannelNotificationPreferenceEndpoint", @"params"]);
                if (kind && [p length]) params[kind] = p;
            }
            NSDictionary *curSt = byId[[tg[@"currentStateId"] description]];
            NSString *cur = TRBellKindOfIcon(TRDig(curSt, @[@"state", @"buttonRenderer", @"icon", @"iconType"]));
            TRRememberBell(cid, params[@"all"], params[@"pers"], params[@"none"], cur);
        }
        // the web's newer subscribe button (subscribeButtonViewModel) keeps the three choices in the sheet it opens:
        // listItemViewModels with a modifyChannelNotificationPreferenceEndpoint each, told apart by their icon or title
        NSMutableArray *vms = [NSMutableArray array];
        TRCollectKey(j, @"subscribeButtonViewModel", vms, 0);
        for (id vm in vms) {
            if (![vm isKindOfClass:[NSDictionary class]]) continue;
            id cids = TRFindKey(vm, @"channelIds", 0);
            NSString *cid = [cids isKindOfClass:[NSArray class]] && [cids count] ? [cids[0] description] : nil;
            if (![cid hasPrefix:@"UC"]) { id c2 = TRFindKey(vm, @"channelId", 0); cid = [c2 isKindOfClass:[NSString class]] ? c2 : nil; }
            if (![cid hasPrefix:@"UC"]) continue;
            NSMutableArray *items = [NSMutableArray array];
            TRCollectKey(vm, @"listItemViewModel", items, 0);
            NSMutableDictionary *params = [NSMutableDictionary dictionary]; NSString *cur = nil;
            for (id it in items) {
                if (![it isKindOfClass:[NSDictionary class]]) continue;
                id mod = TRFindKey(it, @"modifyChannelNotificationPreferenceEndpoint", 0);
                NSString *p = [mod isKindOfClass:[NSDictionary class]] ? mod[@"params"] : nil;
                if (![p length]) continue;
                id img = TRFindKey(it, @"imageName", 0);
                NSString *kind = [img isKindOfClass:[NSString class]] ? TRBellKindOfIcon(img) : nil;
                if (!kind) {
                    NSString *t = [[TRVMText(it[@"title"]) ?: @"" lowercaseString] copy];
                    if ([t hasPrefix:@"all"]) kind = @"all"; else if ([t hasPrefix:@"personal"]) kind = @"pers"; else if ([t hasPrefix:@"none"]) kind = @"none";
                    [t release];
                }
                if (!kind) continue;
                params[kind] = p;
                if ([it[@"isSelected"] boolValue]) cur = kind;
            }
            if (params[@"all"] && params[@"pers"]) {
                TRRememberBell(cid, params[@"all"], params[@"pers"], params[@"none"], cur);
                NSLog(@"[TubeReplacer] bell: %@ from the subscribe view model (now %@)", cid, cur ?: @"personalized");
            }
        }
    } @catch (NSException *e) {}
}
// The channel page itself carries no notification preference commands (the web loads them lazily), but a search result for the
// channel does (classic subscribeButtonRenderer): look the channel up by name, TRScanBells picks the bell out of the answer.
// The bells' params come from the account's channel list (FEchannels: every subscription with its subscribe button and
// notification menu). Searching for the channel id instead put the ids into the account's search history.
static void TRFetchBellsFromSubscriptions(void (^done)(void)) {
    static NSTimeInterval last = 0; static NSMutableArray *waiting = nil; static BOOL running = NO;
    void (^d)(void) = done ? [[done copy] autorelease] : nil;
    @synchronized ([NSNumber class]) {
        if (!waiting) waiting = [[NSMutableArray alloc] init];
        if (!running && [NSDate timeIntervalSinceReferenceDate] - last < 300) { if (d) dispatch_async(dispatch_get_global_queue(0, 0), d); return; }
        if (d) [waiting addObject:d];
        if (running) return;
        running = YES;
    }
    __block void (^page)(NSDictionary *, int) = nil;
    void (^finish)(void) = ^{
        NSArray *w; @synchronized ([NSNumber class]) { running = NO; last = [NSDate timeIntervalSinceReferenceDate]; w = [[waiting copy] autorelease]; [waiting removeAllObjects]; }
        NSLog(@"[TubeReplacer] bells: %lu channel(s) known from the subscriptions list", (unsigned long)[gTRBells count]);
        for (void (^b)(void) in w) b();
    };
    page = [^(NSDictionary *body, int n) {
        TRPostInnerTube(@"browse", body, ^(NSDictionary *j, NSInteger c, NSError *e) {
            id tok = nil;
            @try { id cc = TRFindKey(TRDig(j ?: @{}, @[@"onResponseReceivedActions"]) ?: j ?: @{}, @"continuationCommand", 0); if ([cc isKindOfClass:[NSDictionary class]]) tok = cc[@"token"]; } @catch (NSException *x) {}
            if ([tok isKindOfClass:[NSString class]] && [tok length] && n < 8) page(@{ @"continuation": tok }, n + 1);
            else { [page release]; page = nil; finish(); }
        });
    } copy];
    page(@{ @"browseId": @"FEchannels" }, 0);
}
static void TRFetchBellSync(NSString *cid, NSString *title) { // fire and forget: the bell shows from the next visit on (blocking the bridge threads here crashed the header build)
    if (![cid length]) return;
    static NSMutableSet *inflight = nil;
    @synchronized ([NSNumber class]) {
        if (!inflight) inflight = [[NSMutableSet alloc] init];
        if ([inflight containsObject:cid] || gTRBells[cid]) return;
        [inflight addObject:cid];
    }
    TRFetchBellsFromSubscriptions(^{
        BOOL got; @synchronized ([NSNumber class]) { got = gTRBells[cid] != nil; [inflight removeObject:cid]; }
        NSLog(@"[TubeReplacer] bell lookup for %@ via the subscriptions list: found=%d", cid, got);
    });
}
static void TRSetBellCur(NSString *cid, NSString *cur) {
    if (![cid length] || ![cur length]) return;
    @synchronized ([NSNumber class]) { NSMutableDictionary *d = [[gTRBells[cid] mutableCopy] autorelease]; if (d) { d[@"cur"] = cur; gTRBells[cid] = d; } }
}
// the watch page carries the signed-in user's subscription state for its channel (the guide list can miss channels)
static void TRNoteSubscribedFromPage(NSDictionary *r, NSString *cid) {
    if (![cid length]) return;
    @try {
        NSMutableArray *sse = [NSMutableArray array];
        TRCollectKey(r, @"subscriptionStateEntity", sse, 0);
        for (id se in sse) if ([se isKindOfClass:[NSDictionary class]] && [se[@"subscribed"] respondsToSelector:@selector(boolValue)] && [se[@"subscribed"] boolValue]) {
            @synchronized ([NSProcessInfo processInfo]) { if (!gTRSubs) gTRSubs = [[NSMutableSet alloc] init]; [gTRSubs addObject:cid]; }
            break;
        }
    } @catch (NSException *e) {}
}
static void TRPrepareBell(NSString *cid, NSString *title) {
    if (![cid length] || TRIsOwnChannel(cid)) return;
    if (!TRIsSubscribed(cid)) { NSLog(@"[TubeReplacer] bell: %@ is not a subscription, no bell", cid); return; }
    BOOL have; @synchronized ([NSNumber class]) { have = gTRBells[cid] != nil; }
    if (!have) TRFetchBellSync(cid, title);
}
// LikeStatus enum of the apps' protos (unset reads as LIKE): LIKE 0, DISLIKE 1, INDIFFERENT 2
// The classic share icon (48) is drawn black whatever the page colours; 13.3x+ also has the "Excalibur" share icon (313), which follows them.
static BOOL TRWantsPills(void);
// 16.x - 17.32: the layout before the pills (buttons under the title, then the channel row, then the comments teaser)
static BOOL TRPrePillEra(void) {
    static int c = -1;
    if (c < 0) {
        NSArray *p = [version() componentsSeparatedByString:@"."];
        int maj = [p count] ? [p[0] intValue] : 0, mn = [p count] > 1 ? [p[1] intValue] : 0;
        c = (maj == 16 || (maj == 17 && mn < 33)) ? 1 : 0;
    }
    return c == 1;
}
extern NSString *version(void);
static int TRShareIconType(void) {
    int maj = majorVersion(), min = 0;
    NSArray *parts = [version() componentsSeparatedByString:@"."];
    if ([parts count] > 1) min = [parts[1] intValue];
    if (maj >= 14 || (maj == 13 && min >= 30)) return 313;
    return 48;
}
// 16.x+ draw a second, outlined icon set (-[YTIIcon newIconImageWithColor:]) for some icon types only; the older types fall back to
// the 15.x images (MY_CHANNEL, UPLOADS, NOTIFICATIONS_INBOX, IOS_SHARE ...). These are the types the outlined set has (same on 17.15 - 19.x).
static int TRIconNamed(NSArray *names, int fallback, NSString *what);
static int TRModernIcon(NSString *name, int modern, int old) {
    if (majorVersion() < 16) return old;
    return TRIconNamed(@[name], modern, name);
}
static int TRWatchShareIcon(void) { return majorVersion() >= 16 ? TRModernIcon(@"SHARE_ARROW", 100, 313) : TRShareIconType(); }
// 13.3x+ builds the mosaic URL with NSURLComponents (adds sigh as a query item), so a query already on the base URL
// is kept; the older apps glue "?sigh=" on, which needs the query moved into the signature (TRFixStoryboardSpec)
static BOOL TRStoryboardUsesComponents(void) { return TRShareIconType() == 313; }
static NSNumber *TRLikeStatusNum(NSString *st) { return [st isEqualToString:@"LIKE"] ? @0 : ([st isEqualToString:@"DISLIKE"] ? @1 : @2); }
static NSDictionary *TRSubscribeButtonFor(NSString *cid, BOOL subscribed) {
    if (![cid length] || TRIsOwnChannel(cid)) return nil; // no subscribe button on your own channel
    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithDictionary:@{
        @"channelId": cid, @"enabled": @YES, @"subscribed": @(subscribed || TRIsSubscribed(cid)), @"type": @"FREE", @"showPreferences": @NO,
        @"buttonText": @{ @"runs": @[ @{ @"text": @"Subscribe" } ] },
        @"subscribedButtonText": @{ @"runs": @[ @{ @"text": @"Subscribed" } ] },
        @"unsubscribedButtonText": @{ @"runs": @[ @{ @"text": @"Subscribe" } ] },
        @"unsubscribeButtonText": @{ @"runs": @[ @{ @"text": @"Unsubscribe" } ] },
        // the app picks subscribe/unsubscribe out of this list
        @"serviceEndpoints": @[ @{ @"subscribeEndpoint": @{ @"channelIds": @[cid] } },
                                @{ @"unsubscribeEndpoint": @{ @"channelIds": @[cid] } } ] }];
    NSDictionary *bell = nil; @synchronized ([NSNumber class]) { bell = gTRBells[cid]; }
    if (!bell && majorVersion() >= 12 && (subscribed || TRIsSubscribed(cid))) {
        // the web's preference params are not known yet (looked up in the background): the bell still shows, its taps carry
        // "trbell:<channel>:<state>" and the bridge looks the real params up when one is tapped
        bell = @{ @"all": [NSString stringWithFormat:@"trbell:%@:all", cid], @"pers": [NSString stringWithFormat:@"trbell:%@:pers", cid],
                  @"none": [NSString stringWithFormat:@"trbell:%@:none", cid], @"cur": @"pers" };
        TRPrepareBell(cid, nil);
    }
    if (bell && (subscribed || TRIsSubscribed(cid))) {
        b[@"showPreferences"] = @YES;
        b[@"notificationPreferenceToggleButton"] = TRBellToggleFor(bell, bell[@"cur"] ?: @"pers");
    }
    // 11.x+ draws its switch in the newer look for style type 4 (10.x has no such style)
    return @{ @"subscribeButtonRenderer": b };
}

// Dislike count from the Return YouTube Dislike API (the web no longer exposes it).
static NSString *TRFormatShortCount(long long n) {
    if (n < 1000) return [NSString stringWithFormat:@"%lld", n];
    double v; NSString *suf;
    if (n < 1000000) { v = n / 1000.0; suf = @"K"; } else if (n < 1000000000LL) { v = n / 1000000.0; suf = @"M"; } else { v = n / 1000000000.0; suf = @"B"; }
    NSString *f = v < 10 ? [NSString stringWithFormat:@"%.1f", v] : [NSString stringWithFormat:@"%.0f", v];
    if ([f hasSuffix:@".0"]) f = [f substringToIndex:[f length] - 2];
    return [f stringByAppendingString:suf];
}
static NSMutableDictionary *TRRYDLikesCache(void) { static NSMutableDictionary *d = nil; if (!d) d = [[NSMutableDictionary alloc] init]; return d; }
static NSString *TRRYDDislikeText(NSString *vid);
// the like count Return YouTube Dislike reports with the dislikes (fetched together)
static NSString *TRRYDLikeText(NSString *vid) {
    if (![vid length]) return nil;
    TRRYDDislikeText(vid);
    @synchronized ([NSProcessInfo processInfo]) { return [[TRRYDLikesCache()[vid] retain] autorelease]; }
}
static NSString *TRRYDDislikeText(NSString *vid) {
    if (![vid length]) return nil;
    static NSMutableDictionary *cache = nil;
    @synchronized ([NSProcessInfo processInfo]) {
        if (!cache) cache = [[NSMutableDictionary alloc] init];
        if (cache[vid]) return [cache[vid] length] ? cache[vid] : nil;
    }
    NSString *res = @"";
    @try {
        NSURLRequest *rq = [NSURLRequest requestWithURL:[NSURL URLWithString:[@"https://returnyoutubedislikeapi.com/votes?videoId=" stringByAppendingString:vid]] cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:4];
        NSURLResponse *resp = nil; NSError *err = nil;
        NSData *dt = [NSURLConnection sendSynchronousRequest:rq returningResponse:&resp error:&err];
        id j = [dt length] ? [NSJSONSerialization JSONObjectWithData:dt options:0 error:nil] : nil;
        id dl = [j isKindOfClass:[NSDictionary class]] ? j[@"dislikes"] : nil;
        if ([dl respondsToSelector:@selector(longLongValue)]) res = TRFormatShortCount([dl longLongValue]);
        id lk = [j isKindOfClass:[NSDictionary class]] ? j[@"likes"] : nil;
        if ([lk respondsToSelector:@selector(longLongValue)]) @synchronized ([NSProcessInfo processInfo]) { TRRYDLikesCache()[vid] = TRFormatShortCount([lk longLongValue]); }
        NSLog(@"[TubeReplacer] RYD %@ -> %@ err=%@", vid, res, err);
        if (!dt) return nil; // network failure: do not cache
    } @catch (NSException *e) {}
    @synchronized ([NSProcessInfo processInfo]) { cache[vid] = res; }
    return [res length] ? res : nil;
}
// channel lists: the v11-v13 look (style type 4); the header and watch page keep the classic button
static NSDictionary *TRSubscribeButtonNewLook(NSString *cid) {
    // exactly what the channel header uses: the plain renderer without the FREE type or a style
    NSDictionary *sb = TRSubscribeButtonFor(cid, NO);
    if (!sb) return nil;
    NSMutableDictionary *b = [[sb[@"subscribeButtonRenderer"] mutableCopy] autorelease];
    [b removeObjectForKey:@"type"];
    return @{ @"subscribeButtonRenderer": b };
}
// the Channels tab of a channel page: the v11-13 subscribe button (the red SUBSCRIBE text the video owner row and the channel header use,
// switch style 3), not the plain list button. Style type 9 is our own marker: the SwitchLook hook below turns it into that look.
static id TRSwitchLookTree(id n, int depth) {
    if (depth > 12) return n;
    if ([n isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        for (NSString *k in n) {
            id v = n[k];
            if ([k isEqualToString:@"compactChannelRenderer"] && [v isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *c = [NSMutableDictionary dictionaryWithDictionary:v];
                NSMutableDictionary *sb = [NSMutableDictionary dictionaryWithDictionary:TRDig(c, @[@"subscribeButton", @"subscribeButtonRenderer"]) ?: @{}];
                if ([sb count]) {
                    sb[@"style"] = @{ @"styleType": @9 };
                    c[@"subscribeButton"] = @{ @"subscribeButtonRenderer": sb };
                }
                m[k] = c;
            } else m[k] = TRSwitchLookTree(v, depth + 1);
        }
        return m;
    }
    if ([n isKindOfClass:[NSArray class]]) {
        NSMutableArray *o = [NSMutableArray array];
        for (id v in n) [o addObject:TRSwitchLookTree(v, depth + 1)];
        return o;
    }
    return n;
}
static NSArray *TRImageSources(id sources) {
    NSMutableArray *a = [NSMutableArray array];
    for (NSDictionary *x in ([sources isKindOfClass:[NSArray class]] ? sources : @[]))
        if ([x[@"url"] isKindOfClass:[NSString class]]) [a addObject:@{ @"url": x[@"url"], @"width": x[@"width"] ?: @0, @"height": x[@"height"] ?: @0 }];
    return a;
}

// the web's short ages ("19y ago", "3mo ago") as the apps wrote them ("19 years ago")
static NSString *TRLongAge(NSString *a) {
    if (![a length]) return a;
    static NSRegularExpression *re = nil;
    if (!re) re = [[NSRegularExpression alloc] initWithPattern:@"^(\\d+)\\s*(y|yr|yrs|mo|mos|w|wk|wks|d|h|hr|hrs|m|min|mins|s|sec|secs) ago$" options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:a options:0 range:NSMakeRange(0, [a length])];
    if (!m) return a;
    int n = [[a substringWithRange:[m rangeAtIndex:1]] intValue];
    NSString *u = [[a substringWithRange:[m rangeAtIndex:2]] lowercaseString], *w = nil;
    if ([u hasPrefix:@"y"]) w = @"year"; else if ([u hasPrefix:@"mo"]) w = @"month"; else if ([u hasPrefix:@"w"]) w = @"week";
    else if ([u hasPrefix:@"d"]) w = @"day"; else if ([u hasPrefix:@"h"]) w = @"hour"; else if ([u hasPrefix:@"m"]) w = @"minute"; else w = @"second";
    return [NSString stringWithFormat:@"%d %@%@ ago", n, w, n == 1 ? @"" : @"s"];
}
// "Title 3 minutes 1.2 million views 19 years ago" (the lockup's accessibility label) -> "1.2M views"
static NSString *TRViewsFromLabel(NSString *lab) {
    if (![lab length]) return nil;
    static NSRegularExpression *re = nil;
    if (!re) re = [[NSRegularExpression alloc] initWithPattern:@"([0-9][0-9,.]*)\\s*(thousand|million|billion|K|M|B)?\\s+views" options:NSRegularExpressionCaseInsensitive error:nil];
    NSArray *ms = [re matchesInString:lab options:0 range:NSMakeRange(0, [lab length])];
    NSTextCheckingResult *m = [ms lastObject];
    if (!m) return nil;
    NSString *num = [lab substringWithRange:[m rangeAtIndex:1]];
    NSString *mul = [m rangeAtIndex:2].location != NSNotFound ? [[lab substringWithRange:[m rangeAtIndex:2]] lowercaseString] : @"";
    NSString *suf = [mul hasPrefix:@"t"] || [mul isEqualToString:@"k"] ? @"K" : ([mul hasPrefix:@"m"] ? @"M" : ([mul hasPrefix:@"b"] ? @"B" : @""));
    if (![suf length]) { // a plain count: shorten it like the apps do
        double v = [[num stringByReplacingOccurrencesOfString:@"," withString:@""] doubleValue];
        if (v >= 1e9) { num = [NSString stringWithFormat:@"%.*f", v < 1e10 ? 1 : 0, v / 1e9]; suf = @"B"; }
        else if (v >= 1e6) { num = [NSString stringWithFormat:@"%.*f", v < 1e7 ? 1 : 0, v / 1e6]; suf = @"M"; }
        else if (v >= 1e3) { num = [NSString stringWithFormat:@"%.*f", v < 1e4 ? 1 : 0, v / 1e3]; suf = @"K"; }
        if ([num hasSuffix:@".0"]) num = [num substringToIndex:[num length] - 2];
    }
    return [NSString stringWithFormat:@"%@%@ views", num, suf];
}
// lockupViewModel (current web/mweb lists) -> compactVideoRenderer / compactPlaylistRenderer
static NSDictionary *TRFromLockup(NSDictionary *l) {
    NSString *cid = l[@"contentId"], *type = l[@"contentType"] ?: @"";
    if (![cid length]) return nil;
    NSString *title = TRTextOf(TRDig(l, @[@"metadata", @"lockupMetadataViewModel", @"title"]));
    NSArray *sources = TRDig(l, @[@"contentImage", @"thumbnailViewModel", @"image", @"sources"]);
    if (![sources isKindOfClass:[NSArray class]]) sources = TRDig(l, @[@"contentImage", @"collectionThumbnailViewModel", @"primaryThumbnail", @"thumbnailViewModel", @"image", @"sources"]);
    NSMutableArray *thumbs = [NSMutableArray array];
    for (NSDictionary *s in ([sources isKindOfClass:[NSArray class]] ? sources : @[]))
        if ([s[@"url"] isKindOfClass:[NSString class]]) [thumbs addObject:@{ @"url": s[@"url"], @"width": s[@"width"] ?: @0, @"height": s[@"height"] ?: @0 }];
    NSMutableArray *parts = [NSMutableArray array];
    for (NSDictionary *row in ([TRDig(l, @[@"metadata", @"lockupMetadataViewModel", @"metadata", @"contentMetadataViewModel", @"metadataRows"]) isKindOfClass:[NSArray class]] ? TRDig(l, @[@"metadata", @"lockupMetadataViewModel", @"metadata", @"contentMetadataViewModel", @"metadataRows"]) : @[]))
        for (NSDictionary *p in ([row[@"metadataParts"] isKindOfClass:[NSArray class]] ? row[@"metadataParts"] : @[])) {
            NSString *s = TRTextOf(p[@"text"]); if ([s length]) [parts addObject:s];
        }
    NSString *length = nil;
    NSArray *overlays = TRDig(l, @[@"contentImage", @"thumbnailViewModel", @"overlays"]);
    if (![overlays isKindOfClass:[NSArray class]]) overlays = TRDig(l, @[@"contentImage", @"collectionThumbnailViewModel", @"primaryThumbnail", @"thumbnailViewModel", @"overlays"]);
    for (NSDictionary *o in ([overlays isKindOfClass:[NSArray class]] ? overlays : @[])) {
        NSArray *badges = TRDig(o, @[@"thumbnailOverlayBadgeViewModel", @"thumbnailBadges"]);
        for (NSDictionary *b in ([badges isKindOfClass:[NSArray class]] ? badges : @[])) {
            NSString *s = TRTextOf(TRDig(b, @[@"thumbnailBadgeViewModel", @"text"]));
            if ([s length]) length = s;
        }
    }
    if (![length length]) {
        NSArray *bo = TRDig(l, @[@"contentImage", @"thumbnailViewModel", @"overlays"]);
        if (![bo isKindOfClass:[NSArray class]]) bo = @[];
        for (NSDictionary *o in bo) {
            NSArray *bb = TRDig(o, @[@"thumbnailBottomOverlayViewModel", @"badges"]);
            for (NSDictionary *b in ([bb isKindOfClass:[NSArray class]] ? bb : @[])) {
                NSString *s = TRTextOf(TRDig(b, @[@"thumbnailBadgeViewModel", @"text"]));
                if ([s length]) length = s;
            }
        }
    }
    // inside a channel the author part is missing, so classify the parts instead of trusting positions
    NSString *channel = nil, *views = nil, *when = nil;
    for (NSString *p in parts) {
        NSString *lp = [p lowercaseString];
        if (!views && ([lp rangeOfString:@"view"].location != NSNotFound || [lp rangeOfString:@"watching"].location != NSNotFound || [lp rangeOfString:@"waiting"].location != NSNotFound || [lp hasSuffix:@"subscribers"] || [lp hasSuffix:@"subscriber"])) views = p;
        else if (!when && ([lp rangeOfString:@" ago"].location != NSNotFound || [lp hasPrefix:@"streamed"] || [lp hasPrefix:@"premiered"] || [lp hasPrefix:@"updated"] || [lp hasPrefix:@"scheduled"] || [lp hasPrefix:@"live"])) when = p;
        else if (!channel && !views && !when) channel = p;
        else if (!channel) channel = p;
    }
    if ([type rangeOfString:@"CHANNEL"].location != NSNotFound) {
        NSMutableDictionary *c = [NSMutableDictionary dictionary];
        c[@"channelId"] = cid;
        if (title) { c[@"title"] = TRSimpleText(title); c[@"displayName"] = TRSimpleText(title); }
        NSArray *avs = TRDig(l, @[@"contentImage", @"decoratedAvatarViewModel", @"avatar", @"avatarViewModel", @"image", @"sources"]);
        if (![avs isKindOfClass:[NSArray class]]) avs = sources;
        if ([TRImageSources(avs) count]) c[@"thumbnail"] = @{ @"thumbnails": TRImageSources(avs) };
        if (views) c[@"subscriberCountText"] = TRSimpleText(views);
        c[@"navigationEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": cid } };
        { NSDictionary *csb = TRSubscribeButtonNewLook(cid); if (csb) c[@"subscribeButton"] = csb; else [c removeObjectForKey:@"subscribeButton"]; } // v11-13 style switch; none for your own channel
        return @{ @"compactChannelRenderer": c };
    }
    if ([type rangeOfString:@"PLAYLIST"].location != NSNotFound || [type rangeOfString:@"PODCAST"].location != NSNotFound) {
        NSMutableDictionary *p = [NSMutableDictionary dictionary];
        p[@"playlistId"] = cid;
        if (title) p[@"title"] = TRSimpleText(title);
        if ([thumbs count]) {
            p[@"thumbnail"] = @{ @"thumbnails": thumbs };
            p[@"thumbnailRenderer"] = @{ @"playlistVideoThumbnailRenderer": @{ @"thumbnail": @{ @"thumbnails": thumbs } } };
        }
        if (channel) p[@"shortBylineText"] = TRSimpleText(channel);
        if (length) { p[@"videoCountText"] = TRSimpleText(length); p[@"videoCountShortText"] = TRSimpleText(length); }
        p[@"navigationEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": [@"VL" stringByAppendingString:cid] } };
        return @{ @"compactPlaylistRenderer": p };
    }
    if ([type rangeOfString:@"VIDEO"].location == NSNotFound && [type length]) return nil;
    NSMutableDictionary *v = [NSMutableDictionary dictionary];
    v[@"videoId"] = cid;
    if (title) v[@"title"] = TRSimpleText(title);
    if ([thumbs count]) v[@"thumbnail"] = @{ @"thumbnails": thumbs };
    if (channel) {
        // the lockup keeps the channel's id in the avatar/name tap commands: put it on the byline like the old renderers had it
        NSString *chanId = nil;
        NSMutableArray *bids = [NSMutableArray array];
        TRCollectAll(TRDig(l, @[@"metadata"]), @"browseEndpoint", bids, 0);
        for (id be in bids) { NSString *b = [be isKindOfClass:[NSDictionary class]] ? be[@"browseId"] : nil; if ([b hasPrefix:@"UC"] && [b length] > 10) { chanId = b; break; } }
        if (chanId) {
            NSDictionary *by = @{ @"runs": @[ @{ @"text": channel, @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": chanId } } } ] };
            v[@"longBylineText"] = by; v[@"shortBylineText"] = by;
        } else { v[@"longBylineText"] = TRSimpleText(channel); v[@"shortBylineText"] = TRSimpleText(channel); }
    }
    if (!views) views = TRViewsFromLabel(TRDig(l, @[@"rendererContext", @"accessibilityContext", @"label"]));
    if (views) { v[@"viewCountText"] = TRSimpleText(views); v[@"shortViewCountText"] = TRSimpleText(views); }
    if (when) v[@"publishedTimeText"] = TRSimpleText(TRLongAge(when));
    {   // the channel's picture sits next to the title in the lockup metadata
        NSArray *cav = TRDig(l, @[@"metadata", @"lockupMetadataViewModel", @"image", @"decoratedAvatarViewModel", @"avatar", @"avatarViewModel", @"image", @"sources"]);
        if (![TRImageSources(cav) count]) cav = TRDig(l, @[@"metadata", @"lockupMetadataViewModel", @"image", @"avatarViewModel", @"image", @"sources"]);
        if ([TRImageSources(cav) count]) v[@"channelThumbnail"] = @{ @"thumbnails": TRImageSources(cav) };
    }
    if (length) {
        v[@"lengthText"] = TRSimpleText(length);
        // the cells draw the duration badge from the time-status overlay
        v[@"thumbnailOverlays"] = @[ @{ @"thumbnailOverlayTimeStatusRenderer": @{ @"text": TRSimpleText(length), @"style": @"DEFAULT" } } ];
    }
    // inside a playlist the tap command carries the playlist id and position: keep them, or /next
    // would be requested for the lone video instead of the playlist
    NSMutableDictionary *we = [NSMutableDictionary dictionaryWithObject:cid forKey:@"videoId"];
    NSDictionary *tapWE = TRDig(l, @[@"rendererContext", @"commandContext", @"onTap", @"innertubeCommand", @"watchEndpoint"]);
    if ([tapWE isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in @[@"playlistId", @"index", @"params", @"playerParams", @"startTimeSeconds"])
            if (tapWE[k]) we[k] = tapWE[k];
    }
    v[@"navigationEndpoint"] = @{ @"watchEndpoint": we };
    return @{ @"compactVideoRenderer": v };
}

// videoWithContextRenderer (mobile web) -> compactVideoRenderer
static NSDictionary *TRFromVideoWithContext(NSDictionary *r) {
    NSString *vid = r[@"videoId"];
    if (![vid length]) return nil;
    NSMutableDictionary *v = [NSMutableDictionary dictionary];
    v[@"videoId"] = vid;
    if (r[@"headline"]) v[@"title"] = r[@"headline"];
    if (r[@"thumbnail"]) v[@"thumbnail"] = r[@"thumbnail"];
    if (r[@"shortBylineText"]) { v[@"shortBylineText"] = r[@"shortBylineText"]; v[@"longBylineText"] = r[@"shortBylineText"]; }
    if (r[@"lengthText"]) v[@"lengthText"] = r[@"lengthText"];
    if (r[@"shortViewCountText"]) { v[@"viewCountText"] = r[@"shortViewCountText"]; v[@"shortViewCountText"] = r[@"shortViewCountText"]; }
    if (r[@"publishedTimeText"]) v[@"publishedTimeText"] = r[@"publishedTimeText"];
    return @{ @"compactVideoRenderer": v };
}

static NSString *TRContinuationToken(id element) { // continuationItemRenderer -> token
    return TRDig(element, @[@"continuationItemRenderer", @"continuationEndpoint", @"continuationCommand", @"token"]);
}

static id TRFix(id node);

// The apps only register cells for the "compact" renderers (checked in each binary's cell factory).
static NSString *TRCompactKeyFor(NSString *key) {
    static NSDictionary *m = nil;
    if (!m) m = [@{ @"videoRenderer": @"compactVideoRenderer", @"gridVideoRenderer": @"compactVideoRenderer",
                    @"channelRenderer": @"compactChannelRenderer", @"gridChannelRenderer": @"compactChannelRenderer",
                    @"playlistRenderer": @"compactPlaylistRenderer", @"gridPlaylistRenderer": @"compactPlaylistRenderer" } retain];
    return m[key];
}

// Fix an array of renderers; collects continuation tokens found in it.
static NSArray *TRFixArray(NSArray *in, NSString **token) {
    NSMutableArray *out = [NSMutableArray array];
    for (id e in in) {
        NSString *tk = TRContinuationToken(e);
        if (tk) { if (token) *token = tk; continue; }
        id f = TRFix(e);
        if ([f isKindOfClass:[NSDictionary class]] && [(NSDictionary *)f count] == 0) continue;
        // the apps draw compact renderers directly inside a section, not inside a grid
        NSDictionary *grid = [f isKindOfClass:[NSDictionary class]] ? f[@"gridRenderer"] : nil;
        if ([grid isKindOfClass:[NSDictionary class]] && [grid[@"items"] isKindOfClass:[NSArray class]]) {
            [out addObjectsFromArray:grid[@"items"]];
            NSArray *orig = TRDig(e, @[@"gridRenderer", @"items"]);
            for (id oi in ([orig isKindOfClass:[NSArray class]] ? orig : @[])) { NSString *t2 = TRContinuationToken(oi); if (t2 && token) *token = t2; }
            continue;
        }
        if (f) [out addObject:f];
    }
    return out;
}

static NSArray *TRContinuations(NSString *token) {
    return token ? @[ @{ @"nextContinuationData": @{ @"continuation": token } } ] : nil;
}

static NSDictionary *TRCommentToggle2(int icon, NSString *text, NSString *on, NSString *off, NSString *count);
// A web community post -> the apps' comment cell in its "post" layout (12.x/13.x: attachments + like/dislike/comments toolbar)
static NSDictionary *TRPostThread(NSDictionary *post);
// Live videos in feeds/search: the web marks them with a LIVE_NOW badge or a LIVE thumbnail badge (lockups); the apps draw
// the red LIVE label from the time-status overlay's LIVE style and the metadata badge.
static BOOL TRLooksLive(id o, int d) {
    if (d > 14 || !o) return NO;
    if ([o isKindOfClass:[NSString class]])
        return [o isEqualToString:@"BADGE_STYLE_TYPE_LIVE_NOW"] || [o isEqualToString:@"THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE"] || [o isEqualToString:@"LIVE"];
    if ([o isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in @[@"badges", @"thumbnailOverlays", @"thumbnailOverlayTimeStatusRenderer", @"metadataBadgeRenderer", @"style", @"badgeStyle",
                              @"contentImage", @"thumbnailViewModel", @"overlays", @"thumbnailOverlayBadgeViewModel", @"thumbnailBadges", @"thumbnailBadgeViewModel"])
            if (TRLooksLive(o[k], d + 1)) return YES;
        return NO;
    }
    if ([o isKindOfClass:[NSArray class]]) { for (id x in o) if (TRLooksLive(x, d + 1)) return YES; }
    return NO;
}
static void TRMarkLive(NSMutableDictionary *v) {
    v[@"thumbnailOverlays"] = @[ @{ @"thumbnailOverlayTimeStatusRenderer": @{ @"text": TRSimpleText(@"LIVE"), @"style": @"LIVE" } } ];
    v[@"badges"] = @[ @{ @"metadataBadgeRenderer": @{ @"style": @"BADGE_STYLE_TYPE_LIVE_NOW", @"label": @"LIVE" } }, @{ @"liveBadge": @{ @"label": TRSimpleText(@"LIVE") } } ];
    [v removeObjectForKey:@"lengthText"];
}
static id TRFixInner(id node);
static id TRFix(id node) {
    id r = TRFixInner(node);
    if (![r isKindOfClass:[NSDictionary class]] || ![node isKindOfClass:[NSDictionary class]] || [(NSDictionary *)r count] != 1) return r;
    NSString *k = [[(NSDictionary *)r allKeys] firstObject];
    if (![@[@"compactVideoRenderer", @"videoWithContextRenderer", @"gridVideoRenderer", @"videoRenderer"] containsObject:k]) return r;
    if (![r[k] isKindOfClass:[NSDictionary class]]) return r;
    NSDictionary *orig = [[(NSDictionary *)node allValues] firstObject];
    if (!TRLooksLive(orig, 0) && !TRLooksLive(r[k], 0)) return r;
    NSMutableDictionary *v = [[r[k] mutableCopy] autorelease];
    TRMarkLive(v);
    return @{ k: v };
}

static NSDictionary *TRShortsThumb(NSString *vid);
static NSDictionary *TRShortsCommand(NSString *vid);
static BOOL TRHasShorts(void);
// 15.30-17.x draw a Shorts shelf (tall cards side by side) from reelShelfRenderer; 18/19 have no cell for it
static int TRIconNamed(NSArray *names, int fallback, NSString *what);
static BOOL TRReelShelfOK(void) { return NSClassFromString(@"YTReelShelfCell") && NSClassFromString(@"YTIReelShelfRenderer") && NSClassFromString(@"YTIReelItemRenderer"); }
static NSDictionary *TRReelItemFromShort(NSDictionary *r) {
    if (![r isKindOfClass:[NSDictionary class]]) return nil;
    id cmd = TRFindKey(r, @"reelWatchEndpoint", 0);
    NSString *vid = [r[@"videoId"] isKindOfClass:[NSString class]] ? r[@"videoId"] : ([cmd isKindOfClass:[NSDictionary class]] ? cmd[@"videoId"] : nil);
    if (![vid isKindOfClass:[NSString class]] || ![vid length]) return nil;
    NSString *t = TRDig(r, @[@"overlayMetadata", @"primaryText", @"content"]);
    if (![t isKindOfClass:[NSString class]] || ![t length]) { id hl = r[@"headline"]; t = [hl isKindOfClass:[NSDictionary class]] ? (hl[@"simpleText"] ?: TRDig(hl, @[@"runs", @0, @"text"])) : nil; }
    NSString *views = TRDig(r, @[@"overlayMetadata", @"secondaryText", @"content"]);
    if (![views isKindOfClass:[NSString class]] || ![views length]) { id vc = r[@"viewCountText"]; views = [vc isKindOfClass:[NSDictionary class]] ? (vc[@"simpleText"] ?: TRDig(vc, @[@"runs", @0, @"text"])) : nil; }
    NSMutableDictionary *ri = [NSMutableDictionary dictionaryWithDictionary:@{ @"videoId": vid, @"headline": TRSimpleText([t isKindOfClass:[NSString class]] && [t length] ? t : @"Short"),
        @"thumbnail": TRShortsThumb(vid), @"navigationEndpoint": TRShortsCommand(vid) }];
    if ([views isKindOfClass:[NSString class]] && [views length]) ri[@"viewCountText"] = TRSimpleText(views);
    return @{ @"reelItemRenderer": ri };
}
static id TRFixInner(id node) {
    if ([node isKindOfClass:[NSArray class]]) return TRFixArray(node, NULL);
    if (![node isKindOfClass:[NSDictionary class]]) return node;
    NSDictionary *d = node;

    if (d[@"richItemRenderer"]) { id c = TRFix(TRDig(d, @[@"richItemRenderer", @"content"])); return c ?: @{}; }
    if (d[@"endScreenVideoRenderer"] && majorVersion() <= 12 && [d[@"endScreenVideoRenderer"] isKindOfClass:[NSDictionary class]]) {
        // v12's end screen cells stay grey with the web's sqp-signed thumbnail urls: give them the plain 16:9 one the grid cards use
        NSMutableDictionary *ev = [[d[@"endScreenVideoRenderer"] mutableCopy] autorelease];
        NSString *vid = ev[@"videoId"];
        if ([vid length]) ev[@"thumbnail"] = @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", vid], @"width": @320, @"height": @180 } ] };
        return @{ @"endScreenVideoRenderer": ev };
    }
    if (d[@"lockupViewModel"]) { id c = TRFromLockup(d[@"lockupViewModel"]); return c ?: @{}; }
    if (d[@"videoWithContextRenderer"]) { id c = TRFromVideoWithContext(d[@"videoWithContextRenderer"]); return c ?: @{}; }
    if (d[@"backstagePostThreadRenderer"] && majorVersion() >= 12) {
        NSDictionary *pp = TRDig(d, @[@"backstagePostThreadRenderer", @"post", @"backstagePostRenderer"]) ?: TRDig(d, @[@"backstagePostThreadRenderer", @"post", @"postRenderer"]);
        NSDictionary *t = [pp isKindOfClass:[NSDictionary class]] ? TRPostThread(pp) : nil;
        return t ?: @{};
    }
    if (d[@"backstagePostThreadRenderer"]) {
        // community post: the apps have no post cell, so show it as a text message
        NSDictionary *post = TRDig(d, @[@"backstagePostThreadRenderer", @"post", @"backstagePostRenderer"]) ?: TRDig(d, @[@"backstagePostThreadRenderer", @"post", @"postRenderer"]);
        if (![post isKindOfClass:[NSDictionary class]]) return @{};
        NSString *author = TRTextOf(post[@"authorText"]) ?: @"";
        NSString *when = TRTextOf(post[@"publishedTimeText"]) ?: @"";
        NSString *body = TRTextOf(post[@"contentText"]) ?: @"";
        NSString *likes = TRTextOf(post[@"voteCount"]) ?: @"";
        NSArray *pimgs = TRImageSources(TRDig(post, @[@"backstageAttachment", @"backstageImageRenderer", @"image", @"thumbnails"]) ?: TRDig(post, @[@"attachment", @"backstageImageRenderer", @"image", @"thumbnails"]));
        if ([pimgs count]) {
            // the apps have no post cell with a picture: draw it as a video-style row whose thumbnail is the image
            NSMutableString *tt = [NSMutableString stringWithString:[body length] ? body : @"(image post)"];
            if ([likes length]) [tt appendFormat:@"  \U0001F44D %@", likes];
            return @{ @"compactVideoRenderer": @{ @"title": TRSimpleText(tt),
                @"thumbnail": @{ @"thumbnails": pimgs },
                @"longBylineText": TRSimpleText([NSString stringWithFormat:@"%@%@%@", author, ([author length] && [when length]) ? @" \u00b7 " : @"", when]),
                @"shortBylineText": TRSimpleText(author) } };
        }
        if (![body length] && post[@"attachment"]) body = @"(video post)";
        NSMutableString *t = [NSMutableString string];
        if ([author length] || [when length]) [t appendFormat:@"%@%@%@\n", author, ([author length] && [when length]) ? @" \u00b7 " : @"", when];
        [t appendString:body];
        if ([likes length]) [t appendFormat:@"\n\U0001F44D %@", likes];
        return @{ @"messageRenderer": @{ @"text": @{ @"runs": @[ @{ @"text": t } ] } } };
    }
    if (d[@"richSectionRenderer"]) {
        // library/home shelves: flatten to a titled run of items (TRFixArray unpacks the grid)
        NSDictionary *shelf = TRDig(d, @[@"richSectionRenderer", @"content", @"richShelfRenderer"]);
        if (![shelf isKindOfClass:[NSDictionary class]]) return @{};
        if (TRReelShelfOK() && TRHasShorts()) {
            // the home feed's Shorts shelf: a row of tall Shorts cards
            NSMutableArray *sh = [NSMutableArray array];
            TRCollectKey(shelf, @"shortsLockupViewModel", sh, 0);
            TRCollectKey(shelf, @"reelItemRenderer", sh, 0);
            NSMutableArray *cards = [NSMutableArray array];
            for (id x in sh) { NSDictionary *c = TRReelItemFromShort(x); if (c) [cards addObject:c]; }
            if ([cards count]) {
                NSString *st = TRTextOf(shelf[@"title"]);
                NSLog(@"[TubeReplacer] home Shorts shelf: %lu short(s)", (unsigned long)[cards count]);
                // style 8-10 makes the shelf a row of tall thumbnails; without it the app draws the old story circles
                NSMutableArray *tall = [NSMutableArray array];
                for (NSDictionary *c in cards) { NSMutableDictionary *ri = [[c[@"reelItemRenderer"] mutableCopy] autorelease]; ri[@"style"] = @9; ri[@"videoType"] = @2; /* videoType 2 = a short: the card shows its title and hides the story avatar */ [tall addObject:@{ @"reelItemRenderer": ri }]; }
                return @{ @"reelShelfRenderer": @{ @"title": TRSimpleText([st length] ? st : @"Shorts"), @"items": tall,
                    @"icon": @{ @"iconType": @(TRIconNamed(@[@"YoutubeShortsBrand24", @"YOUTUBE_SHORTS_BRAND_24", @"YoutubeShortsFill24", @"YOUTUBE_SHORTS_FILL_24"], 0, @"shorts shelf")) },
                    @"layout": @{ @"itemScreenWidthPercentagePortrait": @0.42, @"itemScreenWidthPercentageLandscape": @0.2, @"cornerRadiusDp": @8, @"gutterMarginDp": @8,
                                  @"shelfPaddingTopDp": @8, @"shelfPaddingBottomDp": @8 } } };
            }
        }
        NSMutableArray *its = [NSMutableArray array];
        NSString *ttl = TRTextOf(shelf[@"title"]);
        if ([ttl length]) [its addObject:@{ @"messageRenderer": @{ @"text": @{ @"runs": @[ @{ @"text": ttl } ] } } }];
        id inner = shelf[@"contents"];
        if ([inner isKindOfClass:[NSArray class]]) [its addObjectsFromArray:TRFixArray(inner, NULL)];
        return [its count] > 1 ? @{ @"gridRenderer": @{ @"items": its } } : @{};
    }
    if ((d[@"gridShelfViewModel"] || ([d[@"reelShelfRenderer"] isKindOfClass:[NSDictionary class]] && !d[@"reelShelfRenderer"][@"layout"])) && TRReelShelfOK() && TRHasShorts()) {
        // search (and other lists): the web's Shorts row (gridShelfViewModel of shortsLockupViewModels) -> the app's tall Shorts shelf
        NSDictionary *gs = d[@"gridShelfViewModel"] ?: d[@"reelShelfRenderer"];
        NSMutableArray *sh = [NSMutableArray array];
        TRCollectKey(gs, @"shortsLockupViewModel", sh, 0);
        TRCollectKey(gs, @"reelItemRenderer", sh, 0);
        NSMutableArray *tall = [NSMutableArray array];
        for (id x in sh) {
            NSDictionary *c = TRReelItemFromShort(x); if (!c) continue;
            NSMutableDictionary *ri = [[c[@"reelItemRenderer"] mutableCopy] autorelease]; ri[@"style"] = @9; ri[@"videoType"] = @2;
            [tall addObject:@{ @"reelItemRenderer": ri }];
        }
        if ([tall count]) {
            NSString *st = TRTextOf(gs[@"title"]) ?: TRVMText(TRDig(gs, @[@"header", @"sectionHeaderViewModel", @"headline"]));
            static int nl = 0; if (nl++ < 4) NSLog(@"[TubeReplacer] Shorts row: %lu short(s)", (unsigned long)[tall count]);
            return @{ @"reelShelfRenderer": @{ @"title": TRSimpleText([st length] ? st : @"Shorts"), @"items": tall,
                @"icon": @{ @"iconType": @(TRIconNamed(@[@"YoutubeShortsBrand24", @"YOUTUBE_SHORTS_BRAND_24", @"YoutubeShortsFill24", @"YOUTUBE_SHORTS_FILL_24"], 0, @"shorts shelf")) },
                @"layout": @{ @"itemScreenWidthPercentagePortrait": @0.42, @"itemScreenWidthPercentageLandscape": @0.2, @"cornerRadiusDp": @8, @"gutterMarginDp": @8,
                              @"shelfPaddingTopDp": @8, @"shelfPaddingBottomDp": @8 } } };
        }
        return @{};
    }
    if (d[@"shortsLockupViewModel"] && TRReelShelfOK() && TRHasShorts()) {
        // a lone short in a list (the Shorts search filter): a row that opens the Shorts player
        NSDictionary *c = TRReelItemFromShort(d[@"shortsLockupViewModel"]);
        NSDictionary *ri = c[@"reelItemRenderer"];
        if (ri) {
            NSMutableDictionary *cv = [NSMutableDictionary dictionaryWithDictionary:@{ @"videoId": ri[@"videoId"], @"title": ri[@"headline"],
                @"thumbnail": @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", ri[@"videoId"]], @"width": @320, @"height": @180 } ] },
                @"navigationEndpoint": ri[@"navigationEndpoint"] }];
            if (ri[@"viewCountText"]) { cv[@"viewCountText"] = ri[@"viewCountText"]; cv[@"shortViewCountText"] = ri[@"viewCountText"]; }
            return @{ @"compactVideoRenderer": cv };
        }
        return @{};
    }
    if (d[@"adSlotRenderer"] || d[@"shortsLockupViewModel"] || (d[@"reelShelfRenderer"] && !TRReelShelfOK())) return @{};

    if ([d[@"simpleText"] isKindOfClass:[NSString class]] && [d count] <= 2) // YTIFormattedString has runs only
        return @{ @"runs": @[ @{ @"text": d[@"simpleText"] } ] };
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *key in d) {
        id v = d[key];
        if ([key isEqualToString:@"richGridRenderer"] && [v isKindOfClass:[NSDictionary class]]) {
            NSString *token = nil;
            NSArray *items = TRFixArray(v[@"contents"] ?: @[], &token);
            NSMutableDictionary *sl = [NSMutableDictionary dictionary];
            sl[@"contents"] = [items count] ? @[ @{ @"itemSectionRenderer": @{ @"contents": items } } ] : @[];
            if (token) sl[@"continuations"] = TRContinuations(token);
            out[@"sectionListRenderer"] = sl;
            continue;
        }
        if ([v isKindOfClass:[NSArray class]] && ([key isEqualToString:@"contents"] || [key isEqualToString:@"continuationItems"])) {
            NSString *token = nil;
            NSArray *items = TRFixArray(v, &token);
            out[key] = items;
            if (token && !d[@"continuations"]) out[@"continuations"] = TRContinuations(token);
            continue;
        }
        NSString *ck = TRCompactKeyFor(key);
        if (ck && [v isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *c = [[TRFix(v) mutableCopy] autorelease];
            if ([ck isEqualToString:@"compactVideoRenderer"]) {
                if (!c[@"longBylineText"] && c[@"ownerText"]) c[@"longBylineText"] = c[@"ownerText"];
                if (!c[@"shortBylineText"] && c[@"ownerText"]) c[@"shortBylineText"] = c[@"ownerText"];
                if (!c[@"lengthText"]) {
                    for (id o in ([c[@"thumbnailOverlays"] isKindOfClass:[NSArray class]] ? c[@"thumbnailOverlays"] : @[])) {
                        id tx = TRDig(o, @[@"thumbnailOverlayTimeStatusRenderer", @"text"]);
                        if (tx) { c[@"lengthText"] = tx; break; }
                    }
                }
                if (!c[@"navigationEndpoint"] && [c[@"videoId"] length]) c[@"navigationEndpoint"] = @{ @"watchEndpoint": @{ @"videoId": c[@"videoId"] } };
                if (!c[@"channelThumbnail"]) {
                    id ct = TRDig(c, @[@"channelThumbnailSupportedRenderers", @"channelThumbnailWithLinkRenderer", @"thumbnail"]) ?: c[@"channelThumbnail"];
                    if ([ct isKindOfClass:[NSDictionary class]]) c[@"channelThumbnail"] = ct;
                }
            } else if ([ck isEqualToString:@"compactChannelRenderer"]) {
                if (!c[@"displayName"] && c[@"title"]) c[@"displayName"] = c[@"title"];
                if ([c[@"channelId"] length]) {
                    NSDictionary *sb = TRSubscribeButtonNewLook(c[@"channelId"]);
                    if (sb && majorVersion() >= 11) { // the red SUBSCRIBE text of the watch page (SwitchLook marker), not the v10 button
                        NSMutableDictionary *b2 = [[sb[@"subscribeButtonRenderer"] mutableCopy] autorelease];
                        b2[@"style"] = @{ @"styleType": @9 };
                        sb = @{ @"subscribeButtonRenderer": b2 };
                    }
                    if (sb) c[@"subscribeButton"] = sb; else { [c removeObjectForKey:@"subscribeButton"]; [c removeObjectForKey:@"subscribeButtonRenderer"]; } // your own channel
                    if (!c[@"navigationEndpoint"]) c[@"navigationEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": c[@"channelId"] } };
                }
            } else if ([ck isEqualToString:@"compactPlaylistRenderer"]) {
                id tl = c[@"thumbnails"] ?: c[@"thumbnailsArray"];
                if (!c[@"thumbnail"] && [tl isKindOfClass:[NSArray class]] && [tl count]) c[@"thumbnail"] = tl[0];
                if (!c[@"thumbnailRenderer"] && [c[@"thumbnail"] isKindOfClass:[NSDictionary class]])
                    c[@"thumbnailRenderer"] = @{ @"playlistVideoThumbnailRenderer": @{ @"thumbnail": c[@"thumbnail"] } };
                NSString *vc = [c[@"videoCount"] isKindOfClass:[NSString class]] ? c[@"videoCount"] : nil;
                if (!c[@"videoCountText"] && vc) c[@"videoCountText"] = TRSimpleText([vc stringByAppendingString:@" videos"]);
                if (!c[@"navigationEndpoint"] && [c[@"playlistId"] length])
                    c[@"navigationEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": [@"VL" stringByAppendingString:c[@"playlistId"]] } };
            }
            out[ck] = c;
            continue;
        }
        if ([key isEqualToString:@"shareEntityServiceEndpoint"] && [v isKindOfClass:[NSDictionary class]] && [v[@"serializedShareEntity"] length]) {
            // the apps' own share sheet (UIActivityViewController) opens from a video endpoint; the entity
            // endpoint wants a share panel the web no longer describes in a form they understand
            NSString *ent = [v[@"serializedShareEntity"] stringByReplacingOccurrencesOfString:@"-" withString:@"+"];
            ent = [ent stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
            while ([ent length] % 4) ent = [ent stringByAppendingString:@"="];
            NSData *ed = [[NSData dataWithBase64EncodedString:ent] retain];
            NSString *evid = nil;
            if ([ed length] > 2) { const uint8_t *eb = [ed bytes]; if (eb[0] == 0x0a && (NSUInteger)eb[1] + 2 <= [ed length]) evid = [[[NSString alloc] initWithBytes:eb + 2 length:eb[1] encoding:NSUTF8StringEncoding] autorelease]; }
            [ed release];
            if ([evid length]) out[@"shareVideoEndpoint"] = @{ @"videoId": evid };
            else out[@"shareEntityEndpoint"] = @{ @"serializedShareEntity": v[@"serializedShareEntity"] };
            continue;
        }
        out[key] = TRFix(v);
        if ([key isEqualToString:@"sectionListRenderer"] && [out[key] isKindOfClass:[NSDictionary class]]) {
            // loose items directly in a section list crash/stall the apps: wrap them in item sections
            NSArray *cs = out[key][@"contents"];
            if ([cs isKindOfClass:[NSArray class]]) {
                NSMutableArray *wrapped = [NSMutableArray array]; NSMutableArray *run = nil; BOOL changed = NO;
                NSSet *ok = [NSSet setWithObjects:@"itemSectionRenderer", @"shelfRenderer", @"continuationItemRenderer", @"searchPyvRenderer", nil];
                for (id e in cs) {
                    BOOL good = ![e isKindOfClass:[NSDictionary class]];
                    for (NSString *k in ([e isKindOfClass:[NSDictionary class]] ? [e allKeys] : @[])) if ([ok containsObject:k]) good = YES;
                    if (good) { run = nil; [wrapped addObject:e]; }
                    else { if (!run) { run = [NSMutableArray array]; [wrapped addObject:@{ @"itemSectionRenderer": @{ @"contents": run } }]; } [run addObject:e]; changed = YES; }
                }
                if (changed) { NSMutableDictionary *m = [[out[key] mutableCopy] autorelease]; m[@"contents"] = wrapped; out[key] = m; }
            }
        }
    }
    return out;
}


static id TRFindKey(id n, NSString *key, int depth) {
    if (depth > 30) return nil;
    if ([n isKindOfClass:[NSDictionary class]]) {
        if (n[key]) return n[key];
        for (id v in [n allValues]) { id f = TRFindKey(v, key, depth + 1); if (f) return f; }
    } else if ([n isKindOfClass:[NSArray class]]) {
        for (id v in n) { id f = TRFindKey(v, key, depth + 1); if (f) return f; }
    }
    return nil;
}

// 13.x replaced videoMetadataRenderer's cell by the "slim" one
static BOOL TRUsesSlimWatch(void) {
    static int c = -1;
    if (c < 0) c = (NSClassFromString(@"YTSlimVideoMetadataCellController") && (!NSClassFromString(@"YTVideoMetadataCellController") || majorVersion() == 12)) ? 1 : 0;
    return c == 1;
}

// 17.x dropped the slim metadata cell: the header is the section's information / action bar / owner / description cells
static BOOL gTRSlimToSectionList = NO;
static NSDictionary *gTRHedgeSection = nil;
// 17.x: build slimVideoMetadataSectionRenderer from the app's own message schema (field names differ between versions)
static NSDictionary *TRSlimSection(NSDictionary *slim, BOOL *toSectionList) {
    Class sc = NSClassFromString(@"YTISlimVideoMetadataSectionRenderer");
    TRPBSchema *S = sc ? TRSchema(sc) : nil;
    if (!S) return nil;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"videoId", @"title", @"collapsedSubtitle", @"expandedSubtitle", @"dateText"]) if (slim[k]) info[k] = slim[k];
    NSMutableDictionary *desc = [NSMutableDictionary dictionary];
    if (slim[@"description"]) { desc[@"description"] = slim[@"description"]; desc[@"description_p"] = slim[@"description"]; desc[@"descriptionText"] = slim[@"description"]; desc[@"text"] = slim[@"description"]; }
    if ([desc count] && slim[@"dateText"]) desc[@"publishDate"] = slim[@"dateText"];
    if ([desc count] && majorVersion() <= 16) { // 15.x / 16.x: "Published on 11 Feb 2020" above the description
        NSString *dt = TRTextOf(slim[@"dateText"]);
        if ([dt length]) desc[@"publishDate"] = TRSimpleText([dt rangeOfString:@"ublished"].location != NSNotFound || [dt rangeOfString:@"treamed"].location != NSNotFound || [dt rangeOfString:@"remiere"].location != NSNotFound ? dt : [@"Published on " stringByAppendingString:dt]);
    }
    NSMutableDictionary *items = [NSMutableDictionary dictionary];   // renderer key -> (class name, value)
    NSMutableDictionary *cls = [NSMutableDictionary dictionary];
    items[@"slimVideoInformationRenderer"] = info; cls[@"slimVideoInformationRenderer"] = @"YTISlimVideoInformationRenderer";
    if (slim[@"buttons"]) { items[@"slimVideoScrollableActionBarRenderer"] = @{ @"buttons": slim[@"buttons"] }; cls[@"slimVideoScrollableActionBarRenderer"] = @"YTISlimVideoScrollableActionBarRenderer"; }
    id ownerWrap = slim[@"owner"];
    if ([ownerWrap isKindOfClass:[NSDictionary class]] && ownerWrap[@"slimOwnerRenderer"]) { items[@"slimOwnerRenderer"] = ownerWrap[@"slimOwnerRenderer"]; cls[@"slimOwnerRenderer"] = @"YTISlimOwnerRenderer"; }
    if ([desc count]) { items[@"slimVideoDescriptionRenderer"] = desc; cls[@"slimVideoDescriptionRenderer"] = @"YTISlimVideoDescriptionRenderer"; }
    NSMutableDictionary *sec = [NSMutableDictionary dictionary];
    for (NSNumber *n in [[S->byNumber allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        TRPBField *f = S->byNumber[n];
        if (f->type != TRT_Message || !f->msgClass) continue;
        NSString *mcn = NSStringFromClass(f->msgClass);
        BOOL direct = NO;
        for (NSString *k in items) if ([cls[k] isEqualToString:mcn]) { sec[f->name] = f->repeated ? @[ items[k] ] : items[k]; direct = YES; }
        if (direct) continue;
        NSString *mcn2 = NSStringFromClass(f->msgClass);
        TRPBSchema *W = [mcn2 isEqualToString:@"YTIRenderer"] ? nil : TRSchema(f->msgClass);
        if (!W && ![mcn2 isEqualToString:@"YTIRenderer"]) continue;
        NSMutableArray *ents = [NSMutableArray array];
        NSArray *order = majorVersion() <= 16   // 15.x / 16.x: title+views, like/share row, channel row, then the description (opens under them)
            ? @[@"slimVideoInformationRenderer", @"slimVideoScrollableActionBarRenderer", @"slimOwnerRenderer", @"slimVideoDescriptionRenderer"]
            : TRPrePillEra()   // 17.0 - 17.32: title+views, description, like/share row, then the channel row
            ? @[@"slimVideoInformationRenderer", @"slimVideoDescriptionRenderer", @"slimVideoScrollableActionBarRenderer", @"slimOwnerRenderer"]
            : @[@"slimVideoInformationRenderer", @"slimVideoDescriptionRenderer", @"slimOwnerRenderer", @"slimVideoScrollableActionBarRenderer"];
        for (NSString *k in order)   // 17.33+ order: title+views, the description (opens right under the title), channel row, like/share row
            if (items[k] && (!W || W->byName[TRNorm(k)])) [ents addObject:@{ k: items[k] }];   // YTIRenderer: renderers are extensions, resolved by the encoder
        if (![ents count]) continue;
        sec[f->name] = f->repeated ? ents : ents[0];
    }
    // the section's own video id: the app matches it when the next video replaces the header in place (16.30 inserted a nil id and threw)
    if ([slim[@"videoId"] length] && S->byName[TRNorm(@"videoId")]) sec[@"videoId"] = slim[@"videoId"];
    TRPBSchema *SL = TRSchema(NSClassFromString(@"YTISectionListSupportedRenderers"));
    *toSectionList = SL && SL->byName[TRNorm(@"slimVideoMetadataSectionRenderer")] != nil;
    NSLog(@"[TubeReplacer] 17.x watch header: section fields %@, in %@", [sec allKeys], *toSectionList ? @"the section list" : @"an item section");
    return [sec count] ? sec : nil;
}

static BOOL TRUsesSlimSection(void) {
    static int c = -1;
    // 15.x has both headers; its section one (title, buttons, channel, then the description that opens under them) is the 15.49 look
    if (c < 0) c = (NSClassFromString(@"YTSlimVideoInformationCellController") && NSClassFromString(@"YTSlimVideoMetadataSectionController")
                    && (!NSClassFromString(@"YTSlimVideoMetadataCellController") || majorVersion() == 15)) ? 1 : 0;
    return c == 1;
}

static long long TRParseCount(NSString *s);
// videoPrimaryInfo/videoSecondaryInfo (current web) -> videoMetadataRenderer/videoOwnerRenderer (what the apps draw)
static id TRFillDescriptionBody(id n, NSDictionary *desc, int depth) {
    if (depth > 20) return n;
    if ([n isKindOfClass:[NSArray class]]) { NSMutableArray *a = [NSMutableArray array]; for (id x in n) [a addObject:TRFillDescriptionBody(x, desc, depth + 1)]; return a; }
    if (![n isKindOfClass:[NSDictionary class]]) return n;
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSString *k in n) {
        id v = n[k];
        if ([k isEqualToString:@"expandableVideoDescriptionBodyRenderer"] && [v isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *b = [[v mutableCopy] autorelease];
            b[@"descriptionBodyText"] = desc;
            m[k] = b;
        } else m[k] = TRFillDescriptionBody(v, desc, depth + 1);
    }
    return m;
}
static int gTRAutoplayOn = -1;   // the app's autoplay switch as last read (-1 unknown)
static BOOL TRAutonavOff13(void);
static int gTRAutonavSetting = -1; // 12.x / 13.x: YTSettings autonavSettingsState (1 on, 2 off; -1 unknown)
static int gTRReqAutonav = -1;   // 10.x - 12.x: the autonavState the app put in its last next request (1 on by default, 2 switched on, 3 off)
static BOOL gTRAutoplayExplicit = NO; // the user flipped the switch (or did in an earlier session): passive reads don't override it
static BOOL gTRWatchInPlaylist = NO; // the watch page being shown belongs to a playlist (those always go on to the next video)

#pragma mark - Live chat
// Live streams: the web page keeps its chat in twoColumnWatchNextResults.conversationBar.liveChatRenderer.
//  12.x - 17.x read it from singleColumnWatchNextResults.conversationBar (-[YTIWatchNextResponse singleColumnLiveChatRenderer]);
//  17.x+ open it as the engagement panel "live-chat-item-section" (content.liveChatRenderer) from the chat button the player overlay
//  draws for a playerChatOverlayActionRenderer in playerOverlayRenderer.actions (-[YCHLiveChatController chatToggleButtonRendererForPlayerOverlayRenderer:]).
// The chat itself then polls live_chat/get_live_chat (and live_chat/send_message to write), bridged to the web below.
static NSString *const kTRLiveChatPanel = @"live-chat-item-section";
static NSString *const kTRRawLiveChatKey = @"__trRawLiveChat"; // the watch page's raw web liveChatRenderer, handed from TRNormalizeResponse
static NSMutableDictionary *gTRLiveChatParams = nil; // app's base64 of a params blob -> the web's own spelling of it
static id TRLiveChatFix(id n, int depth) {
    if (depth > 40) return n;
    if ([n isKindOfClass:[NSArray class]]) {
        NSMutableArray *o = [NSMutableArray arrayWithCapacity:[n count]];
        for (id v in n) [o addObject:TRLiveChatFix(v, depth + 1)];
        return o;
    }
    if (![n isKindOfClass:[NSDictionary class]]) return n;
    NSMutableDictionary *m = [NSMutableDictionary dictionaryWithCapacity:[n count]];
    for (NSString *k in n) {
        id v = n[k];
        if ([k isEqualToString:@"invalidationContinuationData"] && [v isKindOfClass:[NSDictionary class]]) {
            // the web's chat waits for a push (invalidation) the app cannot receive: poll on a timer instead
            NSInteger ms = [v[@"timeoutMs"] respondsToSelector:@selector(integerValue)] ? [v[@"timeoutMs"] integerValue] : 0;
            if (ms <= 0 || ms > 5000) ms = 4000;
            NSMutableDictionary *t = [NSMutableDictionary dictionaryWithObject:@(ms) forKey:@"timeoutMs"];
            if (v[@"continuation"]) t[@"continuation"] = v[@"continuation"];
            if (v[@"clickTrackingParams"]) t[@"clickTrackingParams"] = v[@"clickTrackingParams"];
            m[@"timedContinuationData"] = t;
            continue;
        }
        if ([k isEqualToString:@"runs"] && [v isKindOfClass:[NSArray class]]) {
            // custom / unicode emoji runs: the apps draw text runs only
            NSMutableArray *runs = [NSMutableArray array];
            for (id run in v) {
                NSDictionary *em = [run isKindOfClass:[NSDictionary class]] ? run[@"emoji"] : nil;
                if (![em isKindOfClass:[NSDictionary class]]) { [runs addObject:TRLiveChatFix(run, depth + 1)]; continue; }
                NSString *eid = [em[@"emojiId"] isKindOfClass:[NSString class]] ? em[@"emojiId"] : nil;
                NSArray *sc = [em[@"shortcuts"] isKindOfClass:[NSArray class]] ? em[@"shortcuts"] : nil;
                BOOL custom = [em[@"isCustomEmoji"] boolValue] || [eid length] > 8;
                NSString *t = (!custom && [eid length]) ? eid : ([sc count] && [sc[0] isKindOfClass:[NSString class]] ? sc[0] : eid);
                if ([t length]) [runs addObject:@{ @"text": t }];
            }
            m[k] = runs;
            continue;
        }
        if ([k isEqualToString:@"params"] && [v isKindOfClass:[NSString class]] && [v length]) {
            // the web writes some params url-safe / url-encoded; the apps keep them as bytes (standard base64 round trip)
            NSString *dec = [v stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: v;
            NSString *std = [dec stringByReplacingOccurrencesOfString:@"-" withString:@"+"];
            std = [std stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
            while ([std length] % 4) std = [std stringByAppendingString:@"="];
            NSData *d = [NSData dataWithBase64EncodedString:std];
            if (d) {
                NSString *back = [d base64EncodedString];
                @synchronized ([NSProcessInfo processInfo]) {
                    if (!gTRLiveChatParams) gTRLiveChatParams = [[NSMutableDictionary alloc] init];
                    if ([gTRLiveChatParams count] > 400) [gTRLiveChatParams removeAllObjects];
                    gTRLiveChatParams[back] = v;
                }
                m[k] = back;
                continue;
            }
        }
        m[k] = TRLiveChatFix(v, depth + 1);
    }
    return m;
}
static NSString *TRLiveChatWebParams(id p) {
    if (![p isKindOfClass:[NSString class]]) return nil;
    NSString *w = nil;
    @synchronized ([NSProcessInfo processInfo]) { w = [[gTRLiveChatParams[p] retain] autorelease]; }
    return w ?: p;
}
static void TRNoteReplayTokens(id j);
static void TRAddLiveChat(NSMutableDictionary *r, NSMutableDictionary *single, NSDictionary *raw) {
    NSMutableDictionary *lc = TRLiveChatFix(raw, 0);
    if ([lc[@"isReplay"] boolValue]) { TRNoteReplayTokens(lc); TRNoteReplayTokens(raw); }
    [lc removeObjectForKey:@"showHideButton"]; // the web's "hide chat" bar: the apps draw their own
    single[@"conversationBar"] = @{ @"liveChatRenderer": lc };
    BOOL replay = [lc[@"isReplay"] boolValue];
    NSLog(@"[TubeReplacer] watch: live chat (%@) for %d.x", replay ? @"replay" : @"live", (int)majorVersion());
    if (!NSClassFromString(@"YCHLiveChatController")) return; // 12.x - 16.x: the conversation bar is all they read
    // 17.x+: the chat engagement panel ...
    NSMutableArray *panels = [NSMutableArray arrayWithArray:[r[@"engagementPanels"] isKindOfClass:[NSArray class]] ? r[@"engagementPanels"] : @[]];
    // header like the 17.33+ app: "Live chat", the chat mode under it ("Top chat" / "Live chat"), the viewer count, the mode menu, X
    NSMutableDictionary *hdr = [NSMutableDictionary dictionaryWithObject:TRSimpleText(replay ? @"Live chat replay" : @"Live chat") forKey:@"title"];
    id sel = TRFindKey(lc[@"header"], @"sortFilterSubMenuRenderer", 0);
    if ([sel isKindOfClass:[NSDictionary class]]) {
        NSString *mode = nil;
        for (id it in ([sel[@"subMenuItems"] isKindOfClass:[NSArray class]] ? sel[@"subMenuItems"] : @[]))
            if ([it isKindOfClass:[NSDictionary class]] && [it[@"selected"] boolValue]) mode = TRTextOf(it[@"title"]);
        if ([mode length]) hdr[@"subtitle"] = TRSimpleText(mode);
        hdr[@"menu"] = @{ @"sortFilterSubMenuRenderer": sel };
    }
    if (!hdr[@"subtitle"]) hdr[@"subtitle"] = TRSimpleText(replay ? @"Top chat replay" : @"Top chat");
    id vc = TRFindKey(r[@"contents"], @"videoViewCountRenderer", 0);
    if ([vc isKindOfClass:[NSDictionary class]]) {
        // "252 watching now" -> "252"
        NSString *t = TRTextOf(vc[@"viewCount"]) ?: TRTextOf(vc[@"shortViewCount"]) ?: @"";
        NSString *num = [[t componentsSeparatedByString:@" "] firstObject];
        if ([vc[@"isLive"] boolValue] && [num length] && isdigit([num characterAtIndex:0])) hdr[@"contextualInfo"] = TRSimpleText(num);
    }
    hdr[@"visibilityButton"] = @{ @"buttonRenderer": @{ @"style": @"STYLE_DEFAULT", @"size": @"SIZE_DEFAULT", @"isDisabled": @NO,
        @"icon": @{ @"iconType": @(TRIconNamed(@[@"CLOSE"], 0, @"close")) },
        @"accessibility": @{ @"label": @"Close" }, @"accessibilityData": @{ @"accessibilityData": @{ @"label": @"Close" } },
        @"command": @{ @"changeEngagementPanelVisibilityAction": @{ @"targetId": kTRLiveChatPanel, @"visibility": @"ENGAGEMENT_PANEL_VISIBILITY_HIDDEN" } } } };
    [panels addObject:@{ @"engagementPanelSectionListRenderer": @{
        @"panelIdentifier": kTRLiveChatPanel, @"targetId": kTRLiveChatPanel,
        @"header": @{ @"engagementPanelTitleHeaderRenderer": hdr },
        // 19.x looks for it at content.sectionListRenderer.contents[].itemSectionRenderer.contents[].liveChatRenderer
        // (-[YTIEngagementPanelSupportedRenderers liveChatRenderer])
        @"content": @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": @[ @{ @"liveChatRenderer": lc } ] } } ] } },
        @"visibility": @"ENGAGEMENT_PANEL_VISIBILITY_HIDDEN" } }];
    // the "Live chat" row under the like / share buttons (17.33+: a teaser that opens the chat panel)
    if (TRUsesSlimSection()) {
        NSString *who = [gTRProfileName length] ? [NSString stringWithFormat:@"Chat publicly as %@...", gTRProfileName] : @"Sign in to join the chat";
        NSDictionary *teaser = @{ @"compactLinkRenderer": @{ @"title": TRSimpleText(replay ? @"Live chat replay" : @"Live chat"),
            @"subtitle": TRSimpleText(replay ? @"See what others said about this video" : who),
            @"icon": @{ @"iconType": @(TRIconNamed(@[@"CHAT", @"LIVE_CHAT"], 246, @"live chat")) },
            @"navigationEndpoint": @{ @"showEngagementPanelEndpoint": @{ @"panelIdentifier": kTRLiveChatPanel } } } };
        NSArray *secs = TRDig(single, @[@"results", @"results", @"contents"]);
        if ([secs isKindOfClass:[NSArray class]] && [secs count]) {
            NSMutableArray *ns = [NSMutableArray arrayWithArray:secs];
            NSUInteger at = 1; // after the header (its own section, or the item section that holds it)
            for (NSUInteger i = 0; i < [ns count]; i++) if ([ns[i] isKindOfClass:[NSDictionary class]] && ns[i][@"slimVideoMetadataSectionRenderer"]) { at = i + 1; break; }
            [ns insertObject:@{ @"itemSectionRenderer": @{ @"contents": @[ teaser ] } } atIndex:MIN(at, [ns count])];
            single[@"results"] = @{ @"results": @{ @"contents": ns } };
        }
    }
    r[@"engagementPanels"] = panels;
    // ... and the chat button on the player that opens it
    NSMutableDictionary *po = [NSMutableDictionary dictionaryWithDictionary:[r[@"playerOverlays"] isKindOfClass:[NSDictionary class]] ? r[@"playerOverlays"] : @{}];
    NSMutableDictionary *por = [NSMutableDictionary dictionaryWithDictionary:[po[@"playerOverlayRenderer"] isKindOfClass:[NSDictionary class]] ? po[@"playerOverlayRenderer"] : @{}];
    NSMutableArray *acts = [NSMutableArray arrayWithArray:[por[@"actions"] isKindOfClass:[NSArray class]] ? por[@"actions"] : @[]];
    int ic = TRIconNamed(@[@"CHAT", @"LIVE_CHAT", @"CHAT_BUBBLE"], 246, @"live chat");
    NSDictionary *icon = @{ @"iconType": @(ic) };
    [acts addObject:@{ @"playerChatOverlayActionRenderer": @{ @"buttonRenderer": @{ @"toggleButtonRenderer": @{
        @"isToggled": @NO, @"isDisabled": @NO, @"defaultIcon": icon, @"toggledIcon": icon,
        @"defaultText": TRSimpleText(@"Chat"), @"toggledText": TRSimpleText(@"Chat"),
        @"accessibility": @{ @"label": @"Show chat" }, @"toggledAccessibilityData": @{ @"accessibilityData": @{ @"label": @"Hide chat" } },
        @"accessibilityData": @{ @"accessibilityData": @{ @"label": @"Show chat" } } } } } }];
    por[@"actions"] = acts;
    po[@"playerOverlayRenderer"] = por;
    r[@"playerOverlays"] = po;
}
// the ⋮ menu of a 16.x video card: Save to Watch later / Save to playlist
static NSDictionary *TRVideoMenu16(NSString *vid) {
    if (![vid length]) return nil;
    return @{ @"menuRenderer": @{ @"items": @[
        @{ @"menuServiceItemRenderer": @{ @"text": TRSimpleText(@"Save to Watch later"), @"icon": @{ @"iconType": @3 },
            @"serviceEndpoint": @{ @"playlistEditEndpoint": @{ @"playlistId": @"WL", @"actions": @[ @{ @"addedVideoId": vid, @"action": @"ACTION_ADD_VIDEO" } ] } } } },
        @{ @"menuNavigationItemRenderer": @{ @"text": TRSimpleText(@"Save to playlist"), @"icon": @{ @"iconType": @46 },
            @"navigationEndpoint": @{ @"addToPlaylistEndpoint": @{ @"videoId": vid } } } } ],
        @"accessibility": @{ @"accessibilityData": @{ @"label": @"Action menu" } } } };
}
// the web's related videos no longer carry view counts ("channel · 2 weeks ago"): fill them in from the Return YouTube Dislike
// API's viewCount, all at once in parallel (at most ~4 s for the whole list)
static NSMutableDictionary *TRViewsCache(void) { static NSMutableDictionary *d = nil; if (!d) d = [[NSMutableDictionary alloc] init]; return d; }
static void TRBackfillRelatedViews(NSMutableArray *related) {
    NSMutableArray *need = [NSMutableArray array];
    for (NSUInteger i = 0; i < [related count] && i < 30; i++) {
        NSDictionary *cv = related[i][@"compactVideoRenderer"];
        if (![cv isKindOfClass:[NSDictionary class]] || ![cv[@"videoId"] length] || TRTextOf(cv[@"viewCountText"]) || TRTextOf(cv[@"shortViewCountText"])) continue;
        [need addObject:@(i)];
    }
    if (![need count]) return;
    dispatch_group_t g = dispatch_group_create();
    dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    for (NSNumber *ix in need) {
        NSString *vid = related[[ix unsignedIntegerValue]][@"compactVideoRenderer"][@"videoId"];
        @synchronized ([NSProcessInfo processInfo]) { if (TRViewsCache()[vid]) continue; }
        dispatch_group_async(g, q, ^{
            @autoreleasepool {
                NSURLRequest *rq = [NSURLRequest requestWithURL:[NSURL URLWithString:[@"https://returnyoutubedislikeapi.com/votes?videoId=" stringByAppendingString:vid]] cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:4];
                NSData *dt = [NSURLConnection sendSynchronousRequest:rq returningResponse:nil error:nil];
                id j = [dt length] ? [NSJSONSerialization JSONObjectWithData:dt options:0 error:nil] : nil;
                id vc = [j isKindOfClass:[NSDictionary class]] ? j[@"viewCount"] : nil;
                if ([vc respondsToSelector:@selector(longLongValue)] && [vc longLongValue] > 0) {
                    long long n = [vc longLongValue];
                    NSString *t = n == 1 ? @"1 view" : [TRFormatShortCount(n) stringByAppendingString:@" views"];
                    @synchronized ([NSProcessInfo processInfo]) { TRViewsCache()[vid] = t; }
                }
            }
        });
    }
    dispatch_group_wait(g, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.5 * NSEC_PER_SEC)));
    dispatch_release(g);
    int got = 0;
    for (NSNumber *ix in need) {
        NSUInteger i = [ix unsignedIntegerValue];
        NSMutableDictionary *cv = [NSMutableDictionary dictionaryWithDictionary:related[i][@"compactVideoRenderer"]];
        NSString *t = nil;
        @synchronized ([NSProcessInfo processInfo]) { t = [[TRViewsCache()[cv[@"videoId"]] retain] autorelease]; }
        if (![t length]) continue;
        cv[@"viewCountText"] = TRSimpleText(t); cv[@"shortViewCountText"] = TRSimpleText(t);
        related[i] = @{ @"compactVideoRenderer": cv };
        got++;
    }
    NSLog(@"[TubeReplacer] related views: %d of %lu filled in from RYD", got, (unsigned long)[need count]);
}
static void TRTranslateWatchNextModern(NSMutableDictionary *r) {
    id tcol = TRDig(r, @[@"contents", @"twoColumnWatchNextResults"]);
    if (![tcol isKindOfClass:[NSDictionary class]]) return;
    id primary = TRFindKey(tcol[@"results"], @"videoPrimaryInfoRenderer", 0);
    id secondary = TRFindKey(tcol[@"results"], @"videoSecondaryInfoRenderer", 0);
    NSString *vid = TRDig(r, @[@"currentVideoEndpoint", @"watchEndpoint", @"videoId"]);
    if (![vid isKindOfClass:[NSString class]]) { id v2 = TRFindKey(primary, @"videoId", 0); vid = [v2 isKindOfClass:[NSString class]] ? v2 : nil; }
    NSMutableArray *top = [NSMutableArray array];
    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    if ([primary isKindOfClass:[NSDictionary class]]) {
        if (primary[@"title"]) meta[@"title"] = primary[@"title"];
        id vc = TRDig(primary, @[@"viewCount", @"videoViewCountRenderer", @"viewCount"]);
        if (vc) meta[@"viewCountText"] = vc;
        id sv = TRDig(primary, @[@"viewCount", @"videoViewCountRenderer", @"shortViewCount"]);
        if (sv) meta[@"shortViewCountText"] = sv;
        if (primary[@"dateText"]) meta[@"dateText"] = primary[@"dateText"];
    }
    NSString *relDate16 = [primary isKindOfClass:[NSDictionary class]] ? TRTextOf(primary[@"relativeDateText"]) : nil; // "5 years ago" (16.x collapsed line)
    if ([secondary isKindOfClass:[NSDictionary class]]) {
        id d = secondary[@"attributedDescription"];
        NSString *content = [d isKindOfClass:[NSDictionary class]] ? d[@"content"] : nil;
        if ([content length]) meta[@"description"] = TRDescriptionRuns(content, vid);
    }
    if (!meta[@"description"]) {
        // the current web page keeps the description elsewhere: the description engagement panel, or the microformat
        NSString *dc = nil;
        id body = TRFindKey(r, @"attributedDescriptionBodyText", 0);
        if ([body isKindOfClass:[NSDictionary class]] && [body[@"content"] isKindOfClass:[NSString class]]) dc = body[@"content"];
        if (![dc length]) {
            id md = TRFindKey(r, @"microformatDataRenderer", 0);
            id dd = [md isKindOfClass:[NSDictionary class]] ? md[@"description"] : nil;
            if ([dd isKindOfClass:[NSString class]]) dc = dd;
            else if ([dd isKindOfClass:[NSDictionary class]]) dc = dd[@"simpleText"];
        }
        if (![dc length]) {
            id pm = TRFindKey(r, @"playerMicroformatRenderer", 0);
            id dd = [pm isKindOfClass:[NSDictionary class]] ? pm[@"description"] : nil;
            if ([dd isKindOfClass:[NSDictionary class]]) dc = dd[@"simpleText"];
        }
        if ([dc length]) meta[@"description"] = TRDescriptionRuns(dc, vid);
    }
    if (meta[@"description"]) { meta[@"description_p"] = meta[@"description"]; }
    // 18.x+ show the description in the structured-description panel; the web's body there is an attributed string they cannot read
    if (meta[@"description"] && [r[@"engagementPanels"] isKindOfClass:[NSArray class]]) r[@"engagementPanels"] = TRFillDescriptionBody(r[@"engagementPanels"], meta[@"description"], 0);
    // like count: the current web UI only keeps it as the like button's label ("12K")
    id lvm = [primary isKindOfClass:[NSDictionary class]] ? TRFindKey(primary, @"likeButtonViewModel", 0) : nil;
    while ([lvm isKindOfClass:[NSDictionary class]] && lvm[@"likeButtonViewModel"]) lvm = lvm[@"likeButtonViewModel"];
    NSString *likeText = nil;
    if ([lvm isKindOfClass:[NSDictionary class]]) {
        id t = TRFindKey(lvm, @"title", 0);
        if ([t isKindOfClass:[NSString class]]) likeText = t;
    }
    if (![likeText length] && [primary isKindOfClass:[NSDictionary class]]) {
        id lc = TRFindKey(primary, @"likeCountText", 0); // older layout
        if ([lc isKindOfClass:[NSString class]]) likeText = lc;
    }
    if ([likeText length]) { meta[@"likesCount"] = TRSimpleText(likeText); meta[@"likesCountWithLike"] = TRSimpleText(likeText); }
    meta[@"allowRatings"] = @YES; meta[@"allowActions"] = @YES;
    if (vid) meta[@"videoId"] = vid;
    if ([vid length]) {
        // like / dislike buttons: the apps toggle them through like/like, like/dislike and like/removelike
        NSString *status = @"INDIFFERENT";
        id lv2 = [primary isKindOfClass:[NSDictionary class]] ? TRFindKey(primary, @"likeButtonViewModel", 0) : nil;
        id tg = [lv2 isKindOfClass:[NSDictionary class]] ? TRFindKey(lv2, @"toggleButtonViewModel", 0) : nil;
        if ([tg isKindOfClass:[NSDictionary class]] && [tg[@"isToggled"] boolValue]) status = @"LIKE";
        id dv = [primary isKindOfClass:[NSDictionary class]] ? TRFindKey(primary, @"dislikeButtonViewModel", 0) : nil;
        id dtg = [dv isKindOfClass:[NSDictionary class]] ? TRFindKey(dv, @"toggleButtonViewModel", 0) : nil;
        if ([dtg isKindOfClass:[NSDictionary class]] && [dtg[@"isToggled"] boolValue]) status = @"DISLIKE";
        if ([status isEqualToString:@"INDIFFERENT"]) {
            // the current web page keeps the account's rating in a likeStatusEntity (frameworkUpdates), not on the buttons
            NSMutableArray *ents = [NSMutableArray array];
            TRCollectKey(r[@"frameworkUpdates"], @"likeStatusEntity", ents, 0);
            for (id e in ents) {
                NSString *ls = [e isKindOfClass:[NSDictionary class]] ? [e[@"likeStatus"] description] : nil;
                if ([ls rangeOfString:@"DISLIKE"].location != NSNotFound) { status = @"DISLIKE"; break; }
                if ([ls rangeOfString:@"LIKE"].location != NSNotFound) { status = @"LIKE"; break; }
            }
        }
        NSLog(@"[TubeReplacer] watch %@: rating %@", vid, status);
        NSMutableDictionary *lb = [NSMutableDictionary dictionaryWithDictionary:@{
            @"target": @{ @"videoId": vid }, @"likeStatus": TRLikeStatusNum(status), @"likesAllowed": @YES,
            @"dislikeCountText": TRSimpleText(TRRYDDislikeText(vid) ?: @"Dislike") }];
        if ([likeText length]) {
            lb[@"likeCountText"] = TRSimpleText(likeText); lb[@"likeCountWithLikeText"] = TRSimpleText(likeText); lb[@"likeCountWithUnlikeText"] = TRSimpleText(likeText);
            lb[@"likeCount"] = @(TRParseCount(likeText));
        }
        meta[@"likeButton"] = @{ @"likeButtonRenderer": lb };
        meta[@"likeStatus"] = TRLikeStatusNum(status);
        {   // share button: the app opens the share panel from the entity endpoint (no endpoint = "please try again")
            NSMutableData *pb = [NSMutableData data]; uint8_t hdr[2] = { 0x0a, (uint8_t)[vid length] };
            [pb appendBytes:hdr length:2]; [pb appendData:[vid dataUsingEncoding:NSUTF8StringEncoding]];
            NSString *ent = [pb base64EncodedString];
            meta[@"shareButton"] = @{ @"buttonRenderer": @{ @"style": @"STYLE_DEFAULT", @"size": @"SIZE_DEFAULT", @"isDisabled": @NO,
                @"text": TRSimpleText(@"Share"),
                @"navigationEndpoint": @{ @"shareEntityEndpoint": @{ @"serializedShareEntity": ent } },
                @"serviceEndpoint": @{ @"shareEntityEndpoint": @{ @"serializedShareEntity": ent } } } };
            meta[@"shareUrl"] = [@"https://youtu.be/" stringByAppendingString:vid];
        }
    }
    [top addObject:@{ @"videoMetadataRenderer": meta }];
    id owner = [secondary isKindOfClass:[NSDictionary class]] ? TRDig(secondary, @[@"owner", @"videoOwnerRenderer"]) : nil;
    if ([owner isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *mo = [[owner mutableCopy] autorelease];
        if (![TRDig(mo, @[@"subscribeButton", @"subscribeButtonRenderer"]) isKindOfClass:[NSDictionary class]]) {
            NSString *ocid = TRDig(mo, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]);
            TRNoteSubscribedFromPage(r, ocid); TRPrepareBell(ocid, TRTextOf(mo[@"title"]));
            NSDictionary *sb = TRSubscribeButtonFor(ocid, NO);
            if (sb) mo[@"subscribeButton"] = sb;
        }
        [top addObject:@{ @"videoOwnerRenderer": mo }];
    }
    if (TRUsesSlimWatch() || TRUsesSlimSection()) {
        // 13.x draws the watch header from slimVideoMetadataRenderer (title, subtitle, owner, like buttons)
        NSString *views = TRTextOf(meta[@"viewCountText"]) ?: TRTextOf(meta[@"shortViewCountText"]) ?: @"";
        NSString *date = TRTextOf(meta[@"dateText"]) ?: @"";
        NSString *sub = [views length] ? views : date; // views only (no date next to them)
        if (TRUsesSlimSection() && majorVersion() != 15 && [views length] && [date length]) sub = [NSString stringWithFormat:@"%@  %@", views, date];   // 16/17: "views  date  ...more"
        NSMutableDictionary *slim = [NSMutableDictionary dictionary];
        if (meta[@"videoId"]) slim[@"videoId"] = meta[@"videoId"];
        if (meta[@"title"]) slim[@"title"] = meta[@"title"];
        if ([sub length]) { slim[@"collapsedSubtitle"] = TRSimpleText(sub); slim[@"expandedSubtitle"] = TRSimpleText(sub); }
        if (majorVersion() == 16) {
            // 16.x: "32K views · 5 years ago" folded, "32,351 views · Dec 31, 2020" unfolded
            NSString *sv16 = TRTextOf(meta[@"shortViewCountText"]) ?: views;
            NSString *rd16 = [relDate16 length] ? relDate16 : date;
            NSString *col = [sv16 length] && [rd16 length] ? [NSString stringWithFormat:@"%@ \u00B7 %@", sv16, rd16] : ([sv16 length] ? sv16 : rd16);
            NSString *exp = [views length] && [date length] ? [NSString stringWithFormat:@"%@ \u00B7 %@", views, date] : col;
            if ([col length]) { slim[@"collapsedSubtitle"] = TRSimpleText(col); slim[@"expandedSubtitle"] = TRSimpleText(exp); }
        }
        if (meta[@"dateText"]) slim[@"dateText"] = meta[@"dateText"];
        if (meta[@"description"]) { slim[@"description"] = meta[@"description"]; slim[@"description_p"] = meta[@"description"]; }
        NSDictionary *own = [owner isKindOfClass:[NSDictionary class]] ? owner : nil;
        if (own) {
            NSMutableDictionary *so = [NSMutableDictionary dictionary];
            if (own[@"thumbnail"]) so[@"thumbnail"] = own[@"thumbnail"];
            if (own[@"title"]) so[@"title"] = own[@"title"];
            if (own[@"navigationEndpoint"]) so[@"navigationEndpoint"] = own[@"navigationEndpoint"];
            if (TRUsesSlimSection() && majorVersion() == 15 && own[@"subscriberCountText"]) {
                so[@"collapsedSubtitle"] = own[@"subscriberCountText"]; so[@"expandedSubtitle"] = own[@"subscriberCountText"];
            } else
            if (TRUsesSlimSection() && own[@"subscriberCountText"]) {
                // 17.x: "Channel  23.2K" - the count sits next to the name (the web says "23.2K subscribers")
                NSString *sc = TRTextOf(own[@"subscriberCountText"]);
                NSRange sp = [sc rangeOfString:@" " options:NSBackwardsSearch];
                NSString *shortSc = sp.location != NSNotFound && sp.location > 0 ? [sc substringToIndex:sp.location] : sc;
                if ([shortSc length]) { so[@"collapsedSubtitle"] = TRSimpleText(shortSc); so[@"expandedSubtitle"] = TRSimpleText(sc); }
            }
            NSString *ocid = TRDig(own, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]);
            TRNoteSubscribedFromPage(r, ocid); TRPrepareBell(ocid, TRTextOf(own[@"title"]));
            NSDictionary *sb = TRSubscribeButtonFor(ocid, NO);
            if (sb) {
                NSMutableDictionary *sbr = [[sb[@"subscribeButtonRenderer"] mutableCopy] autorelease];
                id cnt = own[@"subscriberCountText"];
                if (cnt) { sbr[@"shortSubscriberCountText"] = cnt; sbr[@"longSubscriberCountText"] = cnt; }
                so[@"subscribeButton"] = @{ @"subscribeButtonRenderer": sbr };
            }
            { // a live stream: the red ring with the LIVE badge around the channel picture (16.x+)
                id vcr = TRFindKey(r[@"contents"], @"videoViewCountRenderer", 0);
                NSArray *th = TRDig(so, @[@"thumbnail", @"thumbnails"]);
                if (majorVersion() >= 16 && [vcr isKindOfClass:[NSDictionary class]] && [vcr[@"isLive"] boolValue] && [th count]) {
                    NSMutableDictionary *ra = [NSMutableDictionary dictionaryWithDictionary:@{ @"avatar": so[@"thumbnail"], @"status": @0,
                        @"channelBadgeIcon": @{ @"iconType": @(TRIconNamed(@[@"LIVE_BADGE", @"LIVE"], 0, @"live badge")) } }];
                    if (so[@"navigationEndpoint"]) ra[@"clickAction"] = so[@"navigationEndpoint"];
                    so[@"channelReelAvatar"] = @{ @"channelReelAvatarRenderer": ra };
                    NSLog(@"[TubeReplacer] watch: live ring on the channel picture");
                }
            }
            slim[@"owner"] = @{ @"slimOwnerRenderer": so };
        }
        NSString *svid = meta[@"videoId"];
        if ([svid length]) {
            NSString *lt = TRTextOf(meta[@"likesCount"]) ?: @"Like";
            NSString *curLS = [meta[@"likeStatus"] intValue] == 0 && meta[@"likeStatus"] ? @"LIKE" : ([meta[@"likeStatus"] intValue] == 1 ? @"DISLIKE" : @"INDIFFERENT"); // what the account has now (the buttons start in that state)
            NSDictionary *likeBtn = @{ @"slimMetadataToggleButtonRenderer": @{
                @"target": @{ @"videoId": svid }, @"likeStatus": TRLikeStatusNum(curLS), @"isLike": @YES,
                @"button": @{ @"toggleButtonRenderer": @{
                    @"isToggled": @([curLS isEqualToString:@"LIKE"]), @"defaultIcon": @{ @"iconType": @16 }, @"toggledIcon": @{ @"iconType": @16 },
                    @"defaultText": TRSimpleText(lt), @"toggledText": TRSimpleText(lt),
                    @"defaultServiceEndpoint": @{ @"likeEndpoint": @{ @"status": @0, @"target": @{ @"videoId": svid } } },
                    @"toggledServiceEndpoint": @{ @"likeEndpoint": @{ @"status": @2, @"target": @{ @"videoId": svid } } } } } } };
            NSDictionary *dislikeBtn = @{ @"slimMetadataToggleButtonRenderer": @{
                @"target": @{ @"videoId": svid }, @"likeStatus": TRLikeStatusNum(curLS), @"isDislike": @YES,
                @"button": @{ @"toggleButtonRenderer": @{
                    @"isToggled": @([curLS isEqualToString:@"DISLIKE"]), @"defaultIcon": @{ @"iconType": @51 }, @"toggledIcon": @{ @"iconType": @51 },
                    @"defaultText": TRSimpleText(TRRYDDislikeText(svid) ?: @"Dislike"), @"toggledText": TRSimpleText(TRRYDDislikeText(svid) ?: @"Dislike"),
                    @"defaultServiceEndpoint": @{ @"likeEndpoint": @{ @"status": @1, @"target": @{ @"videoId": svid } } },
                    @"toggledServiceEndpoint": @{ @"likeEndpoint": @{ @"status": @2, @"target": @{ @"videoId": svid } } } } } } };
            NSMutableArray *btns = [NSMutableArray arrayWithObjects:likeBtn, dislikeBtn, nil];
            NSDictionary *shareEp = meta[@"shareButton"][@"buttonRenderer"][@"navigationEndpoint"];
            if (shareEp) [btns addObject:@{ @"slimMetadataButtonRenderer": @{ @"button": @{ @"buttonRenderer": @{
                @"style": @"STYLE_DEFAULT", @"size": @"SIZE_DEFAULT", @"isDisabled": @NO, @"text": TRSimpleText(@"Share"),
                @"icon": @{ @"iconType": @(TRWatchShareIcon()) }, @"navigationEndpoint": shareEp } } } }];
            // Save: the app's own download button (placeholder until it knows the video can be saved)
            [btns addObject:@{ @"slimMetadataButtonRenderer": @{ @"isOfflineButtonPlaceholder": @YES, @"button": @{ @"buttonRenderer": @{
                @"style": @"STYLE_DEFAULT", @"size": @"SIZE_DEFAULT", @"isDisabled": @NO, @"text": TRSimpleText((majorVersion() >= 15 && majorVersion() <= 19) ? @"Download" : @"Save"),
                @"icon": @{ @"iconType": @57 },
                @"serviceEndpoint": @{ @"offlineVideoEndpoint": @{ @"videoId": svid } } } } } }];
            [btns addObject:@{ @"slimMetadataButtonRenderer": @{ @"button": @{ @"buttonRenderer": @{
                @"style": @"STYLE_DEFAULT", @"size": @"SIZE_DEFAULT", @"isDisabled": @NO, @"text": TRSimpleText((majorVersion() >= 15 && majorVersion() <= 19) ? @"Save" : @"Add to"),
                // 14.x / 15.x: Save is the stacked-boxes-with-a-plus icon (LIBRARY_ADD), not the older list-with-a-plus
                @"icon": @{ @"iconType": @(majorVersion() >= 14 ? TRIconNamed(@[@"LIBRARY_ADD", @"PLAYLIST_ADD"], 46, @"save") : 46) },
                @"navigationEndpoint": @{ @"addToPlaylistEndpoint": @{ @"videoId": svid } } } } } }];
            slim[@"buttons"] = btns;
            if (majorVersion() >= 16 && NSClassFromString(@"YTFullscreenEngagementOverlayController")) {
                // full screen (16.x - 20.x): like, dislike, comments, save, share round buttons bottom left, "More videos" bottom right
                NSMutableArray *fb = [NSMutableArray arrayWithObjects:likeBtn, dislikeBtn, nil];
                [fb addObject:@{ @"slimMetadataButtonRenderer": @{ @"button": @{ @"buttonRenderer": @{
                    @"style": @"STYLE_DEFAULT", @"size": @"SIZE_DEFAULT", @"isDisabled": @NO, @"text": TRSimpleText(@"Comments"),
                    @"icon": @{ @"iconType": @(TRIconNamed(@[@"COMMENT"], 0, @"comment")) },
                    @"navigationEndpoint": @{ @"showEngagementPanelEndpoint": @{ @"panelIdentifier": @"engagement-panel-comments-section" } } } } } }];
                [fb addObject:btns[[btns count] - 1]];                     // save (add to playlist)
                if (shareEp) [fb addObject:btns[2]];                        // share
                NSMutableDictionary *po = [NSMutableDictionary dictionaryWithDictionary:[r[@"playerOverlays"] isKindOfClass:[NSDictionary class]] ? r[@"playerOverlays"] : @{}];
                NSMutableDictionary *por = [NSMutableDictionary dictionaryWithDictionary:[po[@"playerOverlayRenderer"] isKindOfClass:[NSDictionary class]] ? po[@"playerOverlayRenderer"] : @{}];
                NSMutableDictionary *fe = [NSMutableDictionary dictionaryWithObject:@{ @"fullscreenEngagementActionBarRenderer": @{ @"actionBarButtons": fb } } forKey:@"actionBar"];
                if (meta[@"title"]) fe[@"title"] = meta[@"title"];
                por[@"fullscreenEngagement"] = @{ @"fullscreenEngagementOverlayRenderer": fe };
                po[@"playerOverlayRenderer"] = por; r[@"playerOverlays"] = po;
                NSLog(@"[TubeReplacer] watch: full screen engagement bar (%lu buttons)", (unsigned long)[fb count]);
            }
        }
        [top removeAllObjects];
        gTRHedgeSection = nil;
        NSLog(@"[TubeReplacer] watch header path: slimWatch=%d slimSection=%d hedge16=%d (cell=%d section=%d info=%d)", TRUsesSlimWatch(), TRUsesSlimSection(), majorVersion() == 16,
              NSClassFromString(@"YTSlimVideoMetadataCellController") != nil, NSClassFromString(@"YTSlimVideoMetadataSectionController") != nil, NSClassFromString(@"YTSlimVideoInformationCellController") != nil);
        if (majorVersion() == 16 && !TRUsesSlimSection()) {
            // 16.x: unknown which of the two headers it draws; hand over both
            BOOL toSL16 = NO;
            NSDictionary *sec16 = TRSlimSection(slim, &toSL16);
            if (sec16 && toSL16) gTRHedgeSection = @{ @"slimVideoMetadataSectionRenderer": sec16 };
            [top addObject:@{ @"slimVideoMetadataRenderer": slim }];
        } else
        if (TRUsesSlimSection()) {
            BOOL toSL = NO;
            NSDictionary *secd = TRSlimSection(slim, &toSL);
            gTRSlimToSectionList = toSL;
            [top addObject:secd ? @{ @"slimVideoMetadataSectionRenderer": secd } : @{ @"slimVideoMetadataRenderer": slim }];
        } else
        [top addObject:@{ @"slimVideoMetadataRenderer": slim }];
    }
    // related videos
    NSMutableArray *related = [NSMutableArray array];
    id sec = tcol[@"secondaryResults"];
    NSMutableArray *stack = sec ? [NSMutableArray arrayWithObject:sec] : [NSMutableArray array];
    while ([stack count] && [related count] < 40) {
        id n = [stack objectAtIndex:0]; [stack removeObjectAtIndex:0];
        if ([n isKindOfClass:[NSDictionary class]]) {
            if (n[@"compactVideoRenderer"]) { [related addObject:@{ @"compactVideoRenderer": n[@"compactVideoRenderer"] }]; continue; }
            [stack addObjectsFromArray:[n allValues]];
        } else if ([n isKindOfClass:[NSArray class]]) [stack addObjectsFromArray:n];
    }
    @try { TRBackfillRelatedViews(related); } @catch (NSException *e) {}
    if (majorVersion() == 16) for (NSUInteger i = 0; i < [related count]; i++) {
        NSDictionary *cv0 = related[i][@"compactVideoRenderer"];
        if (![cv0 isKindOfClass:[NSDictionary class]] || ![cv0[@"videoId"] length]) continue;
        NSMutableDictionary *cv = [NSMutableDictionary dictionaryWithDictionary:cv0];
        if (!cv[@"viewCountText"] && cv[@"shortViewCountText"]) cv[@"viewCountText"] = cv[@"shortViewCountText"];
        if (!cv[@"shortViewCountText"] && cv[@"viewCountText"]) cv[@"shortViewCountText"] = cv[@"viewCountText"];
        if (!cv[@"menu"]) cv[@"menu"] = TRVideoMenu16(cv[@"videoId"]);
        related[i] = @{ @"compactVideoRenderer": cv };
        if (i == 0) NSLog(@"[TubeReplacer] 16.x related: first card views=%@ age=%@", TRTextOf(cv[@"shortViewCountText"]) ?: @"-", TRTextOf(cv[@"publishedTimeText"]) ?: @"-");
    }
    {
        NSString *r0 = [related count] ? TRDig(related[0], @[@"compactVideoRenderer", @"videoId"]) : nil;
        NSLog(@"[TubeReplacer] watch next %@: %lu related, first %@", vid ?: @"-", (unsigned long)[related count], r0 ?: @"-");
    }
    NSMutableArray *sections = [NSMutableArray arrayWithObject:@{ @"itemSectionRenderer": @{ @"contents": top } }];
    if (TRUsesSlimSection() && gTRSlimToSectionList) {   // the header section sits in the section list itself, not inside an item section
        for (id t in [[top copy] autorelease]) if ([t isKindOfClass:[NSDictionary class]] && t[@"slimVideoMetadataSectionRenderer"]) { [top removeObject:t]; [sections insertObject:t atIndex:0]; }
        if (![top count]) [sections removeObjectAtIndex:[sections count] > 1 ? 1 : 0];
    }
    if (gTRHedgeSection) { [sections insertObject:gTRHedgeSection atIndex:0]; gTRHedgeSection = nil; }
    if (NSClassFromString(@"YTDistillerCommentsFeedSectionController") && !NSClassFromString(@"YTCommentThreadCellController") && [vid length]) {
        // 2.3.1 - 10.x draw comments from a section controller that is created for a commentsRenderer (it then asks the distiller service, see below)
        NSString *chan = TRDig(owner, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]) ?: @"";
        // the section list accepts commentsRenderer directly (YTISectionListSupportedRenderers); inside an item section it is ignored
        [sections addObject:@{ @"commentsRenderer": @{
            @"videoId": vid, @"channelId": chan, @"ownerId": chan, @"isDistiller": @YES, @"privacyStatus": @0 } }];
    }
    // 13.x draws compactVideoRenderer rows with the same cell as the other versions; the old "Up next" shelf with a vertical list never showed any rows
    if ([related count] && TRUsesSlimWatch()) {
        // 13.x: "Up next" header with the autoplay switch (a shelf must sit directly in the section list, like on 10.2x)
        NSDictionary *tb = @{ @"isToggled": @(!TRAutonavOff13()), @"defaultText": TRSimpleText(@"Autoplay"), @"toggledText": TRSimpleText(@"Autoplay") };
        [sections addObject:@{ @"shelfRenderer": @{ @"title": TRSimpleText(@"Up next"),
            @"autonavToggle": @{ @"toggleButtonRenderer": tb },
            @"content": @{ @"verticalListRenderer": @{ @"items": related } } } }];
        NSLog(@"[TubeReplacer] 13.x watch: Up next shelf with %lu video(s)", (unsigned long)[related count]);
    } else if ([related count]) [sections addObject:@{ @"itemSectionRenderer": @{ @"contents": related } }];
    NSMutableDictionary *single = [NSMutableDictionary dictionaryWithObject:@{ @"results": @{ @"contents": sections } } forKey:@"results"];
    id pl = TRDig(tcol, @[@"playlist", @"playlist"]);
    if ([pl isKindOfClass:[NSDictionary class]]) single[@"playlist"] = @{ @"playlist": pl };
    if (TRUsesSlimWatch() && [tcol[@"autoplay"] isKindOfClass:[NSDictionary class]]) {
        gTRWatchInPlaylist = [pl isKindOfClass:[NSDictionary class]];
        id ap = tcol[@"autoplay"];
        if (TRAutonavOff13()) { // 13.x with Autoplay off: no autoplay video, so nothing plays after this one
            NSData *ad = [NSJSONSerialization dataWithJSONObject:ap options:0 error:nil];
            NSMutableDictionary *am = ad ? [NSJSONSerialization JSONObjectWithData:ad options:NSJSONReadingMutableContainers error:nil] : nil;
            NSMutableArray *sets = TRDig(am, @[@"autoplay", @"sets"]);
            int removed = 0;
            if ([sets isKindOfClass:[NSMutableArray class]]) for (id st in sets) if ([st isKindOfClass:[NSMutableDictionary class]] && st[@"autoplayVideo"]) { [st removeObjectForKey:@"autoplayVideo"]; removed++; }
            if (am) ap = am;
            NSLog(@"[TubeReplacer] 13.x autoplay off (setting %d, request %d): removed %d autoplay video(s)", gTRAutonavSetting, gTRReqAutonav, removed);
        }
        single[@"autoplay"] = ap;
    }
    if (!TRUsesSlimWatch() && NSClassFromString(@"YTIAutoplayRenderer_AutoplaySet")) {
        // Autoplay / back / next: the app asks autoplay.sets[mode] for the endpoints (normal = 1, shuffle = 2, loop = 3, both = 4).
        // Inside a playlist they are the neighbours in the playlist panel; elsewhere (11.x+) the first suggestion.
        NSMutableDictionary *(^ep)(id) = ^NSMutableDictionary *(id nav) {
            NSDictionary *we = [nav isKindOfClass:[NSDictionary class]] ? nav[@"watchEndpoint"] : nil;
            return [we isKindOfClass:[NSDictionary class]] && [we[@"videoId"] length] ? [NSMutableDictionary dictionaryWithObject:we forKey:@"watchEndpoint"] : nil;
        };
        NSArray *pitems = [pl isKindOfClass:[NSDictionary class]] && [pl[@"contents"] isKindOfClass:[NSArray class]] ? pl[@"contents"] : nil;
        NSMutableArray *eps = [NSMutableArray array]; NSInteger cur = -1;
        for (id it in pitems) {
            NSDictionary *pv = [it isKindOfClass:[NSDictionary class]] ? it[@"playlistPanelVideoRenderer"] : nil;
            id e = ep(pv[@"navigationEndpoint"]);
            if (!e) continue;
            if ([pv[@"selected"] boolValue]) cur = (NSInteger)[eps count];
            [eps addObject:e];
        }
        if (cur < 0 && [eps count] && [pl[@"currentIndex"] respondsToSelector:@selector(integerValue)]) cur = MIN([pl[@"currentIndex"] integerValue], (NSInteger)[eps count] - 1);
        NSDictionary *nextEp = nil, *prevEp = nil, *firstEp = nil, *lastEp = nil;
        if (cur >= 0 && [eps count] > 1) {
            nextEp = cur + 1 < (NSInteger)[eps count] ? eps[cur + 1] : nil;
            prevEp = cur > 0 ? eps[cur - 1] : nil;
            firstEp = eps[0]; lastEp = [eps lastObject];
        } else if (majorVersion() >= 11 && [related count] && related[0][@"compactVideoRenderer"]) {
            nextEp = ep(related[0][@"compactVideoRenderer"][@"navigationEndpoint"]);
        }
        // a normal video: only the autoplay video (the "Up next" countdown plays it), no next / previous buttons like a playlist
        if (nextEp || prevEp) {
            NSMutableArray *sets = [NSMutableArray array];
            for (NSNumber *md in @[@1, @2, @3, @4]) {
                BOOL loop = [md intValue] >= 3;
                NSDictionary *n = nextEp ?: (loop ? firstEp : nil), *p = prevEp ?: (loop ? lastEp : nil);
                NSMutableDictionary *set = [NSMutableDictionary dictionaryWithObject:md forKey:@"mode"];
                // outside a playlist the next suggestion only autoplays when the app's autoplay switch is on
                BOOL autoOK = cur >= 0 || (gTRAutoplayOn != 0 && gTRAutonavSetting != 3 && !(majorVersion() <= 13 && gTRReqAutonav == 3));
                if (majorVersion() <= 13 && cur < 0) NSLog(@"[TubeReplacer] %d.x autoplay: app says autonavState %d -> %@", (int)majorVersion(), gTRReqAutonav, autoOK ? @"next video autoplays" : @"no autoplay video");
                if (n) { if (autoOK) set[@"autoplayVideo"] = n; if (cur >= 0) set[@"nextButtonVideo"] = n; }
                if (p && cur >= 0) set[@"previousButtonVideo"] = p;
                [sets addObject:set];
            }
            single[@"autoplay"] = @{ @"autoplay": @{ @"countDownSecs": @8, @"sets": sets } };
            gTRWatchInPlaylist = cur >= 0;
            NSLog(@"[TubeReplacer] %d.x watch: autoplay sets (%@, prev=%d next=%d, panel %lu, autoplay switch %d)", (int)majorVersion(), cur >= 0 ? @"playlist" : @"suggestion", prevEp != nil, nextEp != nil, (unsigned long)[eps count], gTRAutoplayOn);
        }
    }
    {
        // the autoplay switch on the player: the web sends no thumb icons; the app draws play (on) / pause (off) in the knob
        NSDictionary *po = r[@"playerOverlays"];
        NSDictionary *as = TRDig(po, @[@"playerOverlayRenderer", @"autonavToggle", @"autoplaySwitchButtonRenderer"]);
        if ([as isKindOfClass:[NSDictionary class]] && NSClassFromString(@"YTIAutoplaySwitchButtonRenderer")) {
            NSMutableDictionary *a2 = [[as mutableCopy] autorelease];
            if (!a2[@"enabledThumbIcon"]) a2[@"enabledThumbIcon"] = @{ @"iconType": @(TRIconNamed(@[@"AUTOPLAY_ON"], 722, @"autoplay on")) };
            if (!a2[@"disabledThumbIcon"]) a2[@"disabledThumbIcon"] = @{ @"iconType": @(TRIconNamed(@[@"AUTOPLAY_OFF"], 723, @"autoplay off")) };
            // the web's own switch state would turn the app's switch back on with every new video: keep the user's choice
            if (gTRAutoplayOn >= 0) a2[@"enabled"] = @(gTRAutoplayOn != 0);
            NSMutableDictionary *por = [[po[@"playerOverlayRenderer"] mutableCopy] autorelease];
            NSMutableDictionary *at = [[por[@"autonavToggle"] mutableCopy] autorelease];
            at[@"autoplaySwitchButtonRenderer"] = a2; por[@"autonavToggle"] = at;
            NSMutableDictionary *po2 = [[po mutableCopy] autorelease]; po2[@"playerOverlayRenderer"] = por;
            r[@"playerOverlays"] = po2;
        } else if (majorVersion() >= 14 && NSClassFromString(@"YTIAutoplaySwitchButtonRenderer")) {
            // 14.x / 15.x show the autoplay switch on top of the player only when the overlay carries its renderer
            // (-[YTMainAppControlsOverlayView updateAutonavSwitchAvailability]); the web did not send one: build it
            BOOL on = gTRAutoplayOn >= 0 ? gTRAutoplayOn != 0 : !TRAutonavOff13();
            NSDictionary *a2 = @{ @"enabled": @(on),
                @"onEnabledCommand": @{ @"setSettingEndpoint": @{ @"settingItemId": @"407", @"boolValue": @YES, @"settingItemIdForClient": @"AUTONAV_FOR_DESKTOP" } },
                @"onDisabledCommand": @{ @"setSettingEndpoint": @{ @"settingItemId": @"407", @"boolValue": @NO, @"settingItemIdForClient": @"AUTONAV_FOR_DESKTOP" } },
                @"enabledAccessibilityData": @{ @"accessibilityData": @{ @"label": @"Autoplay is on" } },
                @"disabledAccessibilityData": @{ @"accessibilityData": @{ @"label": @"Autoplay is off" } },
                @"enabledThumbIcon": @{ @"iconType": @(TRIconNamed(@[@"AUTOPLAY_ON"], 722, @"autoplay on")) },
                @"disabledThumbIcon": @{ @"iconType": @(TRIconNamed(@[@"AUTOPLAY_OFF"], 723, @"autoplay off")) } };
            NSMutableDictionary *po2 = [po isKindOfClass:[NSDictionary class]] ? [[po mutableCopy] autorelease] : [NSMutableDictionary dictionary];
            NSMutableDictionary *por = [po2[@"playerOverlayRenderer"] isKindOfClass:[NSDictionary class]] ? [[po2[@"playerOverlayRenderer"] mutableCopy] autorelease] : [NSMutableDictionary dictionary];
            por[@"autonavToggle"] = @{ @"autoplaySwitchButtonRenderer": a2 };
            po2[@"playerOverlayRenderer"] = por; r[@"playerOverlays"] = po2;
            NSLog(@"[TubeReplacer] %d.x watch: autoplay switch on the player built (%@)", (int)majorVersion(), on ? @"on" : @"off");
        }
    }
    if (TRUsesSlimWatch() && majorVersion() <= 15) @try {
        // 13.x: the "Up next" popup at the end of a video is the player overlay's playerOverlayAutoplayRenderer; without one (or with
        // no countdown) the app jumps to the next video right away. Fill it in from the first suggestion and give it a countdown.
        NSDictionary *cv = [related count] ? related[0][@"compactVideoRenderer"] : nil;
        NSData *pd = [r[@"playerOverlays"] isKindOfClass:[NSDictionary class]] ? [NSJSONSerialization dataWithJSONObject:r[@"playerOverlays"] options:0 error:nil] : nil;
        NSMutableDictionary *po = (pd ? [NSJSONSerialization JSONObjectWithData:pd options:NSJSONReadingMutableContainers error:nil] : nil) ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *por = [po[@"playerOverlayRenderer"] isKindOfClass:[NSMutableDictionary class]] ? po[@"playerOverlayRenderer"] : [NSMutableDictionary dictionary];
        po[@"playerOverlayRenderer"] = por;
        NSMutableDictionary *ar = [TRDig(por, @[@"autoplay", @"playerOverlayAutoplayRenderer"]) isKindOfClass:[NSMutableDictionary class]] ? TRDig(por, @[@"autoplay", @"playerOverlayAutoplayRenderer"]) : nil;
        BOOL built = NO;
        if (ar) NSLog(@"[TubeReplacer] 13.x Up next popup: the web's has keys %@", [[ar allKeys] componentsJoinedByString:@","]);
        if (!ar && [cv isKindOfClass:[NSDictionary class]] && cv[@"navigationEndpoint"]) { // none from the web: build one (2.0.556 always built one and crashed)
            ar = [NSMutableDictionary dictionary]; built = YES;
            ar[@"title"] = TRSimpleText(@"Up next");
            if (cv[@"title"]) ar[@"videoTitle"] = cv[@"title"];
            if (cv[@"shortBylineText"] ?: cv[@"longBylineText"]) ar[@"byline"] = cv[@"shortBylineText"] ?: cv[@"longBylineText"];
            if (cv[@"thumbnail"]) ar[@"background"] = cv[@"thumbnail"];
            ar[@"nextEndpoint"] = cv[@"navigationEndpoint"];
            por[@"autoplay"] = [NSMutableDictionary dictionaryWithObject:ar forKey:@"playerOverlayAutoplayRenderer"];
        }
        if (ar) {
            if ([ar[@"countDownSecs"] intValue] < 8) ar[@"countDownSecs"] = @8;
            if (!ar[@"cancelText"]) ar[@"cancelText"] = TRSimpleText(@"Cancel");
            if (!ar[@"pauseText"]) ar[@"pauseText"] = TRSimpleText(@"Autoplay is paused");
            if (!ar[@"title"]) ar[@"title"] = TRSimpleText(@"Up next");
            if (!ar[@"nextEndpoint"] && cv[@"navigationEndpoint"]) ar[@"nextEndpoint"] = cv[@"navigationEndpoint"];
            for (NSArray *bt in @[ @[@"nextButton", @"Play now"], @[@"cancelButton", @"Cancel"] ]) {
                NSMutableDictionary *br = [TRDig(ar, @[bt[0], @"buttonRenderer"]) isKindOfClass:[NSMutableDictionary class]] ? TRDig(ar, @[bt[0], @"buttonRenderer"]) : nil;
                if (!br) { br = [NSMutableDictionary dictionary]; ar[bt[0]] = [NSMutableDictionary dictionaryWithObject:br forKey:@"buttonRenderer"]; }
                if (!TRTextOf(br[@"text"])) br[@"text"] = TRSimpleText(bt[1]);
                if ([bt[0] isEqualToString:@"nextButton"] && !br[@"navigationEndpoint"] && ar[@"nextEndpoint"]) br[@"navigationEndpoint"] = ar[@"nextEndpoint"];
            }
            r[@"playerOverlays"] = po;
        }
        NSMutableDictionary *ap = [single[@"autoplay"] isKindOfClass:[NSDictionary class]] ? [[single[@"autoplay"] mutableCopy] autorelease] : nil;
        NSMutableDictionary *ai = [ap[@"autoplay"] isKindOfClass:[NSDictionary class]] ? [[ap[@"autoplay"] mutableCopy] autorelease] : nil;
        if (ai && [ai[@"countDownSecs"] intValue] < 8) { ai[@"countDownSecs"] = @8; ap[@"autoplay"] = ai; single[@"autoplay"] = ap; }
        NSLog(@"[TubeReplacer] 13.x Up next popup: %@ (countdown %@s)", ar ? (built ? @"built from the first suggestion" : @"from the web") : @"none", ar[@"countDownSecs"] ?: @"-");
    } @catch (NSException *e) {}
    {
        NSDictionary *lc = r[kTRRawLiveChatKey];
        if (lc && NSClassFromString(@"YTIGetLiveChatRequest")) TRAddLiveChat(r, single, lc);
    }
    r[@"contents"] = @{ @"singleColumnWatchNextResults": single };
}

static void TRTranslateWatchNextLegacy(NSMutableDictionary *r) {
    id tcol = TRDig(r, @[@"contents", @"twoColumnWatchNextResults"]);
    if (![tcol isKindOfClass:[NSDictionary class]]) return;
    id primary = TRFindKey(tcol[@"results"], @"videoPrimaryInfoRenderer", 0);
    id secondary = TRFindKey(tcol[@"results"], @"videoSecondaryInfoRenderer", 0);
    NSMutableArray *top = [NSMutableArray array];
    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    if ([primary isKindOfClass:[NSDictionary class]]) {
        if (primary[@"title"]) meta[@"title"] = primary[@"title"];
        id vc = TRDig(primary, @[@"viewCount", @"videoViewCountRenderer", @"viewCount"]);
        if (vc) meta[@"viewCountText"] = vc;
        id sv = TRDig(primary, @[@"viewCount", @"videoViewCountRenderer", @"shortViewCount"]);
        if (sv) meta[@"shortViewCountText"] = sv;
        if (primary[@"dateText"]) meta[@"dateText"] = primary[@"dateText"];
    }
    if ([secondary isKindOfClass:[NSDictionary class]]) {
        id d = secondary[@"attributedDescription"];
        NSString *content = [d isKindOfClass:[NSDictionary class]] ? d[@"content"] : nil;
        if ([content length]) meta[@"description"] = TRSimpleText(content);
    }
    meta[@"allowRatings"] = @YES; meta[@"allowActions"] = @YES;
    id vid = TRDig(r, @[@"currentVideoEndpoint", @"watchEndpoint", @"videoId"]);
    if (vid) meta[@"videoId"] = vid;
    [top addObject:@{ @"videoMetadataRenderer": meta }];
    id owner = [secondary isKindOfClass:[NSDictionary class]] ? TRDig(secondary, @[@"owner", @"videoOwnerRenderer"]) : nil;
    if ([owner isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *mo = [[owner mutableCopy] autorelease];
        if (![TRDig(mo, @[@"subscribeButton", @"subscribeButtonRenderer"]) isKindOfClass:[NSDictionary class]]) {
            NSString *ocid = TRDig(mo, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]);
            TRNoteSubscribedFromPage(r, ocid); TRPrepareBell(ocid, TRTextOf(mo[@"title"]));
            NSDictionary *sb = TRSubscribeButtonFor(ocid, NO);
            if (sb) mo[@"subscribeButton"] = sb;
        }
        [top addObject:@{ @"videoOwnerRenderer": mo }];
    }
    // related videos
    NSMutableArray *related = [NSMutableArray array];
    id sec = tcol[@"secondaryResults"];
    NSMutableArray *stack = sec ? [NSMutableArray arrayWithObject:sec] : [NSMutableArray array];
    while ([stack count] && [related count] < 40) {
        id n = [stack objectAtIndex:0]; [stack removeObjectAtIndex:0];
        if ([n isKindOfClass:[NSDictionary class]]) {
            if (n[@"compactVideoRenderer"]) { [related addObject:@{ @"compactVideoRenderer": n[@"compactVideoRenderer"] }]; continue; }
            [stack addObjectsFromArray:[n allValues]];
        } else if ([n isKindOfClass:[NSArray class]]) [stack addObjectsFromArray:n];
    }
    NSMutableArray *sections = [NSMutableArray arrayWithObject:@{ @"itemSectionRenderer": @{ @"contents": top } }];
    if ([related count]) [sections addObject:@{ @"itemSectionRenderer": @{ @"contents": related } }];
    r[@"contents"] = @{ @"twoColumnWatchNextResults": @{ @"results": @{ @"results": @{ @"contents": sections } } } };
}

// 2.1.x / 2.2.x read twoColumnWatchNextResults; 2.3.1+ read singleColumnWatchNextResults
static void TRTranslateWatchNext(NSMutableDictionary *r) {
    NSString *v = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleShortVersionString"];
    if ([v hasPrefix:@"2.1."] || [v hasPrefix:@"2.2."]) TRTranslateWatchNextLegacy(r);
    else TRTranslateWatchNextModern(r);
}

// Channel tabs: the apps lay shelves out as carousels that need data this bridge can't give them
// (they render as empty lines), so flatten shelves into plain compact-renderer lists.
static NSDictionary *TRFlattenChannelTab(NSDictionary *tab) {
    if (![tab isKindOfClass:[NSDictionary class]]) return tab;
    NSDictionary *tr = tab[@"tabRenderer"];
    NSDictionary *sl = TRDig(tr, @[@"content", @"sectionListRenderer"]);
    if (![sl isKindOfClass:[NSDictionary class]]) return tab;
    NSMutableArray *outSecs = [NSMutableArray array];
    NSMutableArray *flat = [NSMutableArray array];
    BOOL padShelves = majorVersion() == 13 && [[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad && [tr[@"title"] isEqual:@"Home"];
    for (NSDictionary *sec in ([sl[@"contents"] isKindOfClass:[NSArray class]] ? sl[@"contents"] : @[])) {
        NSArray *cs = TRDig(sec, @[@"itemSectionRenderer", @"contents"]);
        if (![cs isKindOfClass:[NSArray class]]) { [outSecs addObject:sec]; continue; }
        for (NSDictionary *c in cs) {
            NSDictionary *shelf = c[@"shelfRenderer"];
            if (!shelf) {
                if (c[@"channelVideoPlayerRenderer"] && majorVersion() == 16) {
                    // 16.x Home tab: the channel's featured video first (thumbnail, title, views and age)
                    NSDictionary *fv = c[@"channelVideoPlayerRenderer"];
                    NSString *fid = [fv[@"videoId"] isKindOfClass:[NSString class]] ? fv[@"videoId"] : nil;
                    if ([fid length]) {
                        NSMutableDictionary *cv = [NSMutableDictionary dictionaryWithDictionary:@{ @"videoId": fid,
                            @"thumbnail": @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", fid], @"width": @320, @"height": @180 } ] },
                            @"navigationEndpoint": @{ @"watchEndpoint": @{ @"videoId": fid } } }];
                        if (fv[@"title"]) cv[@"title"] = fv[@"title"];
                        if (fv[@"viewCountText"]) { cv[@"viewCountText"] = fv[@"viewCountText"]; cv[@"shortViewCountText"] = fv[@"viewCountText"]; }
                        if (fv[@"publishedTimeText"]) cv[@"publishedTimeText"] = fv[@"publishedTimeText"];
                        [flat insertObject:@{ @"compactVideoRenderer": cv } atIndex:0];
                        NSLog(@"[TubeReplacer] channel Home: featured video %@ first", fid);
                    }
                    continue;
                }
                if (c[@"channelVideoPlayerRenderer"]) continue;
                [flat addObject:c]; continue;
            }
            if (padShelves) {
                // 13.x iPad Home tab: each shelf stays a titled section of its own with its cards in a grid (TRGridifyChannel turns
                // the cards into grid cards once they are normalized)
                NSArray *items = nil;
                for (NSString *k in @[@"horizontalListRenderer", @"verticalListRenderer", @"gridRenderer", @"expandedShelfContentsRenderer"]) {
                    NSArray *it = TRDig(shelf, @[@"content", k, @"items"]); if ([it isKindOfClass:[NSArray class]]) { items = it; break; }
                }
                if ([items count]) {
                    NSMutableDictionary *ns = [NSMutableDictionary dictionaryWithObject:@{ @"gridRenderer": @{ @"items": items } } forKey:@"content"];
                    NSString *st = TRTextOf(shelf[@"title"]);
                    ns[@"title"] = TRSimpleText([st length] ? st : @"Videos");
                    NSString *sub = TRTextOf(shelf[@"subtitle"]) ?: TRTextOf(shelf[@"description"]);
                    if ([sub length]) ns[@"subtitle"] = TRSimpleText(sub);
                    id ep = TRDig(shelf, @[@"title", @"runs", @0, @"navigationEndpoint"]) ?: shelf[@"endpoint"];
                    if ([ep isKindOfClass:[NSDictionary class]]) ns[@"endpoint"] = ep;
                    ns[@"trChannelShelf"] = @YES;
                    if ([flat count]) { [outSecs addObject:@{ @"itemSectionRenderer": @{ @"contents": [[flat copy] autorelease] } }]; [flat removeAllObjects]; }
                    [outSecs addObject:@{ @"shelfRenderer": ns }];
                }
                continue;
            }
            for (NSString *k in @[@"horizontalListRenderer", @"verticalListRenderer", @"gridRenderer", @"expandedShelfContentsRenderer"]) {
                NSArray *items = TRDig(shelf, @[@"content", k, @"items"]);
                if ([items isKindOfClass:[NSArray class]]) { [flat addObjectsFromArray:items]; break; }
            }
        }
    }
    if ([flat count]) { if (padShelves) [outSecs addObject:@{ @"itemSectionRenderer": @{ @"contents": flat } }]; else [outSecs insertObject:@{ @"itemSectionRenderer": @{ @"contents": flat } } atIndex:0]; }
    NSMutableDictionary *ns = [[sl mutableCopy] autorelease];
    ns[@"contents"] = outSecs;
    NSMutableDictionary *ntr = [[tr mutableCopy] autorelease];
    ntr[@"content"] = @{ @"sectionListRenderer": ns };
    return @{ @"tabRenderer": ntr };
}


static NSDictionary *TRAccountParams(void);
static void TRCollectKey(id n, NSString *key, NSMutableArray *out, int depth);
static void TRPostInnerTube(NSString *endpoint, NSDictionary *body, void (^cb)(NSDictionary *json, NSInteger code, NSError *err));
static void TRCacheTranscriptParamsFrom(NSString *videoID, id json);
// ---- comments (2.3.1+): the web's comment threads -> the apps' commentThreadRenderer ----
static NSDictionary *TRCommentEntity(NSDictionary *json, NSString *cid) {
    NSArray *muts = TRDig(json, @[@"frameworkUpdates", @"entityBatchUpdate", @"mutations"]);
    if (![muts isKindOfClass:[NSArray class]] || ![cid length]) return nil;
    for (NSDictionary *m in muts) {
        NSDictionary *p = TRDig(m, @[@"payload", @"commentEntityPayload"]);
        if ([p isKindOfClass:[NSDictionary class]] && [TRDig(p, @[@"properties", @"commentId"]) isEqual:cid]) return p;
    }
    return nil;
}

// createReplyParams per comment (only present for signed-in requests); scanned once per response
static NSDictionary *TRReplyParamMap(NSDictionary *json) {
    static NSDictionary *lastJSON = nil; static NSDictionary *lastMap = nil;
    @synchronized ([NSNull null]) {
        if (lastJSON == json && lastMap) return lastMap;
    }
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    NSArray *muts = TRDig(json, @[@"frameworkUpdates", @"entityBatchUpdate", @"mutations"]);
    for (NSDictionary *m in ([muts isKindOfClass:[NSArray class]] ? muts : @[])) {
        id pl = m[@"payload"];
        id rp = TRFindKey(pl, @"createReplyParams", 0);
        if (![rp isKindOfClass:[NSString class]]) continue;
        id mid = TRFindKey(pl, @"commentId", 0);
        if ([mid isKindOfClass:[NSString class]]) map[mid] = rp;
    }
    @synchronized ([NSNull null]) { lastJSON = json; lastMap = [map retain]; }
    return map;
}
static NSArray *TRAllReplyParams(NSDictionary *json) { // [{p: params, d: decoded bytes as latin1}]
    static NSDictionary *lastJSON = nil; static NSArray *lastList = nil;
    @synchronized ([NSNull null]) { if (lastJSON == json && lastList) return lastList; }
    NSMutableArray *found = [NSMutableArray array], *list = [NSMutableArray array];
    TRCollectKey(json, @"createReplyParams", found, 0);
    for (id pstr in found) {
        if (![pstr isKindOfClass:[NSString class]]) continue;
        NSString *b64 = [[[pstr stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"] stringByReplacingOccurrencesOfString:@"%3D" withString:@"="];
        while ([b64 length] % 4) b64 = [b64 stringByAppendingString:@"="];
        NSData *raw = [NSData dataWithBase64EncodedString:b64];
        NSString *rs = raw ? [[[NSString alloc] initWithData:raw encoding:NSISOLatin1StringEncoding] autorelease] : @"";
        [list addObject:@{ @"p": pstr, @"d": rs ?: @"" }];
    }
    NSLog(@"[TubeReplacer] comment reply params in response: %lu", (unsigned long)[list count]);
    @synchronized ([NSNull null]) { lastJSON = json; lastList = [list retain]; }
    return list;
}
static NSString *TRReplyParamsFor(NSDictionary *json, id vm, NSString *cid) {
    id v = vm ? TRFindKey(vm, @"createReplyParams", 0) : nil;
    if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    if (![cid length]) return nil;
    NSString *m = TRReplyParamMap(json)[cid];
    if ([m length]) return m;
    for (NSDictionary *e in TRAllReplyParams(json)) if ([e[@"d"] rangeOfString:cid].location != NSNotFound) return e[@"p"];
    return nil;
}
// like / dislike tokens of every comment (performCommentActionEndpoint.action), found by walking the whole response
static void TRWalkCommentActions(id n, NSString *path, NSMutableArray *out, int depth) {
    if (depth > 40 || [out count] > 400) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id e in n) TRWalkCommentActions(e, path, out, depth + 1); return; }
    if (![n isKindOfClass:[NSDictionary class]]) return;
    for (NSString *k in n) {
        id v = n[k];
        NSString *np = [path stringByAppendingFormat:@"/%@", k];
        if ([k isEqualToString:@"performCommentActionEndpoint"] && [v isKindOfClass:[NSDictionary class]] && [v[@"action"] isKindOfClass:[NSString class]]) {
            [out addObject:@[ np, v[@"action"] ]];
            continue;
        }
        TRWalkCommentActions(v, np, out, depth + 1);
    }
}
static NSDictionary *TRCommentActionMap(NSDictionary *json) {
    static NSDictionary *lastJSON = nil; static NSDictionary *lastMap = nil;
    @synchronized ([NSNull null]) { if (lastJSON == json && lastMap) return lastMap; }
    NSMutableArray *found = [NSMutableArray array];
    TRWalkCommentActions(json, @"", found, 0);
    NSMutableDictionary *map = [NSMutableDictionary dictionary];   // cid -> {like,unlike,dislike,undislike}
    NSArray *muts = TRDig(json, @[@"frameworkUpdates", @"entityBatchUpdate", @"mutations"]);
    NSMutableArray *ids = [NSMutableArray array];
    for (NSDictionary *m in ([muts isKindOfClass:[NSArray class]] ? muts : @[])) {
        id mid = TRFindKey(m[@"payload"], @"commentId", 0);
        if ([mid isKindOfClass:[NSString class]]) [ids addObject:mid];
    }
    int logged = 0;
    for (NSArray *f in found) {
        NSString *path = f[0], *tok = f[1];
        NSString *b64 = [[tok stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
        b64 = [b64 stringByReplacingOccurrencesOfString:@"%3D" withString:@"="];
        while ([b64 length] % 4) b64 = [b64 stringByAppendingString:@"="];
        NSData *raw = [NSData dataWithBase64EncodedString:b64]; // iOS 6 has no -initWithBase64EncodedString:options:
        NSString *rs = raw ? [[[NSString alloc] initWithData:raw encoding:NSISOLatin1StringEncoding] autorelease] : nil;
        NSString *owner = nil;
        for (NSString *cid in ids) if ([rs rangeOfString:cid].location != NSNotFound) { owner = cid; break; }
        NSString *lp = [path lowercaseString];
        NSString *kind = [lp rangeOfString:@"dislike"].location != NSNotFound ? @"dislike" : ([lp rangeOfString:@"like"].location != NSNotFound ? @"like" : nil);
        BOOL toggled = [lp rangeOfString:@"toggled"].location != NSNotFound || [lp rangeOfString:@"unlike"].location != NSNotFound || [lp rangeOfString:@"undislike"].location != NSNotFound || [lp rangeOfString:@"undo"].location != NSNotFound;
        if (logged++ < 6) NSLog(@"[TubeReplacer] comment action: %@ owner=%@ -> %@%@", path, owner ? @"yes" : @"no", kind, toggled ? @"_off" : @"_on");
        if (!owner || !kind) continue;
        NSMutableDictionary *e = map[owner]; if (!e) map[owner] = e = [NSMutableDictionary dictionary];
        e[[kind stringByAppendingString:(toggled ? @"_off" : @"_on")]] = tok;
    }
    @synchronized ([NSNull null]) { lastJSON = json; lastMap = [map retain]; }
    return map;
}
static NSString *TRBumpCount(NSString *c, int d) {
    NSString *plain = [c stringByReplacingOccurrencesOfString:@"," withString:@""];
    NSScanner *sc = [NSScanner scannerWithString:plain]; int n = 0;
    if ([plain length] && [sc scanInt:&n] && [sc isAtEnd]) { n += d; if (n < 0) n = 0; return n ? [NSString stringWithFormat:@"%d", n] : @""; }
    return c ?: @"";
}
// icon 16 = like, 51 = dislike. v11+ updates the heart/thumb from the endpoint's clientActions (updateCommentVoteAction), so each side carries one.
static NSDictionary *TRCommentToggle2(int icon, NSString *text, NSString *on, NSString *off, NSString *count) {
    BOOL isLike = icon == 16;
    NSString *onCount = isLike ? TRBumpCount(count, 1) : (count ?: @"");
    NSString *offCount = count ?: @"";
    NSMutableDictionary *t = [NSMutableDictionary dictionaryWithDictionary:@{ @"isToggled": @NO, @"defaultIcon": @{ @"iconType": @(icon) }, @"toggledIcon": @{ @"iconType": @(icon) },
                                          @"defaultText": TRSimpleText(text ?: @""), @"toggledText": TRSimpleText(text ?: @"") }];
    NSMutableDictionary *onE = [NSMutableDictionary dictionary], *offE = [NSMutableDictionary dictionary];
    if (on) onE[@"action"] = on;
    if (off) offE[@"action"] = off;
    onE[@"clientActions"] = @[ @{ @"updateCommentVoteAction": @{ @"voteStatus": @(isLike ? 0 : 1), @"voteCount": TRSimpleText(onCount) } } ];
    offE[@"clientActions"] = @[ @{ @"updateCommentVoteAction": @{ @"voteStatus": @2, @"voteCount": TRSimpleText(offCount) } } ];
    t[@"defaultServiceEndpoint"] = @{ @"performCommentActionEndpoint": onE };
    t[@"toggledServiceEndpoint"] = @{ @"performCommentActionEndpoint": offE };
    return @{ @"toggleButtonRenderer": t };
}

static NSDictionary *TRPostThread(NSDictionary *post) {
    NSMutableDictionary *cr = [NSMutableDictionary dictionary];
    NSString *pid = post[@"postId"];
    cr[@"commentId"] = [pid length] ? pid : @"post";
    cr[@"authorText"] = post[@"authorText"] ? TRSimpleText(TRTextOf(post[@"authorText"]) ?: @"") : TRSimpleText(@"");
    if ([post[@"authorThumbnail"] isKindOfClass:[NSDictionary class]]) cr[@"authorThumbnail"] = post[@"authorThumbnail"];
    if ([post[@"authorEndpoint"] isKindOfClass:[NSDictionary class]]) cr[@"authorEndpoint"] = post[@"authorEndpoint"];
    NSString *body = TRTextOf(post[@"contentText"]);
    cr[@"contentText"] = TRSimpleText([body length] ? body : @" ");
    if (post[@"publishedTimeText"]) cr[@"publishedTimeText"] = TRSimpleText(TRTextOf(post[@"publishedTimeText"]) ?: @"");
    NSString *likes = TRTextOf(post[@"voteCount"]) ?: @"";
    if ([likes length]) cr[@"voteCount"] = TRSimpleText(likes);
    cr[@"likeCount"] = @([[likes stringByReplacingOccurrencesOfString:@"," withString:@""] intValue]);
    cr[@"isLiked"] = @NO; cr[@"voteStatus"] = @2;
    cr[@"isTopLevelComment"] = @YES;
    cr[@"enablePostsV2"] = @YES; cr[@"iosEnablePostsV2"] = @YES;
    cr[@"engagementToolbarStyle"] = @{ @"value": @1 };
    NSDictionary *ab = TRDig(post, @[@"actionButtons", @"commentActionButtonsRenderer"]);
    NSString *(^act)(NSString *, NSString *) = ^NSString *(NSString *btn, NSString *ep) {
        id a = TRDig(ab, @[btn, @"toggleButtonRenderer", ep, @"performCommentActionEndpoint", @"action"]);
        return [a isKindOfClass:[NSString class]] ? a : nil;
    };
    NSString *rc = TRTextOf(TRDig(ab, @[@"replyButton", @"buttonRenderer", @"text"])) ?: @"";
    NSMutableDictionary *reply = [NSMutableDictionary dictionaryWithObject:TRSimpleText(rc) forKey:@"text"];
    NSDictionary *rbr = TRDig(ab, @[@"replyButton", @"buttonRenderer"]);
    if ([rbr[@"navigationEndpoint"] isKindOfClass:[NSDictionary class]]) reply[@"navigationEndpoint"] = rbr[@"navigationEndpoint"];
    if ([rbr[@"serviceEndpoint"] isKindOfClass:[NSDictionary class]]) reply[@"serviceEndpoint"] = rbr[@"serviceEndpoint"];
    // no guessed fallback: a made-up FEpost_detail params gives "error loading" (HTTP 400)
    NSLog(@"[TubeReplacer] community post reply button: nav=%@ service=%@", reply[@"navigationEndpoint"] ? [[reply[@"navigationEndpoint"] allKeys] componentsJoinedByString:@","] : @"none", reply[@"serviceEndpoint"] ? @"yes" : @"no");
    cr[@"actionButtons"] = @{ @"commentActionButtonsRenderer": @{
        @"likeButton": TRCommentToggle2(16, likes, act(@"likeButton", @"defaultServiceEndpoint"), act(@"likeButton", @"toggledServiceEndpoint"), likes),
        @"dislikeButton": TRCommentToggle2(51, @"Dislike", act(@"dislikeButton", @"defaultServiceEndpoint"), act(@"dislikeButton", @"toggledServiceEndpoint"), likes),
        @"replyButton": @{ @"buttonRenderer": reply } } };
    id att = post[@"backstageAttachment"] ?: post[@"attachment"];
    if ([att isKindOfClass:[NSDictionary class]]) {
        id fx = TRFix(@{ @"backstageAttachment": att });
        id fa = [fx isKindOfClass:[NSDictionary class]] ? fx[@"backstageAttachment"] : nil;
        if ([fa isKindOfClass:[NSDictionary class]] && [fa count]) cr[@"backstageAttachment"] = fa;
    }
    static int logged = 0;
    if (logged++ < 4) NSLog(@"[TubeReplacer] community post %@: attachment=%@ likes=%@ comments=%@", cr[@"commentId"], cr[@"backstageAttachment"] ? [[cr[@"backstageAttachment"] allKeys] componentsJoinedByString:@","] : @"none", likes, rc);
    return @{ @"commentThreadRenderer": @{ @"comment": @{ @"commentRenderer": cr } } };
}

static NSString *gTRCommentVideoID = nil; // the watch page the comments belong to (for timestamp links)
// comment text with clickable timestamps (1:23, 1:02:03): runs whose endpoint seeks the playing video
static NSDictionary *TRCommentText(NSString *text, NSString *vid) {
    if (![text length]) return TRSimpleText(@" ");
    if (![vid length]) return TRSimpleText(text);
    static NSRegularExpression *re = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{ re = [[NSRegularExpression regularExpressionWithPattern:@"(?<![\\d:])(?:(\\d{1,2}):)?(\\d{1,2}):(\\d{2})(?![\\d:])" options:0 error:nil] retain]; });
    NSArray *ms = [re matchesInString:text options:0 range:NSMakeRange(0, [text length])];
    if (![ms count]) return TRSimpleText(text);
    NSMutableArray *runs = [NSMutableArray array];
    NSUInteger pos = 0;
    for (NSTextCheckingResult *m in ms) {
        NSRange r = m.range;
        NSString *h = [m rangeAtIndex:1].location != NSNotFound ? [text substringWithRange:[m rangeAtIndex:1]] : @"0";
        int secs = [h intValue] * 3600 + [[text substringWithRange:[m rangeAtIndex:2]] intValue] * 60 + [[text substringWithRange:[m rangeAtIndex:3]] intValue];
        if (r.location > pos) [runs addObject:@{ @"text": [text substringWithRange:NSMakeRange(pos, r.location - pos)] }];
        NSMutableDictionary *tr = [NSMutableDictionary dictionaryWithObjectsAndKeys:[text substringWithRange:r], @"text",
            @{ @"watchEndpoint": @{ @"videoId": vid, @"startTimeSeconds": @(secs) } }, @"navigationEndpoint", nil];
        if (majorVersion() >= 13) tr[@"textColor"] = @(0xFF065FD4u); // 13.x draws link runs in the text colour unless the run carries its own
        [runs addObject:tr];
        pos = r.location + r.length;
    }
    if (pos < [text length]) [runs addObject:@{ @"text": [text substringFromIndex:pos] }];
    return @{ @"runs": runs };
}
static NSDictionary *TRCommentToggle(int icon, NSString *text) {
    return @{ @"toggleButtonRenderer": @{ @"isToggled": @NO, @"defaultIcon": @{ @"iconType": @(icon) }, @"toggledIcon": @{ @"iconType": @(icon) },
                                          @"defaultText": TRSimpleText(text ?: @""), @"toggledText": TRSimpleText(text ?: @"") } };
}
// One web comment (view-model + entity, or an old commentRenderer) -> the apps' commentRenderer.
static int TRIconNamed(NSArray *names, int fallback, NSString *what);
static NSMutableDictionary *TRCommentRendererFrom(id item, NSDictionary *json, NSString **replyToken, NSString **replyCount) {
    if (![item isKindOfClass:[NSDictionary class]]) return nil;
    id vm = TRDig(item, @[@"commentViewModel", @"commentViewModel"]) ?: item[@"commentViewModel"];
    NSString *cid = [vm isKindOfClass:[NSDictionary class]] ? vm[@"commentId"] : nil;
    NSDictionary *e = TRCommentEntity(json, cid);
    if (!e) return nil;
    NSDictionary *props = e[@"properties"], *au = e[@"author"], *tb = e[@"toolbar"];
    NSString *text = TRDig(props, @[@"content", @"content"]);
    NSMutableDictionary *cr = [NSMutableDictionary dictionary];
    cr[@"commentId"] = cid;
    NSString *name = [au isKindOfClass:[NSDictionary class]] ? au[@"displayName"] : nil;
    if (![name length]) { // newer entities carry only the handle in the channel endpoint
        NSString *base = TRDig(au, @[@"channelCommand", @"innertubeCommand", @"browseEndpoint", @"canonicalBaseUrl"]);
        if ([base hasPrefix:@"/@"]) name = [base substringFromIndex:1];
    }
    if (![name length]) name = @"YouTube user";
    cr[@"authorText"] = TRSimpleText(name);
    NSString *av = [au isKindOfClass:[NSDictionary class]] ? au[@"avatarThumbnailUrl"] : nil;
    if (![av length]) av = TRDig(e, @[@"avatar", @"image", @"sources", @0, @"url"]);
    if ([av length]) cr[@"authorThumbnail"] = @{ @"thumbnails": @[ @{ @"url": av, @"width": @48, @"height": @48 } ] };
    if ([text length]) cr[@"contentText"] = TRCommentText(text, gTRCommentVideoID);
    NSString *pinned = [vm isKindOfClass:[NSDictionary class]] ? vm[@"pinnedText"] : nil;
    if ([pinned isKindOfClass:[NSString class]] && [pinned length]) { // "Pinned by @creator"
        if (majorVersion() >= 12) cr[@"pinnedCommentBadge"] = @{ @"pinnedCommentBadgeRenderer": @{ @"label": TRSimpleText(pinned) } }; // v11 has no pinned badge: nothing shown
    }
    NSString *when = [props isKindOfClass:[NSDictionary class]] ? props[@"publishedTime"] : nil;
    if ([when length]) cr[@"publishedTimeText"] = TRSimpleText(when);
    NSString *likes = [tb isKindOfClass:[NSDictionary class]] ? tb[@"likeCountNotliked"] : nil;
    if ([likes length]) cr[@"voteCount"] = TRSimpleText(likes);
    cr[@"likeCount"] = @([[likes stringByReplacingOccurrencesOfString:@"," withString:@""] intValue]);
    cr[@"isLiked"] = @NO;
    cr[@"voteStatus"] = @2; // LikeStatus: LIKE 0, DISLIKE 1, INDIFFERENT 2 (unset would read as "liked")
    NSString *chan = [au isKindOfClass:[NSDictionary class]] ? au[@"channelId"] : nil;
    if ([chan length]) cr[@"authorEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": chan } };
    if ([au isKindOfClass:[NSDictionary class]] && [au[@"isCreator"] boolValue]) cr[@"authorIsChannelOwner"] = @YES;
    if ([au isKindOfClass:[NSDictionary class]] && [au[@"isCreator"] boolValue] && majorVersion() >= 12) {
        // the grey "creator" pill (name + check) beside the author line
        // just the name gives the white pill; the check (drawn as a verified badge) only for verified creators, as on the web
        NSMutableDictionary *br = [NSMutableDictionary dictionaryWithObject:TRSimpleText(name) forKey:@"authorText"];
        if ([au[@"isVerified"] boolValue] || [au[@"isArtist"] boolValue]) {
            int ck = TRIconNamed(@[@"CheckCircleThick", @"CheckCircle", @"Check"], 0, @"creator badge");
            if (ck > 0) { br[@"icon"] = @{ @"iconType": @(ck) }; br[@"iconTooltip"] = @"Verified"; }
        }
        cr[@"authorCommentBadge"] = @{ @"authorCommentBadgeRenderer": br };
    }
    // explicit "not liked / not disliked" buttons (without them the cells draw every comment as liked)
    NSMutableDictionary *reply = [NSMutableDictionary dictionaryWithObject:TRSimpleText(@"Reply") forKey:@"text"];
    if (majorVersion() == 11) reply[@"icon"] = @{ @"iconType": @243 }; // 11.x draws the reply button from its icon (iconType 243 = comment image)
    NSString *rparams = TRReplyParamsFor(json, vm, cid);
    { static int logged = 0; if (logged < 6) { logged++; NSLog(@"[TubeReplacer] comment reply params for %@: %@", cid, [rparams length] ? @"found" : @"MISSING"); } }
    if ([rparams length]) {
        NSString *me = TRAccountParams()[@"fullName"] ?: @"";
        // the dialog endpoint is a *service* endpoint in the apps' schema (a navigation endpoint drops it)
        reply[@"serviceEndpoint"] = reply[@"navigationEndpoint"] = @{ @"createCommentReplyDialogEndpoint": @{ @"dialog": @{ @"commentReplyDialogRenderer": @{
            @"replyToText": TRReplyToValue([NSString stringWithFormat:@"Reply to %@", name ?: @""]), // plain text on 10.x - 12.x, a formatted string on newer apps
            @"replyButton": @{ @"buttonRenderer": @{ @"text": TRSimpleText(@"Reply"),
                @"serviceEndpoint": @{ @"createCommentReplyEndpoint": @{ @"createReplyParams": rparams } } } },
            @"cancelButton": @{ @"buttonRenderer": @{ @"text": TRSimpleText(@"Cancel") } },
            @"placeholderText": TRSimpleText(@"Add a public reply..."),
            @"replyHint": TRSimpleText(@"Add a public reply...") } } } };
        (void)me;
    }
    NSMutableDictionary *cab = [NSMutableDictionary dictionary];
    cr[@"actionButtons"] = @{ @"commentActionButtonsRenderer": cab };
    [cab addEntriesFromDictionary:@{
        @"likeButton": TRCommentToggle2(16, likes, TRCommentActionMap(json)[cid][@"like_on"], TRCommentActionMap(json)[cid][@"like_off"], likes),
        @"dislikeButton": TRCommentToggle2(51, @"Dislike", TRCommentActionMap(json)[cid][@"dislike_on"], TRCommentActionMap(json)[cid][@"dislike_off"], likes),
        @"replyButton": @{ @"buttonRenderer": reply } }];
    NSString *hs = [tb isKindOfClass:[NSDictionary class]] && [tb[@"heartState"] isKindOfClass:[NSString class]] ? tb[@"heartState"] : nil;
    if (majorVersion() >= 12 && [hs hasSuffix:@"HEARTED"] && ![hs hasSuffix:@"UNHEARTED"]) {
        // the creator's heart (a small creator avatar with a red heart)
        NSMutableDictionary *hr = [NSMutableDictionary dictionaryWithObject:@YES forKey:@"isHearted"];
        NSString *ct = tb[@"creatorThumbnailUrl"];
        if ([ct length]) hr[@"creatorThumbnail"] = @{ @"thumbnails": @[ @{ @"url": ct, @"width": @48, @"height": @48 } ] };
        NSString *tip = tb[@"heartActiveTooltip"]; if ([tip length]) hr[@"heartedTooltip"] = tip;
        int hi = TRIconNamed(@[@"FullHeart", @"HeartFilled"], 0, @"creator heart");
        if (hi > 0) hr[@"heartIcon"] = @{ @"iconType": @(hi) };
        cab[@"creatorHeart"] = @{ @"creatorHeartRenderer": hr };
    }
    NSString *rc = [tb isKindOfClass:[NSDictionary class]] ? tb[@"replyCount"] : nil;
    if (replyCount) *replyCount = [rc length] ? rc : nil;
    return cr;
}

static NSMutableDictionary *TRReplyTokenByComment(void) {
    static NSMutableDictionary *m; static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [[NSMutableDictionary alloc] init]; });
    return m;
}
static NSDictionary *TRCommentThread(NSDictionary *item, NSDictionary *json) {
    NSDictionary *t = [item isKindOfClass:[NSDictionary class]] ? item[@"commentThreadRenderer"] : nil;
    if (![t isKindOfClass:[NSDictionary class]]) return nil;
    if (TRDig(t, @[@"comment", @"commentRenderer"])) return @{ @"commentThreadRenderer": @{ @"comment": t[@"comment"] } };
    NSString *rcount = nil;
    NSMutableDictionary *cr = TRCommentRendererFrom(t, json, NULL, &rcount);
    if (!cr) return nil;
    NSMutableDictionary *th = [NSMutableDictionary dictionaryWithObject:@{ @"commentRenderer": cr } forKey:@"comment"];
    NSArray *rc = TRDig(t, @[@"replies", @"commentRepliesRenderer", @"contents"]);
    NSString *rtoken = [rc isKindOfClass:[NSArray class]] && [rc count] ? TRContinuationToken(rc[0]) : nil;
    if (rtoken) {
        if (cr[@"commentId"]) @synchronized (TRReplyTokenByComment()) { TRReplyTokenByComment()[cr[@"commentId"]] = rtoken; }
        NSString *more = [rcount length] ? ([rcount isEqualToString:@"1"] ? @"View 1 reply" : [NSString stringWithFormat:@"View %@ replies", rcount]) : @"View replies";
        th[@"replies"] = @{ @"commentRepliesRenderer": @{
            @"moreText": TRSimpleText(more), @"lessText": TRSimpleText(@"Hide replies"),
            @"_replyToken": rtoken,
            @"continuations": TRContinuations(rtoken) } };
        if ([rcount length]) th[@"totalRepliesCountLabel"] = TRSimpleText(rcount);
    }
    return @{ @"commentThreadRenderer": th };
}

// All comment threads found in a continuation response, plus the token for the next page.
static NSArray *TRCommentThreadsIn(NSDictionary *json, NSString **next) {
    NSMutableArray *threads = [NSMutableArray array];
    NSArray *cmds = json[@"onResponseReceivedEndpoints"] ?: json[@"onResponseReceivedCommands"] ?: json[@"onResponseReceivedActions"];
    for (NSDictionary *c in ([cmds isKindOfClass:[NSArray class]] ? cmds : @[])) {
        NSArray *items = TRDig(c, @[@"reloadContinuationItemsCommand", @"continuationItems"]);
        if (![items isKindOfClass:[NSArray class]]) items = TRDig(c, @[@"appendContinuationItemsAction", @"continuationItems"]);
        if (![items isKindOfClass:[NSArray class]]) continue;
        for (id it in items) {
            NSString *tk = TRContinuationToken(it);
            if (tk) { if (next) *next = tk; continue; }
            NSDictionary *th = TRCommentThread(it, json);
            if (th) [threads addObject:th];
        }
    }
    return threads;
}

static NSDictionary *TRCommentsHeaderIn(NSDictionary *json) {
    NSArray *cmds = json[@"onResponseReceivedEndpoints"] ?: json[@"onResponseReceivedCommands"] ?: json[@"onResponseReceivedActions"];
    for (NSDictionary *c in ([cmds isKindOfClass:[NSArray class]] ? cmds : @[])) {
        NSArray *items = TRDig(c, @[@"reloadContinuationItemsCommand", @"continuationItems"]);
        if (![items isKindOfClass:[NSArray class]]) continue;
        for (id it in items) {
            NSDictionary *h = [it isKindOfClass:[NSDictionary class]] ? it[@"commentsHeaderRenderer"] : nil;
            if ([h isKindOfClass:[NSDictionary class]]) return h;
        }
    }
    return nil;
}

static int TRIconNamed(NSArray *names, int fallback, NSString *what);
// the web's comment sort menu (choices carry continuationCommand tokens) -> the apps' (choices reload with reloadContinuationData)
static NSDictionary *TRAppCommentSortMenu(id webHeader) {
    @try {
        id sm = TRFindKey(webHeader, @"sortFilterSubMenuRenderer", 0);
        NSArray *subs = [sm isKindOfClass:[NSDictionary class]] ? sm[@"subMenuItems"] : nil;
        NSMutableArray *opts = [NSMutableArray array];
        for (id si in ([subs isKindOfClass:[NSArray class]] ? subs : @[])) {
            if (![si isKindOfClass:[NSDictionary class]]) continue;
            id cc = TRFindKey(si, @"continuationCommand", 0);
            NSString *tok = [cc isKindOfClass:[NSDictionary class]] ? cc[@"token"] : nil;
            if (![tok length]) tok = TRDig(si, @[@"continuation", @"reloadContinuationData", @"continuation"]);
            NSString *t = [si[@"title"] isKindOfClass:[NSString class]] ? si[@"title"] : TRTextOf(si[@"title"]);
            if (![tok length] || ![t length]) continue;
            NSMutableDictionary *o = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": t, @"selected": @([si[@"selected"] boolValue]),
                @"continuation": @{ @"reloadContinuationData": @{ @"continuation": tok } } }];
            if (si[@"serviceEndpoint"]) o[@"serviceEndpoint"] = si[@"serviceEndpoint"];
            [opts addObject:o];
        }
        if ([opts count]) return @{ @"subMenuItems": opts, @"title": @"Sort comments",
            @"icon": @{ @"iconType": @(TRIconNamed(@[@"SORT", @"FILTER", @"TUNE"], 0, @"sort")) },
            @"accessibility": @{ @"accessibilityData": @{ @"label": @"Sort comments" } } };
    } @catch (NSException *e) {}
    return nil;
}
static NSDictionary *TRBuildCommentsHeader(NSDictionary *web, int fallbackCount) {
    NSString *count = TRTextOf(web[@"countText"]) ?: TRTextOf(web[@"titleText"]);
    NSString *params = TRFindKey(web, @"createCommentParams", 0);
    if (![params isKindOfClass:[NSString class]] || ![params length]) params = nil;
    NSMutableDictionary *box = [NSMutableDictionary dictionary];
    box[@"placeholderText"] = TRSimpleText(@"Add a public comment...");
    NSDictionary *prm = TRAccountParams();
    NSString *myPhoto = [gTRProfilePhoto length] ? gTRProfilePhoto : prm[@"avatar"];
    if ([myPhoto length]) box[@"authorThumbnail"] = @{ @"thumbnails": @[ @{ @"url": myPhoto, @"width": @48, @"height": @48 } ] };
    NSMutableDictionary *submit = [NSMutableDictionary dictionaryWithObject:TRSimpleText(@"Comment") forKey:@"text"];
    if (params) submit[@"serviceEndpoint"] = @{ @"createCommentEndpoint": @{ @"createCommentParams": params } };
    box[@"submitButton"] = @{ @"buttonRenderer": submit };
    box[@"cancelButton"] = @{ @"buttonRenderer": @{ @"text": TRSimpleText(@"Cancel") } };
    // 13.x+: the sort button (Top comments / Newest first) right of "Comments N"; each choice reloads the list
    NSDictionary *sm13 = majorVersion() >= 13 ? TRAppCommentSortMenu(web[@"sortMenu"]) : nil;
    NSDictionary *sortMenu = sm13 ? @{ @"sortFilterSubMenuRenderer": sm13 } : nil;
    NSLog(@"[TubeReplacer] comments header: web=%@ count=%@ createParams=%@ sort=%@", web ? @"yes" : @"no", count, params ? @"yes" : @"no", sortMenu ? @"yes" : @"no");
    NSMutableDictionary *ch = [NSMutableDictionary dictionaryWithDictionary:@{ @"countText": TRSimpleText(count ?: @"Comments"),
                                             @"createRenderer": @{ @"commentSimpleboxRenderer": box } }];
    if (sortMenu) ch[@"sortMenu"] = sortMenu;
    if (majorVersion() >= 13) {
        // 13.x+: "Comments  1K" left of the sort button (titleText + commentsCount)
        NSString *digits = [[(count ?: @"") componentsSeparatedByCharactersInSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]] componentsJoinedByString:@""];
        long long n = [digits length] ? [digits longLongValue] : fallbackCount;
        BOOL shortForm = [count rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"KMBkmb"]].location != NSNotFound;
        NSString *num = nil;
        if (shortForm) { // already "1.2K Comments": keep the number part as the web wrote it
            NSString *first = [[count componentsSeparatedByString:@" "] firstObject];
            num = [first length] ? first : nil;
        } else if (n > 0) num = TRFormatShortCount(n);
        ch[@"titleText"] = TRSimpleText(@"Comments");
        if ([num length]) ch[@"commentsCount"] = TRSimpleText(num);
    }
    return @{ @"commentsHeaderRenderer": ch };
}

static NSString *TRFindCommentsToken(id n, int depth) {
    if (depth > 24) return nil;
    if ([n isKindOfClass:[NSDictionary class]]) {
        NSString *sid = n[@"sectionIdentifier"], *pid = n[@"panelIdentifier"] ?: n[@"targetId"];
        BOOL hit = [sid isEqual:@"comment-item-section"] || ([pid isKindOfClass:[NSString class]] && [pid rangeOfString:@"comments-section"].location != NSNotFound);
        if (hit) {
            id cc = TRFindKey(n, @"continuationCommand", 0);
            if ([cc isKindOfClass:[NSDictionary class]] && [cc[@"token"] length]) return cc[@"token"];
        }
        for (id v in [n allValues]) { NSString *t = TRFindCommentsToken(v, depth + 1); if (t) return t; }
    } else if ([n isKindOfClass:[NSArray class]]) {
        for (id v in n) { NSString *t = TRFindCommentsToken(v, depth + 1); if (t) return t; }
    }
    return nil;
}


// The cells only draw a "replies" strip when it has teaser comments: load the first two replies of the first threads.
static void TRFillTeasersFull(NSDictionary *page, void (^done)(NSDictionary *page)) {
    NSArray *threads = page[@"contents"];
    NSMutableArray *newThreads = [NSMutableArray arrayWithArray:threads];
    dispatch_group_t g = dispatch_group_create();
    NSLock *lock = [[NSLock alloc] init];
    int fetched = 0;
    for (NSUInteger i = 0; i < [threads count] && fetched < 20; i++) {
        NSDictionary *rr = TRDig(threads[i], @[@"commentThreadRenderer", @"replies", @"commentRepliesRenderer"]);
        NSString *tok = [rr isKindOfClass:[NSDictionary class]] ? rr[@"_replyToken"] : nil;
        if (!tok) continue;
        fetched++;
        dispatch_group_enter(g);
        TRPostInnerTube(@"next", @{ @"continuation": tok }, ^(NSDictionary *rj, NSInteger rc, NSError *re) {
            @try {
                NSMutableArray *list = [NSMutableArray array];
                NSArray *cmds = rj[@"onResponseReceivedEndpoints"] ?: rj[@"onResponseReceivedCommands"] ?: rj[@"onResponseReceivedActions"];
                for (NSDictionary *c in ([cmds isKindOfClass:[NSArray class]] ? cmds : @[])) {
                    NSArray *items = TRDig(c, @[@"appendContinuationItemsAction", @"continuationItems"]) ?: TRDig(c, @[@"reloadContinuationItemsCommand", @"continuationItems"]);
                    for (id it in ([items isKindOfClass:[NSArray class]] ? items : @[])) {
                        if ([list count] >= 2) break;
                        NSMutableDictionary *cr = TRCommentRendererFrom(it, rj, NULL, NULL);
                        if (cr) { cr[@"avatarSize"] = @2; cr[@"isTopLevelComment"] = @NO; [list addObject:@{ @"commentRenderer": cr }]; }
                    }
                }
                if ([list count]) {
                    NSMutableDictionary *th = [[threads[i][@"commentThreadRenderer"] mutableCopy] autorelease];
                    NSMutableDictionary *rep = [[rr mutableCopy] autorelease];
                    rep[@"contents"] = list;
                    NSString *vt = TRTextOf(rep[@"moreText"]) ?: @"View all replies";
                    NSMutableDictionary *vb = [NSMutableDictionary dictionaryWithObject:TRSimpleText([vt isEqualToString:@"View all replies"] ? @"View replies" : vt) forKey:@"text"];
                    // 12.x and later open their own replies panel for this command; it asks for browse(commentFeedId, params)
                    if (NSClassFromString(@"YTCommentRepliesEngagementPanelContentViewController"))
                        vb[@"navigationEndpoint"] = @{ @"showCommentRepliesEngagementPanelCommand": @{ @"commentFeedId": @"FEcomment_replies", @"params": tok, @"title": TRSimpleText(@"Replies") } };
                    else if (majorVersion() == 11) // 11.x has no replies panel: open the replies as an in-app page (browse FEcomment_replies)
                        vb[@"navigationEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": @"FEcomment_replies", @"params": tok } };
                    rep[@"detailViewButton"] = @{ @"buttonRenderer": vb };
                    th[@"replies"] = @{ @"commentRepliesRenderer": rep };
                    NSLog(@"[TubeReplacer] replies strip for %@: %lu teaser(s), view-all button %@", TRDig(th, @[@"comment", @"commentRenderer", @"commentId"]), (unsigned long)[list count], rep[@"detailViewButton"] ? @"yes" : @"no");
                    [lock lock]; newThreads[i] = @{ @"commentThreadRenderer": th }; [lock unlock];
                }
            } @catch (NSException *e) {}
            dispatch_group_leave(g);
        });
    }
    dispatch_group_notify(g, dispatch_get_global_queue(0, 0), ^{
        NSMutableDictionary *np = [[page mutableCopy] autorelease];
        [lock lock]; np[@"contents"] = [[newThreads copy] autorelease]; [lock unlock];
        done(np);
        dispatch_release(g); [lock release];
    });
}

// The replies strip under a comment: only the "View replies" button, without teaser comments (the view skips the teasers when it has no contents).
static void TRFillTeasers(NSDictionary *page, void (^done)(NSDictionary *page)) {
    Class rrc = NSClassFromString(@"YTICommentRepliesRenderer");
    // no peeked replies on any version: the teaser comments overlapped the "View replies" button; only the button stays
    (void)rrc; (void)TRFillTeasersFull;
    NSArray *threads = page[@"contents"];
    NSMutableArray *newThreads = [NSMutableArray arrayWithArray:threads];
    for (NSUInteger i = 0; i < [threads count]; i++) {
        @try {
            NSDictionary *rr = TRDig(threads[i], @[@"commentThreadRenderer", @"replies", @"commentRepliesRenderer"]);
            NSString *tok = [rr isKindOfClass:[NSDictionary class]] ? rr[@"_replyToken"] : nil;
            if (!tok) continue;
            NSMutableDictionary *th = [[threads[i][@"commentThreadRenderer"] mutableCopy] autorelease];
            NSMutableDictionary *rep = [[rr mutableCopy] autorelease];
            [rep removeObjectForKey:@"contents"];
            NSString *vt = TRTextOf(rep[@"moreText"]) ?: @"View all replies";
            NSMutableDictionary *vb = [NSMutableDictionary dictionaryWithObject:TRSimpleText([vt isEqualToString:@"View all replies"] ? @"View replies" : vt) forKey:@"text"];
            // 12.x and later open their own replies panel for this command; it asks for browse(commentFeedId, params)
            if (NSClassFromString(@"YTCommentRepliesEngagementPanelContentViewController"))
                vb[@"navigationEndpoint"] = @{ @"showCommentRepliesEngagementPanelCommand": @{ @"commentFeedId": @"FEcomment_replies", @"params": tok, @"title": TRSimpleText(@"Replies") } };
            else if (majorVersion() == 11) // 11.x has no replies panel: open the replies as an in-app page (browse FEcomment_replies)
                vb[@"navigationEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": @"FEcomment_replies", @"params": tok } };
            rep[@"detailViewButton"] = @{ @"buttonRenderer": vb };
            th[@"replies"] = @{ @"commentRepliesRenderer": rep };
            newThreads[i] = @{ @"commentThreadRenderer": th };
        } @catch (NSException *e) {}
    }
    NSMutableDictionary *np = [[page mutableCopy] autorelease];
    np[@"contents"] = newThreads;
    done(np);
}

// 16.x - 17.32: a "Comments N  ⌃⌄ / Add a comment..." teaser under the channel row (the app's own comments header cell),
// opening the comments in an engagement panel, instead of the threads under the related videos
static NSString *const kTRCommentsPanel = @"engagement-panel-comments-section";
static NSString *gTRCommentsPanelID = nil; // the comments panel's identifier on the current watch page
static NSDictionary *gTRCommentsPanelJSON = nil; // that panel (engagementPanelSectionListRenderer): 16.x only opens a panel the show command carries
static NSDictionary *TRWithCommentsPanel(NSDictionary *norm, NSDictionary *page, NSString *count) {
    NSArray *threads = page[@"contents"];
    NSMutableDictionary *r = [[norm mutableCopy] autorelease];
    NSMutableDictionary *contents = [[r[@"contents"] mutableCopy] autorelease];
    NSMutableDictionary *single = [[contents[@"singleColumnWatchNextResults"] mutableCopy] autorelease];
    NSMutableDictionary *res1 = [[single[@"results"] mutableCopy] autorelease];
    NSMutableDictionary *res2 = [[res1[@"results"] mutableCopy] autorelease];
    NSMutableArray *secs = [[res2[@"contents"] mutableCopy] autorelease];
    if (!secs || ![threads count]) return norm;
    NSDictionary *open = @{ @"showEngagementPanelEndpoint": @{ @"panelIdentifier": kTRCommentsPanel } };
    // the comments page's own header (its comment box posts real comments) with the teaser's title, count and mark
    NSDictionary *webHdr = TRDig(page, @[@"header", @"commentsHeaderRenderer"]);
    NSMutableDictionary *h = [NSMutableDictionary dictionaryWithDictionary:[webHdr isKindOfClass:[NSDictionary class]] ? webHdr : @{}];
    if (!h[@"createRenderer"]) {
        NSMutableDictionary *box = [NSMutableDictionary dictionaryWithObject:TRSimpleText(@"Add a comment...") forKey:@"placeholderText"];
        if ([gTRProfilePhoto length]) box[@"authorThumbnail"] = @{ @"thumbnails": @[ @{ @"url": gTRProfilePhoto, @"width": @88, @"height": @88 } ] };
        h[@"createRenderer"] = @{ @"commentSimpleboxRenderer": box };
    }
    [h removeObjectForKey:@"sortMenu"];
    h[@"titleText"] = TRSimpleText(@"Comments");
    h[@"commentsCount"] = TRSimpleText([count length] ? count : @""); h[@"countText"] = h[@"commentsCount"];
    h[@"toggleButton"] = @{ @"buttonRenderer": @{ @"icon": @{ @"iconType": @(TRIconNamed(@[@"UNFOLD_MORE", @"EXPAND"], 0, @"unfold")) },
            @"isDisabled": @NO, @"navigationEndpoint": open, @"command": open, @"accessibilityData": @{ @"accessibilityData": @{ @"label": @"Open comments" } } } };
    h[@"showSeparator"] = @YES; h[@"sectionIdentifier"] = @"tr-comments-teaser";
    NSDictionary *hdr = @{ @"commentsHeaderRenderer": h };
    NSUInteger at = MIN((NSUInteger)1, [secs count]); // right under the header
    for (NSUInteger i = 0; i < MIN((NSUInteger)3, [secs count]); i++) // 16.x can carry the header twice (section + item): under the last of them
        if (TRFindKey(secs[i], @"slimVideoMetadataRenderer", 0) || TRFindKey(secs[i], @"slimVideoMetadataSectionRenderer", 0)) at = i + 1;
    // a plain item section (the "comments-entry-point" identifier hands the section to the app's Elements teaser, which draws nothing)
    // the comments header is only a section *header* type (YTIItemSectionHeaderSupportedRenderers), not an item
    [secs insertObject:@{ @"itemSectionRenderer": @{ @"header": hdr, @"contents": @[] } } atIndex:at];
    res2[@"contents"] = secs; res1[@"results"] = res2; single[@"results"] = res1;
    contents[@"singleColumnWatchNextResults"] = single; r[@"contents"] = contents;
    // the panel: the threads (and the next pages) under "Comments N", sort menu and X
    NSMutableDictionary *isr = [NSMutableDictionary dictionaryWithObject:threads forKey:@"contents"];
    isr[@"sectionIdentifier"] = @"comment-item-section";
    if (page[@"continuations"]) isr[@"continuations"] = page[@"continuations"];
    if (page[@"header"]) isr[@"header"] = page[@"header"];
    NSMutableDictionary *ph = [NSMutableDictionary dictionaryWithObject:TRSimpleText(@"Comments") forKey:@"title"];
    if ([count length]) ph[@"contextualInfo"] = TRSimpleText(count);
    NSDictionary *sortMenu = TRAppCommentSortMenu(page[@"header"]);   // the choices reload with the web's tokens
    if (!sortMenu) { id wsm = TRFindKey(page[@"header"], @"sortFilterSubMenuRenderer", 0); if ([wsm isKindOfClass:[NSDictionary class]]) sortMenu = wsm; }
    if (sortMenu) ph[@"menu"] = @{ @"sortFilterSubMenuRenderer": sortMenu };
    ph[@"visibilityButton"] = @{ @"buttonRenderer": @{ @"icon": @{ @"iconType": @(TRIconNamed(@[@"CLOSE"], 0, @"close")) }, @"isDisabled": @NO,
        @"command": @{ @"changeEngagementPanelVisibilityAction": @{ @"targetId": kTRCommentsPanel, @"visibility": @"ENGAGEMENT_PANEL_VISIBILITY_HIDDEN" } } } };
    // keep the web's own comments panel (17.15 registers it; one built from scratch never showed up) with the first page of comments put in
    NSMutableArray *panels = [NSMutableArray array];
    BOOL merged = NO;
    NSMutableArray *ids = [NSMutableArray array];
    for (id pn in ([r[@"engagementPanels"] isKindOfClass:[NSArray class]] ? r[@"engagementPanels"] : @[])) {
        NSDictionary *ep = [pn isKindOfClass:[NSDictionary class]] ? pn[@"engagementPanelSectionListRenderer"] : nil;
        NSString *pid = [ep isKindOfClass:[NSDictionary class]] ? [ep[@"panelIdentifier"] description] : nil;
        if (pid) [ids addObject:pid];
        if (!merged && [pid hasPrefix:@"engagement-panel-comments"]) {
            NSMutableDictionary *e2 = [[ep mutableCopy] autorelease];
            e2[@"content"] = @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": isr } ] } };
            if (![e2[@"header"] isKindOfClass:[NSDictionary class]]) e2[@"header"] = @{ @"engagementPanelTitleHeaderRenderer": ph };
            [panels addObject:@{ @"engagementPanelSectionListRenderer": e2 }];
            [gTRCommentsPanelID release]; gTRCommentsPanelID = [pid copy];
            merged = YES;
            continue;
        }
        [panels addObject:pn];
    }
    if (!merged) {
        [panels addObject:@{ @"engagementPanelSectionListRenderer": @{ @"panelIdentifier": kTRCommentsPanel, @"targetId": kTRCommentsPanel,
            @"header": @{ @"engagementPanelTitleHeaderRenderer": ph },
            @"content": @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": isr } ] } },
            @"visibility": @"ENGAGEMENT_PANEL_VISIBILITY_HIDDEN" } }];
        [gTRCommentsPanelID release]; gTRCommentsPanelID = [kTRCommentsPanel copy];
    }
    NSLog(@"[TubeReplacer] watch: panels %@, comments %@ (%@)", ids, gTRCommentsPanelID, merged ? @"the web's" : @"built");
    for (id pn in panels) {
        NSDictionary *ep = [pn isKindOfClass:[NSDictionary class]] ? pn[@"engagementPanelSectionListRenderer"] : nil;
        if ([ep isKindOfClass:[NSDictionary class]] && [[ep[@"panelIdentifier"] description] isEqualToString:gTRCommentsPanelID]) {
            @synchronized ([NSProcessInfo processInfo]) { [gTRCommentsPanelJSON release]; gTRCommentsPanelJSON = [ep retain]; }
            break;
        }
    }
    r[@"engagementPanels"] = panels;
    NSLog(@"[TubeReplacer] watch: comments teaser + panel (%lu thread(s), %@)", (unsigned long)[threads count], count ?: @"-");
    return r;
}
// Adds a comments section (first page already loaded) after the related videos.
static NSDictionary *TRWithComments(NSDictionary *norm, NSDictionary *page) {
    NSArray *threads = page[@"contents"];
    if (![threads count]) return norm;
    NSMutableDictionary *r = [[norm mutableCopy] autorelease];
    NSMutableDictionary *contents = [[r[@"contents"] mutableCopy] autorelease];
    NSMutableDictionary *single = [[contents[@"singleColumnWatchNextResults"] mutableCopy] autorelease];
    NSMutableDictionary *res1 = [[single[@"results"] mutableCopy] autorelease];
    NSMutableDictionary *res2 = [[res1[@"results"] mutableCopy] autorelease];
    NSMutableArray *secs = [[res2[@"contents"] mutableCopy] autorelease];
    if (!secs) return norm;
    NSMutableDictionary *sec = [NSMutableDictionary dictionaryWithObject:threads forKey:@"contents"];
    if (page[@"continuations"]) sec[@"continuations"] = page[@"continuations"];
    if (page[@"header"]) sec[@"header"] = page[@"header"];
    [secs addObject:@{ @"itemSectionRenderer": sec }];
    res2[@"contents"] = secs; res1[@"results"] = res2; single[@"results"] = res1;
    contents[@"singleColumnWatchNextResults"] = single; r[@"contents"] = contents;
    return r;
}

// Whole-response rewrite. `isContinuation` responses carry onResponseReceivedCommands.
static BOOL TRHasShorts(void);
// 15.x-19.x pick the Shorts player layout from reelWatchEndpoint.overlay.reelPlayerOverlayRenderer.style: only the vertical
// styles (5-9) give the swipe-up Shorts player; REEL_PLAYER_OVERLAY_STYLE_SHORTS (4), which the web sends, and no style at all
// give the old left/right "stories" player. Ask for VERTICAL_SHORTS (6, same number in 15.30, 18.x and 19.x) everywhere.
// apps that have the modern right-side Shorts layout (likes, dislikes, comments down the right edge; 17.x+, maybe late 16.x) get
// SHORTS_RIGHT_SIDE (11); older ones VERTICAL_SHORTS (6). Checked on the overlay view itself, so it covers builds not looked at.
static int TRShortsStyleValue(void) {
    static int v = 0;
    if (!v) {
        Class ov = NSClassFromString(@"YTReelWatchPlaybackOverlayView");
        v = (ov && [ov instancesRespondToSelector:NSSelectorFromString(@"layoutRightMenu_Shorts")]) ? 11 : 6;
        NSLog(@"[TubeReplacer] shorts: overlay style %d (%@)", v, v == 11 ? @"right side" : @"vertical, bottom menu");
    }
    return v;
}
#define kTRVerticalShortsStyle TRShortsStyleValue()
static void TRShortsEndpointExtras(NSMutableDictionary *ep, NSString *vid);
static id TRShortsVertical(id o, int depth) {
    if (depth > 60) return o;
    if ([o isKindOfClass:[NSArray class]]) {
        NSMutableArray *a = nil; NSUInteger i = 0;
        for (id x in (NSArray *)o) {
            id y = TRShortsVertical(x, depth + 1);
            if (y != x && !a) a = [[o mutableCopy] autorelease];
            if (a) a[i] = y;
            i++;
        }
        return a ?: o;
    }
    if (![o isKindOfClass:[NSDictionary class]]) return o;
    NSMutableDictionary *m = nil;
    for (NSString *k in (NSDictionary *)o) {
        id v = o[k], v2 = TRShortsVertical(v, depth + 1);
        if ([k isEqualToString:@"reelWatchEndpoint"] && [v2 isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *ep = [[v2 mutableCopy] autorelease];
            NSMutableDictionary *ov = [ep[@"overlay"] isKindOfClass:[NSDictionary class]] ? [[ep[@"overlay"] mutableCopy] autorelease] : [NSMutableDictionary dictionary];
            NSMutableDictionary *rp = [ov[@"reelPlayerOverlayRenderer"] isKindOfClass:[NSDictionary class]] ? [[ov[@"reelPlayerOverlayRenderer"] mutableCopy] autorelease] : [NSMutableDictionary dictionary];
            rp[@"style"] = @(kTRVerticalShortsStyle); rp[@"reelPlayerNavigationModel"] = @2; // vertical swiping
            ov[@"reelPlayerOverlayRenderer"] = rp; ep[@"overlay"] = ov;
            if ([ep[@"videoId"] isKindOfClass:[NSString class]]) TRShortsEndpointExtras(ep, ep[@"videoId"]);
            if ([ep[@"videoId"] isKindOfClass:[NSString class]] && ![[ep[@"sequenceParams"] description] hasPrefix:@"trseq:"]) {
                ep[@"sequenceParams"] = [@"trseq:" stringByAppendingString:ep[@"videoId"]]; ep[@"sequenceProvider"] = @"REEL_WATCH_SEQUENCE_PROVIDER_RPC";
            }
            v2 = ep;
        } else if ([k isEqualToString:@"reelPlayerOverlayRenderer"] && [v2 isKindOfClass:[NSDictionary class]]) {
            id st = v2[@"style"];
            if (!st || [st isEqual:@"REEL_PLAYER_OVERLAY_STYLE_SHORTS"] || [st isEqual:@4]) {
                NSMutableDictionary *rp = [[v2 mutableCopy] autorelease]; rp[@"style"] = @(kTRVerticalShortsStyle); rp[@"reelPlayerNavigationModel"] = @2; v2 = rp;
            }
        }
        if (v2 != v && !m) m = [[o mutableCopy] autorelease];
        if (m) m[k] = v2;
    }
    return m ?: o;
}

// The Shorts player's queue: shorts from the signed-in feeds (home, shorts shelves) first, then the #shorts search.
static NSMutableArray *gTRShortsQueue = nil;
static void TRShortsQueueAdd(NSArray *ids, BOOL front) {
    @synchronized ([NSUserDefaults class]) {
        if (!gTRShortsQueue) gTRShortsQueue = [[NSMutableArray alloc] init];
        NSUInteger at = 0;
        for (NSString *v in ids) {
            if (![v isKindOfClass:[NSString class]] || [v length] != 11 || [gTRShortsQueue containsObject:v]) continue;
            if (front) [gTRShortsQueue insertObject:v atIndex:at++]; else [gTRShortsQueue addObject:v];
        }
        while ([gTRShortsQueue count] > 300) [gTRShortsQueue removeLastObject];
    }
}
static void TRCollectKey(id node, NSString *key, NSMutableArray *out, int depth);
static void TRHarvestShorts(id json, BOOL personal) {
    @try {
        NSMutableArray *eps = [NSMutableArray array], *ids = [NSMutableArray array];
        TRCollectKey(json, @"reelWatchEndpoint", eps, 0);
        for (NSDictionary *e in eps) if ([e isKindOfClass:[NSDictionary class]] && [e[@"videoId"] isKindOfClass:[NSString class]]) [ids addObject:e[@"videoId"]];
        if ([ids count]) TRShortsQueueAdd(ids, personal);
    } @catch (NSException *e) {}
}
static NSString *TRShortsNeighbour(NSString *vid, int step) {
    @synchronized ([NSUserDefaults class]) {
        NSUInteger n = [gTRShortsQueue count];
        if (!n) return nil;
        NSUInteger i = vid ? [gTRShortsQueue indexOfObject:vid] : NSNotFound;
        if (i == NSNotFound) return step > 0 ? ([gTRShortsQueue[0] isEqualToString:vid ?: @""] ? (n > 1 ? gTRShortsQueue[1] : nil) : gTRShortsQueue[0]) : nil;
        if (step > 0) return i + 1 < n ? gTRShortsQueue[i + 1] : nil;
        return i > 0 ? gTRShortsQueue[i - 1] : nil;
    }
}
static NSString *gTRShortsPivotSeed = nil; static NSMutableSet *gTRShortsSeen = nil;
static void TRShortsLoadSeen(void) {
    if (gTRShortsSeen) return;
    NSArray *a = [[NSUserDefaults standardUserDefaults] arrayForKey:@"TRShortsSeen"];
    gTRShortsSeen = [[NSMutableSet alloc] initWithArray:[a isKindOfClass:[NSArray class]] ? a : @[]];
}
// shorts already watched (kept across launches) go to the back of the queue
static void TRShortsMarkSeen(NSString *v) {
    @synchronized ([NSUserDefaults class]) {
        TRShortsLoadSeen();
        if (![v length] || [gTRShortsSeen containsObject:v]) return;
        [gTRShortsSeen addObject:v];
        NSMutableArray *a = [NSMutableArray arrayWithArray:[[NSUserDefaults standardUserDefaults] arrayForKey:@"TRShortsSeen"] ?: @[]];
        [a addObject:v];
        while ([a count] > 1500) [a removeObjectAtIndex:0];
        [[NSUserDefaults standardUserDefaults] setObject:a forKey:@"TRShortsSeen"];
    }
}
static void TRFetchShortsSeedAsync(void);
// a different feed each time the Shorts tab opens: unseen shorts first, shuffled; the queue is topped up in the background
static void TRShortsReshuffle(void) {
    NSUInteger unseen = 0;
    @synchronized ([NSUserDefaults class]) {
        TRShortsLoadSeen();
        NSMutableArray *u = [NSMutableArray array], *w = [NSMutableArray array];
        for (NSString *v in gTRShortsQueue) [([gTRShortsSeen containsObject:v] ? w : u) addObject:v];
        for (NSUInteger i = [u count]; i > 1; i--) [u exchangeObjectAtIndex:i - 1 withObjectAtIndex:arc4random_uniform((uint32_t)i)];
        for (NSUInteger i = [w count]; i > 1; i--) [w exchangeObjectAtIndex:i - 1 withObjectAtIndex:arc4random_uniform((uint32_t)i)];
        [gTRShortsQueue removeAllObjects]; [gTRShortsQueue addObjectsFromArray:u]; [gTRShortsQueue addObjectsFromArray:w];
        unseen = [u count];
    }
    NSLog(@"[TubeReplacer] shorts: queue reshuffled, %lu unseen", (unsigned long)unseen);
    if (unseen < 40) TRFetchShortsSeedAsync();
}
static NSString *TRShortsFirstUnseen(NSString *except) {
    @synchronized ([NSUserDefaults class]) {
        TRShortsLoadSeen();
        for (NSString *v in gTRShortsQueue) if (![v isEqualToString:except ?: @""] && ![gTRShortsSeen containsObject:v]) return [[v retain] autorelease];
        return nil;
    }
}
// the picture the player shows until the short's first frame is decoded
static NSDictionary *TRShortsThumb(NSString *vid) {
    return @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/oardefault.jpg", vid], @"width": @1080, @"height": @1920 },
                                @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid], @"width": @480, @"height": @360 } ] };
}
// right-side layout (17.x+): the channel row and subscribe button come from the header, which the app only shows when the reel is not
// typed as a short (videoType 2: shorts get a server-drawn metapanel instead); VOD_VIDEO (5) keeps the header
static void TRShortsEndpointExtras(NSMutableDictionary *ep, NSString *vid) {
    if (!ep[@"thumbnail"] && [vid length]) ep[@"thumbnail"] = TRShortsThumb(vid);
    if (kTRVerticalShortsStyle == 11 && majorVersion() >= 18) ep[@"videoType"] = @5; // checked on 19's header; 17.x is left as before
}
static NSDictionary *TRShortsCommand(NSString *vid) {
    // sequenceParams: without a token the player's infinite data source never asks reel_watch_sequence for more shorts
    NSMutableDictionary *ep = [NSMutableDictionary dictionaryWithDictionary:@{ @"videoId": vid, @"playerParams": @"8AEB", @"params": @"CAUwAQ==", @"sequenceProvider": @"REEL_WATCH_SEQUENCE_PROVIDER_RPC",
                                        @"sequenceParams": [@"trseq:" stringByAppendingString:vid],
                                        @"overlay": @{ @"reelPlayerOverlayRenderer": @{ @"style": @(kTRVerticalShortsStyle), @"reelPlayerNavigationModel": @2 } } }];
    TRShortsEndpointExtras(ep, vid);
    return @{ @"reelWatchEndpoint": ep };
}

// the HD streams found for a video, put into its player JSON (muxed HD ahead of the 360p, adaptive pairs, or an HLS list)
static NSDictionary *TRWithHDFormats(NSDictionary *json0, NSArray *adaptive, NSString *hls) {
    if (![TRDig(json0, @[@"streamingData", @"formats"]) count]) return json0;
    NSMutableDictionary *mj = [[json0 mutableCopy] autorelease];
    NSMutableDictionary *sd = [[json0[@"streamingData"] mutableCopy] autorelease];
    if ([adaptive count] && [adaptive[0][@"muxed"] boolValue]) {
        NSMutableArray *fm = [NSMutableArray arrayWithArray:sd[@"formats"]];
        NSUInteger at = 0;
        for (NSDictionary *a0 in adaptive) { NSMutableDictionary *mf = [NSMutableDictionary dictionaryWithDictionary:a0]; [mf removeObjectForKey:@"muxed"]; [fm insertObject:mf atIndex:at++]; }
        sd[@"formats"] = fm;
    } else if ([adaptive count]) {
        sd[@"adaptiveFormats"] = adaptive;
    } else if ([hls length]) {
        sd[@"hlsManifestUrl"] = hls;
        [sd removeObjectForKey:@"formats"];
    } else return json0;
    mj[@"streamingData"] = sd;
    return mj;
}
static NSDictionary *TRNormalizeResponse(NSDictionary *json) {
    id rawLiveChat = [json isKindOfClass:[NSDictionary class]] ? TRDig(json, @[@"contents", @"twoColumnWatchNextResults", @"conversationBar", @"liveChatRenderer"]) : nil;
    if (TRHasShorts()) { TRHarvestShorts(json, YES); json = TRShortsVertical(json, 0); }
    NSMutableDictionary *r = [[TRFix(json) mutableCopy] autorelease];
    if (![r isKindOfClass:[NSMutableDictionary class]]) return json;
    NSArray *cmds = json[@"onResponseReceivedCommands"] ?: json[@"onResponseReceivedActions"] ?: json[@"onResponseReceivedEndpoints"];
    {
        NSString *cnext = nil;
        NSArray *threads = TRCommentThreadsIn(json, &cnext);
        if ([threads count]) {
            NSMutableDictionary *cont = [NSMutableDictionary dictionaryWithObject:threads forKey:@"contents"];
            if (cnext) cont[@"continuations"] = TRContinuations(cnext);
            cont[@"header"] = TRBuildCommentsHeader(TRCommentsHeaderIn(json), (int)[threads count]);
            r[@"continuationContents"] = @{ @"itemSectionContinuation": cont };
            cmds = nil;
        }
    }
    for (NSDictionary *c in ([cmds isKindOfClass:[NSArray class]] ? cmds : @[])) {
        NSArray *items = TRDig(c, @[@"appendContinuationItemsAction", @"continuationItems"]);
        if (![items isKindOfClass:[NSArray class]]) items = TRDig(c, @[@"reloadContinuationItemsCommand", @"continuationItems"]);
        if (![items isKindOfClass:[NSArray class]]) continue;
        NSString *token = nil;
        NSArray *fixed = TRFixArray(items, &token);
        BOOL sections = NO;
        for (NSDictionary *e in fixed) if (e[@"itemSectionRenderer"]) sections = YES;
        BOOL richGrid = NO;
        for (id e in items) if ([e isKindOfClass:[NSDictionary class]] && (e[@"richItemRenderer"] || e[@"richSectionRenderer"])) { richGrid = YES; break; }
        if (!sections && richGrid && [fixed count]) {
            // a rich grid's next page (Home / Subscriptions): the first page's token sits on its section list, which only takes a section list page
            fixed = @[ @{ @"itemSectionRenderer": @{ @"contents": fixed } } ];
            sections = YES;
        }
        NSMutableDictionary *cont = [NSMutableDictionary dictionaryWithObject:fixed forKey:@"contents"];
        if (token) cont[@"continuations"] = TRContinuations(token);
        r[@"continuationContents"] = sections ? @{ @"sectionListContinuation": cont }
                                              : @{ @"itemSectionContinuation": cont };
        break;
    }
    // The apps read contents.sectionListRenderer directly (search) or single-column tabs; the
    // desktop layout wraps the same content in twoColumn*Renderer, which they never look at.
    if ([rawLiveChat isKindOfClass:[NSDictionary class]]) r[kTRRawLiveChatKey] = rawLiveChat; // the web's own, before TRFix (see TRTranslateWatchNextModern)
    TRTranslateWatchNext(r);
    [r removeObjectForKey:kTRRawLiveChatKey];
    NSDictionary *contents = r[@"contents"];
    if ([contents isKindOfClass:[NSDictionary class]]) {
        id sl = TRDig(contents, @[@"twoColumnSearchResultsRenderer", @"primaryContents", @"sectionListRenderer"]);
        if ([sl isKindOfClass:[NSDictionary class]]) {
            r[@"contents"] = @{ @"sectionListRenderer": sl };
        } else {
            NSArray *tabs = TRDig(contents, @[@"twoColumnBrowseResultsRenderer", @"tabs"]);
            if ([tabs isKindOfClass:[NSArray class]] && [tabs count]) {
                NSDictionary *hdr = r[@"header"];
                BOOL channel = [hdr isKindOfClass:[NSDictionary class]] && (hdr[@"c4TabbedHeaderRenderer"] || hdr[@"pageHeaderRenderer"]);
                id first = nil;
                for (id t in tabs) { id c = TRDig(t, @[@"tabRenderer", @"content", @"sectionListRenderer"]); if (c) { first = c; break; } }
                if (!channel && first) r[@"contents"] = @{ @"sectionListRenderer": first };
                else {
                    if (channel) {
                        NSMutableArray *nt = [NSMutableArray array];
                        NSDictionary *template = nil; BOOL hasChannelsTab = NO;
                        for (id t in tabs) {
                            NSDictionary *tr = [t isKindOfClass:[NSDictionary class]] ? (t[@"tabRenderer"] ?: t[@"expandableTabRenderer"]) : nil;
                            NSLog(@"[TubeReplacer] channel tab: %@ title=%@ content=%d", t[@"tabRenderer"] ? @"tab" : (t[@"expandableTabRenderer"] ? @"expandable" : @"?"), tr[@"title"], tr[@"content"] != nil);
                            // 12.x walks the tab list as plain tabs (the expandable "Search" entry crashes it)
                            if (![t isKindOfClass:[NSDictionary class]] || !t[@"tabRenderer"]) continue;
                            if ([tr[@"title"] isEqual:@"Channels"]) hasChannelsTab = YES;
                            if (!template && tr[@"endpoint"] && ![tr[@"content"] isKindOfClass:[NSDictionary class]]) template = tr;
                            NSDictionary *ft = TRFlattenChannelTab(t);
                            if ([tr[@"title"] isEqual:@"Posts"] && majorVersion() < 12) continue; // 11.x and older have no community post cell
                            if ([tr[@"title"] isEqual:@"Posts"]) { // the web's "Posts" tab is the community tab
                                NSMutableDictionary *ftm = [[ft mutableCopy] autorelease];
                                NSMutableDictionary *ftr = [[ftm[@"tabRenderer"] mutableCopy] autorelease];
                                if (ftr) { ftr[@"title"] = @"Community"; ftm[@"tabRenderer"] = ftr; ft = ftm; }
                            }
                            [nt addObject:ft];
                        }
                        if (!hasChannelsTab && template && [TRDig(template, @[@"endpoint", @"browseEndpoint", @"browseId"]) length]) {
                            NSMutableDictionary *ct = [[template mutableCopy] autorelease];
                            NSMutableDictionary *ep = [[template[@"endpoint"] mutableCopy] autorelease];
                            NSMutableDictionary *be = [[ep[@"browseEndpoint"] mutableCopy] autorelease];
                            be[@"params"] = @"EghjaGFubmVscw=="; // the "channels" tab
                            ep[@"browseEndpoint"] = be;
                            ct[@"endpoint"] = ep; ct[@"title"] = @"Channels"; ct[@"selected"] = @NO;
                            [ct removeObjectForKey:@"content"];
                            NSUInteger at = [nt count];
                            // the real apps order the tabs Home, Videos, Playlists, Community, Channels, About
                            for (NSUInteger i = 0; i < [nt count]; i++) if ([TRDig(nt[i], @[@"tabRenderer", @"title"]) isEqual:@"Playlists"]) { at = i + 1; break; }
                            for (NSUInteger i = 0; i < [nt count]; i++) if ([TRDig(nt[i], @[@"tabRenderer", @"title"]) isEqual:@"Community"]) { at = i + 1; break; }
                            [nt insertObject:@{ @"tabRenderer": ct } atIndex:at];
                        }
                        if (majorVersion() >= 12) {
                            // the web has no About tab any more; 12.x/13.x still draw channelAboutFullMetadataRenderer
                            NSDictionary *cm = TRDig(r, @[@"metadata", @"channelMetadataRenderer"]);
                            NSString *desc = [cm isKindOfClass:[NSDictionary class]] ? cm[@"description"] : nil;
                            NSString *cttl = [cm isKindOfClass:[NSDictionary class]] ? cm[@"title"] : nil;
                            NSString *curl = [cm isKindOfClass:[NSDictionary class]] ? (cm[@"vanityChannelUrl"] ?: cm[@"channelUrl"]) : nil;
                            if ([desc length] || [curl length]) {
                                NSMutableDictionary *ab = [NSMutableDictionary dictionary];
                                if ([cttl length]) ab[@"title"] = TRSimpleText(cttl);
                                if ([desc length]) { ab[@"description"] = TRSimpleText(desc); ab[@"description_p"] = TRSimpleText(desc); }
                                if ([curl length]) { ab[@"canonicalChannelUrl"] = curl; ab[@"canonicalChannelURL"] = curl; }
                                ab[@"showDescription"] = @YES;
                                ab[@"descriptionLabel"] = TRSimpleText(@"Description");
                                ab[@"detailsLabel"] = TRSimpleText(@"Details");
                                ab[@"statsLabel"] = TRSimpleText(@"Stats");
                                ab[@"primaryLinksLabel"] = TRSimpleText(@"Links");
                                NSString *subsT = TRTextOf(TRDig(hdr, @[@"pageHeaderRenderer", @"content", @"pageHeaderViewModel", @"metadata", @"contentMetadataViewModel", @"metadataRows"]));
                                (void)subsT;
                                NSMutableDictionary *aboutTab = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": @"About", @"selected": @NO,
                                    @"content": @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": @[ @{ @"channelAboutMetadataRenderer": ab } ] } } ] } } }];
                                [nt addObject:@{ @"tabRenderer": aboutTab }];
                                NSLog(@"[TubeReplacer] channel About tab added (description %lu chars)", (unsigned long)[desc length]);
                            }
                        }
                        tabs = nt;
                        NSDictionary *ph = TRDig(hdr, @[@"pageHeaderRenderer", @"content", @"pageHeaderViewModel"]);
                        NSString *hcid = TRDig(r, @[@"metadata", @"channelMetadataRenderer", @"externalId"]);
                        if ([ph isKindOfClass:[NSDictionary class]] && [hcid length]) {
                            NSMutableDictionary *c4 = [NSMutableDictionary dictionary];
                            c4[@"channelId"] = hcid;
                            NSString *ht = TRTextOf(TRDig(ph, @[@"title", @"dynamicTextViewModel", @"text"])) ?: TRDig(r, @[@"metadata", @"channelMetadataRenderer", @"title"]);
                            if ([ht length]) c4[@"title"] = ht;
                            NSArray *av = TRImageSources(TRDig(ph, @[@"image", @"decoratedAvatarViewModel", @"avatar", @"avatarViewModel", @"image", @"sources"]));
                            if (![av count]) av = TRImageSources(TRDig(r, @[@"metadata", @"channelMetadataRenderer", @"avatar", @"thumbnails"]));
                            if ([av count]) c4[@"avatar"] = @{ @"thumbnails": av };
                            NSArray *bn = TRImageSources(TRDig(ph, @[@"banner", @"imageBannerViewModel", @"image", @"sources"]));
                            // phones (compact layout) read mobileBanner, tablets banner
                            if ([bn count]) { c4[@"banner"] = @{ @"thumbnails": bn }; c4[@"mobileBanner"] = @{ @"thumbnails": bn }; }
                            { NSDictionary *pal = TRBannerPalette(bn); if (pal) c4[@"headerColorPalette"] = pal; }
                            for (NSDictionary *row in ([TRDig(ph, @[@"metadata", @"contentMetadataViewModel", @"metadataRows"]) isKindOfClass:[NSArray class]] ? TRDig(ph, @[@"metadata", @"contentMetadataViewModel", @"metadataRows"]) : @[]))
                                for (NSDictionary *p in ([row[@"metadataParts"] isKindOfClass:[NSArray class]] ? row[@"metadataParts"] : @[])) {
                                    NSString *pt = TRTextOf(p[@"text"]);
                                    if ([pt rangeOfString:@"subscriber"].location != NSNotFound) c4[@"subscriberCountText"] = TRSimpleText(pt);
                                    else if ([pt hasPrefix:@"@"]) c4[@"channelHandleText"] = TRSimpleText(pt);
                                    else if ([pt rangeOfString:@"video"].location != NSNotFound) c4[@"videosCountText"] = TRSimpleText(pt);
                                }
                            { // the channel is live now: the ring with the LIVE badge around its picture, tapping it opens the stream
                                id ld = TRDig(ph, @[@"image", @"decoratedAvatarViewModel", @"liveData"]);
                                if (majorVersion() >= 16 && ld && c4[@"avatar"]) {
                                    NSMutableDictionary *ra = [NSMutableDictionary dictionaryWithDictionary:@{ @"avatar": c4[@"avatar"], @"status": @0,
                                        @"channelBadgeIcon": @{ @"iconType": @(TRIconNamed(@[@"LIVE_BADGE", @"LIVE"], 0, @"live badge")) } }];
                                    id we = TRFindKey(TRDig(ph, @[@"image", @"decoratedAvatarViewModel"]), @"watchEndpoint", 0);
                                    if ([we isKindOfClass:[NSDictionary class]]) ra[@"clickAction"] = @{ @"watchEndpoint": we };
                                    c4[@"reelAvatar"] = @{ @"channelReelAvatarRenderer": ra };
                                    NSLog(@"[TubeReplacer] channel header: live ring (%@)", we ? @"opens the stream" : @"no stream link");
                                }
                            }
                            if (majorVersion() == 16) {
                                // 16.x header: picture, name, "N subscribers", SUBSCRIBE (no @handle, no video count, no tagline)
                                [c4 removeObjectForKey:@"channelHandleText"]; [c4 removeObjectForKey:@"videosCountText"];
                            } else
                            if (TRPrePillEra()) {
                                // 16.x - 17.32 header: "N subscribers · N videos" under the name, then the description's first line with a chevron
                                NSString *st = TRTextOf(c4[@"subscriberCountText"]), *vt = TRTextOf(c4[@"videosCountText"]);
                                if ([st length] && [vt length]) c4[@"subscriberCountText"] = TRSimpleText([NSString stringWithFormat:@"%@ \u00B7 %@", st, vt]);
                                NSString *dsc = TRTextOf(TRDig(ph, @[@"description", @"descriptionPreviewViewModel", @"description"])) ?: TRDig(ph, @[@"description", @"descriptionPreviewViewModel", @"description", @"content"]);
                                if (![dsc isKindOfClass:[NSString class]]) dsc = TRDig(r, @[@"metadata", @"channelMetadataRenderer", @"description"]);
                                NSString *line = [dsc isKindOfClass:[NSString class]] ? [[dsc componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] firstObject] : nil;
                                if ([line length] > 60) line = [[line substringToIndex:57] stringByAppendingString:@"..."];
                                if ([line length]) { c4[@"tagline"] = TRSimpleText([line stringByAppendingString:@"  \u203A"]); c4[@"description"] = c4[@"tagline"]; c4[@"description_p"] = c4[@"tagline"]; }
                            }
                            if (TRWantsPills()) {
                                // 17.33+ header: "@handle", "N subscribers • N videos", "More about this channel ›", the links line
                                if (!c4[@"channelHandleText"]) { NSString *cu = TRDig(r, @[@"metadata", @"channelMetadataRenderer", @"vanityChannelUrl"]); NSRange at = [cu rangeOfString:@"/@"]; if (at.location != NSNotFound) c4[@"channelHandleText"] = TRSimpleText([cu substringFromIndex:at.location + 1]); }
                                NSString *st = TRTextOf(c4[@"subscriberCountText"]), *vt = TRTextOf(c4[@"videosCountText"]);
                                if ([st length] && [vt length]) c4[@"subscriberCountText"] = TRSimpleText([NSString stringWithFormat:@"%@ \u2022 %@", st, vt]);
                                c4[@"description"] = TRSimpleText(@"More about this channel  \u203A"); c4[@"description_p"] = c4[@"description"];
                                NSString *att = TRTextOf(TRDig(ph, @[@"attribution", @"attributionViewModel", @"text"])) ?: TRDig(ph, @[@"attribution", @"attributionViewModel", @"text", @"content"]);
                                if ([att length]) {
                                    id ue = TRFindKey(ph[@"attribution"], @"urlEndpoint", 0);
                                    NSMutableDictionary *lk = [NSMutableDictionary dictionaryWithObject:TRSimpleText(att) forKey:@"title"];
                                    if ([ue isKindOfClass:[NSDictionary class]]) lk[@"navigationEndpoint"] = @{ @"urlEndpoint": ue };
                                    c4[@"headerLinks"] = @{ @"channelHeaderLinksRenderer": @{ @"primaryLinks": @[ lk ] } };
                                }
                            }
                            if (!c4[@"subscriberCountText"]) {
                                NSString *st = TRFindSubscriberText(ph, 0) ?: TRFindSubscriberText(TRDig(r, @[@"header"]), 0) ?: TRFindSubscriberText(TRDig(r, @[@"metadata"]), 0);
                                if (st) c4[@"subscriberCountText"] = TRSimpleText(st);
                            }
                            NSLog(@"[TubeReplacer] channel header: subscribers=%@", TRTextOf(c4[@"subscriberCountText"]) ?: @"(none found)");
                            c4[@"navigationEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": hcid } };
                            BOOL isSub = NO;
                            { // the web keeps the signed-in user's state in a subscriptionStateEntity mutation
                                NSMutableArray *sse = [NSMutableArray array];
                                TRCollectKey(json, @"subscriptionStateEntity", sse, 0);
                                for (id se in sse) if ([se isKindOfClass:[NSDictionary class]] && [se[@"subscribed"] respondsToSelector:@selector(boolValue)] && [se[@"subscribed"] boolValue]) { isSub = YES; break; }
                                if (!isSub) { // older shape: a toggled subscribeButtonRenderer / unsubscribe endpoint on the header
                                    NSMutableArray *sbs = [NSMutableArray array];
                                    TRCollectKey(hdr, @"subscribeButtonRenderer", sbs, 0);
                                    for (id sbr in sbs) if ([sbr isKindOfClass:[NSDictionary class]] && [sbr[@"subscribed"] boolValue]) { isSub = YES; break; }
                                }
                                NSLog(@"[TubeReplacer] channel header: subscriptionStateEntity=%lu subscribed=%d", (unsigned long)[sse count], isSub);
                            }
                            gTRHeaderIsOwn = [hcid length] && TRIsOwnChannel(hcid);
                            { // the header's notification sheet lists the modify-preference commands: all / personalized / none
                                NSMutableArray *mps = [NSMutableArray array];
                                TRCollectKey(json, @"modifyChannelNotificationPreferenceEndpoint", mps, 0);
                                NSMutableArray *ps = [NSMutableArray array];
                                for (id m in mps) if ([m isKindOfClass:[NSDictionary class]] && [m[@"params"] length] && ![ps containsObject:m[@"params"]]) [ps addObject:m[@"params"]];
                                // the signed-in user's current setting, when the page carries one
                                NSString *curKind = nil;
                                NSMutableArray *nse = [NSMutableArray array];
                                TRCollectKey(json, @"subscriptionNotificationStateEntity", nse, 0);
                                for (id ne in nse) {
                                    NSString *sv = [ne isKindOfClass:[NSDictionary class]] ? [ne[@"state"] description] : nil;
                                    NSLog(@"[TubeReplacer] channel header: notification state entity %@", ne);
                                    if (![sv length]) continue;
                                    if ([sv rangeOfString:@"ALL"].location != NSNotFound) curKind = @"all";
                                    else if ([sv rangeOfString:@"NONE"].location != NSNotFound || [sv rangeOfString:@"OFF"].location != NSNotFound) curKind = @"none";
                                    else curKind = @"pers";
                                    break;
                                }
                                if (!curKind) { NSMutableArray *ids = [NSMutableArray array]; TRCollectKey(hdr, @"currentStateId", ids, 0); if ([ids count]) NSLog(@"[TubeReplacer] channel header: currentStateId %@", ids[0]); }
                                NSLog(@"[TubeReplacer] channel header: %lu notification preference command(s), current=%@", (unsigned long)[ps count], curKind ?: @"unknown");
                                if ([ps count] >= 2) TRRememberBell(hcid, ps[0], ps[1], [ps count] > 2 ? ps[2] : nil, curKind);
                                { BOOL have; @synchronized ([NSNumber class]) { have = gTRBells[hcid] != nil; }
                                  if (!have && isSub && [hcid length] && !TRIsOwnChannel(hcid)) TRFetchBellSync(hcid, ht);
                                  TRSetBellCur(hcid, curKind); }
                            }
                            NSDictionary *sb = TRSubscribeButtonFor(hcid, isSub);
                            if (sb) { // plain button: the FREE type draws a red outline in the tablet header
                                NSMutableDictionary *hb = [[sb[@"subscribeButtonRenderer"] mutableCopy] autorelease];
                                [hb removeObjectForKey:@"type"];
                                c4[@"subscribeButton"] = @{ @"subscribeButtonRenderer": hb };
                            }
                            r[@"header"] = @{ @"c4TabbedHeaderRenderer": c4 };
                            NSLog(@"[TubeReplacer] channel header built: %@ avatar=%lu banner=%lu", ht, (unsigned long)[av count], (unsigned long)[bn count]);
                        }
                    }
                    r[@"contents"] = @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": tabs } };
                }
            }
        }
    }
    [r removeObjectForKey:@"onResponseReceivedCommands"];
    [r removeObjectForKey:@"onResponseReceivedActions"];
    return r;
}

// forward declaration
static void TRPostInnerTube(NSString *endpoint, NSDictionary *body, void (^cb)(NSDictionary *json, NSInteger code, NSError *err));
static void TRPostInnerTubeEx(NSString *endpoint, NSDictionary *body, BOOL anon, void (^cb)(NSDictionary *json, NSInteger code, NSError *err));

// 12.x never asks for the content of a channel tab it was given without content (the spinner just
// stays), so fetch each tab up front and hand them all over in the channel response.


// first string anywhere in a JSON tree that mentions subscribers ("1.2M subscribers")
static NSString *TRFindSubscriberText(id n, int depth) {
    if (depth > 14) return nil;
    if ([n isKindOfClass:[NSString class]]) {
        NSString *t = n;
        return ([t length] < 60 && [t rangeOfString:@"subscriber" options:NSCaseInsensitiveSearch].location != NSNotFound && [t rangeOfCharacterFromSet:[NSCharacterSet decimalDigitCharacterSet]].location != NSNotFound) ? t : nil;
    }
    if ([n isKindOfClass:[NSArray class]]) { for (id e in n) { NSString *r = TRFindSubscriberText(e, depth + 1); if (r) return r; } return nil; }
    if ([n isKindOfClass:[NSDictionary class]]) { for (id k in n) { NSString *r = TRFindSubscriberText(n[k], depth + 1); if (r) return r; } }
    return nil;
}


// Home-style video cards (big thumbnail, channel avatar, title, "channel . views . age"): the apps draw
// videoWithContextRenderer that way, the compact list renderer as a thumbnail/title row.
static void TRBigCardsIn(id n, int depth) {
    if (depth > 30) return;
    if ([n isKindOfClass:[NSMutableArray class]]) {
        NSMutableArray *a = n;
        for (NSUInteger i = 0; i < [a count]; i++) {
            id e = a[i];
            NSDictionary *cv = [e isKindOfClass:[NSDictionary class]] ? e[@"compactVideoRenderer"] : nil;
            if ([cv isKindOfClass:[NSDictionary class]] && [cv[@"videoId"] length] && cv[@"thumbnail"]) {
                NSMutableDictionary *w = [NSMutableDictionary dictionary];
                w[@"videoId"] = cv[@"videoId"];
                if (cv[@"title"]) w[@"headline"] = cv[@"title"];
                w[@"thumbnail"] = cv[@"thumbnail"];
                id by = cv[@"shortBylineText"] ?: cv[@"longBylineText"];
                if (by) w[@"shortBylineText"] = by;
                if (cv[@"lengthText"]) w[@"lengthText"] = cv[@"lengthText"];
                id vc = cv[@"shortViewCountText"] ?: cv[@"viewCountText"];
                if (vc) w[@"shortViewCountText"] = vc;
                if (cv[@"publishedTimeText"]) w[@"publishedTimeText"] = cv[@"publishedTimeText"];
                if (cv[@"channelThumbnail"]) {
                    id ct = cv[@"channelThumbnail"];
                    // the card's channel picture field is channelThumbnailSupportedRenderers (a wrapper holding channelThumbnailWithLinkRenderer) on 13.x-17.x
                    static int wrapKind = -1; static NSString *wrapField = nil;
                    if (wrapKind < 0) {
                        TRPBSchema *vs = TRSchema(NSClassFromString(@"YTIVideoWithContextRenderer"));
                        TRPBField *f1 = vs ? vs->byName[TRNorm(@"channelThumbnailSupportedRenderers")] : nil;
                        TRPBField *f2 = vs ? vs->byName[TRNorm(@"channelThumbnail")] : nil;
                        // 13.x-17.x: the picture field (channelThumbnail, #16) is a wrapper message (YTIChannelThumbnailSupportedRenderers) that holds channelThumbnailWithLinkRenderer
                        if (f1) wrapField = @"channelThumbnailSupportedRenderers";
                        else if (f2 && f2->msgClass && [NSStringFromClass(f2->msgClass) hasSuffix:@"SupportedRenderers"]) wrapField = @"channelThumbnail";
                        wrapKind = wrapField ? 1 : 0;
                        NSLog(@"[TubeReplacer] big cards: channel picture field is %@ (%@)", wrapKind ? wrapField : @"channelThumbnail (plain)", f2 && f2->msgClass ? NSStringFromClass(f2->msgClass) : @"-");
                    }
                    if (wrapKind == 1) {
                        NSMutableDictionary *lk = [NSMutableDictionary dictionaryWithObject:ct forKey:@"thumbnail"];
                        NSDictionary *be = TRDig(by, @[@"runs", @0, @"navigationEndpoint"]);
                        if ([be isKindOfClass:[NSDictionary class]]) lk[@"navigationEndpoint"] = be;
                        w[wrapField] = @{ @"channelThumbnailWithLinkRenderer": lk };
                    } else w[@"channelThumbnail"] = ct;
                }
                if (!cv[@"channelThumbnail"]) { static int nl = 0; if (nl++ < 3) NSLog(@"[TubeReplacer] big cards: card has no channel picture, keys: %@", [[cv allKeys] componentsJoinedByString:@","]); }
                if (cv[@"navigationEndpoint"]) w[@"navigationEndpoint"] = cv[@"navigationEndpoint"];
                if (cv[@"thumbnailOverlays"]) w[@"thumbnailOverlays"] = cv[@"thumbnailOverlays"];
                if (majorVersion() == 16 && !w[@"menu"]) { NSDictionary *mm = TRVideoMenu16(w[@"videoId"]); if (mm) w[@"menu"] = mm; } // the card's ⋮
                a[i] = @{ @"videoWithContextRenderer": w };
            } else if (majorVersion() >= 17 && NSClassFromString(@"YTRadioRendererCell") && [e isKindOfClass:[NSDictionary class]]
                       && [e[@"compactPlaylistRenderer"] isKindOfClass:[NSDictionary class]] && [e[@"compactPlaylistRenderer"][@"playlistId"] hasPrefix:@"RD"]) {
                // 17.x home: a Mix is a big card of its own (the stacked-cards thumbnail with the Mix badge)
                NSDictionary *cp = e[@"compactPlaylistRenderer"];
                NSString *pid = cp[@"playlistId"];
                NSString *first = [pid length] == 13 ? [pid substringFromIndex:2] : nil;
                id th = cp[@"thumbnail"];
                if (!th && [first length]) th = @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", first], @"width": @480, @"height": @360 } ] };
                NSMutableDictionary *rr = [NSMutableDictionary dictionary];
                rr[@"playlistId"] = pid;
                if (cp[@"title"]) rr[@"title"] = cp[@"title"];
                if (th) rr[@"thumbnail"] = th;
                id by = cp[@"shortBylineText"] ?: cp[@"longBylineText"];
                if (by) { rr[@"longBylineText"] = by; rr[@"shortBylineText"] = by; }
                if (cp[@"videoCountText"]) rr[@"videoCountText"] = cp[@"videoCountText"];
                if (cp[@"videoCountShortText"]) rr[@"videoCountShortText"] = cp[@"videoCountShortText"];
                rr[@"navigationEndpoint"] = [first length] ? @{ @"watchEndpoint": @{ @"videoId": first, @"playlistId": pid } } : (cp[@"navigationEndpoint"] ?: @{});
                a[i] = @{ @"radioRenderer": rr };
            } else TRBigCardsIn(e, depth + 1);
        }
        return;
    }
    if ([n isKindOfClass:[NSMutableDictionary class]]) for (id k in [(NSDictionary *)n allKeys]) TRBigCardsIn(n[k], depth + 1);
}
static BOOL TRIsPad(void);
static NSDictionary *TRBigCardsOnly(NSDictionary *norm) {
    @try {
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        id mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        if (!mn) return norm;
        TRBigCardsIn(mn, 0);
        return mn;
    } @catch (NSException *e) { return norm; }
}
static BOOL TRIsPad(void) { return [[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad; }
// iPad v11/v12 draw the home feed as titled shelves holding a 3-column grid of video cards (shelfRenderer > gridRenderer > gridVideoRenderer)
// iPad v11-v13 home: horizontal shelves (see TRHShelfHome); the other feeds keep the titled grid
// iPad 16.x: the home / subscriptions feeds are the same big cards as on phones (picture, channel picture, title, "channel · views · age", ⋮),
// laid out in columns by the app, under the filter chips; no titled "Recommended" shelf
static BOOL TRWantsGridShelves(void) { return TRIsPad() && majorVersion() >= 11; } // 16.x: the shelves have no title (the column shelf of big cards drew nothing)
static BOOL TRWantsHShelves(void) { return TRIsPad() && majorVersion() >= 11 && majorVersion() <= 13; }
static BOOL TRWantsBigCards(void) {
    if (majorVersion() < 11) return NO;
    if (TRIsPad()) return TRWantsGridShelves(); // other tablets keep their own list layout
    return YES;
}
static NSString *gTRGridTitle = nil; // title of the first grid shelf (Recommended on home, New videos on subscriptions)
static NSDictionary *TRGridShelves(NSDictionary *norm) {
    @try {
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        id mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        if (!mn) return norm;
        NSMutableArray *secs = [NSMutableArray array];
        TRCollectKey(mn, @"sectionListRenderer", secs, 0);
        int made = 0;
        for (id sl in secs) {
            NSMutableArray *cs = [sl isKindOfClass:[NSMutableDictionary class]] && [sl[@"contents"] isKindOfClass:[NSMutableArray class]] ? sl[@"contents"] : nil;
            if (!cs) continue;
            NSMutableArray *outSecs = [NSMutableArray array];
            for (id sec in cs) {
                NSArray *items = [sec isKindOfClass:[NSDictionary class]] ? TRDig(sec, @[@"itemSectionRenderer", @"contents"]) : nil;
                NSMutableArray *vids = [NSMutableArray array], *rest = [NSMutableArray array];
                for (id it in ([items isKindOfClass:[NSArray class]] ? items : @[])) {
                    NSMutableDictionary *cv = [it isKindOfClass:[NSDictionary class]] ? it[@"compactVideoRenderer"] : nil;
                    if ([cv isKindOfClass:[NSMutableDictionary class]]) {
                        if (!cv[@"shortBylineText"] && cv[@"longBylineText"]) cv[@"shortBylineText"] = cv[@"longBylineText"];
                        if (!cv[@"viewCountText"] && cv[@"shortViewCountText"]) cv[@"viewCountText"] = cv[@"shortViewCountText"];
                        // keep only 16:9 thumbnails (hqdefault is 4:3 with black bars); fall back to mqdefault
                        NSArray *th = TRDig(cv, @[@"thumbnail", @"thumbnails"]);
                        if ([th isKindOfClass:[NSArray class]]) {
                            NSMutableArray *wide = [NSMutableArray array];
                            for (id t in th) {
                                double w = [t[@"width"] doubleValue], h = [t[@"height"] doubleValue];
                                if (w > 0 && h > 0 && fabs(w / h - 16.0 / 9.0) < 0.05) [wide addObject:t];
                            }
                            if (![wide count] && [cv[@"videoId"] length])
                                [wide addObject:@{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", cv[@"videoId"]], @"width": @320, @"height": @180 }];
                            if ([wide count]) cv[@"thumbnail"] = @{ @"thumbnails": wide };
                        }
                        if (majorVersion() == 12) { cv[@"isNarrow"] = @YES; [vids addObject:@{ @"gridNarrowVideoRenderer": cv }]; } // v12's narrow card: smaller thumbnails, more columns
                        else {
                            if (majorVersion() == 16 && !cv[@"menu"]) { NSDictionary *mm = TRVideoMenu16(cv[@"videoId"]); if (mm) cv[@"menu"] = mm; } // the card's ⋮
                            if (majorVersion() == 16 && !TRDig(cv, @[@"channelThumbnail", @"thumbnails"])) { // the picture left of the title (GridAvatars)
                                id ct = TRDig(cv, @[@"channelThumbnailSupportedRenderers", @"channelThumbnailWithLinkRenderer", @"thumbnail"]) ?: TRDig(cv, @[@"channelThumbnail", @"channelThumbnailWithLinkRenderer", @"thumbnail"]);
                                if ([ct isKindOfClass:[NSDictionary class]]) cv[@"channelThumbnail"] = ct;
                                else { static int nc = 0; if (nc++ < 2) NSLog(@"[TubeReplacer] 16.x iPad grid: card has no channel picture (keys %@)", [[cv allKeys] componentsJoinedByString:@","]); }
                            }
                            if (majorVersion() == 16) { // the real iPad card: one line under the title, "Channel · 53K views · 8 hours ago", wrapping to a second line
                                NSString *ch = TRTextOf(cv[@"shortBylineText"]), *vw = TRTextOf(cv[@"shortViewCountText"]) ?: TRTextOf(cv[@"viewCountText"]), *ag = TRTextOf(cv[@"publishedTimeText"]);
                                NSMutableArray *parts = [NSMutableArray array];
                                for (NSString *pt in @[ ch ?: @"", vw ?: @"", ag ?: @"" ]) if ([pt length]) [parts addObject:pt];
                                if ([parts count] > 1) {
                                    NSMutableDictionary *by = [NSMutableDictionary dictionaryWithObject:@[ [NSMutableDictionary dictionaryWithObject:[parts componentsJoinedByString:@" \u00B7 "] forKey:@"text"] ] forKey:@"runs"];
                                    id ne = TRDig(cv, @[@"shortBylineText", @"runs", @0, @"navigationEndpoint"]);
                                    if (ne) by[@"runs"][0][@"navigationEndpoint"] = ne;
                                    cv[@"shortBylineText"] = by;
                                    [cv removeObjectForKey:@"viewCountText"]; [cv removeObjectForKey:@"shortViewCountText"]; [cv removeObjectForKey:@"publishedTimeText"];
                                }
                            }
                            if (majorVersion() == 16 && !cv[@"thumbnailOverlays"] && [TRTextOf(cv[@"lengthText"]) length]) // the duration badge
                                cv[@"thumbnailOverlays"] = @[ @{ @"thumbnailOverlayTimeStatusRenderer": @{ @"text": TRSimpleText(TRTextOf(cv[@"lengthText"])), @"style": @"DEFAULT" } } ];
                            [vids addObject:@{ @"gridVideoRenderer": cv }];
                        }
                    } else [rest addObject:it];
                }
                if ([vids count] < 3) { [outSecs addObject:sec]; continue; }
                NSUInteger per = majorVersion() == 16 ? [vids count] : 12, n = 0;
                for (NSUInteger i = 0; i < [vids count]; i += per, n++) {
                    NSArray *chunk = [vids subarrayWithRange:NSMakeRange(i, MIN(per, [vids count] - i))];
                    // 16.x: no shelf title, cards with page margins and gaps between them, 3 across in landscape / 2 in portrait (as the real app)
                    NSDictionary *shelf = majorVersion() == 16 ? @{ @"hideHeader": @YES, @"content": @{ @"gridRenderer": @{ @"items": chunk,
                            @"gridSpacingOverrideData": @{ @"largeFormFactorPortraitPageMargin": @24, @"largeFormFactorLandscapePageMargin": @24,
                                @"largeFormFactorPortraitInteritemSpacing": @16, @"largeFormFactorLandscapeInteritemSpacing": @16 },
                            @"gridColumnOverrideData": @{ @"largeFormFactorPortraitNumColumns": @2, @"largeFormFactorLandscapeNumColumns": @3 } } } }
                        : @{ @"title": TRSimpleText(n == 0 ? (gTRGridTitle ?: @"Recommended") : @"More videos"),
                        @"content": @{ @"gridRenderer": @{ @"items": chunk } } };
                    // the shelf must be a section of its own: YTShelfSectionController (v11/v12) lays a gridRenderer out in columns and draws the title header.
                    // Inside an item section it is only a cell, which draws no grid (v12 showed nothing).
                    [outSecs addObject:@{ @"shelfRenderer": shelf }];
                    made++;
                }
                if ([rest count]) [outSecs addObject:@{ @"itemSectionRenderer": @{ @"contents": rest } }];
            }
            sl[@"contents"] = outSecs;
        }
        NSLog(@"[TubeReplacer] iPad grid shelves (section-level): %d", made);
        return made ? mn : norm;
    } @catch (NSException *e) { return norm; }
}
static NSDictionary *gTRChipsLast = nil;
static NSMutableSet *gTRChipReloadTokens = nil;
static NSString *const kTRChipAllToken = @"trchip_all";   // 18.x+: chip tokens the app sends back as a section reload continuation   // the web chip bar with its original continuation tokens (taps reload the feed with one)
static NSString *TRChipToken(NSDictionary *chip) {
    id t = TRFindKey(chip[@"navigationEndpoint"] ?: chip[@"onTap"] ?: chip, @"token", 0);
    return [t isKindOfClass:[NSString class]] ? t : nil;
}
// chips the app can tap: each one browses the home feed with params "trchip:<token>" (the bridge turns that back into the continuation)
static NSDictionary *TRChipsForApp(NSDictionary *chips, NSString *selTok) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *c in chips[@"contents"]) {
        NSDictionary *cr = [c isKindOfClass:[NSDictionary class]] ? c[@"chipCloudChipRenderer"] : nil;
        { NSString *ct = TRTextOf(cr[@"text"]) ?: TRTextOf(TRFindKey(c, @"text", 0));
          if ([ct isEqualToString:@"Custom feed"]) continue; } // the web's feed editor: the apps have nothing to open it with
        if (!cr) { [out addObject:c]; continue; }
        NSMutableDictionary *m = [[cr mutableCopy] autorelease];
        NSString *tok = TRChipToken(cr);
        BOOL sel = selTok ? (tok && [tok isEqualToString:selTok]) : ([cr[@"isSelected"] boolValue] || !tok);
        if (selTok && !tok) sel = NO;
        m[@"isSelected"] = @(sel);
        m[@"navigationEndpoint"] = @{ @"browseEndpoint": tok ? @{ @"browseId": @"FEwhat_to_watch", @"params": [@"trchip:" stringByAppendingString:tok] } : @{ @"browseId": @"FEwhat_to_watch" } };
        // 18.x+: a browseEndpoint opens the filtered feed as a new page (and Home comes back without its chips); their own chips
        // reload the feed in place, which sectionReloadCommand does with the chip's continuation
        if (majorVersion() >= 18 && NSClassFromString(@"YTISectionReloadCommand"))
        {
            NSString *rt = tok ?: kTRChipAllToken; // "All" has no token on the web: the bridge answers that one with the plain home feed
            m[@"navigationEndpoint"] = @{ @"sectionReloadCommand": @{ @"continuation": @{ @"reloadContinuationData": @{ @"continuation": rt } } } };
            @synchronized ([NSProcessInfo processInfo]) { if (!gTRChipReloadTokens) gTRChipReloadTokens = [[NSMutableSet alloc] init]; [gTRChipReloadTokens addObject:rt]; }
        }
        [m removeObjectForKey:@"onTap"];
        [out addObject:@{ @"chipCloudChipRenderer": m }];
    }
    NSMutableDictionary *r = [[chips mutableCopy] autorelease];
    r[@"contents"] = out;
    return r;
}
// 17.x only draws a feed that sits in the single column > tab > section list structure the older servers sent
static NSString *gTRChipSel = nil;
static NSDictionary *gTRHomeChips = nil;   // feedFilterChipBarRenderer of the web home response being converted
static NSDictionary *TRWrapSingleColumn(NSDictionary *n) {
    NSDictionary *c = [n isKindOfClass:[NSDictionary class]] ? n[@"contents"] : nil;
    if (![c isKindOfClass:[NSDictionary class]] || c[@"singleColumnBrowseResultsRenderer"] || ![c[@"sectionListRenderer"] isKindOfClass:[NSDictionary class]]) return n;
    NSMutableDictionary *m = [[n mutableCopy] autorelease];
    id slr = c[@"sectionListRenderer"];
    if (majorVersion() >= 16 && ![slr[@"header"] isKindOfClass:[NSDictionary class]]) {
        // the filter chips above the home feed (All / Music / Games ...): the web page carries them as feedFilterChipBarRenderer
        id chips = gTRHomeChips ?: TRFindKey(n, @"feedFilterChipBarRenderer", 0);
        if ([chips isKindOfClass:[NSDictionary class]] && [chips[@"contents"] count]) {
            NSMutableDictionary *sl2 = [[slr mutableCopy] autorelease];
            sl2[@"header"] = @{ @"feedFilterChipBarRenderer": TRChipsForApp(chips, gTRChipSel) };
            slr = sl2;
            NSLog(@"[TubeReplacer] home filter chips: %lu", (unsigned long)[chips[@"contents"] count]);
        }
    }
    m[@"contents"] = @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": @[ @{ @"tabRenderer": @{ @"selected": @YES, @"content": @{ @"sectionListRenderer": slr } } } ] } };
    NSLog(@"[TubeReplacer] feed wrapped in a single column tab (17.x)");
    return m;
}
static NSDictionary *TRBigCards(NSDictionary *norm) { return TRWantsGridShelves() ? TRGridShelves(norm) : TRBigCardsOnly(norm); }

// ---- v11/v12 iPad home: titled shelves with one row of cards each (like the 2016 iPad app): a few subscription channels,
// "#PopularOnYouTube" and "Recommended for you". The shelf's chevron expands it into the whole list.
static NSArray *gTRShelfSubs = nil, *gTRShelfTrend = nil;
static NSMutableDictionary *TRHCard(NSDictionary *cv0) {
    NSMutableDictionary *cv = [[cv0 mutableCopy] autorelease];
    if (!cv[@"shortBylineText"] && cv[@"longBylineText"]) cv[@"shortBylineText"] = cv[@"longBylineText"];
    if (!cv[@"longBylineText"] && cv[@"shortBylineText"]) cv[@"longBylineText"] = cv[@"shortBylineText"];
    if (!cv[@"viewCountText"] && cv[@"shortViewCountText"]) cv[@"viewCountText"] = cv[@"shortViewCountText"];
    NSArray *th = TRDig(cv, @[@"thumbnail", @"thumbnails"]);
    if ([th isKindOfClass:[NSArray class]]) {
        NSMutableArray *wide = [NSMutableArray array];
        for (id t in th) { double w = [t[@"width"] doubleValue], h = [t[@"height"] doubleValue]; if (w > 0 && h > 0 && fabs(w / h - 16.0 / 9.0) < 0.05) [wide addObject:t]; }
        if (![wide count] && [cv[@"videoId"] length]) [wide addObject:@{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", cv[@"videoId"]], @"width": @320, @"height": @180 }];
        if ([wide count]) cv[@"thumbnail"] = @{ @"thumbnails": wide };
    }
    return cv;
}
static NSDictionary *TRHShelf(NSString *title, NSString *subtitle, id thumb, NSDictionary *endpoint, NSArray *videos) {
    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *v in videos) [items addObject:@{ @"gridVideoRenderer": TRHCard(v) }];
    NSMutableDictionary *shelf = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": TRSimpleText(title),
        @"content": @{ @"horizontalListRenderer": @{ @"items": items, @"viewAllText": TRSimpleText(@"Show more") } } }];
    if ([subtitle length]) shelf[@"subtitle"] = TRSimpleText(subtitle);
    if ([thumb isKindOfClass:[NSDictionary class]]) shelf[@"thumbnail"] = thumb;
    if (endpoint) shelf[@"endpoint"] = endpoint;
    return @{ @"shelfRenderer": shelf };
}
static NSArray *TRVideosOf(NSDictionary *tn) {
    NSMutableArray *vs = [NSMutableArray array], *out = [NSMutableArray array];
    TRCollectKey(tn, @"compactVideoRenderer", vs, 0);
    for (id v in vs) if ([v isKindOfClass:[NSDictionary class]] && [v[@"videoId"] length]) [out addObject:v];
    return out;
}
// ---- subscriptions strip dots: a channel gets the blue dot when it uploaded in the last two days and the person has not opened
// the channel since; the live marker when the feed shows it live. Visits are remembered per channel.
static NSString *kTRChanVisitKey = @"TRSubsChanVisit";
static NSMutableSet *TRLiveStripCids(void) { static NSMutableSet *s = nil; static dispatch_once_t o; dispatch_once(&o, ^{ s = [[NSMutableSet alloc] init]; }); return s; }
static void TRNoteChannelVisit(NSString *cid) {
    if (![cid hasPrefix:@"UC"]) return;
    @try {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:[ud dictionaryForKey:kTRChanVisitKey] ?: @{}];
        d[cid] = @([[NSDate date] timeIntervalSince1970]);
        if ([d count] > 400) [d removeAllObjects];
        [ud setObject:d forKey:kTRChanVisitKey];
    } @catch (NSException *e) {}
}
// "3 hours ago" / "Streamed 2 days ago" -> seconds (-1 when unknown)
static double TRAgeSeconds(NSString *t) {
    if (![t length]) return -1;
    NSScanner *sc = [NSScanner scannerWithString:[t lowercaseString]];
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    [sc scanUpToCharactersFromSet:digits intoString:NULL];
    double n = 0; if (![sc scanDouble:&n]) return -1;
    NSString *rest = [[t lowercaseString] substringFromIndex:[sc scanLocation]];
    double unit = 0;
    if ([rest rangeOfString:@"sec"].location != NSNotFound) unit = 1;
    else if ([rest rangeOfString:@"min"].location != NSNotFound) unit = 60;
    else if ([rest rangeOfString:@"hour"].location != NSNotFound) unit = 3600;
    else if ([rest rangeOfString:@"day"].location != NSNotFound) unit = 86400;
    else if ([rest rangeOfString:@"week"].location != NSNotFound) unit = 7 * 86400;
    else if ([rest rangeOfString:@"month"].location != NSNotFound) unit = 30 * 86400;
    else if ([rest rangeOfString:@"year"].location != NSNotFound) unit = 365 * 86400;
    return unit ? n * unit : -1;
}
static NSDictionary *TRStripStatuses(NSDictionary *norm) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    @try {
        NSDictionary *visits = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kTRChanVisitKey];
        double now = [[NSDate date] timeIntervalSince1970];
        for (NSDictionary *v in TRVideosOf(norm)) {
            id runs = TRDig(v, @[@"shortBylineText", @"runs"]) ?: TRDig(v, @[@"longBylineText", @"runs"]) ?: TRDig(v, @[@"ownerText", @"runs"]);
            NSString *cid = ([runs isKindOfClass:[NSArray class]] && [runs count]) ? TRDig(runs[0], @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]) : nil;
            if (![cid length]) cid = TRDig(v, @[@"channelThumbnail", @"channelThumbnailWithLinkRenderer", @"navigationEndpoint", @"browseEndpoint", @"browseId"]);
            if (![cid hasPrefix:@"UC"]) continue;
            NSString *blob = [[NSString stringWithFormat:@"%@ %@", v[@"badges"] ?: @"", v[@"thumbnailOverlays"] ?: @""] uppercaseString];
            BOOL live = [blob rangeOfString:@"LIVE_NOW"].location != NSNotFound || [blob rangeOfString:@"STYLE = LIVE"].location != NSNotFound
                || [blob rangeOfString:@"\"LIVE\""].location != NSNotFound || [[TRTextOf(v[@"viewCountText"]) lowercaseString] rangeOfString:@"watching"].location != NSNotFound;
            if (live) { out[cid] = @"CHANNEL_STATUS_LIVE"; continue; }
            if (out[cid]) continue;
            NSString *pt = TRTextOf(v[@"publishedTimeText"]);
            double age = TRAgeSeconds(pt);
            if (age < 0 || age > 2 * 86400) continue;
            double visit = [visits[cid] doubleValue];
            if (visit > 0 && visit > now - age) continue; // opened the channel after this upload
            if ([v[@"isWatched"] boolValue] || [[blob lowercaseString] rangeOfString:@"resumeplayback"].location != NSNotFound) continue;
            out[cid] = @"CHANNEL_STATUS_UNREAD";
        }
    } @catch (NSException *e) {}
    return out;
}
// 13.x iPad subscriptions side list: how many new videos each channel has in the feed (last 7 days, after the last visit)
static NSDictionary *TRStripCounts(NSDictionary *norm) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    @try {
        NSDictionary *visits = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kTRChanVisitKey];
        double now = [[NSDate date] timeIntervalSince1970];
        for (NSDictionary *v in TRVideosOf(norm)) {
            id runs = TRDig(v, @[@"shortBylineText", @"runs"]) ?: TRDig(v, @[@"longBylineText", @"runs"]) ?: TRDig(v, @[@"ownerText", @"runs"]);
            NSString *cid = ([runs isKindOfClass:[NSArray class]] && [runs count]) ? TRDig(runs[0], @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]) : nil;
            if (![cid length]) cid = TRDig(v, @[@"channelThumbnail", @"channelThumbnailWithLinkRenderer", @"navigationEndpoint", @"browseEndpoint", @"browseId"]);
            if (![cid length]) cid = TRDig(v, @[@"channelId"]);
            if (![cid hasPrefix:@"UC"]) continue;
            double age = TRAgeSeconds(TRTextOf(v[@"publishedTimeText"]));
            if (age < 0 || age > 7 * 86400) continue;
            double visit = [visits[cid] doubleValue];
            if (visit > 0 && visit > now - age) continue;
            out[cid] = @([out[cid] intValue] + 1);
        }
    } @catch (NSException *e) {}
    return out;
}
static BOOL TRSubsSplit13(void) { return majorVersion() == 13 && TRIsPad(); }
// the channel list is only served when the app really built the split (signed out it makes a one-pane YTWrapperViewController)
static BOOL gTRSubsSplitLive = NO;
static NSString *gTRSubsAllTotal = nil; // the "All channels" total, drawn in its circle by the cell hook (not sent as a field)
static BOOL gTRSubsSortAZ = NO; // 13.x iPad subscriptions list: "New activity" (default) or "A-Z"
// 13.x iPad list safe mode: the sort-menu header and the compact rows are new (2.0.577); 13.14 crashed laying the page out.
// A flag is set while the list is shown and cleared once it has been on screen for a few seconds: if the app died in between,
// the next launches use the plain header and the app's own row layout.
static int gTRSubsSafe = -1;
static BOOL TRSubsSafeMode(void) {
    if (gTRSubsSafe < 0) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        gTRSubsSafe = ([ud boolForKey:@"TRSubsListPending4"] || [ud boolForKey:@"TRSubsListSafe4"]) ? 1 : 0;
        if (gTRSubsSafe) { [ud setBool:YES forKey:@"TRSubsListSafe4"]; [ud removeObjectForKey:@"TRSubsListPending4"]; }
        NSLog(@"[TubeReplacer] 13.x iPad subscriptions list: %@", gTRSubsSafe ? @"safe mode (the last try crashed): plain header, the app's own rows" : @"menu header and compact rows");
    }
    return gTRSubsSafe == 1;
}
static void TRFetchShelfFeeds(void) {
    dispatch_group_t g = dispatch_group_create();
    NSArray *ids = @[ @"FEsubscriptions", @"FEtrending" ];
    for (NSString *bid in ids) {
        dispatch_group_enter(g);
        dispatch_retain(g); // released by the callback, which may come after the wait gave up
        TRPostInnerTube(@"browse", @{ @"browseId": bid }, ^(NSDictionary *tj, NSInteger tc, NSError *te) {
            @try {
                if (tj && tc < 400) {
                    NSArray *vs = TRVideosOf(TRNormalizeResponse(tj));
                    if ([vs count]) { if ([bid isEqual:@"FEsubscriptions"]) gTRShelfSubs = [vs copy]; else gTRShelfTrend = [vs copy]; }
                }
            } @catch (NSException *e) {}
            dispatch_group_leave(g);
            dispatch_release(g);
        });
    }
    if (![NSThread isMainThread] && !(gTRShelfSubs && gTRShelfTrend)) dispatch_group_wait(g, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC));
    dispatch_release(g);
}
static NSDictionary *TRHShelfHome(NSDictionary *norm) {
    @try {
        TRFetchShelfFeeds();
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        id mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        if (!mn) return norm;
        NSMutableArray *secs = [NSMutableArray array];
        TRCollectKey(mn, @"sectionListRenderer", secs, 0);
        int made = 0;
        for (id sl in secs) {
            NSMutableArray *cs = [sl isKindOfClass:[NSMutableDictionary class]] && [sl[@"contents"] isKindOfClass:[NSMutableArray class]] ? sl[@"contents"] : nil;
            if (!cs) continue;
            NSMutableArray *outSecs = [NSMutableArray array];
            BOOL first = YES;
            for (id sec in cs) {
                NSArray *items = [sec isKindOfClass:[NSDictionary class]] ? TRDig(sec, @[@"itemSectionRenderer", @"contents"]) : nil;
                NSMutableArray *vids = [NSMutableArray array], *rest = [NSMutableArray array];
                for (id it in ([items isKindOfClass:[NSArray class]] ? items : @[])) {
                    NSDictionary *cv = [it isKindOfClass:[NSDictionary class]] ? it[@"compactVideoRenderer"] : nil;
                    if ([cv isKindOfClass:[NSDictionary class]]) [vids addObject:cv]; else [rest addObject:it];
                }
                if ([vids count] < 4) { [outSecs addObject:sec]; continue; }
                if (first) {
                    first = NO;
                    // subscriptions: one shelf per channel with its newest videos
                    NSMutableArray *order = [NSMutableArray array]; NSMutableDictionary *by = [NSMutableDictionary dictionary];
                    for (NSDictionary *v in gTRShelfSubs) {
                        NSString *chan = TRTextOf(v[@"shortBylineText"]) ?: TRTextOf(v[@"longBylineText"]);
                        if (![chan length]) continue;
                        NSMutableArray *l = by[chan]; if (!l) { l = [NSMutableArray array]; by[chan] = l; [order addObject:chan]; }
                        [l addObject:v];
                    }
                    int ch = 0;
                    for (NSString *chan in order) {
                        NSArray *l = by[chan]; if ([l count] < 2) continue;
                        NSDictionary *f = l[0];
                        id runs = TRDig(f, @[@"shortBylineText", @"runs"]) ?: TRDig(f, @[@"longBylineText", @"runs"]);
                        NSString *cid = ([runs isKindOfClass:[NSArray class]] && [runs count]) ? TRDig(runs[0], @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]) : nil;
                        [outSecs addObject:TRHShelf(chan, nil, f[@"channelThumbnail"], [cid length] ? @{ @"browseEndpoint": @{ @"browseId": cid } } : nil, [l subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)12, [l count]))])];
                        made++; if (++ch >= 2) break;
                    }
                    if ([gTRShelfTrend count] >= 4) {
                        [outSecs addObject:TRHShelf(@"#PopularOnYouTube", @"Recommended channel for you", nil, nil, [gTRShelfTrend subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)12, [gTRShelfTrend count]))])];
                        made++;
                    }
                }
                NSUInteger n = 0;
                for (NSUInteger i = 0; i < [vids count]; i += 12, n++) {
                    [outSecs addObject:TRHShelf(n == 0 ? @"Recommended for you" : @"More videos", nil, nil, nil, [vids subarrayWithRange:NSMakeRange(i, MIN((NSUInteger)12, [vids count] - i))])];
                    made++;
                }
                if ([rest count]) [outSecs addObject:@{ @"itemSectionRenderer": @{ @"contents": rest } }];
            }
            sl[@"contents"] = outSecs;
        }
        NSLog(@"[TubeReplacer] iPad horizontal shelves: %d (subs %lu, trending %lu)", made, (unsigned long)[gTRShelfSubs count], (unsigned long)[gTRShelfTrend count]);
        return made ? mn : norm;
    } @catch (NSException *e) { return norm; }
}
// the home feed only: v11/v12 iPad get horizontal shelves, everything else (trending, subscriptions, v13) the grid
static NSDictionary *TRBigCardsHome(NSDictionary *norm) { return TRWantsHShelves() ? TRHShelfHome(norm) : TRBigCards(norm); }


// v10.x home: white cards with a title and a row of video cards that scrolls sideways (shelf + horizontal list)
static BOOL TRWantsShelves(void) {
    if (majorVersion() == 10) return YES;
    // v2.3 and later 2.x apps have the shelf classes too; 2.2.0 and older do not
    if (majorVersion() == 2) return [version() compare:@"2.3" options:NSNumericSearch] != NSOrderedAscending;
    return NO;
}
// history videos for the v10 "Watch it again" shelf (filled before TRShelvesHome runs)
static NSArray *gTRHistoryItems = nil;
static void TRFetchHistoryItems(void (^done)(void)) {
    TRPostInnerTube(@"browse", @{ @"browseId": @"FEhistory" }, ^(NSDictionary *tj, NSInteger tc, NSError *te) {
        @try {
            if (tj && tc < 400) {
                NSDictionary *tn = TRNormalizeResponse(tj);
                NSMutableArray *vs = [NSMutableArray array];
                TRCollectKey(tn, @"compactVideoRenderer", vs, 0);
                NSMutableArray *items = [NSMutableArray array];
                for (id v in vs) {
                    if (![v isKindOfClass:[NSDictionary class]] || ![v[@"videoId"] length]) continue;
                    NSMutableDictionary *cv = [[v mutableCopy] autorelease];
                    if (!cv[@"shortBylineText"] && cv[@"longBylineText"]) cv[@"shortBylineText"] = cv[@"longBylineText"];
                    [items addObject:@{ @"compactVideoRenderer": cv }];
                    if ([items count] >= 8) break;
                }
                if ([items count]) gTRHistoryItems = [items copy];
            }
        } @catch (NSException *e) {}
        if (done) done();
    });
}


static NSDictionary *TRVerticalShelfSection(NSString *title, NSString *subtitle, NSArray *shown, NSArray *expanded) {
    NSMutableDictionary *shelf = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": TRSimpleText(title),
        @"content": @{ @"verticalListRenderer": @{ @"items": shown } } }];
    if ([subtitle length]) shelf[@"subtitle"] = TRSimpleText(subtitle);
    if ([expanded count]) {
        // the chevron under the shelf: the app expands into these
        NSMutableArray *ex = [NSMutableArray array];
        for (NSDictionary *e in expanded) {
            NSDictionary *cv = e[@"compactVideoRenderer"];
            if ([cv isKindOfClass:[NSDictionary class]]) [ex addObject:@{ @"videoRenderer": cv }];
            else [ex addObject:e];
        }
        shelf[@"expandedShelfContentsRenderer"] = @{ @"itemsArray": ex };
    }
    return @{ @"itemSectionRenderer": @{ @"header": @{ @"itemSectionHeaderRenderer": @{ @"title": TRSimpleText(title), @"subtitle": subtitle ? TRSimpleText(subtitle) : (id)[NSNull null] } },
                                         @"contents": @[ @{ @"shelfRenderer": shelf } ] } };
}


// 10.2x draws a shelf only as a section of its own (YTShelfSectionController: header, rows, show-all); inside an item section it is a
// bare cell that draws nothing (blank white cards). 10.11 draws the wrapped form, so only newer apps get the hoisted one.
static BOOL TRShelfAsSection(void) { return majorVersion() == 10 && [version() compare:@"10.2" options:NSNumericSearch] != NSOrderedAscending; }
static NSDictionary *TRHoistShelves(NSDictionary *mn) {
    if (!TRShelfAsSection()) return mn;
    NSMutableArray *secs = [NSMutableArray array];
    TRCollectKey(mn, @"sectionListRenderer", secs, 0);
    int hoisted = 0;
    for (id sl in secs) {
        NSMutableArray *cs = [sl isKindOfClass:[NSMutableDictionary class]] && [sl[@"contents"] isKindOfClass:[NSMutableArray class]] ? sl[@"contents"] : nil;
        for (NSUInteger i = 0; i < [cs count]; i++) {
            NSArray *in = TRDig(cs[i], @[@"itemSectionRenderer", @"contents"]);
            if ([in isKindOfClass:[NSArray class]] && [in count] == 1 && [in[0] isKindOfClass:[NSDictionary class]] && in[0][@"shelfRenderer"]) { cs[i] = in[0]; hoisted++; }
        }
    }
    NSLog(@"[TubeReplacer] v10 shelves hoisted to sections: %d", hoisted);
    return mn;
}

static NSDictionary *TRShelvesHome(NSDictionary *norm) {
    @try {
        BOOL vertical = majorVersion() == 10; // the real 10.x app draws shelves as vertical thumbnail/title rows
        BOOL hasGrid = !vertical && NSClassFromString(@"YTIGridVideoRenderer") != nil; // v2.3.1 has none: its horizontal list takes compact videos
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        id mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        NSMutableArray *secs = [NSMutableArray array];
        TRCollectKey(mn, @"sectionListRenderer", secs, 0);
        int made = 0;
        NSMutableArray *mixes = [NSMutableArray array];
        for (id sl in secs) {
            NSMutableArray *cs = [sl isKindOfClass:[NSMutableDictionary class]] && [sl[@"contents"] isKindOfClass:[NSMutableArray class]] ? sl[@"contents"] : nil;
            if (!cs) continue;
            NSMutableArray *outSecs = [NSMutableArray array];
            for (id sec in cs) {
                NSArray *items = [sec isKindOfClass:[NSDictionary class]] ? TRDig(sec, @[@"itemSectionRenderer", @"contents"]) : nil;
                NSMutableArray *vids = [NSMutableArray array], *rest = [NSMutableArray array];
                for (id it in ([items isKindOfClass:[NSArray class]] ? items : @[])) {
                    NSMutableDictionary *cv = [it isKindOfClass:[NSDictionary class]] ? it[@"compactVideoRenderer"] : nil;
                    if ([cv isKindOfClass:[NSMutableDictionary class]]) {
                        if (!cv[@"shortBylineText"] && cv[@"longBylineText"]) cv[@"shortBylineText"] = cv[@"longBylineText"];
                        if (!cv[@"longBylineText"] && cv[@"shortBylineText"]) cv[@"longBylineText"] = cv[@"shortBylineText"];
                        // the v10 grid cell reads these (YTIGridVideoRenderer): view count, length, owner avatar
                        if (!cv[@"viewCountText"] && cv[@"shortViewCountText"]) cv[@"viewCountText"] = cv[@"shortViewCountText"];
                        if (!cv[@"shortViewCountText"] && cv[@"viewCountText"]) cv[@"shortViewCountText"] = cv[@"viewCountText"];
                        [vids addObject:hasGrid ? @{ @"gridVideoRenderer": cv } : @{ @"compactVideoRenderer": cv }];
                    } else {
                        NSDictionary *pl = [it isKindOfClass:[NSDictionary class]] ? (it[@"compactPlaylistRenderer"] ?: it[@"compactRadioRenderer"]) : nil;
                        if (vertical && [pl isKindOfClass:[NSDictionary class]] && [pl[@"playlistId"] hasPrefix:@"RD"]) [mixes addObject:it];
                        else [rest addObject:it];
                    }
                }
                if ([vids count] < 4) { [outSecs addObject:sec]; continue; }
                NSUInteger per = vertical ? 5 : 10, n = 0;
                for (NSUInteger i = 0; i < [vids count]; i += per, n++) {
                    NSArray *chunk = [vids subarrayWithRange:NSMakeRange(i, MIN(per, [vids count] - i))];
                    NSString *ttl = n == 0 ? (vertical ? @"Recommended" : @"Recommended videos") : @"More videos";
                    NSDictionary *shelf = @{ @"title": TRSimpleText(ttl),
                        @"content": vertical ? @{ @"verticalListRenderer": @{ @"items": chunk } } : @{ @"horizontalListRenderer": @{ @"items": chunk } } };
                    // the shelf cell draws no title itself; the item section header does (itemSectionHeaderRenderer.title)
                    [outSecs addObject:@{ @"itemSectionRenderer": @{ @"header": @{ @"itemSectionHeaderRenderer": @{ @"title": TRSimpleText(ttl) } },
                                                                      @"contents": @[ @{ @"shelfRenderer": shelf } ] } }];
                    made++;
                }
                if ([rest count]) [outSecs addObject:@{ @"itemSectionRenderer": @{ @"contents": rest } }];
            }
            if (vertical && made) {
                if ([gTRHistoryItems count]) {
                    NSArray *h = gTRHistoryItems;
                    [outSecs addObject:TRVerticalShelfSection(@"Watch it again", nil, [h subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)2, [h count]))],
                        [h count] > 2 ? [h subarrayWithRange:NSMakeRange(2, [h count] - 2)] : nil)];
                }
                if ([mixes count]) [outSecs addObject:TRVerticalShelfSection(@"YouTube Mixes", @"Nonstop playlists based on a song or artist", mixes, nil)];
            }
            sl[@"contents"] = outSecs;
        }
        NSLog(@"[TubeReplacer] v10 home shelves: %d (mixes %lu, history %lu)", made, (unsigned long)[mixes count], (unsigned long)[gTRHistoryItems count]);
        return made ? TRHoistShelves(mn) : norm;
    } @catch (NSException *e) { return norm; }
}

// v10 Subscriptions: one card per channel (avatar + name, its newest video, SHOW ALL), like the real app
static NSDictionary *TRSubsShelves(NSDictionary *norm) {
    @try {
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        id mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        NSMutableArray *secs = [NSMutableArray array];
        TRCollectKey(mn, @"sectionListRenderer", secs, 0);
        int made = 0;
        for (id sl in secs) {
            NSMutableArray *cs = [sl isKindOfClass:[NSMutableDictionary class]] && [sl[@"contents"] isKindOfClass:[NSMutableArray class]] ? sl[@"contents"] : nil;
            if (!cs) continue;
            NSMutableArray *order = [NSMutableArray array];
            NSMutableDictionary *byChan = [NSMutableDictionary dictionary], *rest = nil;
            NSMutableArray *others = [NSMutableArray array];
            for (id sec in cs) {
                NSArray *items = [sec isKindOfClass:[NSDictionary class]] ? TRDig(sec, @[@"itemSectionRenderer", @"contents"]) : nil;
                if (![items isKindOfClass:[NSArray class]]) { [others addObject:sec]; continue; }
                for (id it in items) {
                    NSMutableDictionary *cv = [it isKindOfClass:[NSDictionary class]] ? it[@"compactVideoRenderer"] : nil;
                    NSString *chan = [cv isKindOfClass:[NSMutableDictionary class]] ? (TRTextOf(cv[@"shortBylineText"]) ?: TRTextOf(cv[@"longBylineText"])) : nil;
                    if (![chan length]) { [others addObject:@{ @"itemSectionRenderer": @{ @"contents": @[ it ] } }]; continue; }
                    if (!cv[@"shortBylineText"] && cv[@"longBylineText"]) cv[@"shortBylineText"] = cv[@"longBylineText"];
                    NSMutableArray *list = byChan[chan];
                    if (!list) { list = [NSMutableArray array]; byChan[chan] = list; [order addObject:chan]; }
                    [list addObject:@{ @"compactVideoRenderer": cv }];
                }
            }
            (void)rest;
            if ([order count] < 2) continue;
            NSMutableArray *outSecs = [NSMutableArray array];
            for (NSString *chan in order) {
                NSArray *list = byChan[chan];
                NSDictionary *first = list[0][@"compactVideoRenderer"];
                NSMutableDictionary *shelf = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": TRSimpleText(chan),
                    @"content": @{ @"verticalListRenderer": @{ @"items": [list subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)2, [list count]))] } } }];
                id ct = first[@"channelThumbnail"];
                if ([ct isKindOfClass:[NSDictionary class]]) shelf[@"thumbnail"] = ct;
                NSString *cid = TRDig(first, @[@"shortBylineText", @"runs", @"0", @"navigationEndpoint", @"browseEndpoint", @"browseId"]);
                id runs = TRDig(first, @[@"shortBylineText", @"runs"]);
                if ([runs isKindOfClass:[NSArray class]] && [runs count]) cid = TRDig(runs[0], @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]);
                if ([cid length]) shelf[@"endpoint"] = @{ @"browseEndpoint": @{ @"browseId": cid } };
                [outSecs addObject:@{ @"itemSectionRenderer": @{ @"contents": @[ @{ @"shelfRenderer": shelf } ] } }];
                made++;
            }
            [outSecs addObjectsFromArray:others];
            sl[@"contents"] = outSecs;
        }
        NSLog(@"[TubeReplacer] v10 subscription shelves: %d", made);
        return made ? TRHoistShelves(mn) : norm;
    } @catch (NSException *e) { return norm; }
}

// iPad channel pages draw uploads as a square grid (gridVideoRenderer inside a gridRenderer), not a list
static NSMutableDictionary *TRHCard(NSDictionary *cv0);
static NSDictionary *TRGridifyChannel(NSDictionary *norm) {
    if (majorVersion() < 12 || [[UIDevice currentDevice] userInterfaceIdiom] != UIUserInterfaceIdiomPad) return norm;
    if (majorVersion() == 13) @try {
        // the Home tab's shelves (TRFlattenChannelTab): grid cards, two rows of four at most, with the channel's picture
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        id mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        NSMutableArray *shelves = [NSMutableArray array];
        if (mn) TRCollectKey(mn, @"shelfRenderer", shelves, 0);
        id cav = TRDig(mn, @[@"header", @"c4TabbedHeaderRenderer", @"avatar"]);
        int made = 0;
        for (NSMutableDictionary *sh in shelves) {
            if (![sh isKindOfClass:[NSMutableDictionary class]] || ![sh[@"trChannelShelf"] boolValue]) continue;
            [sh removeObjectForKey:@"trChannelShelf"];
            NSArray *items = TRDig(sh, @[@"content", @"gridRenderer", @"items"]);
            NSMutableArray *cards = [NSMutableArray array];
            for (id it in ([items isKindOfClass:[NSArray class]] ? items : @[])) {
                if (![it isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *v = it[@"compactVideoRenderer"] ?: it[@"gridVideoRenderer"];
                if ([v isKindOfClass:[NSDictionary class]] && [v[@"videoId"] length]) {
                    NSMutableDictionary *cv = TRHCard(v);
                    if (!cv[@"channelThumbnail"] && [cav isKindOfClass:[NSDictionary class]]) cv[@"channelThumbnail"] = cav;
                    [cards addObject:@{ @"gridVideoRenderer": cv }];
                } else if (it[@"compactPlaylistRenderer"] || it[@"gridPlaylistRenderer"] || it[@"compactChannelRenderer"] || it[@"gridChannelRenderer"]) {
                    if (it[@"compactPlaylistRenderer"]) [cards addObject:@{ @"gridPlaylistRenderer": it[@"compactPlaylistRenderer"] }];
                    else if (it[@"compactChannelRenderer"]) [cards addObject:@{ @"gridChannelRenderer": it[@"compactChannelRenderer"] }];
                    else [cards addObject:it];
                }
                if ([cards count] >= 12) break;
            }
            // 13.x draws a section-level shelf's gridRenderer as nothing (title only); a sideways row of cards is what it lays out
            sh[@"content"] = @{ @"horizontalListRenderer": @{ @"items": cards } };
            made++;
        }
        NSLog(@"[TubeReplacer] 13.x iPad channel Home: %d shelf row(s)", made);
        if (made) norm = mn;
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] 13.x iPad channel Home failed: %@", e); }
    // experimental and off by default: the app drew nothing for the grid. Create /var/mobile/tr_grid to try it.
    if (![[NSFileManager defaultManager] fileExistsAtPath:@"/var/mobile/tr_grid"]) return norm;
    @try {
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        id mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        if (!mn) return norm;
        NSMutableArray *tabs = TRDig(mn, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]);
        if (![tabs isKindOfClass:[NSArray class]]) return norm;
        int changed = 0;
        for (id t in tabs) {
            NSString *title = TRDig(t, @[@"tabRenderer", @"title"]);
            if (!([title isEqual:@"Home"] || [title isEqual:@"Videos"] || [title isEqual:@"Live"])) continue;
            NSMutableArray *secs = [NSMutableArray array];
            TRCollectKey(t, @"itemSectionRenderer", secs, 0);
            for (id sec in secs) {
                NSMutableArray *cs = [sec isKindOfClass:[NSMutableDictionary class]] && [sec[@"contents"] isKindOfClass:[NSMutableArray class]] ? sec[@"contents"] : nil;
                if (!cs) continue;
                NSMutableArray *vids = [NSMutableArray array], *rest = [NSMutableArray array];
                for (id c in cs) {
                    NSMutableDictionary *cv = [c isKindOfClass:[NSDictionary class]] ? c[@"compactVideoRenderer"] : nil;
                    if ([cv isKindOfClass:[NSMutableDictionary class]]) {
                        if (!cv[@"shortBylineText"] && cv[@"longBylineText"]) cv[@"shortBylineText"] = cv[@"longBylineText"];
                        if (!cv[@"longBylineText"] && cv[@"shortBylineText"]) cv[@"longBylineText"] = cv[@"shortBylineText"];
                        // the v10 grid cell reads these (YTIGridVideoRenderer): view count, length, owner avatar
                        if (!cv[@"viewCountText"] && cv[@"shortViewCountText"]) cv[@"viewCountText"] = cv[@"shortViewCountText"];
                        if (!cv[@"shortViewCountText"] && cv[@"viewCountText"]) cv[@"shortViewCountText"] = cv[@"viewCountText"];
                        [vids addObject:@{ @"gridVideoRenderer": cv }];
                    } else [rest addObject:c];
                }
                if ([vids count] < 3) continue;
                [rest insertObject:@{ @"gridRenderer": @{ @"items": vids } } atIndex:0]; // bare gridVideoRenderers in a section are dropped by the schema
                sec[@"contents"] = rest; changed++;
            }
        }
        NSLog(@"[TubeReplacer] channel grid: %d section(s)", changed);
        return changed ? mn : norm;
    } @catch (NSException *e) { return norm; }
}


static id TRDeepKey(id n, NSString *key, int depth) {
    if (depth > 24) return nil;
    if ([n isKindOfClass:[NSDictionary class]]) {
        id v = n[key]; if (v) return v;
        for (id c in [n allValues]) { id r = TRDeepKey(c, key, depth + 1); if (r) return r; }
    } else if ([n isKindOfClass:[NSArray class]]) {
        for (id c in n) { id r = TRDeepKey(c, key, depth + 1); if (r) return r; }
    }
    return nil;
}
static NSString *TRVMText(id v) { // a view-model string: "text" or {content:"text"}
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSDictionary class]]) { id c = v[@"content"]; if ([c isKindOfClass:[NSString class]]) return c; return TRTextOf(v); }
    return nil;
}
// The web puts views / join date / links behind the channel's description panel (a continuation).
static void TRFetchAboutStats(NSDictionary *rawJson, void (^done)(NSDictionary *vm)) {
    NSString *token = nil;
    id panels = rawJson[@"engagementPanels"];
    id ct = TRDeepKey(panels, @"continuationCommand", 0);
    if (!ct) { id se = TRDeepKey(rawJson[@"header"], @"showEngagementPanelEndpoint", 0); if (se) ct = TRDeepKey(se, @"continuationCommand", 0); }
    if (!ct) { id se = TRDeepKey(rawJson, @"showEngagementPanelEndpoint", 0); if (se) ct = TRDeepKey(se, @"continuationCommand", 0); }
    if ([ct isKindOfClass:[NSDictionary class]] && [ct[@"token"] isKindOfClass:[NSString class]]) token = ct[@"token"];
    if (![token length]) { NSLog(@"[TubeReplacer] channel About: no description panel token"); done(nil); return; }
    __block void (^fetchStats)(BOOL) = nil;
    fetchStats = [^(BOOL anon) {
    TRPostInnerTubeEx(@"browse", @{ @"continuation": token }, anon, ^(NSDictionary *j, NSInteger code, NSError *err) {
        NSDictionary *vm = nil;
        @try { id f = j ? TRDeepKey(j, @"aboutChannelViewModel", 0) : nil; if ([f isKindOfClass:[NSDictionary class]]) vm = f; } @catch (NSException *e) {}
        NSLog(@"[TubeReplacer] channel About: stats http=%ld %@%@", (long)code, vm ? [[vm allKeys] componentsJoinedByString:@","] : @"not found", anon ? @" (anonymous)" : @"");
        if (!vm && !anon) { fetchStats(YES); return; }
        [fetchStats release]; fetchStats = nil;
        done(vm);
    });
    } copy];
    fetchStats(NO);
}
static void TRPatchAbout(NSMutableDictionary *tr, NSDictionary *vm, NSString *subs) {
    NSDictionary *sl = TRDig(tr, @[@"content", @"sectionListRenderer", @"contents"]) ? nil : nil; (void)sl;
    NSArray *sc = TRDig(tr, @[@"content", @"sectionListRenderer", @"contents"]);
    NSDictionary *is = [sc count] ? sc[0][@"itemSectionRenderer"] : nil;
    NSDictionary *ab0 = [is[@"contents"] count] ? is[@"contents"][0][@"channelAboutMetadataRenderer"] : nil;
    if (![ab0 isKindOfClass:[NSDictionary class]]) return;
    NSMutableDictionary *ab = [[ab0 mutableCopy] autorelease];
    NSString *d = TRVMText(vm[@"description"]); if ([d length]) { ab[@"description"] = TRSimpleText(d); ab[@"description_p"] = TRSimpleText(d); }
    NSString *sub = TRVMText(vm[@"subscriberCountText"]); if (![sub length]) sub = subs;
    if ([sub length]) ab[@"subscriberCountText"] = TRSimpleText(sub);
    NSString *vw = TRVMText(vm[@"viewCountText"]); if ([vw length]) ab[@"viewCountText"] = TRSimpleText(vw);
    NSString *jd = TRVMText(vm[@"joinedDateText"]); if ([jd length]) ab[@"joinedDateText"] = TRSimpleText(jd);
    NSString *co = TRVMText(vm[@"country"]); if ([co length]) ab[@"country"] = TRSimpleText(co);
    NSString *cu = TRVMText(vm[@"canonicalChannelUrl"]); if ([cu length]) { ab[@"canonicalChannelUrl"] = cu; ab[@"canonicalChannelURL"] = cu; }
    NSMutableArray *links = [NSMutableArray array];
    for (id l in ([vm[@"links"] isKindOfClass:[NSArray class]] ? vm[@"links"] : @[])) {
        NSDictionary *lv = [l isKindOfClass:[NSDictionary class]] ? (l[@"channelExternalLinkViewModel"] ?: l) : nil;
        NSString *ttl = TRVMText(lv[@"title"]), *lk = TRVMText(lv[@"link"]);
        if (![lk length]) continue;
        NSString *url = [lk hasPrefix:@"http"] ? lk : [@"https://" stringByAppendingString:lk];
        [links addObject:@{ @"title": TRSimpleText([ttl length] ? ttl : lk), @"navigationEndpoint": @{ @"urlEndpoint": @{ @"url": url } } }];
    }
    if ([links count]) ab[@"primaryLinks"] = links;
    ab[@"showDescription"] = @YES;
    tr[@"content"] = @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": @[ @{ @"channelAboutMetadataRenderer": ab } ] } } ] } };
}
// channel sort chips (Latest / Popular / Oldest): the web's chip bar (chipBarViewModel or feedFilterChipBarRenderer) as chips the app
// can tap: each reloads the tab's list in place (sectionReloadCommand) with the chip's continuation, which the bridge answers
static NSMutableDictionary *gTRChanChipLists = nil; // token -> the chip list it belongs to ([{text, token}])
static NSDictionary *TRChanChipBar(NSArray *list, NSString *selTok) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *c in list) {
        BOOL sel = selTok ? [c[@"token"] isEqualToString:selTok] : [c[@"selected"] boolValue];
        [out addObject:@{ @"chipCloudChipRenderer": @{ @"text": TRSimpleText(c[@"text"]), @"isSelected": @(sel),
            @"navigationEndpoint": @{ @"sectionReloadCommand": @{ @"continuation": @{ @"reloadContinuationData": @{ @"continuation": c[@"token"] } } } } } }];
    }
    return @{ @"contents": out };
}
// 12.x up to the modern pill era (17.33): the channel sub-menu bar's own "Sort by" dropdown instead of chips
static BOOL TRWantsSortMenu(void) {
    static int w = -1;
    if (w < 0) w = (majorVersion() >= 12 && !TRWantsPills() && NSClassFromString(@"YTIChannelSubMenuSortSupportedRenderers") && NSClassFromString(@"YTChannelSubMenuView")) ? 1 : 0;
    return w == 1;
}
static NSString *TRSortMenuTitle(NSString *t) { // the era's own wording for the web's chips
    NSString *l = [t lowercaseString];
    if ([l isEqualToString:@"latest"] || [l isEqualToString:@"newest"]) return @"Date added (newest)";
    if ([l isEqualToString:@"popular"]) return @"Most popular";
    if ([l isEqualToString:@"oldest"]) return @"Date added (oldest)";
    return t;
}
static NSDictionary *TRChanSortMenu(NSArray *list, NSString *selTok, NSString *tabTitle) {
    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *c in list) {
        BOOL sel = selTok ? [c[@"token"] isEqualToString:selTok] : [c[@"selected"] boolValue];
        [items addObject:@{ @"title": TRSortMenuTitle(c[@"text"]), @"selected": @(sel),
            @"continuation": @{ @"reloadContinuationData": @{ @"continuation": c[@"token"] } } }];
    }
    // 12.x - 17.32 read the options straight off the channel sub-menu (sortFilterSubMenuItems); sortSetting is kept for builds that use it
    NSMutableDictionary *csm = [NSMutableDictionary dictionaryWithObject:@{ @"sortFilterSubMenuRenderer": @{ @"title": @"Sort by", @"subMenuItems": items } } forKey:@"sortSetting"];
    csm[@"sortFilterSubMenuItems"] = items;
    NSString *tt = [tabTitle isEqualToString:@"Videos"] ? @"Uploads" : tabTitle;
    if ([tt length]) csm[@"contentTypeSubMenuItems"] = @[ @{ @"title": tt, @"selected": @YES } ];
    return @{ @"channelSubMenuRenderer": csm };
}
static NSDictionary *TRChanChipsFrom(id json, NSString *selTok) {
    if (!TRWantsSortMenu() && (!NSClassFromString(@"YTISectionReloadCommand") || majorVersion() < 17)) return nil;
    NSMutableArray *list = [NSMutableArray array];
    NSMutableArray *vms = [NSMutableArray array], *crs = [NSMutableArray array];
    TRCollectKey(json, @"chipViewModel", vms, 0); TRCollectKey(json, @"chipCloudChipRenderer", crs, 0);
    for (NSDictionary *c in vms) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        id tok = TRFindKey(c[@"tapCommand"] ?: c, @"token", 0);
        NSString *t = [c[@"text"] isKindOfClass:[NSString class]] ? c[@"text"] : TRTextOf(c[@"text"]);
        if ([tok isKindOfClass:[NSString class]] && [t length]) [list addObject:@{ @"text": t, @"token": tok, @"selected": @([c[@"selected"] boolValue]) }];
    }
    if (![list count]) for (NSDictionary *c in crs) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        id tok = TRFindKey(c[@"navigationEndpoint"] ?: c, @"token", 0);
        NSString *t = TRTextOf(c[@"text"]);
        if ([tok isKindOfClass:[NSString class]] && [t length]) [list addObject:@{ @"text": t, @"token": tok, @"selected": @([c[@"isSelected"] boolValue]) }];
    }
    NSLog(@"[TubeReplacer] channel sort chips: %lu view model(s), %lu chip renderer(s) -> %lu usable (sort menu=%d)", (unsigned long)[vms count], (unsigned long)[crs count], (unsigned long)[list count], TRWantsSortMenu());
    if ([list count] < 2) return nil;
    @synchronized ([NSProcessInfo processInfo]) {
        if (!gTRChanChipLists) gTRChanChipLists = [[NSMutableDictionary alloc] init];
        if ([gTRChanChipLists count] > 200) [gTRChanChipLists removeAllObjects];
        for (NSDictionary *c in list) gTRChanChipLists[c[@"token"]] = list;
    }
    NSMutableDictionary *bar = [[TRChanChipBar(list, selTok) mutableCopy] autorelease];
    bar[@"trList"] = list;
    return bar;
}
static NSArray *TRWithChipSection(id contents, NSDictionary *chips) {
    NSMutableArray *c = [NSMutableArray arrayWithObject:@{ @"chipCloudRenderer": @{ @"chips": chips[@"contents"] ?: @[], @"horizontalScrollable": @YES } }];
    for (id x in ([contents isKindOfClass:[NSArray class]] ? contents : @[])) if (!([x isKindOfClass:[NSDictionary class]] && x[@"chipCloudRenderer"])) [c addObject:x];
    return c;
}
static void TRInlineChannelTabs(NSDictionary *norm, NSDictionary *aboutVM, void (^done)(NSDictionary *)) {
    NSArray *tabs = TRDig(norm, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]);
    if (![tabs isKindOfClass:[NSArray class]] || [tabs count] < 2) { done(norm); return; }
    NSMutableArray *work = [NSMutableArray arrayWithCapacity:[tabs count]];
    dispatch_group_t g = dispatch_group_create();
    for (NSDictionary *t in tabs) {
        NSMutableDictionary *tr = [[t[@"tabRenderer"] mutableCopy] autorelease];
        if (![tr isKindOfClass:[NSMutableDictionary class]]) continue;
        NSString *title = [tr[@"title"] isKindOfClass:[NSString class]] ? tr[@"title"] : @"";
        if ([title isEqualToString:@"Shorts"] && (!TRHasShorts() || majorVersion() <= 16)) continue; // no Shorts player, or (16.x) channels had no Shorts tab yet
        if (majorVersion() <= 16 && ([title isEqualToString:@"Live"] || [title isEqualToString:@"Releases"] || [title isEqualToString:@"Podcasts"] || [title isEqualToString:@"Store"] || [title isEqualToString:@"Courses"])) continue; // tabs the 16.x channel page never had
        [work addObject:tr];
        if ([tr[@"content"] isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *be = TRDig(tr, @[@"endpoint", @"browseEndpoint"]);
        if (![be[@"browseId"] length] || ![be[@"params"] length]) continue;
        dispatch_group_enter(g);
        __block void (^fetchTab)(BOOL) = nil;
        fetchTab = [^(BOOL anon) {
        TRPostInnerTubeEx(@"browse", @{ @"browseId": be[@"browseId"], @"params": be[@"params"] }, anon, ^(NSDictionary *tj, NSInteger code, NSError *err) {
            BOOL retry = NO;
            @try {
                if (tj && code < 400 && [title isEqualToString:@"Shorts"]) {
                    // 15.30+: the channel's shorts as a video list; each opens in the Shorts player
                    NSMutableArray *lock = [NSMutableArray array], *reels = [NSMutableArray array], *items = [NSMutableArray array], *ids = [NSMutableArray array], *reelCards = [NSMutableArray array], *gridCards = [NSMutableArray array];
                    TRCollectKey(tj, @"shortsLockupViewModel", lock, 0); TRCollectKey(tj, @"reelItemRenderer", reels, 0);
                    for (NSDictionary *r in [lock arrayByAddingObjectsFromArray:reels]) {
                        if (![r isKindOfClass:[NSDictionary class]]) continue;
                        id cmd = TRFindKey(r, @"reelWatchEndpoint", 0);
                        NSString *vid = [r[@"videoId"] isKindOfClass:[NSString class]] ? r[@"videoId"] : ([cmd isKindOfClass:[NSDictionary class]] ? cmd[@"videoId"] : nil);
                        if (![vid length] || [ids containsObject:vid]) continue;
                        [ids addObject:vid];
                        NSString *t = TRDig(r, @[@"overlayMetadata", @"primaryText", @"content"]);
                        if (![t length]) { id hl = r[@"headline"]; t = [hl isKindOfClass:[NSDictionary class]] ? (hl[@"simpleText"] ?: TRDig(hl, @[@"runs", @0, @"text"])) : nil; }
                        NSString *views = TRDig(r, @[@"overlayMetadata", @"secondaryText", @"content"]);
                        if (![views length]) { id vc = r[@"viewCountText"]; views = [vc isKindOfClass:[NSDictionary class]] ? (vc[@"simpleText"] ?: TRDig(vc, @[@"runs", @0, @"text"])) : nil; }
                        NSMutableDictionary *cv = [NSMutableDictionary dictionaryWithDictionary:@{ @"videoId": vid, @"title": TRSimpleText([t length] ? t : @"Short"),
                            @"thumbnail": @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid], @"width": @480, @"height": @360 } ] },
                            @"navigationEndpoint": TRShortsCommand(vid) }];
                        if ([views length]) cv[@"viewCountText"] = TRSimpleText(views);
                        [items addObject:@{ @"compactVideoRenderer": cv }];
                        // the Shorts tab is a grid of tall short cards (three across)
                        NSMutableDictionary *ri = [NSMutableDictionary dictionaryWithDictionary:@{ @"videoId": vid, @"headline": cv[@"title"],
                            @"thumbnail": TRShortsThumb(vid), @"navigationEndpoint": TRShortsCommand(vid) }];
                        if (cv[@"viewCountText"]) ri[@"viewCountText"] = cv[@"viewCountText"];
                        [reelCards addObject:@{ @"reelItemRenderer": ri }];
                        // 18.x+ have no Shorts card cell (theirs is server-drawn): a grid of the regular grid video cards there
                        NSMutableDictionary *gv = [NSMutableDictionary dictionaryWithDictionary:@{ @"videoId": vid, @"title": cv[@"title"],
                            @"thumbnail": TRShortsThumb(vid), @"navigationEndpoint": TRShortsCommand(vid) }];
                        if (cv[@"viewCountText"]) { gv[@"viewCountText"] = cv[@"viewCountText"]; gv[@"shortViewCountText"] = cv[@"viewCountText"]; }
                        [gridCards addObject:@{ @"gridVideoRenderer": gv }];
                    }
                    TRShortsQueueAdd(ids, YES);
                    static int gridOK = -1;
                    if (gridOK < 0) { TRPBSchema *is = TRSchema(NSClassFromString(@"YTIItemSectionSupportedRenderers")); gridOK = (is && is->byName[TRNorm(@"gridRenderer")]) ? 1 : 0; }
                    BOOL reelCell = NSClassFromString(@"YTReelItemCell") && NSClassFromString(@"YTIReelItemRenderer");
                    NSLog(@"[TubeReplacer] channel tab Shorts: grid=%d shorts cards=%d", gridOK, reelCell);
                    if (gridOK && [reelCards count] && reelCell && NO) { // no version draws the grid on a channel page: the list everywhere // 18/19 draw no grid of grid video cards here: they keep the list
                        NSDictionary *grid = @{ @"gridRenderer": @{ @"items": reelCell ? reelCards : gridCards, @"numSpansHint": @3 } };
                        @synchronized (tr) { tr[@"content"] = @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": @[ grid ] } } ] } }; }
                    } else if ([items count]) @synchronized (tr) { tr[@"content"] = @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": items } } ] } }; }
                    NSLog(@"[TubeReplacer] channel tab Shorts: %lu short(s)", (unsigned long)[items count]);
                    if (![items count] && !anon) retry = YES;
                } else if (tj && code < 400) {
                    NSDictionary *tn = TRNormalizeResponse(tj);
                    id content = nil;
                    for (NSDictionary *tt in ([TRDig(tn, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]) isKindOfClass:[NSArray class]] ? TRDig(tn, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]) : @[])) {
                        id c = TRDig(tt, @[@"tabRenderer", @"content"]);
                        if ([c isKindOfClass:[NSDictionary class]] && [TRDig(tt, @[@"tabRenderer", @"title"]) isEqual:title]) { content = c; break; }
                    }
                    if (!content && ![title isEqualToString:@"Home"] && ![title isEqualToString:@"Channels"]) { id sl = TRDig(tn, @[@"contents", @"sectionListRenderer"]); if (sl) content = @{ @"sectionListRenderer": sl }; }
                    if (content && ![title isEqualToString:@"Home"]) {
                        // Latest / Popular / Oldest above the videos
                        NSDictionary *chips = TRChanChipsFrom(tj, nil);
                        NSLog(@"[TubeReplacer] channel tab %@: chips=%d content=%@", title, chips != nil, [[content allKeys] componentsJoinedByString:@","]);
                        if (chips && [content[@"sectionListRenderer"] isKindOfClass:[NSDictionary class]]) {
                            // a channel tab draws no section list header: the chips go in as the list's first section
                            NSMutableDictionary *sl = [[content[@"sectionListRenderer"] mutableCopy] autorelease];
                            if (TRWantsSortMenu()) sl[@"subMenu"] = TRChanSortMenu(chips[@"trList"], nil, title); // 12 - 17.32: the "Sort by" dropdown
                            else sl[@"contents"] = TRWithChipSection(sl[@"contents"], chips);
                            content = @{ @"sectionListRenderer": sl };
                            NSLog(@"[TubeReplacer] channel tab %@: %lu sort chip(s)", title, (unsigned long)[chips[@"contents"] count]);
                        }
                    }
                    if (content) @synchronized (tr) { tr[@"content"] = content; }
                    NSLog(@"[TubeReplacer] channel tab %@: %@ (http=%ld%@)", title, content ? @"loaded" : @"no content", (long)code, anon ? @", anonymous" : @"");
                    if (!content && !anon) retry = YES;
                } else { NSLog(@"[TubeReplacer] channel tab %@: failed http=%ld %@%@", title, (long)code, err, anon ? @" (anonymous)" : @""); if (!anon) retry = YES; }
            } @catch (NSException *e) { NSLog(@"[TubeReplacer] channel tab %@: %@", title, e); }
            if (retry) { fetchTab(YES); return; } // the signed-in request was refused or empty: the public page still has the tab
            [fetchTab release]; fetchTab = nil;
            dispatch_group_leave(g);
        });
        } copy];
        fetchTab(NO);
    }
    dispatch_group_notify(g, dispatch_get_main_queue(), ^{
        NSMutableArray *nt = [NSMutableArray array];
        for (NSMutableDictionary *tr in work) { // "Channels" the web won't serve: use the channels the other tabs feature
            if (![tr[@"title"] isEqual:@"Channels"] || [tr[@"content"] isKindOfClass:[NSDictionary class]]) continue;
            NSMutableArray *found = [NSMutableArray array];
            NSMutableSet *seen = [NSMutableSet set];
            NSMutableArray *stack = [NSMutableArray arrayWithObject:work];
            while ([stack count]) {
                id n = [stack lastObject]; [stack removeLastObject];
                if ([n isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *cc = n[@"compactChannelRenderer"];
                    if ([cc isKindOfClass:[NSDictionary class]]) { NSString *i = cc[@"channelId"]; if (i && ![seen containsObject:i]) { [seen addObject:i]; { NSMutableDictionary *ccm = [[cc mutableCopy] autorelease]; NSDictionary *fsb = TRSubscribeButtonNewLook(i); if (fsb) ccm[@"subscribeButton"] = fsb; [found addObject:@{ @"compactChannelRenderer": ccm }]; } } continue; }
                    [stack addObjectsFromArray:[n allValues]];
                } else if ([n isKindOfClass:[NSArray class]]) [stack addObjectsFromArray:n];
            }
            NSLog(@"[TubeReplacer] channel tab Channels: fallback found %lu channel(s)", (unsigned long)[found count]);
            if ([found count]) tr[@"content"] = @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": found } } ] } };
        }
        if (majorVersion() >= 11) for (NSMutableDictionary *tr in work) // v11+: the Channels tab uses the app's switch look
            if ([tr[@"title"] isEqual:@"Channels"] && [tr[@"content"] isKindOfClass:[NSDictionary class]]) tr[@"content"] = TRSwitchLookTree(tr[@"content"], 0);
        for (NSMutableDictionary *tr in work) {
            if ([tr[@"title"] isEqual:@"About"]) { @try { TRPatchAbout(tr, aboutVM ?: @{}, TRFindSubscriberText(norm[@"header"], 0)); } @catch (NSException *e) {} }
            // a tab with nothing in it (no content, or a list without any item) would show up as an empty tab
            if (![tr[@"title"] isEqual:@"Home"]) {
                NSMutableArray *st = [NSMutableArray arrayWithObject:tr[@"content"] ?: @{}];
                BOOL hasItem = NO;
                while ([st count] && !hasItem) {
                    id n = [st lastObject]; [st removeLastObject];
                    if ([n isKindOfClass:[NSDictionary class]]) {
                        for (NSString *k in n) {
                            if ([k hasPrefix:@"compact"] || [k isEqualToString:@"reelItemRenderer"] || [k isEqualToString:@"gridVideoRenderer"] || [k isEqualToString:@"messageRenderer"] || [k isEqualToString:@"commentThreadRenderer"] || [k isEqualToString:@"channelAboutMetadataRenderer"]) { hasItem = YES; break; }
                            [st addObject:n[k]];
                        }
                    } else if ([n isKindOfClass:[NSArray class]]) [st addObjectsFromArray:n];
                }
                if (!hasItem) { NSLog(@"[TubeReplacer] channel tab %@: empty, dropped", tr[@"title"]); continue; }
            }
            [nt addObject:@{ @"tabRenderer": tr }];
        }
        NSMutableDictionary *r = [[norm mutableCopy] autorelease];
        r[@"contents"] = @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": nt } };
        dispatch_release(g);
        done(r);
    });
}

// The guide endpoint no longer exists for these clients: build the drawer locally.
static NSString *TRTrendingBrowseId(void);
// ---- subscriptions "new videos" dot: remember the newest video the person has seen in the Subscriptions feed
static int gTRSubsUnseen = 0;
static NSTimeInterval gTRUnseenAt = 0;
static NSString *TRSeenKey(void) { return @"TRSubsSeenTopVideo"; }
static void TRNoteSubsFeed(NSArray *videos, BOOL opened) {
    @try {
        NSString *top = [videos count] ? videos[0][@"videoId"] : nil;
        if (![top length]) return;
        NSString *seen = [[NSUserDefaults standardUserDefaults] stringForKey:TRSeenKey()];
        if (opened || !seen) { [[NSUserDefaults standardUserDefaults] setObject:top forKey:TRSeenKey()]; gTRSubsUnseen = 0; return; }
        int n = 0;
        for (NSDictionary *v in videos) { if ([v[@"videoId"] isEqualToString:seen]) break; n++; }
        gTRSubsUnseen = n >= (int)[videos count] ? 0 : MIN(n, 99); // the seen video fell out of the list: don't guess
    } @catch (NSException *e) {}
}
static void TRRefreshUnseen(void) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - gTRUnseenAt < 300) return;
    gTRUnseenAt = now;
    TRPostInnerTube(@"browse", @{ @"browseId": @"FEsubscriptions" }, ^(NSDictionary *tj, NSInteger tc, NSError *te) {
        @try { if (tj && tc < 400) TRNoteSubsFeed(TRVideosOf(TRNormalizeResponse(tj)), NO); } @catch (NSException *e) {}
        NSLog(@"[TubeReplacer] subscriptions unseen: %d", gTRSubsUnseen);
    });
}
// The guide endpoint no longer exists for these clients: build the drawer, the bottom tab bar and the account button locally.

// the account menu answers a moment after launch; the guide / library are built earlier: use what was saved last time, else wait a little
static void TRWaitIdentity(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (![gTRProfileName length]) { NSString *v = [ud stringForKey:@"TRIdName"]; if ([v length]) gTRProfileName = [v copy]; }
    if (![gTRProfilePhoto length]) { NSString *v = [ud stringForKey:@"TRIdPhoto"]; if ([v length]) gTRProfilePhoto = [v copy]; }
    if (!gTRMyChannel) { NSString *v = [ud stringForKey:@"TRIdChannel"]; if ([v length]) gTRMyChannel = [v copy]; }
    if ([gTRProfileName length] && gTRMyChannel) return;
    TRRefreshSubs();
    if ([NSThread isMainThread]) return;
    for (int i = 0; i < 30 && !([gTRProfileName length] && gTRMyChannel); i++) [NSThread sleepForTimeInterval:0.1];
}
// 15.30+ ships the Shorts player: the Trending tab (a dead page anyway) becomes Shorts
static BOOL TRHasShorts(void) {
    int maj = majorVersion(), min = 0;
    NSArray *parts = [version() componentsSeparatedByString:@"."];
    if ([parts count] > 1) min = [parts[1] intValue];
    if (maj < 15 || maj > 19) return NO;
    // the vertical Shorts player shipped in 15.30; earlier 15.x builds that already carry it get it too
    return maj > 15 || min >= 30 || NSClassFromString(@"YTReelPlayerViewController") != nil;
}
#define kTRShortsBrowseId @"FEshorts_tr"
// a short to seed the Shorts tab's reelWatchEndpoint (the player then asks reel/reel_watch_sequence for the rest)
static NSString *gTRShortsSeed = nil; static NSDate *gTRShortsSeedAt = nil; static BOOL gTRShortsSeedBusy = NO;
static void TRFetchShortsSeedAsync(void) {
    @synchronized ([NSUserDefaults class]) { if (gTRShortsSeedBusy) return; gTRShortsSeedBusy = YES; }
    static NSArray *topics = nil;
    if (!topics) topics = [@[@"#shorts", @"#shorts funny", @"#shorts trending", @"#shorts music", @"#shorts gaming", @"#shorts satisfying", @"#shorts animals",
                            @"#shorts comedy", @"#shorts food", @"#shorts sports", @"#shorts dance", @"#shorts memes", @"#shorts art", @"#shorts tech"] retain];
    static NSUInteger topicRound = 0;
    NSString *query = topicRound++ == 0 ? @"#shorts" : topics[arc4random_uniform((uint32_t)[topics count])];
    TRPostInnerTubeEx(@"search", @{ @"query": query, @"params": @"EgIYAQ==" }, YES, ^(NSDictionary *sj, NSInteger sc, NSError *se) {
        NSString *found = nil;
        @try {
            NSMutableArray *vr = [NSMutableArray array], *rr = [NSMutableArray array];
            if (sj) { TRCollectKey(sj, @"videoRenderer", vr, 0); TRCollectKey(sj, @"reelItemRenderer", rr, 0); }
            NSMutableArray *all = [NSMutableArray array];
            for (NSDictionary *pv in [vr arrayByAddingObjectsFromArray:rr])
                if ([pv isKindOfClass:[NSDictionary class]] && [pv[@"videoId"] length]) { if (!found) found = pv[@"videoId"]; [all addObject:pv[@"videoId"]]; }
            TRShortsQueueAdd(all, NO); // after the signed-in feed's shorts
            if (sj) TRHarvestShorts(sj, NO);
        } @catch (NSException *e) {}
        @synchronized ([NSUserDefaults class]) {
            if (found) {
                [gTRShortsSeed release]; gTRShortsSeed = [found copy];
                [gTRShortsSeedAt release]; gTRShortsSeedAt = [[NSDate date] retain];
                [[NSUserDefaults standardUserDefaults] setObject:found forKey:@"TRShortsSeed"];
            }
            gTRShortsSeedBusy = NO;
        }
        NSLog(@"[TubeReplacer] shorts tab seed: %@ (http %ld)", found ?: @"(none found)", (long)sc);
    });
}
// a short to start the vertical player with: the last one found (kept across launches), refreshed in the background
static NSString *TRShortsSeed(void) {
    NSString *s = nil; BOOL stale;
    @synchronized ([NSUserDefaults class]) {
        if (!gTRShortsSeed) gTRShortsSeed = [[[NSUserDefaults standardUserDefaults] stringForKey:@"TRShortsSeed"] copy];
        s = [[gTRShortsSeed retain] autorelease];
        stale = !gTRShortsSeedAt || [gTRShortsSeedAt timeIntervalSinceNow] < -600;
    }
    if (stale) TRFetchShortsSeedAsync();
    return s;
}
// YTIIcon.iconType values by enum name (the numbers differ between app versions): first candidate the app knows, else the fallback
static int TRIconNamed(NSArray *names, int fallback, NSString *what) {
    static NSMutableDictionary *cache; if (!cache) cache = [[NSMutableDictionary alloc] init];
    NSString *ck = [names componentsJoinedByString:@"|"];
    if (cache[ck]) return [cache[ck] intValue];
    int found = fallback; NSString *via = @"fallback";
    @try {
        TRPBSchema *S = TRSchema(NSClassFromString(@"YTIIcon"));
        TRPBField *f = S ? S->byName[TRNorm(@"iconType")] : nil;
        id ed = f ? f->enumDesc : nil;
        if (ed && [ed respondsToSelector:@selector(getValue:forEnumName:)]) {
            unsigned cnt = [ed respondsToSelector:@selector(enumNameCount)] ? ((unsigned (*)(id, SEL))objc_msgSend)(ed, @selector(enumNameCount)) : 0;
            NSMutableArray *like = [NSMutableArray array];
            for (unsigned i = 0; i < cnt; i++) {
                NSString *nm = ((id (*)(id, SEL, unsigned))objc_msgSend)(ed, @selector(getEnumNameForIndex:), i);
                NSString *u = [nm uppercaseString];
                if ([u rangeOfString:@"SHORT"].location != NSNotFound || [u rangeOfString:@"NOTIF"].location != NSNotFound || [u rangeOfString:@"EXPLORE"].location != NSNotFound) [like addObject:nm];
            }
            NSLog(@"[TubeReplacer] icon names (%u total) like shorts/notif/explore: %@", cnt, [like componentsJoinedByString:@" "]);
            BOOL ok = NO;
            for (NSString *cand in names) {
                for (unsigned i = 0; i < cnt && !ok; i++) {
                    NSString *nm = ((id (*)(id, SEL, unsigned))objc_msgSend)(ed, @selector(getEnumNameForIndex:), i);
                    NSMutableString *camel = [NSMutableString string];
                    for (NSString *w in [[cand lowercaseString] componentsSeparatedByString:@"_"]) if ([w length]) [camel appendString:[w capitalizedString]];
                    if ([nm isEqualToString:cand] || [nm hasSuffix:[@"_" stringByAppendingString:cand]] || [nm hasSuffix:[@"_" stringByAppendingString:camel]]) {
                        int out = 0;
                        if (((BOOL (*)(id, SEL, int *, id))objc_msgSend)(ed, @selector(getValue:forEnumName:), &out, nm)) { found = out; via = nm; ok = YES; }
                    }
                }
                if (ok) break;
            }
        }
    } @catch (NSException *e) {}
    NSLog(@"[TubeReplacer] icon %@ -> %d (%@)", what, found, via);
    cache[ck] = @(found);
    return found;
}
static id TRStripKeys(id n, NSArray *keys) {
    if ([n isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        for (NSString *k in n) { if ([keys containsObject:k]) continue; m[k] = TRStripKeys(n[k], keys); }
        return m;
    }
    if ([n isKindOfClass:[NSArray class]]) { NSMutableArray *a = [NSMutableArray array]; for (id x in n) [a addObject:TRStripKeys(x, keys)]; return a; }
    return n;
}
static BOOL gTRGuideLite = NO; // set when the app rejected the tab bar / account button: fall back to the drawer only
static NSDictionary *TRSyntheticGuide(void) {
    // iconType values from YTIIcon's icon switch (2=history 3=watch later 5=what to watch 6=subscriptions 7=playlists 16=likes)
    NSArray *spec = @[ @[@"What to Watch", @"FEwhat_to_watch", @5], @[@"Trending", @"FEtrending", @17],
                       @[@"Subscriptions", @"FEsubscriptions", @6], @[@"History", @"FEhistory", @2],
                       @[@"Library", @"FElibrary", @7], @[@"Liked videos", @"VLLL", @16], @[@"Watch later", @"VLWL", @3] ];
    NSMutableArray *entries = [NSMutableArray array];
    for (NSArray *s in spec)
        [entries addObject:@{ @"guideEntryRenderer": @{
            @"title": s[0], @"icon": @{ @"iconType": s[2] }, @"formattedTitle": @{ @"runs": @[ @{ @"text": s[0] } ] },
            @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": s[1] } } } }];
    NSMutableArray *items = [NSMutableArray arrayWithObject:@{ @"guideSectionRenderer": @{ @"items": entries } }];
    if (majorVersion() >= 12 && !gTRGuideLite) {
        TRRefreshUnseen();
        TRWaitIdentity();
        NSLog(@"[TubeReplacer] guide identity: name=%@ photo=%@ channel=%@", gTRProfileName ?: @"-", [gTRProfilePhoto length] ? @"yes" : @"no", gTRMyChannel ?: @"-");
        // bottom tab bar (YTPivotBarRenderer): icons 65 home, 66 subscriptions, 67 trending, 68 library, 355 activity from the app's pivot icon switch;
        // pivotBarItemStyle 1 = the little red dot
        NSMutableArray *piv = [NSMutableArray array];
        void (^addPivot)(NSString *, NSString *, int, BOOL) = ^(NSString *title, NSString *bid, int icon, BOOL dot) {
            NSMutableDictionary *it = [NSMutableDictionary dictionaryWithDictionary:@{ @"pivotIdentifier": bid, @"title": TRSimpleText(title),
                @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": bid } }, @"icon": @{ @"iconType": @(icon) },
                @"accessibility": @{ @"accessibilityData": @{ @"label": title } } }];
            if (dot) it[@"presentationStyle"] = @{ @"pivotBarItemStyle": @1 };
            [piv addObject:@{ @"pivotBarItemRenderer": it }];
        };
        addPivot(@"Home", @"FEwhat_to_watch", 65, NO);
        if (TRHasShorts()) {
            NSString *sv = TRShortsSeed();
            { NSString *fq = TRShortsNeighbour(nil, 1); if ([fq length]) sv = fq; } // a short from the signed-in feed when one has been seen
            @synchronized ([NSUserDefaults class]) { [gTRShortsPivotSeed release]; gTRShortsPivotSeed = [sv copy]; }
            if ([sv length]) {
                // the real Shorts tab: a pivot item whose endpoint is a reelWatchEndpoint (opens the vertical player)
                NSLog(@"[TubeReplacer] shorts tab: vertical player seeded with %@", sv);
                [piv addObject:@{ @"pivotBarItemRenderer": @{ @"pivotIdentifier": @"FEshorts", @"title": TRSimpleText(@"Shorts"),
                    @"navigationEndpoint": @{ @"reelWatchEndpoint": @{ @"videoId": sv, @"playerParams": @"8AEB", @"params": @"CAUwAQ==",
                                                                       @"sequenceProvider": @"REEL_WATCH_SEQUENCE_PROVIDER_RPC", @"sequenceParams": [@"trseq:" stringByAppendingString:sv],
                                                                       @"overlay": @{ @"reelPlayerOverlayRenderer": @{ @"style": @(kTRVerticalShortsStyle), @"reelPlayerNavigationModel": @2 } } } },
                    @"icon": @{ @"iconType": @(TRIconNamed(@[@"TAB_SHORTS", @"SHORTS_DESTINATION", @"YOUTUBE_SHORTS_FILL_24"], 67, @"shorts")) }, @"accessibility": @{ @"accessibilityData": @{ @"label": @"Shorts" } } } }];
            } else {
                NSLog(@"[TubeReplacer] shorts tab: no seed short yet, showing the list");
                addPivot(@"Shorts", kTRShortsBrowseId, TRIconNamed(@[@"TAB_SHORTS", @"SHORTS_DESTINATION", @"YOUTUBE_SHORTS_FILL_24"], 67, @"shorts"), NO);
            }
        } else if (majorVersion() == 14 || majorVersion() == 15) {
            // 14.x - 15.29 had an Explore tab here (compass icon); it opens the same trending list
            addPivot(@"Explore", TRTrendingBrowseId(), TRIconNamed(@[@"TAB_EXPLORE", @"EXPLORE"], 67, @"explore"), NO);
        } else addPivot(@"Trending", TRTrendingBrowseId(), 67, NO);
        BOOL dotOnActivity = majorVersion() >= 13 && majorVersion() <= 14;
        if (majorVersion() >= 16) { // 15.x: no create button (asked to leave it out); 16.x has it (Home, Explore, +, Subscriptions, Library)
            // the "+" create button in the middle of the tab bar: opens the app's create sheet (creationEntryEndpoint);
            // 17.x+ have the icon-only item type for it, older apps get a plain item with no title
            int plus = TRIconNamed(@[@"CREATION_TAB_LARGE", @"CREATION_TAB", @"ADD_CIRCLE_OUTLINE", @"ADD_CIRCLE", @"ADD"], 0, @"create tab");
            // the create sheet's buttons travel inside the endpoint (creationEntryEndpoint.buttonSheetSupportedRenderers): upload a video,
            // a post (the channel's Posts tab, where YouTube shows the post box) and go live
            NSMutableArray *cbtn = [NSMutableArray array];
            NSDictionary *(^cb)(NSString *, NSArray *, NSDictionary *) = ^NSDictionary *(NSString *t, NSArray *icons, NSDictionary *ep) {
                NSMutableDictionary *br = [NSMutableDictionary dictionaryWithDictionary:@{ @"text": TRSimpleText(t), @"isDisabled": @NO, @"navigationEndpoint": ep,
                    @"accessibility": @{ @"label": t }, @"accessibilityData": @{ @"accessibilityData": @{ @"label": t } } }];
                int ic = TRIconNamed(icons, 0, t);
                if (ic) br[@"icon"] = @{ @"iconType": @(ic) };
                return @{ @"buttonRenderer": br };
            };
            // as the app's own sheet: Video, Live, Post
            [cbtn addObject:cb(@"Video", @[@"MY_VIDEOS", @"VIDEO_YOUTUBE", @"UPLOAD", @"VIDEO_UPLOAD", @"FILE_UPLOAD"], @{ @"uploadEndpoint": @{ @"hack": @YES } })];
            [cbtn addObject:cb(@"Live", @[@"LIVE", @"BROADCAST", @"LIVE_TV", @"VIDEO_CAMERA"], @{ @"liveCreationEndpoint": @{ @"hack": @YES } })];
            if ([gTRMyChannel length])
                [cbtn addObject:cb(@"Post", @[@"CREATE_POST", @"EDIT", @"POST", @"CREATE"], @{ @"browseEndpoint": @{ @"browseId": gTRMyChannel, @"params": @"EgVwb3N0c_IGBAoCSgA=" } })];
            NSDictionary *cep = @{ @"creationEntryEndpoint": @{ @"hack": @YES, @"buttonSheetSupportedRenderers": @{ @"buttonSheetRenderer": @{
                @"title": TRSimpleText(@"Create"), @"buttons": cbtn } } } };
            NSMutableDictionary *pit = [NSMutableDictionary dictionaryWithDictionary:@{ @"pivotIdentifier": @"FEuploads", @"navigationEndpoint": cep,
                @"accessibility": @{ @"accessibilityData": @{ @"label": @"Create" } } }];
            if (plus) pit[@"icon"] = @{ @"iconType": @(plus) };
            if (NSClassFromString(@"YTIPivotBarIconOnlyItemRenderer")) [piv addObject:@{ @"pivotBarIconOnlyItemRenderer": pit }];
            else { pit[@"title"] = TRSimpleText(@""); [piv addObject:@{ @"pivotBarItemRenderer": pit }]; }
            NSLog(@"[TubeReplacer] tab bar: create button added (icon %d, %@)", plus, NSClassFromString(@"YTIPivotBarIconOnlyItemRenderer") ? @"icon-only item" : @"plain item");
        }
        addPivot(@"Subscriptions", @"FEsubscriptions", 66, gTRSubsUnseen > 0);
        if (majorVersion() >= 13 && !(majorVersion() >= 15 && majorVersion() <= 19)) addPivot(@"Activity", @"FEactivity", 355, dotOnActivity && gTRSubsUnseen > 0);
        if (majorVersion() >= 18) {
            // 18.x+: the "You" tab (Library under that name, with the account picture as its icon when signed in)
            addPivot(@"You", @"FElibrary", 68, NO);
            NSMutableDictionary *you = [[[piv lastObject][@"pivotBarItemRenderer"] mutableCopy] autorelease];
            if ([gTRProfilePhoto length]) you[@"thumbnail"] = @{ @"thumbnails": @[ @{ @"url": gTRProfilePhoto, @"width": @88, @"height": @88 } ] };
            [piv replaceObjectAtIndex:[piv count] - 1 withObject:@{ @"pivotBarItemRenderer": you }];
        } else
        addPivot(@"Library", @"FElibrary", 68, NO);
        [items addObject:@{ @"pivotBarRenderer": @{ @"items": piv } }];
        // account button: opens the "Your account" panel (multiPageMenuRenderer: header with the person, then links)
        NSString *name = [gTRProfileName length] ? gTRProfileName : @"Your account";
        NSMutableDictionary *hdr = [NSMutableDictionary dictionaryWithObject:TRSimpleText(name) forKey:@"accountName"];
        NSDictionary *photo = [gTRProfilePhoto length] ? @{ @"thumbnails": @[ @{ @"url": gTRProfilePhoto, @"width": @96, @"height": @96 } ] } : nil;
        if (photo) hdr[@"accountPhoto"] = photo;
        if ([gTRProfileHandle length]) hdr[@"email"] = TRSimpleText(gTRProfileHandle);
        if ([gTRMyChannel length]) hdr[@"channelEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": gTRMyChannel } };
        // 14.x / 15.x: tapping the name in the header runs its serviceEndpoint (-[YTAccountPanelHeaderViewController didTapTitleTarget]);
        // the app's sign-in command, while signed in, opens the account switcher
        if (majorVersion() >= 14) hdr[@"serviceEndpoint"] = @{ @"signInEndpoint": @{ @"hack": @YES } }; // the same on 16.x (checked on 16.42)
        NSDictionary *(^lk)(NSString *, int, NSDictionary *) = ^NSDictionary *(NSString *t, int icon, NSDictionary *ep) {
            NSMutableDictionary *c = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": TRSimpleText(t), @"navigationEndpoint": ep }];
            if (icon) c[@"icon"] = @{ @"iconType": @(icon) };
            return @{ @"compactLinkRenderer": c };
        };
        NSDictionary *(^be)(NSString *) = ^NSDictionary *(NSString *b) { return @{ @"browseEndpoint": @{ @"browseId": b } }; };
        NSDictionary *(^ue)(NSString *) = ^NSDictionary *(NSString *u) { return @{ @"urlEndpoint": @{ @"url": u } }; };
        NSMutableArray *s1 = [NSMutableArray array];
        if ([gTRMyChannel length]) [s1 addObject:lk(@"My channel", TRModernIcon(@"ACCOUNT_BOX", 258, 1), be(gTRMyChannel))];
        [s1 addObject:lk(@"Notifications", TRModernIcon(@"TAB_ACTIVITY", 355, 29), be(@"FEnotifications_inbox"))];
        [s1 addObject:lk(@"History", 2, be(@"FEhistory"))];
        [s1 addObject:lk(@"Watch Later", 3, be(@"VLWL"))];
        [s1 addObject:lk(@"Settings", 44, @{ @"applicationSettingsEndpoint": @{ @"hack": @YES } })];
        NSArray *s2 = @[ lk(@"Terms & privacy policy", 49, ue(@"https://www.youtube.com/t/terms")), lk(@"Help", 80, ue(@"https://support.google.com/youtube")) ];
        NSMutableDictionary *btn = [NSMutableDictionary dictionaryWithDictionary:@{
            @"tooltip": name,
            @"menuRenderer": @{ @"multiPageMenuRenderer": @{ @"header": @{ @"activeAccountHeaderRenderer": hdr },
                @"sections": @[ @{ @"multiPageMenuSectionRenderer": @{ @"items": s1 } }, @{ @"multiPageMenuSectionRenderer": @{ @"items": s2 } } ] } } }];
        if (photo) btn[@"avatar"] = photo;
        // the record/upload camera: the app's top bar turns a buttonRenderer with a cameraEndpoint into its camera button (icon 141 = cameraIconWithColor:)
        NSDictionary *cam = @{ @"buttonRenderer": @{ @"icon": @{ @"iconType": @141 }, @"navigationEndpoint": @{ @"cameraEndpoint": @{ @"hack": @YES } },
            @"accessibility": @{ @"label": @"Record" }, @"accessibilityData": @{ @"accessibilityData": @{ @"label": @"Record" } } } };
        NSMutableArray *tbBtns = [NSMutableArray arrayWithObjects:cam, @{ @"topbarMenuButtonRenderer": btn }, nil];
        if (majorVersion() >= 15 && majorVersion() <= 19) {
            // 15.x - 19.x: the app's own bell. -[YTHeaderViewController loadTopbar:] takes a topbarButtonRenderer holding a
            // buttonRenderer as the notifications button (_notificationButton, drawn with +[YTUIResources bellOutline])
            if (majorVersion() <= 16) [tbBtns removeObject:cam]; // 15.x/16.x: the bell takes the camera's place
            // no style: STYLE_DEFAULT gives the button a filled round background (the white circle the bell sat in);
            // no icon on 15.x/16.x (they have no image for the bell icon types); TopbarBell puts the app's bell image back
            NSMutableDictionary *br = [NSMutableDictionary dictionaryWithDictionary:@{
                @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": @"FEnotifications_inbox" } },
                @"accessibility": @{ @"label": @"Notifications" }, @"accessibilityData": @{ @"accessibilityData": @{ @"label": @"Notifications" } } }];
            if (majorVersion() >= 17) br[@"icon"] = @{ @"iconType": @(TRModernIcon(@"TAB_ACTIVITY", 355, 29)) };
            [tbBtns insertObject:@{ @"topbarButtonRenderer": @{ @"buttonRenderer": @{ @"buttonRenderer": br } } } atIndex:0];
        }
        [items addObject:@{ @"mobileTopbarRenderer": @{ @"buttons": tbBtns } }];
    }
    return @{ @"items": items };
}


// v10/v11 drawer, laid out like the real app's guide: account header, Home / My Channel / Subscriptions / History / Watch Later,
// a collapsible PLAYLISTS section and the SUBSCRIPTIONS channel list (guide entries from the web guide)
static NSDictionary *TRDrawerGuide(NSDictionary *web, NSInteger wlCount) {
    NSMutableArray *subs = [NSMutableArray array], *lists = [NSMutableArray array], *extra = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSMutableArray *entries = [NSMutableArray array];
    @try { if (web) TRCollectKey(web, @"guideEntryRenderer", entries, 0); } @catch (NSException *e) {}
    for (id en in entries) {
        if (![en isKindOfClass:[NSDictionary class]]) continue;
        NSString *bid = TRDig(en, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]);
        if (![bid length] || [seen containsObject:bid]) continue;
        NSString *t = TRTextOf(en[@"formattedTitle"]); if (![t length]) t = TRTextOf(en[@"title"]);
        if (![t length]) continue;
        if ([bid hasPrefix:@"UC"] && [bid length] > 20) {
            if ([bid isEqualToString:gTRMyChannel] || [t isEqualToString:@"Your channel"] || [t isEqualToString:@"My channel"]) { [seen addObject:bid]; continue; } // My Channel is already in the top section
            NSString *xi = nil; // YouTube's own channels, shown apart from the user's subscriptions
            if ([bid isEqualToString:@"UC-9-kyTW8ZkZNDHQJ6FgpwQ"]) xi = @"Music";
            else if ([bid isEqualToString:@"UC4R8DWoMoI7CAwX8_LjQHig"]) xi = @"Live";
            else if ([bid isEqualToString:@"UCOpNcN46UbXVtpKMrmU4Abg"]) xi = @"Gaming";
            if (xi) {
                // only Music has a guide icon in the app (21); the others keep their channel picture
                NSMutableDictionary *e = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": xi, @"formattedTitle": TRSimpleText(xi),
                    @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": bid } } }];
                NSArray *th = TRDig(en, @[@"thumbnail", @"thumbnails"]);
                NSString *tu = [th isKindOfClass:[NSArray class]] && [th count] ? th[0][@"url"] : nil;
                if ([xi isEqualToString:@"Music"]) e[@"icon"] = @{ @"iconType": @21 };
                else if ([tu length]) e[@"thumbnail"] = @{ @"thumbnails": @[ @{ @"url": tu, @"width": @88, @"height": @88 } ] };
                [seen addObject:bid]; [extra addObject:@{ @"guideEntryRenderer": e }];
                continue;
            }
            NSMutableDictionary *e = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": t, @"formattedTitle": TRSimpleText(t),
                @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": bid } } }];
            NSArray *th = TRDig(en, @[@"thumbnail", @"thumbnails"]);
            NSString *tu = [th isKindOfClass:[NSArray class]] && [th count] ? th[0][@"url"] : nil;
            if ([tu length]) e[@"thumbnail"] = @{ @"thumbnails": @[ @{ @"url": tu, @"width": @88, @"height": @88 } ] };
            [seen addObject:bid]; [subs addObject:@{ @"guideEntryRenderer": e }];
        } else if ([bid hasPrefix:@"VL"] && ![bid isEqualToString:@"VLWL"] && ![bid isEqualToString:@"VLLL"] && [bid length] > 6) {
            [seen addObject:bid];
            [lists addObject:@{ @"guideEntryRenderer": @{ @"title": t, @"formattedTitle": TRSimpleText(t), @"icon": @{ @"iconType": @7 },
                @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": bid } } } }];
        }
    }
    NSDictionary *(^ent)(NSString *, int, NSString *, NSInteger) = ^NSDictionary *(NSString *t, int icon, NSString *bid, NSInteger count) {
        NSMutableDictionary *e = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": t, @"formattedTitle": TRSimpleText(t), @"icon": @{ @"iconType": @(icon) } }];
        if ([bid length]) e[@"navigationEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": bid } };
        if (count > 0) e[@"count"] = @(count);
        return @{ @"guideEntryRenderer": e };
    };
    NSMutableArray *top = [NSMutableArray array];
    [top addObject:ent(@"Home", 5, @"FEwhat_to_watch", 0)];
    if ([gTRMyChannel length]) {
        // My Channel carries the upload button as its secondary action
        NSString *t = @"My Channel";
        [top addObject:@{ @"guideEntryWithSecondaryActionRenderer": @{ @"title": t, @"formattedTitle": TRSimpleText(t), @"icon": @{ @"iconType": @(TRModernIcon(@"ACCOUNT_BOX", 258, 1)) },
            @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": gTRMyChannel } },
            @"secondaryIcon": @{ @"iconType": @10 }, @"secondaryNavigationEndpoint": @{ @"uploadEndpoint": @{ @"hack": @YES } } } }];
    }
    [top addObject:ent(@"Subscriptions", 6, @"FEsubscriptions", 0)];
    if (majorVersion() >= 11) [top addObject:TRHasShorts() ? ent(@"Shorts", 17, kTRShortsBrowseId, 0) : ent(@"Trending", 17, TRTrendingBrowseId(), 0)];
    [top addObject:ent(@"History", 2, @"FEhistory", 0)];
    [top addObject:ent(@"Watch Later", 3, @"VLWL", wlCount)];
    NSMutableArray *sections = [NSMutableArray arrayWithObject:@{ @"guideSectionRenderer": @{ @"items": top } }];
    if ([lists count]) {
        NSMutableArray *pl = [NSMutableArray array];
        NSUInteger vis = MIN((NSUInteger)3, [lists count]);
        for (NSUInteger i = 0; i < vis; i++) [pl addObject:lists[i]];
        if ([lists count] > vis) {
            NSDictionary *(^plain)(NSString *, int) = ^NSDictionary *(NSString *t, int icon) {
                return @{ @"guideEntryRenderer": @{ @"title": t, @"formattedTitle": TRSimpleText(t), @"icon": @{ @"iconType": @(icon) } } };
            };
            [pl addObject:@{ @"guideCollapsibleEntryRenderer": @{
                @"expanderItem": plain(@"Show more", 19), @"collapserItem": plain(@"Show less", 20),
                @"expandableItems": [lists subarrayWithRange:NSMakeRange(vis, [lists count] - vis)] } }];
        }
        [sections addObject:@{ @"guideSectionRenderer": @{ @"title": @"Playlists", @"formattedTitle": TRSimpleText(@"Playlists"), @"items": pl } }];
    }
    if ([subs count])
        [sections addObject:@{ @"guideSubscriptionsSectionRenderer": @{ @"title": @"Subscriptions", @"formattedTitle": TRSimpleText(@"Subscriptions"), @"items": subs } }];
    if ([extra count]) [sections addObject:@{ @"guideSectionRenderer": @{ @"title": @"More from YouTube", @"formattedTitle": TRSimpleText(@"More from YouTube"), @"items": extra } }];
    // the real guide ends with Settings (the web guide has none, so without this the drawer had no way into the settings screen, signed in or not)
    [sections addObject:@{ @"guideSectionRenderer": @{ @"items": @[
        @{ @"guideEntryRenderer": @{ @"title": @"Settings", @"formattedTitle": TRSimpleText(@"Settings"),
            @"navigationEndpoint": @{ @"applicationSettingsEndpoint": @{ @"hack": @YES } } } } ] } }];
    NSMutableDictionary *res = [NSMutableDictionary dictionaryWithObject:sections forKey:@"items"];
    if ([gTRProfileName length]) {
        NSMutableDictionary *hdr = [NSMutableDictionary dictionaryWithObject:TRSimpleText(gTRProfileName) forKey:@"accountName"];
        if ([gTRProfilePhoto length]) hdr[@"accountPhoto"] = @{ @"thumbnails": @[ @{ @"url": gTRProfilePhoto, @"width": @96, @"height": @96 } ] };
        if ([gTRMyChannel length]) hdr[@"channelEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": gTRMyChannel } };
        hdr[@"settingsEndpoint"] = @{ @"applicationSettingsEndpoint": @{ @"hack": @YES } };
        res[@"accountListHeader"] = @{ @"activeAccountHeaderRenderer": hdr };
    }
    NSLog(@"[TubeReplacer] drawer guide: %lu playlist(s), %lu subscription(s), watch later=%ld", (unsigned long)[lists count], (unsigned long)[subs count], (long)wlCount);
    return res;
}

#pragma mark - InnerTube plumbing

static BOOL TRBridgeEnabled(void) {
    static int cached = -1;
    if (cached < 0) {
        // Versions that still carry the legacy GData screens are handled by the legacy path
        // (clientconfig.x forces them), so only take over where those screens are gone.
        // 12.x replaced YTBaseApiaryService with YTBaseInnerTubeService (-> TRBridgeIsV12)
        // 18.x+ renamed the InnerTube transport again (YTInnerTubeServiceImpl)
        BOOL apiary = NSClassFromString(@"YTBaseApiaryService") != nil || NSClassFromString(@"YTBaseInnerTubeService") != nil || NSClassFromString(@"YTInnerTubeServiceImpl") != nil;
        cached = (apiary && NSClassFromString(@"YTVideosFeedController") == nil) ? 1 : 0;
    }
    return cached == 1;
}

static NSString *TREndpointFromURL(NSURL *url) {
    NSString *path = [url path];
    NSRange r = [path rangeOfString:@"/youtubei/v1/"];
    if (r.location == NSNotFound) return nil;
    NSString *e = [path substringFromIndex:r.location + r.length];
    return [e length] ? e : nil;
}

static NSDictionary *TRUploadClassMap(void) { // endpoint -> message class stem (the stems do not follow the path names)
    return @{ @"upload/register": @"RegisterVideo", @"upload/create": @"CreateDraftVideo", @"upload/commit": @"CommitVideo",
              @"upload/process": @"ProcessVideo", @"upload/replace": @"ReplaceDraftVideo", @"upload/feedback": @"GetUploadFeedback",
              @"upload/get_upload_video_form": @"GetUploadVideoForm", @"video_manager/metadata_editor": @"GetMetadataEditor",
              @"video_manager/metadata_update": @"MetadataUpdate",
              @"notification/modify_channel_preference": @"ModifyChannelNotificationPreference" };
}
static NSDictionary *TRLiveChatClassMap(void) { // live_chat/* endpoint -> message class stem
    return @{ @"live_chat/get_live_chat": @"GetLiveChat", @"live_chat/get_live_chat_replay": @"GetLiveChatReplay",
              @"live_chat/send_message": @"SendLiveChatMessage", @"live_chat/get_item_context_menu": @"GetLiveChatItemContextMenu",
              @"live_chat/moderate": @"ModerateLiveChat", @"live_chat/manage_user": @"ManageLiveChatUser",
              @"live_chat/live_chat_action": @"LiveChatAction", @"live_chat/send_live_chat_vote": @"SendLiveChatVote" };
}
static Class TRResponseClassFor(id service, NSString *endpoint) {
    SEL s = NSSelectorFromString(@"responseClass");
    if ([service respondsToSelector:s]) {
        id c = [service performSelector:s];
        if (c && class_isMetaClass(object_getClass(c))) return (Class)c;
    }
    { NSString *us = TRUploadClassMap()[endpoint]; if (us) return NSClassFromString([NSString stringWithFormat:@"YTI%@Response", us]); }
    if ([[endpoint lastPathComponent] isEqualToString:@"next"]) return NSClassFromString(@"YTIWatchNextResponse");
    if ([endpoint isEqualToString:@"like/removelike"]) return NSClassFromString(@"YTIRemoveLikeResponse");
    if ([endpoint isEqualToString:@"browse/edit_playlist"]) return NSClassFromString(@"YTIPlaylistEditActionResponse");
    if ([endpoint isEqualToString:@"playlist/create"]) return NSClassFromString(@"YTICreatePlaylistResponse");
    if ([endpoint isEqualToString:@"playlist/delete"]) return NSClassFromString(@"YTIDeletePlaylistResponse");
    { NSString *lc = TRLiveChatClassMap()[endpoint]; if (lc) return NSClassFromString([NSString stringWithFormat:@"YTI%@Response", lc]); }
    NSMutableString *m = [NSMutableString stringWithString:@"YTI"];
    for (NSString *p in [[endpoint lastPathComponent] componentsSeparatedByString:@"_"])
        if ([p length]) [m appendString:[[[p substringToIndex:1] uppercaseString] stringByAppendingString:[p substringFromIndex:1]]];
    [m appendString:@"Response"];
    return NSClassFromString(m);
}

static Class TRProtoClassOfParser(id parser) {
    if (!parser || !TRHasIvar(parser, @"_protoClass")) return nil;
    id c = [parser valueForKey:@"_protoClass"];
    return (c && class_isMetaClass(object_getClass(c))) ? (Class)c : nil;
}

// endpoint -> request message class (services that expose -requestClass are preferred)
static Class TRRequestClassFor(id service, NSString *endpoint) {
    SEL requestClassSel = NSSelectorFromString(@"requestClass");
    if ([service respondsToSelector:requestClassSel]) {
        id c = [service performSelector:requestClassSel];
        if (c && class_isMetaClass(object_getClass(c))) return (Class)c;
    }
    NSDictionary *special = @{ @"next": @"YTIWatchNextRequest", @"like/removelike": @"YTIRemoveLikeRequest", @"browse/edit_playlist": @"YTIPlaylistEditActionRequest", @"playlist/create": @"YTICreatePlaylistRequest", @"playlist/delete": @"YTIDeletePlaylistRequest" };
    NSString *name = special[endpoint];
    { NSString *us = TRUploadClassMap()[endpoint]; if (us) name = [NSString stringWithFormat:@"YTI%@Request", us]; }
    { NSString *lc = TRLiveChatClassMap()[endpoint]; if (lc) name = [NSString stringWithFormat:@"YTI%@Request", lc]; }
    if (!name) {
        NSMutableString *m = [NSMutableString stringWithString:@"YTI"];
        for (NSString *p in [[endpoint lastPathComponent] componentsSeparatedByString:@"_"])
            if ([p length]) [m appendString:[[[p substringToIndex:1] uppercaseString] stringByAppendingString:[p substringFromIndex:1]]];
        [m appendString:@"Request"];
        name = m;
    }
    return NSClassFromString(name);
}

// Read-only endpoints that exist as plain InnerTube JSON calls.
static BOOL TRIsReadEndpoint(NSString *e) {
    static NSSet *s = nil;
    if (!s) s = [[NSSet setWithObjects:@"browse", @"search", @"next", @"guide", @"get_search_suggestions", @"share/get_share_panel", @"share/send_share", @"playlist/get_add_to_playlist", @"picker/get_playlists_for_add_to", @"search/get_suggestions", @"reel/reel_watch_sequence", @"reel/reel_item_watch", nil] retain];
    return [s containsObject:e];
}

static NSOperationQueue *TRBridgeQueue(void) {
    static NSOperationQueue *q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = [[NSOperationQueue alloc] init]; [q setMaxConcurrentOperationCount:4]; });
    return q;
}

static NSError *TRError(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:@"TubeReplacer" code:code userInfo:@{ NSLocalizedDescriptionKey: msg ?: @"Request failed." }];
}

// JSON -> message through the app's own parser


static NSOperationQueue *TRBridgeQueue(void);
// Signed-in support: the app's own (web-cookie based) sign-in keeps a GTMOAuth2Authentication
// whose authorizeNSRequest: adds Cookie + SAPISIDHASH headers, which is exactly what the web
// InnerTube client wants. Remember the service's userAuth so every bridged call can use it.
static id gTRUserAuth = nil;
static void TRRememberUserAuth(id service) {
    @try {
        if ([service respondsToSelector:@selector(userAuth)]) {
            id ua = [service performSelector:@selector(userAuth)];
            if (ua) gTRUserAuth = [ua retain];
        }
    } @catch (NSException *e) {}
}
// 12.x hands the active YTIdentity to the service on every call: identity.authorization.identity.auth
static id gTRGauth = nil;
static NSString *gTRAccountName = nil;
// the account the sign-in just finished with (set by signin12.x), used until the app has an active identity
NSDictionary *gTRLastAccountParams = nil;

// Signing out in the app must also drop what the tweak keeps of the account (saved cookies, remembered authorizer, profile),
// or every bridged request keeps going out signed in and the feed stays personal.
extern int TRKeepIdentityCache(void);
void TRClearAccountState(void) {
    if (TRKeepIdentityCache()) { NSLog(@"[TubeReplacer] sign-out: one account is being removed, the signed-in account stays"); return; }
    NSLog(@"[TubeReplacer] sign-out: clearing the remembered account");
    BOOL isSignOut = NO;
    @try {
        NSArray *st = [NSThread callStackSymbols];
        NSLog(@"[TubeReplacer] sign-out: caller stack: %@", [[st subarrayWithRange:NSMakeRange(1, MIN((NSUInteger)10, [st count] - 1))] componentsJoinedByString:@" | "]);
        for (NSString *f in st) if ([f rangeOfString:@"ignOut"].location != NSNotFound || [f rangeOfString:@"nAuthenticate"].location != NSNotFound || [f rangeOfString:@"SingleAppSignOut"].location != NSNotFound) isSignOut = YES;
    } @catch (NSException *e) {}
    (void)isSignOut; // the sign-out hooks do the removal themselves
    @synchronized ([NSNumber class]) {
        id o1 = gTRGauth; gTRGauth = nil; [o1 release];
        id o2 = gTRUserAuth; gTRUserAuth = nil; [o2 release];
        NSDictionary *o3 = gTRLastAccountParams; gTRLastAccountParams = nil; [o3 release];
        NSString *o4 = gTRProfileName; gTRProfileName = nil; [o4 release];
        NSString *o5 = gTRProfilePhoto; gTRProfilePhoto = nil; [o5 release];
        NSString *o6 = gTRMyChannel; gTRMyChannel = nil; [o6 release];
        NSString *o7 = gTRAccountName; gTRAccountName = nil; [o7 release];
    }
    @try {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        for (NSString *k in @[@"TRIdName", @"TRIdPhoto", @"TRIdChannel"]) [ud removeObjectForKey:k];
        [ud synchronize];
        [[NSFileManager defaultManager] removeItemAtPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/dev.preloading.tubereplacer.account.plist"] error:nil];
    } @catch (NSException *e) {}
}
static void TRRememberIdentity(id service, id identity) {
    @try {
        if (!identity) {
            Ivar iv = class_getInstanceVariable([service class], "_identityProvider");
            id ip = iv ? object_getIvar(service, iv) : nil;
            if ([ip respondsToSelector:@selector(activeIdentity)]) identity = [ip performSelector:@selector(activeIdentity)];
        }
        id az = [identity respondsToSelector:@selector(authorization)] ? [identity performSelector:@selector(authorization)] : nil;
        id sso = [az respondsToSelector:@selector(identity)] ? [az performSelector:@selector(identity)] : nil;
        id g = [sso respondsToSelector:@selector(auth)] ? [sso performSelector:@selector(auth)] : nil;
        // after a relaunch the active identity's authorization can be empty for a while: keep the account already found
        if (g) { id old = gTRGauth; gTRGauth = [g retain]; [old release]; }
    } @catch (NSException *e) {}
}
// the signed-in account's parameters: 12.x identity, else the 10.x/11.x user auth, else what the sign-in just produced
static NSDictionary *TRAccountParams(void) {
    @try {
        id g = gTRGauth;
        if (!g && gTRUserAuth) {
            id ua = gTRUserAuth;
            id authn = [ua respondsToSelector:@selector(authentication)] ? [ua performSelector:@selector(authentication)] : nil;
            id ident = [authn respondsToSelector:@selector(identity)] ? [authn performSelector:@selector(identity)] : nil;
            g = [ident respondsToSelector:@selector(auth)] ? [ident performSelector:@selector(auth)] : nil;
            if (!g) { id i2 = [ua respondsToSelector:@selector(identity)] ? [ua performSelector:@selector(identity)] : nil; g = [i2 respondsToSelector:@selector(auth)] ? [i2 performSelector:@selector(auth)] : nil; }
            if (!g && [authn respondsToSelector:@selector(parameters)]) g = authn;
            if (!g && [ua respondsToSelector:@selector(auth)]) g = [ua performSelector:@selector(auth)];
            NSLog(@"[TubeReplacer] account params: userAuth=%@ authentication=%@ identity=%@ auth=%@", [ua class], [authn class], [ident class], [g class]);
        }
        if ([g respondsToSelector:@selector(parameters)]) {
            id p = [g performSelector:@selector(parameters)];
            if ([p isKindOfClass:[NSDictionary class]] && [p count]) return p;
        }
    } @catch (NSException *e) {}
    if (!gTRLastAccountParams) { extern id TRSavedAccountAuth(void); id sa = TRSavedAccountAuth(); if ([sa respondsToSelector:@selector(parameters)]) return [sa performSelector:@selector(parameters)]; }
    return gTRLastAccountParams;
}
static BOOL TRAuthorizeRequest(NSMutableURLRequest *req) {
    @try {
        id gauth = gTRGauth;
        if (!gauth) { extern id TRSavedAccountAuth(void); gauth = TRSavedAccountAuth(); }
        if (!gauth) {
        id ua = gTRUserAuth;
        if (!ua) return NO;
        if ([ua respondsToSelector:@selector(isAuthenticated)] && ![ua performSelector:@selector(isAuthenticated)]) return NO;
        id authn = [ua respondsToSelector:@selector(authentication)] ? [ua performSelector:@selector(authentication)] : nil;
        id ident = [authn respondsToSelector:@selector(identity)] ? [authn performSelector:@selector(identity)] : nil;
        gauth = [ident respondsToSelector:@selector(auth)] ? [ident performSelector:@selector(auth)] : nil;
        }
        if (![gauth respondsToSelector:@selector(authorizeNSRequest:)]) return NO;
        NSMutableURLRequest *r = req;
        BOOL ok = ((BOOL (*)(id, SEL, NSMutableURLRequest **))objc_msgSend)(gauth, @selector(authorizeNSRequest:), &r);
        return ok;
    } @catch (NSException *e) {
        NSLog(@"[TubeReplacer] authorize failed: %@", e);
        return NO;
    }
}
BOOL TRAuthorizeRequestExt(NSMutableURLRequest *req) { return TRAuthorizeRequest(req); }
static void TRPostInnerTube(NSString *endpoint, NSDictionary *body, void (^cb)(NSDictionary *json, NSInteger code, NSError *err));
// the signed-in web player answer (the bridge's own web client), for the HD merge
void TRFetchWebPlayerSigned(NSString *videoID, NSNumber *sts, void (^cb)(NSDictionary *json, NSInteger code)) {
    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithDictionary:@{ @"videoId": videoID, @"contentCheckOk": @YES, @"racyCheckOk": @YES }];
    if (sts) b[@"playbackContext"] = @{ @"contentPlaybackContext": @{ @"signatureTimestamp": sts } };
    TRPostInnerTube(@"player", b, ^(NSDictionary *wj, NSInteger c, NSError *e) { cb(wj, c); });
}

static void TRPostInnerTubeEx(NSString *endpoint, NSDictionary *body, BOOL anon, void (^cb)(NSDictionary *json, NSInteger code, NSError *err));
static void TRPostInnerTube(NSString *endpoint, NSDictionary *body, void (^cb)(NSDictionary *json, NSInteger code, NSError *err)) { TRPostInnerTubeEx(endpoint, body, NO, cb); }
// for the other hook files (channels.x: the 1.x channel store)
void TRPostInnerTubeShared(NSString *endpoint, NSDictionary *body, void (^cb)(NSDictionary *json, NSInteger code, NSError *err)) { TRPostInnerTubeEx(endpoint, body, NO, cb); }
static void TRPostInnerTubeEx(NSString *endpoint, NSDictionary *body, BOOL anon, void (^cb)(NSDictionary *json, NSInteger code, NSError *err)) {
    YoutubeClientType *client = [YoutubeClientType webClient];
    NSMutableDictionary *ctx = [NSMutableDictionary dictionaryWithDictionary:[client makeContext]];
    if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.youtubekids"]) { // Kids: ask the server for restricted mode
        NSMutableDictionary *usr = [NSMutableDictionary dictionaryWithDictionary:ctx[@"user"] ?: @{}];
        usr[@"lockedSafetyMode"] = @YES; ctx[@"user"] = usr;
    }
    NSMutableDictionary *full = [NSMutableDictionary dictionaryWithObject:ctx forKey:@"context"];
    [full addEntriesFromDictionary:body];
    NSString *u = [NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/%@?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8&prettyPrint=false", endpoint];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25.0];
    [req setHTTPMethod:@"POST"];
    [req setHTTPBody:[NSJSONSerialization dataWithJSONObject:full options:0 error:nil]];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if ([client.useragent length]) [req setValue:client.useragent forHTTPHeaderField:@"User-Agent"];
    BOOL signedIn = anon ? NO : TRAuthorizeRequest(req);
    NSLog(@"[TubeReplacer] innertube %@: %@", endpoint, signedIn ? @"signed in" : (anon ? @"anonymous (retry)" : @"anonymous"));
    [NSURLConnection sendAsynchronousRequest:req queue:TRBridgeQueue() completionHandler:^(NSURLResponse *resp, NSData *data, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if ([json isKindOfClass:[NSDictionary class]]) TRScanBells(json);
        cb([json isKindOfClass:[NSDictionary class]] ? json : nil, code, err);
    }];
}


// Watch history sync: the old apps' own stats pings never reach the account, so report the playback the way the web player
// does (signed-in web player answer -> videostats playback + watchtime URLs). The real position is unknown here, so the
// watch time follows the wall clock while this video is the latest one asked for.
static NSString *gTRWatchVideo = nil; static int gTRWatchGen = 0;
static void TRWatchPing(NSString *base, NSDictionary *extra, NSString *ua) {
    if (![base length]) return;
    NSMutableString *u = [NSMutableString stringWithString:base];
    for (NSString *k in extra) [u appendFormat:@"%@%@=%@", [u rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&", k, extra[k]];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    if ([ua length]) [r setValue:ua forHTTPHeaderField:@"User-Agent"];
    [r setValue:@"https://m.youtube.com/" forHTTPHeaderField:@"Referer"];
    TRAuthorizeRequest(r);
    [NSURLConnection sendAsynchronousRequest:r queue:TRBridgeQueue() completionHandler:^(NSURLResponse *resp, NSData *d, NSError *e) {
        NSLog(@"[TubeReplacer] watch sync: ping http=%ld", (long)([resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0));
    }];
}
static void TRReportWatch(NSString *videoID, NSNumber *lengthSec, NSDictionary *fallbackJSON) {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
    if (prefs[@"EnableVideoStats"] && ![prefs[@"EnableVideoStats"] boolValue]) return;
    int gen;
    @synchronized ([NSNumber class]) {
        if ([gTRWatchVideo isEqualToString:videoID]) return; // retries of the same video
        [gTRWatchVideo release]; gTRWatchVideo = [videoID copy]; gen = ++gTRWatchGen;
    }
    TRFetchWebPlayerSigned(videoID, nil, ^(NSDictionary *wj, NSInteger code) {
        NSString *pb = TRDig(wj, @[@"playbackTracking", @"videostatsPlaybackUrl", @"baseUrl"]);
        NSString *wt = TRDig(wj, @[@"playbackTracking", @"videostatsWatchtimeUrl", @"baseUrl"]);
        NSLog(@"[TubeReplacer] watch sync: %@ web player http=%ld playback=%d watchtime=%d", videoID, (long)code, [pb length] > 0, [wt length] > 0);
        if (![pb length]) { // the web answer carries no tracking URLs: use the ones of the player response the app got (sent signed)
            pb = TRDig(fallbackJSON, @[@"playbackTracking", @"videostatsPlaybackUrl", @"baseUrl"]);
            wt = TRDig(fallbackJSON, @[@"playbackTracking", @"videostatsWatchtimeUrl", @"baseUrl"]);
            NSLog(@"[TubeReplacer] watch sync: fallback urls playback=%d watchtime=%d", [pb length] > 0, [wt length] > 0);
        }
        if (![pb length]) return;
        NSString *ua = [[YoutubeClientType webClient] useragent];
        static const char *abc = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_";
        NSMutableString *cpn = [NSMutableString string];
        for (int i = 0; i < 16; i++) [cpn appendFormat:@"%c", abc[arc4random_uniform(64)]];
        TRWatchPing(pb, @{ @"ver": @"2", @"cpn": cpn, @"cmt": @"0", @"el": @"detailpage", @"fmt": @"18" }, ua);
        if (![wt length]) return;
        double total = [lengthSec doubleValue] > 0 ? [lengthSec doubleValue] : 600;
        __block double pos = 0; __block int n = 0;
        __block void (^step)(void) = nil;
        step = [^{
            @synchronized ([NSNumber class]) { if (gen != gTRWatchGen) { [step release]; step = nil; return; } }
            double inc = n == 0 ? 10 : 30; double prev = pos; pos = MIN(total, pos + inc); n++;
            BOOL last = pos >= total || n >= 14;
            NSString *p = [NSString stringWithFormat:@"%.3f", pos], *st = [NSString stringWithFormat:@"%.3f", prev];
            NSMutableDictionary *ex = [NSMutableDictionary dictionaryWithDictionary:@{ @"ver": @"2", @"cpn": cpn, @"cmt": p, @"st": st, @"et": p, @"state": @"playing", @"el": @"detailpage", @"fmt": @"18" }];
            if (last) { ex[@"final"] = @"1"; ex[@"state"] = @"paused"; }
            TRWatchPing(wt, ex, ua);
            if (last) { [step release]; step = nil; return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)), dispatch_get_global_queue(0, 0), step);
        } copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_global_queue(0, 0), step);
    });
}


// Live streams on 11.x+: the app's own HLS proxy parser refuses the modern master playlist (no stream at all). Fetch it, keep
// only the plain H.264/AAC variants with the tags the old parser knows, and hand the app a local copy.
static NSString *TRSplitAttr(NSString *attrs, NSString *key) {
    BOOL q = NO; NSMutableString *cur = [NSMutableString string];
    NSMutableArray *parts = [NSMutableArray array];
    for (NSUInteger i = 0; i < [attrs length]; i++) {
        unichar c = [attrs characterAtIndex:i];
        if (c == '"') q = !q;
        if (c == ',' && !q) { [parts addObject:[[cur copy] autorelease]]; [cur setString:@""]; } else [cur appendFormat:@"%C", c];
    }
    [parts addObject:cur];
    for (NSString *p in parts) if ([p hasPrefix:[key stringByAppendingString:@"="]]) return [[p substringFromIndex:[key length] + 1] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\""]];
    return nil;
}
static NSString *TRAbsURL(NSString *u, NSURL *base) { NSURL *a = [NSURL URLWithString:u relativeToURL:base]; return [[a absoluteURL] absoluteString] ?: u; }
static NSString *TRSanitizeMaster(NSString *text, NSURL *base, int *kept) {
    NSMutableString *out = [NSMutableString stringWithString:@"#EXTM3U\n"];
    NSArray *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSString *pending = nil; int n = 0;
    for (NSString *raw in lines) {
        NSString *l = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (![l length] || [l hasPrefix:@"#EXTM3U"]) continue;
        if ([l hasPrefix:@"#EXT-X-STREAM-INF:"]) {
            NSString *attrs = [l substringFromIndex:18];
            NSString *codecs = TRSplitAttr(attrs, @"CODECS") ?: @"";
            NSString *res = TRSplitAttr(attrs, @"RESOLUTION");
            int h = [[[res componentsSeparatedByString:@"x"] lastObject] intValue];
            BOOL ok = [codecs rangeOfString:@"avc1"].location != NSNotFound && [codecs rangeOfString:@"vp09"].location == NSNotFound && [codecs rangeOfString:@"av01"].location == NSNotFound && h <= 1080;
            if (ok) {
                NSMutableString *a = [NSMutableString stringWithFormat:@"BANDWIDTH=%@", TRSplitAttr(attrs, @"BANDWIDTH") ?: @"1000000"];
                if (res) [a appendFormat:@",RESOLUTION=%@", res];
                [a appendFormat:@",CODECS=\"%@\"", codecs];
                NSString *fr = TRSplitAttr(attrs, @"FRAME-RATE"); if (fr) [a appendFormat:@",FRAME-RATE=%@", fr];
                NSString *au = TRSplitAttr(attrs, @"AUDIO"); if (au) [a appendFormat:@",AUDIO=\"%@\"", au];
                pending = [NSString stringWithFormat:@"#EXT-X-STREAM-INF:%@", a];
            } else pending = @"";
            continue;
        }
        if ([l hasPrefix:@"#"]) {
            if ([l hasPrefix:@"#EXT-X-MEDIA:"]) {
                NSString *uri = TRSplitAttr([l substringFromIndex:13], @"URI");
                [out appendFormat:@"%@\n", uri ? [l stringByReplacingOccurrencesOfString:uri withString:TRAbsURL(uri, base)] : l];
            }
            continue; // session data / keys / i-frame lists / independent-segments are dropped
        }
        if (pending) { if ([pending length]) { [out appendFormat:@"%@\n%@\n", pending, TRAbsURL(l, base)]; n++; } pending = nil; }
    }
    if (kept) *kept = n;
    return n ? out : nil;
}
static void TRPrepareLive(NSDictionary *json0, void (^proceed)(NSDictionary *)) {
    NSString *hls = TRDig(json0, @[@"streamingData", @"hlsManifestUrl"]);
    if (!json0 || ![hls length] || ![TRDig(json0, @[@"videoDetails", @"isLive"]) boolValue] || [TRDig(json0, @[@"streamingData", @"formats"]) count]) { proceed(json0); return; }
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:hls] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
    [NSURLConnection sendAsynchronousRequest:r queue:TRBridgeQueue() completionHandler:^(NSURLResponse *resp, NSData *d, NSError *e) {
        NSString *txt = d ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] : nil;
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
        NSLog(@"[TubeReplacer] live: master http=%ld bytes=%lu", (long)code, (unsigned long)[d length]);
        NSLog(@"[TubeReplacer] live: master head: %@", [txt length] > 1800 ? [txt substringToIndex:1800] : txt);
        int kept = 0;
        NSString *clean = txt ? TRSanitizeMaster(txt, [resp URL] ?: [NSURL URLWithString:hls], &kept) : nil;
        NSString *local = clean ? TRServeText(@"m3u8", @"application/vnd.apple.mpegurl", clean) : nil;
        NSLog(@"[TubeReplacer] live: kept %d variant(s) -> %@", kept, local ?: @"(original manifest)");
        if (clean) NSLog(@"[TubeReplacer] live: clean master: %@", [clean length] > 1500 ? [clean substringToIndex:1500] : clean);
        // for the log: what the media playlist looks like (TS or fMP4 segments)
        for (NSString *ln in [clean componentsSeparatedByString:@"\n"]) {
            if (![ln hasPrefix:@"http"]) continue;
            NSMutableURLRequest *mr = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:ln] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
            [NSURLConnection sendAsynchronousRequest:mr queue:TRBridgeQueue() completionHandler:^(NSURLResponse *r2, NSData *d2, NSError *e2) {
                NSString *t2 = d2 ? [[[NSString alloc] initWithData:d2 encoding:NSUTF8StringEncoding] autorelease] : nil;
                NSLog(@"[TubeReplacer] live: media playlist head: %@", [t2 length] > 900 ? [t2 substringToIndex:900] : t2);
            }];
            break;
        }
        NSMutableDictionary *mj = [[json0 mutableCopy] autorelease];
        NSMutableDictionary *sd = [[json0[@"streamingData"] mutableCopy] autorelease];
        if (local) { sd[@"hlsManifestUrl"] = local; [sd removeObjectForKey:@"adaptiveFormats"]; [sd removeObjectForKey:@"dashManifestUrl"]; }
        if (majorVersion() >= 11 && majorVersion() <= 19) {
            // 10.x plays a live stream as a plain stream: AVPlayer gets the manifest URL itself. 11.x would send it through its own HLS proxy
            // (MLHLSStreamSelector), so give it one ordinary format whose url is the manifest and no hlsManifestUrl (-> MLSingleStreamSelector).
            NSString *murl = local ?: hls;
            sd[@"formats"] = @[ @{ @"itag": @18, @"url": murl, @"mimeType": @"video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"",
                                   @"width": @1280, @"height": @720, @"bitrate": @2000000, @"quality": @"hd720", @"qualityLabel": @"720p" } ];
            [sd removeObjectForKey:@"hlsManifestUrl"]; [sd removeObjectForKey:@"adaptiveFormats"]; [sd removeObjectForKey:@"dashManifestUrl"];
            NSLog(@"[TubeReplacer] live: v11-19 plays %@ as a plain stream", murl);
        }
        mj[@"streamingData"] = sd;
        proceed(mj);
    }];
}

// Channel info (avatar etc.) for 2.3.x: the app asks for one channel per video, so share fetches.
void TRFetchChannelJSON(NSString *channelID, void (^cb)(NSDictionary *json)) {
    static NSMutableDictionary *done = nil, *waiting = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ done = [[NSMutableDictionary alloc] init]; waiting = [[NSMutableDictionary alloc] init]; });
    if (![channelID length]) { cb(nil); return; }
    NSDictionary *hit = nil; BOOL start = NO;
    @synchronized (done) {
        hit = done[channelID];
        if (!hit) {
            NSMutableArray *w = waiting[channelID];
            if (!w) { w = [NSMutableArray array]; waiting[channelID] = w; start = YES; }
            [w addObject:[[cb copy] autorelease]];
        }
    }
    if (hit) { cb(hit); return; }
    if (!start) return;
    TRPostInnerTube(@"browse", @{ @"browseId": channelID, @"params": @"EgZzaG9ydHPyBgUKA5oBAA%3D%3D" }, ^(NSDictionary *j, NSInteger code, NSError *err) {
        NSArray *cbs;
        @synchronized (done) {
            if (j) done[channelID] = j;
            cbs = [[waiting[channelID] copy] autorelease];
            [waiting removeObjectForKey:channelID];
        }
        NSLog(@"[TubeReplacer] channel %@: http=%ld %@", channelID, (long)code, j ? @"ok" : @"failed");
        for (void (^c)(NSDictionary *) in cbs) c(j);
    });
}

// the channel's banner for the 2.x apps (they ask a GData branding feed that is gone): from the web channel page, cropped like
// the old Data API's bannerMobileImageUrl (640, phones) / bannerTabletImageUrl (1138, tablets)
void TRFetchChannelBanner(NSString *channelID, void (^cb)(NSURL *url)) {
    void (^done)(NSURL *) = [[cb copy] autorelease];
    TRFetchChannelJSON(channelID, ^(NSDictionary *j) {
        NSString *src = nil;
        @try {
            NSArray *bn = TRImageSources(TRDig(TRFindKey(j ?: @{}, @"imageBannerViewModel", 0), @[@"image", @"sources"]));
            if (![bn count]) {
                NSDictionary *c4 = TRFindKey(j ?: @{}, @"c4TabbedHeaderRenderer", 0);
                id b = c4[@"mobileBanner"] ?: c4[@"banner"] ?: c4[@"tvBanner"];
                bn = [b isKindOfClass:[NSDictionary class]] ? b[@"thumbnails"] : nil;
            }
            // the web page's own banner links work as they are (a rewritten size / crop answers HTTP 400): the smallest one that is
            // still wide enough for the device
            BOOL pad = [[UIDevice currentDevice] respondsToSelector:@selector(userInterfaceIdiom)] && [[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad;
            double want = pad ? 1138 : 640, bestW = 0;
            for (id t in bn) {
                if (![t isKindOfClass:[NSDictionary class]] || ![t[@"url"] length]) continue;
                double w = [t[@"width"] doubleValue];
                BOOL better = !src || (w >= want && (bestW < want || w < bestW)) || (bestW < want && w > bestW);
                if (better) { src = t[@"url"]; bestW = w; }
            }
        } @catch (NSException *e) {}
        if ([src hasPrefix:@"//"]) src = [@"https:" stringByAppendingString:src];
        NSURL *url = [src length] ? [NSURL URLWithString:src] : nil;
        NSLog(@"[TubeReplacer] channel %@ banner: %@", channelID, url ?: @"none");
        done(url);
    });
}

// ---- captions for the old apps -------------------------------------------------------------
// The timedtext URLs of the player response need a proof-of-origin token these apps cannot make,
// so the caption file would come back empty. The web client's transcript (get_transcript) needs no
// token; it is turned into the "format 3" XML the apps' own parser reads (see captions.x).
static NSMutableDictionary *TRTranscriptParams(void) {
    static NSMutableDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [[NSMutableDictionary alloc] init]; });
    return d;
}
static void TRCacheTranscriptParamsFrom(NSString *videoID, id json) {
    id ep = TRFindKey(json, @"getTranscriptEndpoint", 0);
    NSString *params = [ep isKindOfClass:[NSDictionary class]] ? ep[@"params"] : nil;
    if ([videoID length]) @synchronized (TRTranscriptParams()) { TRTranscriptParams()[videoID] = params ?: @""; } // "" = looked, none
}
// the player and next requests run side by side: wait (briefly) until /next told whether there is a transcript
static void TRAwaitTranscriptInfo(NSString *videoID, int tries, void (^done)(void)) {
    BOOL seen; @synchronized (TRTranscriptParams()) { seen = TRTranscriptParams()[videoID] != nil; }
    if (seen || tries <= 0) { done(); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{ TRAwaitTranscriptInfo(videoID, tries - 1, done); });
}
BOOL TRHasTranscript(NSString *videoID) { @synchronized (TRTranscriptParams()) { return [TRTranscriptParams()[videoID] length] > 0; } }
static void TRCollectAll(id n, NSString *key, NSMutableArray *out, int depth) { // like TRCollectKey, without the 200 cap
    if (depth > 60) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id e in n) TRCollectAll(e, key, out, depth + 1); return; }
    if (![n isKindOfClass:[NSDictionary class]]) return;
    if (n[key]) { [out addObject:n[key]]; return; }
    for (id v in [n allValues]) TRCollectAll(v, key, out, depth + 1);
}
static NSString *TRXMLEscape(NSString *t) {
    t = [t stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    t = [t stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    t = [t stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    return t;
}
void TRFetchTranscriptXML(NSString *videoID, void (^cb)(NSString *xml)) {
    void (^go)(NSString *) = ^(NSString *params) {
        if (![params length]) { cb(nil); return; }
        TRPostInnerTube(@"get_transcript", @{ @"params": params }, ^(NSDictionary *tj, NSInteger tc, NSError *te) {
            NSMutableArray *segs = [NSMutableArray array];
            if (tj) TRCollectAll(tj, @"transcriptSegmentRenderer", segs, 0);
            NSMutableString *xml = [NSMutableString stringWithString:@"<?xml version=\"1.0\" encoding=\"utf-8\" ?><timedtext format=\"3\"><body>"];
            NSUInteger n = 0;
            for (NSDictionary *sg in segs) {
                if (![sg isKindOfClass:[NSDictionary class]]) continue;
                NSString *text = TRTextOf(sg[@"snippet"]);
                if (![text length]) continue;
                long long st = [sg[@"startMs"] longLongValue], en = [sg[@"endMs"] longLongValue];
                if (en <= st) en = st + 2000;
                [xml appendFormat:@"<p t=\"%lld\" d=\"%lld\">%@</p>", st, en - st, TRXMLEscape(text)];
                n++;
            }
            [xml appendString:@"</body></timedtext>"];
            NSLog(@"[TubeReplacer] transcript %@: http=%ld %lu line(s)", videoID, (long)tc, (unsigned long)n);
            cb(n ? xml : nil);
        });
    };
    NSString *params; @synchronized (TRTranscriptParams()) { params = TRTranscriptParams()[videoID]; }
    if ([params length]) { go(params); return; }
    if (![videoID length]) { cb(nil); return; }
    TRPostInnerTube(@"next", @{ @"videoId": videoID }, ^(NSDictionary *nj, NSInteger nc, NSError *ne) {
        if (nj) TRCacheTranscriptParamsFrom(videoID, nj);
        NSString *p; @synchronized (TRTranscriptParams()) { p = TRTranscriptParams()[videoID]; }
        go(p);
    });
}

static BOOL TRHasVideos(id n, int depth) {
    if (depth > 60) return NO;
    if ([n isKindOfClass:[NSArray class]]) { for (id e in n) if (TRHasVideos(e, depth + 1)) return YES; return NO; }
    if (![n isKindOfClass:[NSDictionary class]]) return NO;
    if (n[@"compactVideoRenderer"] || n[@"videoRenderer"]) return YES;
    for (id v in [n allValues]) if (TRHasVideos(v, depth + 1)) return YES;
    return NO;
}


static NSDictionary *TRSquarePlaylistThumbs(NSDictionary *it);
static BOOL gTRLibSortAZ = NO;
static NSDictionary *TRLibraryPage(NSDictionary *norm) {
    @try {
        TRWaitIdentity();
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        NSMutableDictionary *mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        if (![mn isKindOfClass:[NSMutableDictionary class]]) return norm;
        NSMutableArray *tabs = TRDig(mn, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]);
        NSMutableDictionary *tab = nil;
        if ([tabs isKindOfClass:[NSMutableArray class]] && [tabs count] && [tabs[0][@"tabRenderer"] isKindOfClass:[NSMutableDictionary class]]) tab = tabs[0][@"tabRenderer"];
        else {
            id sl = TRDig(mn, @[@"contents", @"sectionListRenderer"]);
            if (!sl) { NSMutableArray *f = [NSMutableArray array]; TRCollectKey(mn, @"sectionListRenderer", f, 0); sl = [f count] ? f[0] : nil; }
            if (!sl) return norm;
            tab = [NSMutableDictionary dictionaryWithObjectsAndKeys:@{ @"sectionListRenderer": sl }, @"content", @YES, @"selected", nil];
            mn[@"contents"] = @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": @[ @{ @"tabRenderer": tab } ] } };
        }
        if (majorVersion() == 16 || majorVersion() == 13) {
            // 16.x Library (as the real app): History / Your videos, then "Playlists": Watch Later, Liked videos and the account's
            // playlists, newest first. Phones keep the "Recent" row of watched videos on top; the iPad lists only the links.
            NSArray *old16 = TRDig(tab, @[@"content", @"sectionListRenderer", @"contents"]);
            NSMutableArray *pls = [NSMutableArray array];
            TRCollectKey(old16 ?: @[], @"compactPlaylistRenderer", pls, 0);
            NSString *wlCount = nil, *llCount = nil;
            NSMutableArray *mine = [NSMutableArray array]; NSMutableSet *seen = [NSMutableSet set];
            for (NSDictionary *pr in pls) {
                if (![pr isKindOfClass:[NSDictionary class]]) continue;
                NSString *pid = [pr[@"playlistId"] description];
                NSString *cnt = TRTextOf(pr[@"videoCountText"]) ?: TRTextOf(pr[@"videoCountShortText"]);
                if ([pid isEqualToString:@"WL"]) { wlCount = cnt; continue; }
                if ([pid isEqualToString:@"LL"]) { llCount = cnt; continue; }
                if (![pid length] || [seen containsObject:pid]) continue;
                [seen addObject:pid];
                [mine addObject:TRSquarePlaylistThumbs(@{ @"compactPlaylistRenderer": pr })];
            }
            if (majorVersion() == 13 && gTRLibSortAZ) [mine sortUsingComparator:^NSComparisonResult(id a, id b) {
                NSString *ta = TRTextOf(TRDig(a, @[@"compactPlaylistRenderer", @"title"])) ?: @"", *tb = TRTextOf(TRDig(b, @[@"compactPlaylistRenderer", @"title"])) ?: @"";
                return [ta localizedCaseInsensitiveCompare:tb];
            }];
            NSDictionary *(^lk16)(NSString *, int, NSDictionary *, NSString *) = ^NSDictionary *(NSString *t, int icon, NSDictionary *ep, NSString *sub) {
                NSMutableDictionary *c = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": TRSimpleText(t), @"icon": @{ @"iconType": @(icon) }, @"navigationEndpoint": ep }];
                if ([sub length]) c[@"subtitle"] = TRSimpleText(sub);
                return @{ @"compactLinkRenderer": c };
            };
            NSMutableArray *secs16 = [NSMutableArray array];
            BOOL v13 = majorVersion() == 13; // 13.x: Recent row, History / My videos / Watch later, then "Playlists (Recently added)"
            BOOL gotRecent = NO;
            if (!TRIsPad() || v13) for (id sec in (old16 ?: @[])) { // the watched videos row, titled "Recent" like the app
                NSDictionary *sh = TRFindKey(sec, @"shelfRenderer", 0);
                NSString *st = [sh isKindOfClass:[NSDictionary class]] ? TRTextOf(sh[@"title"]) : nil;
                if (![st isEqualToString:@"History"] && ![st isEqualToString:@"Recent"]) continue;
                NSMutableDictionary *sh2 = [[sh mutableCopy] autorelease]; sh2[@"title"] = TRSimpleText(@"Recent");
                [secs16 addObject:@{ @"itemSectionRenderer": @{ @"contents": @[ @{ @"shelfRenderer": sh2 } ] } }];
                gotRecent = YES;
                break;
            }
            if (!gotRecent && (!TRIsPad() || v13)) {
                // the web's Library page no longer carries the history row: fetch the watch history and build the row from it
                if (![NSThread isMainThread]) {
                    dispatch_semaphore_t hs = dispatch_semaphore_create(0);
                    dispatch_retain(hs); // the callback's own reference: it may come after the 5 s wait gave up (signalling a freed semaphore crashed 13.14)
                    TRFetchHistoryItems(^{ dispatch_semaphore_signal(hs); dispatch_release(hs); });
                    dispatch_semaphore_wait(hs, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
                    dispatch_release(hs);
                }
                NSMutableArray *hv = [NSMutableArray array];
                for (NSDictionary *it in (gTRHistoryItems ?: @[])) if ([it[@"compactVideoRenderer"] isKindOfClass:[NSDictionary class]]) [hv addObject:it[@"compactVideoRenderer"]];
                if ([hv count]) {
                    if (v13) { // 13.x: a row of cards that scrolls sideways (horizontalCardList of grid videos) under a "Recent" header
                        NSMutableArray *cards = [NSMutableArray array];
                        // the card list sizes only its own card types (videoCardRenderer, playlistCardRenderer ...); grid videos get no height
                        for (NSDictionary *v in hv) {
                            NSMutableDictionary *g = TRHCard(v), *vc = [NSMutableDictionary dictionary];
                            for (NSString *k in @[@"videoId", @"thumbnail", @"title", @"lengthText", @"navigationEndpoint", @"thumbnailOverlays", @"menu"]) if (g[k]) vc[k] = g[k];
                            if (g[@"shortBylineText"]) vc[@"bylineText"] = g[@"shortBylineText"];
                            NSString *views = TRTextOf(g[@"shortViewCountText"]) ?: TRTextOf(g[@"viewCountText"]), *age = TRTextOf(g[@"publishedTimeText"]);
                            NSString *meta = [views length] && [age length] ? [NSString stringWithFormat:@"%@ · %@", views, age] : (views ?: age);
                            if ([meta length]) vc[@"metadataText"] = TRSimpleText(meta);
                            if (!vc[@"title"] && g[@"headline"]) vc[@"title"] = g[@"headline"];
                            [cards addObject:@{ @"videoCardRenderer": vc }];
                        }
                        [secs16 addObject:@{ @"itemSectionRenderer": @{ @"header": @{ @"itemSectionHeaderRenderer": @{ @"title": TRSimpleText(@"Recent") } },
                            @"contents": @[ @{ @"horizontalCardListRenderer": @{ @"cards": cards } } ] } }];
                    } else {
                        // no shelf endpoint: on 16.x it only drew a lone chevron at the top of the page
                        NSDictionary *row = TRHShelf(@"Recent", nil, nil, majorVersion() >= 16 ? nil : @{ @"browseEndpoint": @{ @"browseId": @"FEhistory" } }, hv);
                        if (majorVersion() >= 16) { NSMutableDictionary *sh = [[row[@"shelfRenderer"] mutableCopy] autorelease]; NSMutableDictionary *ct = [[sh[@"content"] mutableCopy] autorelease];
                            NSMutableDictionary *hl = [[ct[@"horizontalListRenderer"] mutableCopy] autorelease]; [hl removeObjectForKey:@"viewAllText"]; ct[@"horizontalListRenderer"] = hl; sh[@"content"] = ct; row = @{ @"shelfRenderer": sh }; }
                        [secs16 addObject:@{ @"itemSectionRenderer": @{ @"contents": @[ row ] } }];
                    }
                    gotRecent = YES;
                }
            }
            NSMutableArray *top16 = [NSMutableArray arrayWithObject:lk16(@"History", 2, @{ @"browseEndpoint": @{ @"browseId": @"FEhistory" } }, nil)];
            if ([gTRMyChannel length]) [top16 addObject:lk16(v13 ? @"My videos" : @"Your videos", TRModernIcon(@"MY_VIDEOS", 658, 10),
                majorVersion() == 16 ? @{ @"browseEndpoint": @{ @"browseId": @"FEmy_videos" } } // 16.x: the app's own Your videos page (TRMyVideosPage)
                                     : @{ @"browseEndpoint": @{ @"browseId": gTRMyChannel, @"params": @"EgZ2aWRlb3PyBgQKAjoA" } }, nil)];
            if (v13) [top16 addObject:lk16(@"Watch later", 3, @{ @"browseEndpoint": @{ @"browseId": @"VLWL" } }, wlCount)];
            [secs16 addObject:@{ @"itemSectionRenderer": @{ @"contents": top16 } }];
            NSMutableArray *plist = [NSMutableArray array];
            if (!v13) [plist addObject:lk16(@"Watch Later", 3, @{ @"browseEndpoint": @{ @"browseId": @"VLWL" } }, wlCount)];
            [plist addObject:lk16(@"Liked videos", 16, @{ @"browseEndpoint": @{ @"browseId": @"VLLL" } }, llCount)];
            [plist addObjectsFromArray:mine];
            NSDictionary *plHdr;
            if (v13) { // "Playlists (Recently added) v": the section header with the sort menu (itemSectionMenuHeaderRenderer + sortFilterSubMenu)
                NSDictionary *(^opt)(NSString *, NSString *, BOOL) = ^NSDictionary *(NSString *t, NSString *pa, BOOL sel) {
                    return @{ @"title": t, @"selected": @(sel), @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": @"FElibrary", @"params": pa } } };
                };
                plHdr = @{ @"itemSectionMenuHeaderRenderer": @{ @"title": TRSimpleText(@"Playlists"),
                    @"subMenu": @{ @"sortFilterSubMenuRenderer": @{ @"title": gTRLibSortAZ ? @"A-Z" : @"Recently added", @"subMenuItems": @[
                        opt(@"Recently added", @"trlib:new", !gTRLibSortAZ), opt(@"A-Z", @"trlib:az", gTRLibSortAZ) ] } } } };
            } else plHdr = @{ @"itemSectionHeaderRenderer": @{ @"title": TRSimpleText(@"Playlists"), @"subtitle": TRSimpleText(@"Recently added") } };
            [secs16 addObject:@{ @"itemSectionRenderer": @{ @"header": plHdr, @"contents": plist } }];
            [tab removeObjectForKey:@"header"];
            tab[@"content"] = @{ @"sectionListRenderer": @{ @"contents": secs16 } };
            NSLog(@"[TubeReplacer] %d.x library: %lu playlist(s), watch later %@, liked %@, recent row %d (history %lu)%@", (int)majorVersion(), (unsigned long)[mine count], wlCount ?: @"-", llCount ?: @"-", gotRecent, (unsigned long)[gTRHistoryItems count], gTRLibSortAZ ? @", sorted A-Z" : @"");
            return mn;
        }
        NSMutableDictionary *hdr = [NSMutableDictionary dictionaryWithObject:TRSimpleText([gTRProfileName length] ? gTRProfileName : @"Library") forKey:@"accountName"];
        if ([gTRProfilePhoto length]) hdr[@"accountPhoto"] = @{ @"thumbnails": @[ @{ @"url": gTRProfilePhoto, @"width": @96, @"height": @96 } ] };
        if ([gTRMyChannel length]) hdr[@"channelEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": gTRMyChannel } };
        hdr[@"fab"] = @{ @"headerFabRenderer": @{ @"icon": @{ @"iconType": @140 }, @"navigationEndpoint": @{ @"cameraEndpoint": @{ @"hack": @YES } },
            @"accessibility": @{ @"accessibilityData": @{ @"label": @"Record" } } } }; // the red record / upload button (iconType 140 = fabUploadIcon)
        tab[@"header"] = @{ @"activeAccountHeaderRenderer": hdr };
        NSDictionary *(^link)(NSString *, int, NSString *) = ^NSDictionary *(NSString *t, int icon, NSString *bid) {
            return @{ @"compactLinkRenderer": @{ @"title": TRSimpleText(t), @"icon": @{ @"iconType": @(icon) },
                @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": bid } } } };
        };
        NSMutableArray *secs = [NSMutableArray array];
        NSMutableArray *lks = [NSMutableArray arrayWithObject:link(@"History", 2, @"FEhistory")];
        if ([gTRMyChannel length]) // the channel's Videos tab
            [lks addObject:@{ @"compactLinkRenderer": @{ @"title": TRSimpleText(@"My videos"), @"icon": @{ @"iconType": @(TRModernIcon(@"MY_VIDEOS", 658, 10)) },
                @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": gTRMyChannel, @"params": @"EgZ2aWRlb3PyBgQKAjoA" } } } }];
        [lks addObject:link(@"Notifications", TRModernIcon(@"TAB_ACTIVITY", 355, 29), @"FEnotifications_inbox")];
        [lks addObject:link(@"Watch Later", 3, @"VLWL")];
        [lks addObject:@{ @"compactLinkRenderer": @{ @"title": TRSimpleText(@"Settings"), @"icon": @{ @"iconType": @44 }, @"navigationEndpoint": @{ @"applicationSettingsEndpoint": @{ @"hack": @YES } } } }]; // the account tab's way into the settings screen
        [secs addObject:@{ @"itemSectionRenderer": @{ @"contents": lks } }];
        NSArray *old = TRDig(tab, @[@"content", @"sectionListRenderer", @"contents"]);
        if ([old isKindOfClass:[NSArray class]]) [secs addObjectsFromArray:old];
        tab[@"content"] = @{ @"sectionListRenderer": @{ @"contents": secs } };
        return mn;
    } @catch (NSException *e) { return norm; }
}
// the account page lists playlists with square thumbnails (the cell draws a square when the thumbnails' aspect ratio is 1)
static NSArray *TRSquareThumbList(NSArray *ths) {
    NSMutableArray *out = [NSMutableArray array];
    for (id t in ths) {
        if (![t isKindOfClass:[NSDictionary class]]) continue;
        NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:t];
        m[@"width"] = @168; m[@"height"] = @168;
        [out addObject:m];
    }
    return out;
}
static NSDictionary *TRSquarePlaylistThumbs(NSDictionary *it) {
    NSDictionary *pr = it[@"compactPlaylistRenderer"];
    if (![pr isKindOfClass:[NSDictionary class]]) return it;
    NSMutableDictionary *p = [NSMutableDictionary dictionaryWithDictionary:pr];
    NSArray *th = TRDig(p, @[@"thumbnail", @"thumbnails"]);
    if ([th isKindOfClass:[NSArray class]] && [th count]) p[@"thumbnail"] = @{ @"thumbnails": TRSquareThumbList(th) };
    NSArray *th2 = TRDig(p, @[@"thumbnailRenderer", @"playlistVideoThumbnailRenderer", @"thumbnail", @"thumbnails"]);
    if ([th2 isKindOfClass:[NSArray class]] && [th2 count]) p[@"thumbnailRenderer"] = @{ @"playlistVideoThumbnailRenderer": @{ @"thumbnail": @{ @"thumbnails": TRSquareThumbList(th2) } } };
    return @{ @"compactPlaylistRenderer": p };
}
static BOOL TRIsHomeFeedId(NSString *b) { return [b isEqualToString:@"FEwhat_to_watch"] || [b isEqualToString:@"FEtrending"]; }

static void TRCountRenderers(id n, NSMutableDictionary *c, int depth) {
    if (depth > 60) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id e in n) TRCountRenderers(e, c, depth + 1); return; }
    if (![n isKindOfClass:[NSDictionary class]]) return;
    for (NSString *k in n) {
        if ([k hasSuffix:@"Renderer"] || [k hasSuffix:@"ViewModel"] || [k isEqualToString:@"continuations"] || [k hasSuffix:@"Endpoint"])
            c[k] = @([c[k] intValue] + 1);
        TRCountRenderers(n[k], c, depth + 1);
    }
}
static NSString *TRRendererSummary(id n) {
    NSMutableDictionary *c = [NSMutableDictionary dictionary];
    TRCountRenderers(n, c, 0);
    NSMutableArray *p = [NSMutableArray array];
    for (NSString *k in [c keysSortedByValueUsingComparator:^NSComparisonResult(id a, id b) { return [b compare:a]; }]) {
        if ([p count] >= 24) break;
        [p addObject:[NSString stringWithFormat:@"%@=%@", k, c[k]]];
    }
    return [p componentsJoinedByString:@" "];
}

// 2.3.x routes navigation through mobileV2 channel/playlist/feed endpoints (its router has no
// browseEndpoint handler, so browse taps end in "unable to perform action"). Rewrite them.
static BOOL TRNeedsMobileV2Nav(void) {
    static int c = -1;
    if (c < 0) c = (NSClassFromString(@"YTPBActivityListResponse") != nil) ? 1 : 0;
    return c == 1;
}
static id TRConvertNav(id n) {
    if ([n isKindOfClass:[NSArray class]]) {
        NSMutableArray *o = [NSMutableArray arrayWithCapacity:[n count]];
        for (id e in n) [o addObject:TRConvertNav(e)];
        return o;
    }
    if (![n isKindOfClass:[NSDictionary class]]) return n;
    NSDictionary *be = n[@"browseEndpoint"];
    NSMutableDictionary *o = [NSMutableDictionary dictionaryWithCapacity:[n count] + 1];
    for (NSString *k in n) o[k] = TRConvertNav(n[k]);
    if ([be isKindOfClass:[NSDictionary class]] && [be[@"browseId"] isKindOfClass:[NSString class]]) {
        NSString *b = be[@"browseId"];
        NSDictionary *rep = nil;
        if ([b hasPrefix:@"UC"] && [b length] > 10) rep = @{ @"mobileV2ChannelEndpoint": @{ @"channelId": b } };
        else if ([b isEqualToString:@"VLWL"]) rep = @{ @"mobileV2UserFeedEndpoint": @{ @"feedName": @"watch_later" } };
        else if ([b isEqualToString:@"VLLL"]) rep = @{ @"mobileV2UserFeedEndpoint": @{ @"feedName": @"favorites" } };
        else if ([b hasPrefix:@"VL"] && [b length] > 4) rep = @{ @"mobileV2PlaylistEndpoint": @{ @"playlistId": [b substringFromIndex:2] } };
        else {
            NSDictionary *feeds = @{ @"FEwhat_to_watch": @"what_to_watch", @"FEtrending": @"popular", @"FEsubscriptions": @"subscriptions",
                                     @"FEhistory": @"history", @"FElibrary": @"playlists" };
            if (feeds[b]) rep = @{ @"mobileV2UserFeedEndpoint": @{ @"feedName": feeds[b] } };
        }
        if (rep) { [o removeObjectForKey:@"browseEndpoint"]; [o addEntriesFromDictionary:rep]; }
    }
    return o;
}

static id TRParseJSONInto(NSDictionary *json, Class respClass, id parser, NSString *tag, NSError **error) {
    if (TRNeedsMobileV2Nav()) json = TRConvertNav(json);
    // 15.x and older: no entity updates in any response the bridge builds (player included); the app's entity store
    // throws on the web's ones and the response (a video's player data, a page) is lost
    if (majorVersion() <= 15 && json) @try {
        NSUInteger n = 0;
        id stripped = TRStripEntityUpdates(json, &n, 0);
        if (n) { json = stripped; NSLog(@"[TubeReplacer] bridge %@: removed %lu entity update block(s) (15.x cannot store them)", tag, (unsigned long)n); }
    } @catch (NSException *e) {}
    // 16.x+: keep the entity updates, but not the deletions or ones without a key: 16.38 threw on the web's delete mutations
    // (-[__NSArrayM insertObject:atIndex:]: nil inside YTAssociationTrackingUtilsDeleteEntitiesForKeys) and lost the whole watch page
    if (majorVersion() >= 16 && [json isKindOfClass:[NSDictionary class]]) @try {
        NSArray *muts = TRDig(json, @[@"frameworkUpdates", @"entityBatchUpdate", @"mutations"]);
        if ([muts isKindOfClass:[NSArray class]] && [muts count]) {
            NSMutableArray *keep = [NSMutableArray array]; NSUInteger dropped = 0;
            for (id m in muts) {
                NSString *type = [m isKindOfClass:[NSDictionary class]] ? [m[@"type"] description] : nil;
                NSString *key = [m isKindOfClass:[NSDictionary class]] ? m[@"entityKey"] : nil;
                if (![key isKindOfClass:[NSString class]] || ![key length] || [type rangeOfString:@"DELETE"].location != NSNotFound
                    || ![m[@"payload"] isKindOfClass:[NSDictionary class]]) { dropped++; continue; }
                [keep addObject:m];
            }
            if (dropped) {
                NSMutableDictionary *mj = [[json mutableCopy] autorelease];
                NSMutableDictionary *fu = [[json[@"frameworkUpdates"] mutableCopy] autorelease];
                NSMutableDictionary *eb = [[fu[@"entityBatchUpdate"] mutableCopy] autorelease];
                eb[@"mutations"] = keep; fu[@"entityBatchUpdate"] = eb; mj[@"frameworkUpdates"] = fu;
                json = mj;
                NSLog(@"[TubeReplacer] bridge %@: dropped %lu entity deletion(s) / keyless update(s), kept %lu", tag, (unsigned long)dropped, (unsigned long)[keep count]);
            }
        }
    } @catch (NSException *e) {}
    BOOL raw = (parser == nil); // no parser given: the caller parses the bytes itself (10.x InnerTube services)
    TRStats *st = [[[TRStats alloc] init] autorelease];
    NSMutableData *bytes = [NSMutableData data];
    TREncodeMessage(json, respClass, bytes, st, 0);
    NSArray *top = [[st->unknown keysSortedByValueUsingComparator:^NSComparisonResult(id a, id b) { return [b compare:a]; }]
                    subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)10, [st->unknown count]))];
    NSLog(@"[TubeReplacer] bridge %@: %lu field(s) set, %lu unknown key(s) dropped (top: %@) -> %lu proto bytes as %@",
          tag, (unsigned long)st->fieldsSet, (unsigned long)[st->unknown count], [top componentsJoinedByString:@","],
          (unsigned long)[bytes length], NSStringFromClass(respClass));
    @try {
        NSLog(@"[TubeReplacer] bridge %@: in : %@", tag, TRRendererSummary(json));
        NSLog(@"[TubeReplacer] bridge %@: out: %@", tag, TRRendererSummary(TRDecodeMessage(bytes, respClass, 0)));
    } @catch (NSException *e) {}
    id result = nil;
    if (raw) return [NSData dataWithData:bytes];
    @try {
        result = [parser performSelector:@selector(parse:) withObject:bytes];
    } @catch (NSException *e) {
        NSLog(@"[TubeReplacer] bridge %@: parse threw %@", tag, e);
    }
    if (!result && error) *error = TRError(301, @"The response could not be understood.");
    @try { NSString *ds = [result description]; NSLog(@"[TubeReplacer] bridge %@: parsed %@: %@", tag, NSStringFromClass([result class]), [ds length] > 700 ? [ds substringToIndex:700] : ds); } @catch (NSException *e) {}
    return result;
}

// Do the whole round trip; completion is called on a background queue.

// ---- signed-out home feed: the curated "trending" playlist (same one the upstream tweak uses) ----
static NSMutableSet *gTRFeedTokens = nil;   // continuation tokens that belong to that playlist
static NSString *TRTrendingBrowseId(void) {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
    NSString *b = [prefs[@"TrendingBrowseId"] isKindOfClass:[NSString class]] ? prefs[@"TrendingBrowseId"] : nil;
    if ([b isEqualToString:@"VLPLbgMm37FwiYk"]) b = nil; // the settings page's old default: that playlist comes back empty now
    return [b length] ? b : @"VLPL-p0-Yh03xpi2AsCiyuafMeQrMF6czMoL"; // same default as 1.x / 2.x (frontfeed.x)
}
static NSDictionary *TRVideoRendererFromPlaylistItem(NSDictionary *pv) {
    if (![pv isKindOfClass:[NSDictionary class]] || ![pv[@"videoId"] length]) return nil;
    NSMutableDictionary *v = [NSMutableDictionary dictionary];
    v[@"videoId"] = pv[@"videoId"];
    if (pv[@"title"]) v[@"title"] = pv[@"title"];
    if (pv[@"thumbnail"]) v[@"thumbnail"] = pv[@"thumbnail"];
    if (pv[@"shortBylineText"]) { v[@"ownerText"] = pv[@"shortBylineText"]; v[@"longBylineText"] = pv[@"shortBylineText"]; }
    if (pv[@"lengthText"]) v[@"lengthText"] = pv[@"lengthText"];
    if (pv[@"navigationEndpoint"]) v[@"navigationEndpoint"] = pv[@"navigationEndpoint"];
    NSArray *info = TRDig(pv, @[@"videoInfo", @"runs"]);
    if ([info isKindOfClass:[NSArray class]]) {
        if ([info count] > 0) v[@"viewCountText"] = @{ @"simpleText": info[0][@"text"] ?: @"" };
        if ([info count] > 2) v[@"publishedTimeText"] = @{ @"simpleText": info[2][@"text"] ?: @"" };
    }
    return @{ @"videoRenderer": v };
}
// Items of a playlist page / continuation -> web search-style items (+ the next token).
static NSArray *TRFeedItemsFromPlaylistItems(NSArray *items) {
    NSMutableArray *out = [NSMutableArray array];
    for (id it in items) {
        NSString *tk = TRContinuationToken(it);
        if (tk) {
            @synchronized (gTRFeedTokens ?: (gTRFeedTokens = [[NSMutableSet alloc] init])) { [gTRFeedTokens addObject:tk]; }
            [out addObject:it]; continue;
        }
        NSDictionary *v = TRVideoRendererFromPlaylistItem(it[@"playlistVideoRenderer"]);
        if (v) [out addObject:v];
    }
    return out;
}
static void TRCollectPlaylistItems(id n, NSMutableArray *out, int depth) {
    if (depth > 30 || [out count] > 300) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id e in n) TRCollectPlaylistItems(e, out, depth + 1); return; }
    if (![n isKindOfClass:[NSDictionary class]]) return;
    if (n[@"playlistVideoRenderer"] || n[@"continuationItemRenderer"]) { [out addObject:n]; return; }
    for (id v in [n allValues]) TRCollectPlaylistItems(v, out, depth + 1);
}
static NSDictionary *TRFeedFromPlaylistJSON(NSDictionary *pj) {
    NSMutableArray *found = [NSMutableArray array];
    TRCollectPlaylistItems(pj[@"contents"] ?: pj, found, 0);
    NSLog(@"[TubeReplacer] trending playlist: %lu item(s); %@", (unsigned long)[found count], TRRendererSummary(pj));
    if (![found count]) return nil;
    NSArray *conv = TRFeedItemsFromPlaylistItems(found);
    return @{ @"contents": @{ @"twoColumnSearchResultsRenderer": @{ @"primaryContents": @{ @"sectionListRenderer": @{
        @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": conv } } ] } } } } };
}
static NSDictionary *TRFeedContinuationFromPlaylist(NSDictionary *pj) {
    NSArray *cmds = pj[@"onResponseReceivedActions"] ?: pj[@"onResponseReceivedCommands"];
    NSMutableArray *outCmds = [NSMutableArray array];
    for (NSDictionary *c in ([cmds isKindOfClass:[NSArray class]] ? cmds : @[])) {
        NSArray *items = TRDig(c, @[@"appendContinuationItemsAction", @"continuationItems"]);
        if (![items isKindOfClass:[NSArray class]]) continue;
        [outCmds addObject:@{ @"appendContinuationItemsAction": @{ @"continuationItems": TRFeedItemsFromPlaylistItems(items) } }];
    }
    return [outCmds count] ? @{ @"onResponseReceivedActions": outCmds } : pj;
}


// ---- the apps' own share panel ----
static NSString *TRVideoIDFromEntity(NSString *sent) {
    if (![sent isKindOfClass:[NSString class]] || ![sent length]) return nil;
    NSString *e2 = [sent stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: sent;
    e2 = [[e2 stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while ([e2 length] % 4) e2 = [e2 stringByAppendingString:@"="];
    NSData *d2 = [NSData dataWithBase64EncodedString:e2];
    if ([d2 length] > 2) { const uint8_t *b2 = [d2 bytes]; if (b2[0] == 0x0a && (NSUInteger)b2[1] + 2 <= [d2 length]) return [[[NSString alloc] initWithBytes:b2 + 2 length:b2[1] encoding:NSUTF8StringEncoding] autorelease]; }
    return nil;
}
static NSString *gTRShareLastVideo = nil;
static NSString *TRShareVideoID(NSDictionary *body) {
    NSString *v = TRVideoIDFromEntity(body[@"serializedSharedEntity"]) ?: TRVideoIDFromEntity(body[@"sharedObjectParams"]) ?: TRVideoIDFromEntity(TRDig(body, @[@"sharedObjectParams", @"serializedSharedEntity"]));
    if ([v length]) { [gTRShareLastVideo release]; gTRShareLastVideo = [v copy]; }
    return [v length] ? v : gTRShareLastVideo;
}
static NSDictionary *TRShareTarget(int sid, NSString *title, NSString *entity, NSString *icon) {
    return @{ @"shareTargetServiceUpdateRenderer": @{
        @"title": TRSimpleText(title), @"shareServiceIdentifier": @(sid), @"trackingParams": @"CAAQ",
        @"thumbnail": @{ @"thumbnails": @[ @{ @"url": [@"https://i.ytimg.com/tubereplacer/share/" stringByAppendingString:icon], @"width": @120, @"height": @120 } ] },
        @"serviceEndpoint": @{ @"sendShareExternallyEndpoint": @{ @"sharedObjectParams": entity, @"shareExternallyParams": @{ @"shareServiceIdentifier": @(sid), @"useConversation": @NO } } } } };
}
static NSDictionary *TRSharePanelJSON(NSString *vid, NSDictionary *body) {
    NSMutableData *pb = [NSMutableData data]; uint8_t hdr[2] = { 0x0a, (uint8_t)[vid length] };
    [pb appendBytes:hdr length:2]; [pb appendData:[vid dataUsingEncoding:NSUTF8StringEncoding]];
    NSString *ent = [pb base64EncodedString];
    NSArray *installed = [body[@"installedSharingServiceIds"] isKindOfClass:[NSArray class]] ? body[@"installedSharingServiceIds"] : @[];
    NSMutableArray *targets = [NSMutableArray arrayWithObject:TRShareTarget(55, @"Copy link", ent, @"copy.png")];
    if ([installed containsObject:@57]) [targets addObject:TRShareTarget(57, @"Messages", ent, @"messages.png")];
    if ([installed containsObject:@56]) [targets addObject:TRShareTarget(56, @"Mail", ent, @"mail.png")];
    [targets addObject:TRShareTarget(82, @"More", ent, @"more.png")];
    return @{ @"contents": @{ @"unifiedSharePanelRenderer": @{
        @"trackingParams": @"CAAQ", @"showLoadingSpinner": @NO,
        @"title": @{ @"sharePanelTitleV15Renderer": @{ @"title": TRSimpleText(@"Share"), @"trackingParams": @"CAAQ" } },
        @"contents": @[ @{ @"thirdPartyNetworkSection": @{ @"shareTargets": targets, @"trackingParams": @"CAAQ", @"showThirdPartyShareTargetsButton": @NO } } ] } } };
}
static NSDictionary *TRSendShareJSON(NSString *vid, NSDictionary *body) {
    NSString *url = [@"https://youtu.be/" stringByAppendingString:vid];
    int sid = [TRDig(body, @[@"shareExternallyParams", @"shareServiceIdentifier"]) intValue];
    NSDictionary *ep = nil;
    if (sid == 55) ep = @{ @"copyURLEndpoint": @{ @"url": url, @"URL": url } };
    else if (sid == 57) ep = @{ @"textMessageEndpoint": @{ @"bodyText": url, @"title": @"" } };
    else if (sid == 56) ep = @{ @"emailEndpoint": @{ @"messageBody": url, @"messageBodyIsHtml": @NO, @"subject": @"YouTube video" } };
    else ep = @{ @"iosSystemShareEndpoint": @{ @"shareURL": url, @"shareString": @"", @"shareSubject": @"" } };
    return @{ @"navigationEndpoint": ep, @"trackingParams": @"CAAQ" };
}

// The web's share panel has no counterpart in the apps, so share with the system sheet: close the
// (empty) panel the app opens and present a UIActivityViewController with the video link instead.
static UIViewController *TRTopVC(void) {
    UIWindow *w = [[UIApplication sharedApplication] keyWindow];
    UIViewController *vc = [w rootViewController];
    while ([vc presentedViewController]) vc = [vc presentedViewController];
    return vc;
}
static void TRPresentSystemShare(NSString *vid) {
    if (![vid length]) return;
    NSURL *url = [NSURL URLWithString:[@"https://youtu.be/" stringByAppendingString:vid]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @try {
            UIViewController *top = TRTopVC();
            NSString *cn = NSStringFromClass([top class]);
            NSLog(@"[TubeReplacer] share: top controller %@", cn);
            void (^present)(UIViewController *) = ^(UIViewController *host) {
                UIActivityViewController *av = [[[UIActivityViewController alloc] initWithActivityItems:@[ url ] applicationActivities:nil] autorelease];
                if ([av respondsToSelector:@selector(popoverPresentationController)] && [av popoverPresentationController]) {
                    [[av popoverPresentationController] setSourceView:[host view]];
                    CGRect b = [[host view] bounds];
                    [[av popoverPresentationController] setSourceRect:CGRectMake(CGRectGetMidX(b), CGRectGetMidY(b), 1, 1)];
                }
                [host presentViewController:av animated:YES completion:nil];
            };
            if ([cn rangeOfString:@"Share" options:NSCaseInsensitiveSearch].location != NSNotFound && [top presentingViewController]) {
                UIViewController *host = [top presentingViewController];
                [host dismissViewControllerAnimated:NO completion:^{ present(host); }];
            } else present(top);
        } @catch (NSException *e) { NSLog(@"[TubeReplacer] share: %@", e); }
    });
}


// Upload creation: the web InnerTube answers upload/create with 501, so emulate what YouTube Studio does (studio.youtube.com).
static NSMutableDictionary *gTRUploadVideos = nil; // frontendUploadId -> videoId
static void TRPostStudio(NSString *endpoint, NSDictionary *body, void (^cb)(NSDictionary *json, NSInteger code, NSError *err)) {
    NSMutableDictionary *full = [NSMutableDictionary dictionaryWithObject:@{ @"client": @{ @"clientName": @"62", @"clientVersion": @"1.20240820.01.00", @"hl": @"en", @"gl": @"US" } } forKey:@"context"];
    [full addEntriesFromDictionary:body];
    NSString *u = [NSString stringWithFormat:@"https://studio.youtube.com/youtubei/v1/%@?alt=json&key=AIzaSyBUPetSUmoZL-OhlxA7wSac5XinrygCqMo", endpoint];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:40.0];
    [req setHTTPMethod:@"POST"];
    [req setHTTPBody:[NSJSONSerialization dataWithJSONObject:full options:0 error:nil]];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"https://studio.youtube.com" forHTTPHeaderField:@"Origin"];
    [req setValue:@"https://studio.youtube.com" forHTTPHeaderField:@"X-Origin"];
    [req setValue:@"https://studio.youtube.com/" forHTTPHeaderField:@"Referer"];
    [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15" forHTTPHeaderField:@"User-Agent"];
    BOOL signedIn = TRAuthorizeRequest(req);
    [req setValue:@"https://studio.youtube.com" forHTTPHeaderField:@"Origin"];
    NSLog(@"[TubeReplacer] studio %@: %@ body=%@", endpoint, signedIn ? @"signed in" : @"anonymous", body);
    [NSURLConnection sendAsynchronousRequest:req queue:TRBridgeQueue() completionHandler:^(NSURLResponse *resp, NSData *data, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSLog(@"[TubeReplacer] studio %@: http=%ld bytes=%lu reply=%@", endpoint, (long)code, (unsigned long)[data length], [json isKindOfClass:[NSDictionary class]] ? [json description] : [[[NSString alloc] initWithData:data ?: [NSData data] encoding:NSUTF8StringEncoding] autorelease]);
        cb([json isKindOfClass:[NSDictionary class]] ? json : nil, code, err);
    }];
}
static NSString *TRStr(id v) { if ([v isKindOfClass:[NSString class]]) return v; if ([v isKindOfClass:[NSDictionary class]]) { id t = v[@"newTitle"] ?: v[@"newDescription"] ?: v[@"text"]; if ([t isKindOfClass:[NSString class]]) return t; } return nil; }
// The apps build a preview mosaic URL as <base>?sigh=<signature>. The web's spec carries its query (sqp=...) on the base URL,
// which would give "...jpg?sqp=...?sigh=...": move that query into the signature fields so the result stays one valid query.
static NSString *TRFixStoryboardSpec(NSString *spec) {
    NSArray *parts = [spec componentsSeparatedByString:@"|"];
    if ([parts count] < 2) return spec;
    NSString *base = parts[0], *extra = @"";
    NSRange q = [base rangeOfString:@"?"];
    if (q.location != NSNotFound) { extra = [base substringFromIndex:q.location + 1]; base = [base substringToIndex:q.location]; }
    NSMutableArray *out = [NSMutableArray arrayWithObject:base];
    for (NSUInteger i = 1; i < [parts count]; i++) {
        NSMutableArray *f = [[[parts[i] componentsSeparatedByString:@"#"] mutableCopy] autorelease];
        if ([f count] >= 8 && [extra length]) f[7] = [NSString stringWithFormat:@"%@&%@", f[7], extra];
        [out addObject:[f componentsJoinedByString:@"#"]];
    }
    return [out componentsJoinedByString:@"|"];
}
#pragma mark - YouTube Creator Studio pages
// Studio's browse screens read BrowseResponse.contents.sectionListRenderer (plus an optional header) and know nothing of
// the web's page types, so every FE* page is built here from real data: the channel's videos (Studio's own
// creator/list_creator_videos when it answers, the public Videos tab otherwise) and recent comments of those videos.
// Note: Studio's formatted strings only have `runs`, never `simpleText`.
static NSDictionary *TRSt(NSString *s) { return TRSimpleText(s ?: @""); }
static NSDictionary *TRStMsg(NSString *t) { return @{ @"messageRenderer": @{ @"text": TRSt(t) } }; }
static double TRStNumber(NSString *s) { // "1,880 views" / "5.4K subscribers" / "2.1M" -> number
    if (![s length]) return 0;
    NSUInteger i = 0, n = [s length];
    while (i < n && !isdigit([s characterAtIndex:i])) i++;
    NSMutableString *num = [NSMutableString string];
    while (i < n) { unichar c = [s characterAtIndex:i]; if (isdigit(c) || c == '.') [num appendFormat:@"%C", c]; else if (c != ',') break; i++; }
    double v = [num doubleValue];
    if (i < n) { unichar c = [s characterAtIndex:i]; if (c == 'K' || c == 'k') v *= 1e3; else if (c == 'M') v *= 1e6; else if (c == 'B') v *= 1e9; }
    return v;
}
static NSString *TRStFmt(double v) {
    static NSNumberFormatter *f = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [[NSNumberFormatter alloc] init]; [f setNumberStyle:NSNumberFormatterDecimalStyle]; [f setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US"] autorelease]]; });
    return [f stringFromNumber:@((long long)v)] ?: @"0";
}
static NSString *TRStDuration(long long secs) {
    if (secs >= 3600) return [NSString stringWithFormat:@"%lld:%02lld:%02lld", secs / 3600, (secs / 60) % 60, secs % 60];
    return [NSString stringWithFormat:@"%lld:%02lld", secs / 60, secs % 60];
}
static NSDictionary *TRStBrowseEp(NSString *bid, NSString *params) {
    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithObject:bid forKey:@"browseId"];
    if ([params length]) b[@"params"] = params;
    return @{ @"browseEndpoint": b };
}
static NSDictionary *TRStEntry(NSDictionary *v) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    m[@"viewCount"] = @((unsigned long long)[v[@"views"] doubleValue]);
    m[@"viewCountString"] = TRSt(TRStFmt([v[@"views"] doubleValue]));
    if (v[@"comments"]) { m[@"commentCount"] = @((unsigned long long)[v[@"comments"] doubleValue]); m[@"commentCountString"] = TRSt(TRStFmt([v[@"comments"] doubleValue])); }
    if (v[@"likes"]) { m[@"likesCount"] = @((unsigned long long)[v[@"likes"] doubleValue]); m[@"likesCountString"] = TRSt(TRStFmt([v[@"likes"] doubleValue])); }
    if (v[@"dislikes"]) { m[@"dislikesCount"] = @((unsigned long long)[v[@"dislikes"] doubleValue]); m[@"dislikesCountString"] = TRSt(TRStFmt([v[@"dislikes"] doubleValue])); }
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    e[@"videoId"] = v[@"id"];
    e[@"title"] = @{ @"title": v[@"title"] ?: @"" };
    e[@"privacy"] = @{ @"state": v[@"privacy"] ?: @1 };
    if ([v[@"len"] length]) e[@"lengthString"] = TRSt(v[@"len"]);
    if ([v[@"thumbs"] count]) e[@"thumbnail"] = @{ @"thumbnails": v[@"thumbs"] };
    e[@"metrics"] = m;
    e[@"canEdit"] = @NO;
    e[@"videoDetailEndpoint"] = TRStBrowseEp(@"FEvideo_detail", v[@"id"]);
    return @{ @"videoListEntryRenderer": e };
}
static NSDictionary *TRStWidget(NSString *title, NSString *sub, NSArray *items, NSDictionary *moreEndpoint) {
    NSMutableDictionary *h = [NSMutableDictionary dictionaryWithObject:TRSt(title) forKey:@"title"];
    if ([sub length]) h[@"subtitle"] = TRSt(sub);
    NSMutableDictionary *w = [NSMutableDictionary dictionary];
    w[@"header"] = @{ @"dashboardBasicHeaderRenderer": h };
    w[@"contents"] = items;
    if (moreEndpoint) w[@"footer"] = @{ @"dashboardAdditionalContentFooter": @{ @"viewMoreText": TRSt(@"View more"), @"viewMoreEndpoint": moreEndpoint }, @"dashboardAdditionalContentRenderer": @{ @"viewMoreText": TRSt(@"View more"), @"viewMoreEndpoint": moreEndpoint } }; // renamed in 17.x
    return @{ @"dashboardWidgetRenderer": w };
}
static NSDictionary *TRStStats(NSArray *pairs) { // @[@[title, value], ...] -> analyticsDashboardRenderer
    NSMutableArray *rows = [NSMutableArray array];
    for (NSArray *p in pairs) [rows addObject:@{ @"analyticsDashboardStatRenderer": @{ @"title": TRSt(p[0]), @"displayTotal": TRSt(p[1]) } }];
    return @{ @"analyticsDashboardRenderer": @{ @"contents": rows } };
}

static NSString *gTRStSubs = nil, *gTRStVideoCount = nil;
// vids: [{id,title,thumbs,len,views,likes,comments,dislikes,privacy}]; subs / count are display strings from the channel header
static void TRStVideosRaw(NSUInteger max, void (^cb)(NSArray *vids)) {
    if (![gTRMyChannel length]) { cb(@[]); return; }
    TRPostInnerTube(@"browse", @{ @"browseId": gTRMyChannel, @"params": @"EgZ2aWRlb3PyBgQKAjoA" }, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
        NSMutableArray *vids = [NSMutableArray array];
        if (wj && wc < 400) {
            NSMutableArray *raw = [NSMutableArray array];
            TRCollectAll(wj, @"videoRenderer", raw, 0); TRCollectAll(wj, @"gridVideoRenderer", raw, 0);
            NSMutableArray *lk = [NSMutableArray array]; TRCollectAll(wj, @"lockupViewModel", lk, 0);
            for (NSDictionary *l in lk) { NSDictionary *c = TRFromLockup(l)[@"compactVideoRenderer"]; if ([c isKindOfClass:[NSDictionary class]]) [raw addObject:c]; }
            NSMutableSet *seen = [NSMutableSet set];
            for (NSDictionary *r in raw) {
                NSString *vid = r[@"videoId"];
                if (![vid isKindOfClass:[NSString class]] || ![vid length] || [seen containsObject:vid]) continue;
                [seen addObject:vid];
                NSArray *th = TRDig(r, @[@"thumbnail", @"thumbnails"]);
                NSString *views = TRTextOf(r[@"viewCountText"]) ?: TRTextOf(r[@"shortViewCountText"]) ?: @"";
                [vids addObject:@{ @"id": vid, @"title": TRTextOf(r[@"title"]) ?: @"", @"thumbs": [th isKindOfClass:[NSArray class]] ? th : @[],
                                   @"len": TRTextOf(r[@"lengthText"]) ?: @"", @"views": @(TRStNumber(views)), @"privacy": @1,
                                   @"age": TRTextOf(r[@"publishedTimeText"]) ?: @"" }];
                if ([vids count] >= max) break;
            }
            // channel header: "@handle • 5.42K subscribers • 69 videos"
            NSMutableArray *rows = [NSMutableArray array]; TRCollectAll(wj, @"metadataParts", rows, 0);
            for (id parts in rows) for (NSDictionary *p in ([parts isKindOfClass:[NSArray class]] ? parts : @[])) {
                NSString *s = TRTextOf(p[@"text"]); NSString *ls = [s lowercaseString];
                if ([ls hasSuffix:@"subscribers"] || [ls hasSuffix:@"subscriber"]) { [gTRStSubs release]; gTRStSubs = [[s stringByReplacingOccurrencesOfString:@" subscribers" withString:@""] copy]; }
                else if ([ls hasSuffix:@" videos"] || [ls hasSuffix:@" video"]) { [gTRStVideoCount release]; gTRStVideoCount = [[[s componentsSeparatedByString:@" "] firstObject] copy]; }
            }
            NSString *sc = TRTextOf(TRDig(wj, @[@"header", @"c4TabbedHeaderRenderer", @"subscriberCountText"]));
            if ([sc length] && !gTRStSubs) gTRStSubs = [[sc stringByReplacingOccurrencesOfString:@" subscribers" withString:@""] copy];
        }
        NSLog(@"[TubeReplacer] studio: public videos %lu (http %ld) subs=%@ videos=%@", (unsigned long)[vids count], (long)wc, gTRStSubs, gTRStVideoCount);
        // Studio's own list has exact counts, privacy and likes
        NSDictionary *sb = @{ @"filter": @{ @"and": @{ @"operands": @[ @{ @"channelIdIs": @{ @"value": gTRMyChannel } }, @{ @"videoOriginIs": @{ @"value": @"VIDEO_ORIGIN_UPLOAD" } } ] } },
                              @"order": @"VIDEO_ORDER_DISPLAY_TIME_DESC", @"pageSize": @(max),
                              @"mask": @{ @"channelId": @YES, @"videoId": @YES, @"lengthSeconds": @YES, @"privacy": @YES, @"title": @YES, @"timeCreatedSeconds": @YES,
                                          @"metrics": @{ @"all": @YES }, @"thumbnailDetails": @{ @"all": @YES } } };
        TRPostStudio(@"creator/list_creator_videos", sb, ^(NSDictionary *sj, NSInteger sc2, NSError *se) {
            NSArray *sv = [sj[@"videos"] isKindOfClass:[NSArray class]] ? sj[@"videos"] : nil;
            if (sc2 >= 400 || ![sv count]) { NSLog(@"[TubeReplacer] studio: list_creator_videos unavailable (http %ld), using the public list", (long)sc2); cb(vids); return; }
            NSMutableArray *out = [NSMutableArray array];
            for (NSDictionary *v in sv) {
                if (![v[@"videoId"] length]) continue;
                NSDictionary *m = [v[@"metrics"] isKindOfClass:[NSDictionary class]] ? v[@"metrics"] : @{};
                NSString *pv = [v[@"privacy"] description] ?: @"";
                int priv = [pv rangeOfString:@"UNLISTED"].location != NSNotFound ? 2 : ([pv rangeOfString:@"PRIVATE"].location != NSNotFound ? 3 : 1);
                NSArray *th = TRDig(v, @[@"thumbnailDetails", @"thumbnails"]);
                NSMutableDictionary *o = [NSMutableDictionary dictionaryWithDictionary:@{ @"id": v[@"videoId"], @"title": v[@"title"] ?: @"",
                    @"thumbs": [th isKindOfClass:[NSArray class]] ? th : @[], @"len": TRStDuration([v[@"lengthSeconds"] longLongValue]),
                    @"views": @([(m[@"viewCount"] ?: TRDig(v, @[@"publicMetrics", @"viewCount"]) ?: TRDig(v, @[@"metrics", @"views"])) doubleValue]), @"privacy": @(priv) }];
                if ([v[@"timeCreatedSeconds"] doubleValue] > 0) o[@"created"] = @([v[@"timeCreatedSeconds"] doubleValue]);
                if (m[@"commentCount"]) o[@"comments"] = @([m[@"commentCount"] doubleValue]);
                if (m[@"likeCount"]) o[@"likes"] = @([m[@"likeCount"] doubleValue]);
                if (m[@"dislikeCount"]) o[@"dislikes"] = @([m[@"dislikeCount"] doubleValue]);
                [out addObject:o];
            }
            // Studio's metrics can come back empty (every video "No views"): take the public list's counts for those
            NSMutableDictionary *pub = [NSMutableDictionary dictionary];
            for (NSDictionary *pv in vids) if ([pv[@"views"] doubleValue] > 0) pub[pv[@"id"]] = pv[@"views"];
            NSUInteger filled = 0, zero = 0;
            for (NSMutableDictionary *o in out) {
                if ([o[@"views"] doubleValue] > 0) continue;
                zero++;
                if (pub[o[@"id"]]) { o[@"views"] = pub[o[@"id"]]; filled++; }
            }
            NSLog(@"[TubeReplacer] studio: list_creator_videos -> %lu videos (%lu without views, %lu filled from the public list)", (unsigned long)[out count], (unsigned long)zero, (unsigned long)filled);
            cb([out count] ? out : vids);
        });
    });
}


// Per-video numbers from the watch page when the lists carry none (the public Videos tab has rough counts at best).
static NSMutableDictionary *gTRStStatCache = nil; // videoId -> {views,likes,comments,t}
static NSString *TRStRegex(NSString *s, NSString *pat) {
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, [s length])];
    return (m && [m numberOfRanges] > 1) ? [s substringWithRange:[m rangeAtIndex:1]] : nil;
}
static void TRStVideoStats(NSString *vid, void (^cb)(NSDictionary *st)) {
    @synchronized ([NSNumber class]) {
        NSDictionary *c = gTRStStatCache[vid];
        if (c && [[NSDate date] timeIntervalSince1970] - [c[@"t"] doubleValue] < 600) { cb(c); return; }
    }
    TRPostInnerTube(@"next", @{ @"videoId": vid }, ^(NSDictionary *nj, NSInteger nc, NSError *ne) {
        NSMutableDictionary *st = [NSMutableDictionary dictionary];
        if (nj && nc < 400) {
            NSData *jd = [NSJSONSerialization dataWithJSONObject:nj options:0 error:nil];
            NSString *js = jd ? [[[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] autorelease] : @"";
            NSString *v = TRStRegex(js, @"\"originalViewCount\":\"(\\d+)\"");
            double views = v ? [v doubleValue] : 0;
            if (!views) { NSString *t = TRStRegex(js, @"\"videoViewCountRenderer\":\\{\"viewCount\":\\{\"simpleText\":\"([^\"]+)\""); views = TRStNumber(t); }
            NSString *l = TRStRegex(js, @"along with ([\\d,\\.KMB]+) other") ?: TRStRegex(js, @"\"likeCountIfIndifferent\":\\{\"content\":\"([^\"]+)\"") ?: TRStRegex(js, @"\"likeCountIfLiked\":\\{\"content\":\"([^\"]+)\"");
            NSString *cm = TRStRegex(js, @"\"commentsEntryPointHeaderRenderer\":\\{[^\\}]*?\"commentCount\":\\{\"simpleText\":\"([^\"]+)\"") ?: TRStRegex(js, @"\"commentCount\":\\{\"simpleText\":\"([^\"]+)\"");
            st[@"views"] = @(views); if (l) st[@"likes"] = @(TRStNumber(l)); if (cm) st[@"comments"] = @(TRStNumber(cm));
            NSLog(@"[TubeReplacer] studio stats %@: views=%@ likes=%@ comments=%@", vid, v ?: @"?", l ?: @"?", cm ?: @"?");
        }
        st[@"t"] = @([[NSDate date] timeIntervalSince1970]);
        @synchronized ([NSNumber class]) { if (!gTRStStatCache) gTRStStatCache = [[NSMutableDictionary alloc] init]; gTRStStatCache[vid] = st; }
        cb(st);
    });
}
static void TRStVideos(NSUInteger max, void (^cb)(NSArray *vids)) {
    TRStVideosRaw(max, ^(NSArray *raw) {
        NSMutableArray *vids = [NSMutableArray array];
        for (NSDictionary *v in raw) [vids addObject:[NSMutableDictionary dictionaryWithDictionary:v]];
        NSUInteger n = MIN((NSUInteger)15, [vids count]), need = 0;
        for (NSUInteger i = 0; i < n; i++) if (![vids[i][@"views"] doubleValue] || !vids[i][@"likes"]) need++;
        if (!need) { cb(vids); return; }
        dispatch_group_t g = dispatch_group_create();
        for (NSUInteger i = 0; i < n; i++) {
            NSMutableDictionary *v = vids[i];
            if ([v[@"views"] doubleValue] && v[@"likes"]) continue;
            dispatch_group_enter(g);
            TRStVideoStats(v[@"id"], ^(NSDictionary *st) {
                @synchronized (v) {
                    if (![v[@"views"] doubleValue] && [st[@"views"] doubleValue]) v[@"views"] = st[@"views"];
                    if (!v[@"likes"] && st[@"likes"]) v[@"likes"] = st[@"likes"];
                    if (!v[@"comments"] && st[@"comments"]) v[@"comments"] = st[@"comments"];
                }
                dispatch_group_leave(g);
            });
        }
        dispatch_group_notify(g, dispatch_get_global_queue(0, 0), ^{ dispatch_release(g); cb(vids); });
    });
}

// Recent comments of the given videos (top comments of each), newest videos first.
static NSString *TRStCommentToken(NSDictionary *nj) {
    NSMutableArray *secs = [NSMutableArray array]; TRCollectAll(nj, @"itemSectionRenderer", secs, 0);
    for (NSDictionary *s in secs) {
        if (![s[@"sectionIdentifier"] isEqual:@"comment-item-section"]) continue;
        for (id it in ([s[@"contents"] isKindOfClass:[NSArray class]] ? s[@"contents"] : @[])) { NSString *t = TRContinuationToken(it); if ([t length]) return t; }
    }
    NSMutableArray *panels = [NSMutableArray array]; TRCollectAll(nj, @"engagementPanelSectionListRenderer", panels, 0);
    for (NSDictionary *p in panels) {
        if ([[p[@"panelIdentifier"] description] rangeOfString:@"comments"].location == NSNotFound) continue;
        NSMutableArray *cis = [NSMutableArray array]; TRCollectAll(p, @"continuationItemRenderer", cis, 0);
        for (NSDictionary *ci in cis) { NSString *t = TRContinuationToken(@{ @"continuationItemRenderer": ci }); if ([t length]) return t; }
    }
    return nil;
}
static void TRStComments(NSArray *vids, NSUInteger videoLimit, NSUInteger perVideo, void (^cb)(NSArray *threads)) {
    NSUInteger n = MIN(videoLimit, [vids count]);
    if (!n) { cb(@[]); return; }
    NSMutableArray *slots = [NSMutableArray array]; for (NSUInteger i = 0; i < n; i++) [slots addObject:@[]];
    NSLock *lock = [[NSLock alloc] init];
    dispatch_group_t g = dispatch_group_create();
    for (NSUInteger i = 0; i < n; i++) {
        NSDictionary *v = vids[i];
        dispatch_group_enter(g);
        TRPostInnerTube(@"next", @{ @"videoId": v[@"id"] }, ^(NSDictionary *nj, NSInteger nc, NSError *ne) {
            NSString *tok = (nj && nc < 400) ? TRStCommentToken(nj) : nil;
            if (![tok length]) { dispatch_group_leave(g); return; }
            TRPostInnerTube(@"next", @{ @"continuation": tok }, ^(NSDictionary *cj, NSInteger cc, NSError *ce) {
                NSMutableArray *mine = [NSMutableArray array];
                if (cj && cc < 400) {
                    NSString *next = nil;
                    for (NSDictionary *th in TRCommentThreadsIn(cj, &next)) {
                        NSMutableDictionary *t = [[th[@"commentThreadRenderer"] mutableCopy] autorelease];
                        if (![t isKindOfClass:[NSMutableDictionary class]]) continue;
                        [t removeObjectForKey:@"replies"]; [t removeObjectForKey:@"totalRepliesCountLabel"];
                        t[@"commentTargetTitle"] = TRSt(v[@"title"]);
                        [mine addObject:@{ @"commentThreadRenderer": t }];
                        if ([mine count] >= perVideo) break;
                    }
                }
                [lock lock]; slots[i] = mine; [lock unlock];
                dispatch_group_leave(g);
            });
        });
    }
    dispatch_group_notify(g, dispatch_get_global_queue(0, 0), ^{
        NSMutableArray *all = [NSMutableArray array];
        [lock lock]; for (NSArray *s in slots) [all addObjectsFromArray:s]; [lock unlock];
        NSLog(@"[TubeReplacer] studio: %lu comments from %lu videos", (unsigned long)[all count], (unsigned long)n);
        dispatch_release(g); [lock release];
        cb(all);
    });
}

static void TRStBrowse(NSDictionary *body, Class respClass, id parser, NSString *endpoint, void (^completion)(id result, NSError *error)) {
    NSString *bid = [body[@"browseId"] description];
    NSString *params = [[body[@"params"] description] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: [body[@"params"] description];
    NSLog(@"[TubeReplacer] studio browse %@ params=%@", bid, params);
    TRWaitIdentity();
    void (^finish)(NSDictionary *, NSArray *) = ^(NSDictionary *header, NSArray *sections) {
        NSMutableDictionary *out = [NSMutableDictionary dictionaryWithObject:@{ @"sectionListRenderer": @{ @"contents": sections } } forKey:@"contents"];
        if (header) out[@"header"] = header;
        NSError *pe = nil; id res = TRParseJSONInto(out, respClass, parser, endpoint, &pe);
        NSLog(@"[TubeReplacer] studio browse %@: parse=%@ err=%@", bid, res ? @"ok" : @"nil", pe);
        completion(res, pe);
    };
    NSArray *(^firstN)(NSArray *, NSUInteger) = ^NSArray *(NSArray *a, NSUInteger n) { return [a subarrayWithRange:NSMakeRange(0, MIN(n, [a count]))]; };
    NSArray *(^entries)(NSArray *) = ^NSArray *(NSArray *vs) { NSMutableArray *e = [NSMutableArray array]; for (NSDictionary *v in vs) [e addObject:TRStEntry(v)]; return e; };
    NSArray *(^channelStats)(NSArray *) = ^NSArray *(NSArray *vs) {
        double sum = 0; for (NSDictionary *v in vs) sum += [v[@"views"] doubleValue];
        NSMutableArray *p = [NSMutableArray array];
        [p addObject:@[ @"Subscribers", gTRStSubs ?: @"–" ]];
        if ([gTRStVideoCount length]) [p addObject:@[ @"Videos", gTRStVideoCount ]];
        [p addObject:@[ @"Views on recent videos", TRStFmt(sum) ]];
        return p;
    };
    if ([bid isEqualToString:@"FEvideo_detail"]) {
        NSString *vid = nil;
        if ([params length] == 11) vid = params;
        else { // the id may be wrapped in a protobuf blob (0x0a, len, id)
            NSString *e2 = [[params stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
            while ([e2 length] % 4) e2 = [e2 stringByAppendingString:@"="];
            NSData *d2 = [NSData dataWithBase64EncodedString:e2];
            if ([d2 length] > 12) { const uint8_t *b = [d2 bytes]; if (b[0] == 0x0a && b[1] == 11) vid = [[[NSString alloc] initWithBytes:b + 2 length:11 encoding:NSUTF8StringEncoding] autorelease]; }
        }
        TRStVideos(50, ^(NSArray *vs) {
            NSDictionary *v = nil;
            for (NSDictionary *x in vs) if ([x[@"id"] isEqualToString:vid]) { v = x; break; }
            if (!v && [vid length]) v = @{ @"id": vid, @"title": @"", @"thumbs": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid], @"width": @480, @"height": @360 } ], @"views": @0, @"privacy": @1 };
            if (!v) { finish(nil, @[ TRStWidget(@"Video", nil, @[ TRStMsg(@"This video could not be found.") ], nil) ]); return; }
            TRStComments(@[ v ], 1, 12, ^(NSArray *threads) {
                NSDictionary *e = TRStEntry(v)[@"videoListEntryRenderer"];
                NSDictionary *hdr = @{ @"creatorVideoDetailHeaderRenderer": @{ @"videoId": v[@"id"], @"videoTitle": TRSt(v[@"title"]),
                    @"videoThumbnail": e[@"thumbnail"] ?: @{}, @"privacy": e[@"privacy"], @"metrics": e[@"metrics"],
                    @"editVideoLabel": TRSt(@"Edit"), @"shareVideoLabel": TRSt(@"Share"), @"playVideoLabel": TRSt(@"Play") } };
                NSMutableArray *stats = [NSMutableArray arrayWithObject:@[ @"Views", TRStFmt([v[@"views"] doubleValue]) ]];
                if (v[@"likes"]) [stats addObject:@[ @"Likes", TRStFmt([v[@"likes"] doubleValue]) ]];
                if (v[@"comments"]) [stats addObject:@[ @"Comments", TRStFmt([v[@"comments"] doubleValue]) ]];
                finish(hdr, @[ TRStWidget(@"Analytics", @"All time", @[ TRStStats(stats) ], nil),
                               TRStWidget(@"Comments", nil, [threads count] ? threads : @[ TRStMsg(@"No comments yet.") ], nil) ]);
            });
        });
        return;
    }
    if ([bid isEqualToString:@"FEdashboard"]) {
        TRStVideos(30, ^(NSArray *vs) {
            TRStComments(vs, 4, 2, ^(NSArray *threads) {
                finish(nil, @[ TRStWidget(@"Analytics", @"Channel overview", @[ TRStStats(channelStats(vs)) ], TRStBrowseEp(@"FEanalytics", @"wgECEAI%3D")),
                               TRStWidget(@"Videos", nil, [vs count] ? entries(firstN(vs, 3)) : @[ TRStMsg(@"No videos to show.") ], TRStBrowseEp(@"FEvideo_manager", nil)),
                               TRStWidget(@"Comments", nil, [threads count] ? firstN(threads, 4) : @[ TRStMsg(@"No recent comments.") ], TRStBrowseEp(@"FEcomments", nil)) ]);
            });
        });
        return;
    }
    if ([bid isEqualToString:@"FEvideo_manager"]) {
        TRStVideos(50, ^(NSArray *vs) {
            finish(nil, @[ @{ @"itemSectionRenderer": @{ @"contents": [vs count] ? entries(vs) : @[ TRStMsg(@"No videos to show.") ] } } ]);
        });
        return;
    }
    if ([bid isEqualToString:@"FEcomments"]) {
        TRStVideos(30, ^(NSArray *vs) {
            TRStComments(vs, 10, 5, ^(NSArray *threads) {
                finish(nil, @[ @{ @"commentSectionRenderer": @{ @"itemsArray": [threads count] ? threads : @[ TRStMsg(@"No comments yet.") ] } } ]);
            });
        });
        return;
    }
    if ([bid isEqualToString:@"FEanalytics"]) {
        int sel = [params isEqualToString:@"tr_discovery"] ? 1 : ([params isEqualToString:@"tr_audience"] ? 2 : 0);
        NSArray *names = @[ @"Overview", @"Discovery", @"Audience" ], *keys = @[ @"tr_overview", @"tr_discovery", @"tr_audience" ];
        NSMutableArray *tabs = [NSMutableArray array];
        for (int i = 0; i < 3; i++) {
            NSDictionary *t = @{ @"title": names[i], @"selected": @(i == sel), @"endpoint": TRStBrowseEp(@"FEanalytics", keys[i]) };
            NSMutableDictionary *both = [NSMutableDictionary dictionaryWithDictionary:t];
            both[@"tabRenderer"] = t; // whichever wrapper the app's tab list uses
            [tabs addObject:both];
        }
        NSDictionary *hdr = @{ @"feedTabbedHeaderRenderer": @{ @"title": TRSt(@"Analytics"), @"filterTabs": tabs } };
        if (sel != 0) { finish(hdr, @[ TRStWidget(names[sel], nil, @[ TRStMsg(@"Detailed reports aren't available in this version.") ], nil) ]); return; }
        TRStVideos(30, ^(NSArray *vs) {
            NSArray *top = [vs sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"views"] compare:a[@"views"]]; }];
            finish(hdr, @[ TRStWidget(@"Channel", @"Totals", @[ TRStStats(channelStats(vs)) ], nil),
                           TRStWidget(@"Top videos", @"Most viewed of the latest uploads", [top count] ? entries(firstN(top, 5)) : @[ TRStMsg(@"No videos to show.") ], TRStBrowseEp(@"FEvideo_manager", nil)) ]);
        });
        return;
    }
    finish(nil, @[ TRStWidget(@"Nothing here yet", nil, @[ TRStMsg(@"This page isn't available in this version.") ], nil) ]);
}


#pragma mark - YouTube Music
// Music 1.10 speaks the YouTube 10.x protocol but draws music renderers: its home is a tabbed page ("default"), songs are
// musicList/Narrow/WideVideoRenderer rows on a dark background (the plain compact* renderers get the white YouTube cells),
// and its watch page is a "Playing now" / "Explore" pair of tabs around a musicWatchMetadataRenderer.
// Gaming lays shelves out as rails: a horizontalListRenderer of grid cards (a vertical list of compact rows draws only the header)
static NSDictionary *TRGamingShelves(NSDictionary *norm) {
    @try {
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        id mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        if (!mn) return norm;
        NSMutableArray *shelves = [NSMutableArray array];
        TRCollectKey(mn, @"shelfRenderer", shelves, 0);
        int n = 0;
        for (id sh in shelves) {
            if (![sh isKindOfClass:[NSMutableDictionary class]]) continue;
            NSMutableDictionary *content = sh[@"content"];
            NSMutableDictionary *vl = [content isKindOfClass:[NSMutableDictionary class]] ? content[@"verticalListRenderer"] : nil;
            if (![vl isKindOfClass:[NSMutableDictionary class]]) continue;
            NSMutableArray *items = [NSMutableArray array];
            for (id it in ([vl[@"items"] isKindOfClass:[NSArray class]] ? vl[@"items"] : @[])) {
                NSDictionary *cv = [it isKindOfClass:[NSDictionary class]] ? it[@"compactVideoRenderer"] : nil;
                if (cv) {
                    NSMutableDictionary *gv = TRHCard(cv);
                    NSString *vc = [TRTextOf(gv[@"viewCountText"]) lowercaseString] ?: @"";
                    if ([vc rangeOfString:@"watching"].location != NSNotFound) gv[@"badges"] = @[ @{ @"liveBadge": @{ @"label": TRSimpleText(@"LIVE") } } ];
                    [items addObject:@{ @"gridVideoRenderer": gv }];
                }
                else if ([it isKindOfClass:[NSDictionary class]] && it[@"compactPlaylistRenderer"]) { /* no grid form needed: skip */ }
                else if (it) [items addObject:it];
            }
            if (![items count]) continue;
            [content removeObjectForKey:@"verticalListRenderer"];
            content[@"horizontalListRenderer"] = @{ @"items": items };
            n++;
        }
        NSLog(@"[TubeReplacer] bridge gaming: %d shelf(s) -> rails", n);
        return mn;
    } @catch (NSException *e) { return norm; }
}


// everything Gaming's browse pages need on top of the normalized response: its own header renderers, the hero carousel,
// the Games / Home / Channels tabs and the channel page's header and tabs
static NSDictionary *TRGamingBrowse(NSDictionary *norm0, NSDictionary *body, BOOL gTRGamingHome) {
    @try {
        if ([body[@"continuation"] length]) return norm0;
        NSDictionary *norm = TRGamingShelves(norm0);
        NSMutableDictionary *gm = [[norm mutableCopy] autorelease];
        NSDictionary *oh = gm[@"header"];
        BOOL own = NO; for (NSString *k in ([oh isKindOfClass:[NSDictionary class]] ? [oh allKeys] : @[])) if ([k hasPrefix:@"gaming"]) own = YES;
        NSMutableArray *gvids = [NSMutableArray array];
        if (gTRGamingHome) TRCollectKey(gm, @"gridVideoRenderer", gvids, 0);
        NSMutableArray *heroes = [NSMutableArray array];
        for (NSDictionary *gv in gvids) {
            if (![gv isKindOfClass:[NSDictionary class]] || ![gv[@"videoId"] length] || [heroes count] >= 5) continue;
            NSMutableDictionary *md = [NSMutableDictionary dictionary];
            if (gv[@"title"]) md[@"title"] = gv[@"title"];
            if (gv[@"shortBylineText"]) md[@"shortBylineText"] = gv[@"shortBylineText"];
            if (gv[@"channelThumbnail"]) md[@"channelThumbnail"] = gv[@"channelThumbnail"];
            if (gv[@"viewCountText"]) md[@"viewCountText"] = gv[@"viewCountText"];
            NSMutableDictionary *ip = [NSMutableDictionary dictionary];
            ip[@"videoId"] = gv[@"videoId"];
            ip[@"thumbnail"] = @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/maxresdefault.jpg", gv[@"videoId"]], @"width": @1280, @"height": @720 },
                                                      @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", gv[@"videoId"]], @"width": @320, @"height": @180 } ] };
            if (gv[@"lengthText"]) ip[@"lengthText"] = gv[@"lengthText"];
            NSDictionary *wep = @{ @"watchEndpoint": @{ @"videoId": gv[@"videoId"] } };
            ip[@"navigationEndpoint"] = gv[@"navigationEndpoint"] ?: wep;
            ip[@"inlinePlaybackEndpoint"] = wep; // plays the video in the carousel
            ip[@"metadataRenderer"] = @{ @"inlinePlaybackMetadataRenderer": md };
            [heroes addObject:@{ @"inlinePlaybackRenderer": ip }];
        }
        NSDictionary *sl = TRDig(gm, @[@"contents", @"sectionListRenderer"]);
        if (gTRGamingHome && [sl isKindOfClass:[NSDictionary class]] && TRIsPad()) {
            NSMutableDictionary *firstShelf = nil;
            for (id sec in ([sl[@"contents"] isKindOfClass:[NSArray class]] ? sl[@"contents"] : @[])) if ([sec isKindOfClass:[NSDictionary class]] && sec[@"shelfRenderer"]) { firstShelf = sec[@"shelfRenderer"]; break; }
            if ([firstShelf isKindOfClass:[NSMutableDictionary class]]) { firstShelf[@"title"] = TRSimpleText(@"My channels"); firstShelf[@"subtitle"] = TRSimpleText(@"The latest from creators you like"); }
            NSMutableArray *games = [NSMutableArray array];
            // portrait box art from the Steam CDN (library capsules, 600x900)
            NSArray *glist = @[ @[@"Counter-Strike 2", @"Shooter", @"730"], @[@"Dota 2", @"MOBA", @"570"], @[@"Grand Theft Auto V", @"Action", @"271590"], @[@"Apex Legends", @"Battle royale", @"1172470"],
                                @[@"PUBG: BATTLEGROUNDS", @"Battle royale", @"578080"], @[@"Rust", @"Survival", @"252490"], @[@"Terraria", @"Sandbox", @"105600"], @[@"Elden Ring", @"Action RPG", @"1245620"],
                                @[@"Rainbow Six Siege", @"Shooter", @"359550"], @[@"Rocket League", @"Sports", @"252950"] ];
            for (NSArray *g in glist) {
                NSDictionary *cg = @{ @"title": TRSimpleText(g[0]), @"genre": TRSimpleText(g[1]), @"hasOfficialBoxArt": @YES,
                    @"thumbnail": @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://cdn.cloudflare.steamstatic.com/steam/apps/%@/library_600x900.jpg", g[2]], @"width": @600, @"height": @900 } ] },
                    @"navigationEndpoint": @{ @"searchEndpoint": @{ @"query": g[0] } } };
                [games addObject:@{ @"compactGameRenderer": cg }];
            }
            NSMutableArray *subItems = [NSMutableArray array];
            for (NSDictionary *v in (gTRShelfSubs ?: @[])) if ([v isKindOfClass:[NSDictionary class]] && [subItems count] < 12) {
                NSMutableDictionary *gv = TRHCard(v);
                NSString *vc = [TRTextOf(gv[@"viewCountText"]) lowercaseString] ?: @"";
                if ([vc rangeOfString:@"watching"].location != NSNotFound) gv[@"badges"] = @[ @{ @"liveBadge": @{ @"label": TRSimpleText(@"LIVE") } } ];
                [subItems addObject:@{ @"gridVideoRenderer": gv }];
            }
            NSDictionary *gamesTab = @{ @"softTabRenderer": @{ @"title": @"Games", @"tabIdentifier": @"FEgaming_collection", @"content": @{ @"sectionListRenderer": @{ @"contents": @[
                @{ @"itemSectionRenderer": @{ @"contents": games } } ] } } } };
            NSDictionary *chTab = @{ @"softTabRenderer": @{ @"title": @"Channels", @"tabIdentifier": @"FEgaming_channels", @"content": @{ @"sectionListRenderer": @{ @"contents": [subItems count] ? @[
                @{ @"shelfRenderer": @{ @"title": TRSimpleText(@"My channels"), @"subtitle": TRSimpleText(@"The latest from creators you like"), @"content": @{ @"horizontalListRenderer": @{ @"items": subItems } } } } ] : @[] } } } };
            NSDictionary *homeTab = @{ @"softTabRenderer": @{ @"title": @"Home", @"selected": @YES, @"tabIdentifier": @"FEgaming_home", @"content": @{ @"sectionListRenderer": sl } } };
            gm[@"contents"] = @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": @[ gamesTab, homeTab, chTab ] } };
            NSLog(@"[TubeReplacer] bridge gaming: home in 3 soft tabs, %lu hero(es), %lu video(s)", (unsigned long)[heroes count], (unsigned long)[gvids count]);
        }
        NSDictionary *c4 = [oh isKindOfClass:[NSDictionary class]] ? oh[@"c4TabbedHeaderRenderer"] : nil;
        if (!own && [c4 isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *ch = [NSMutableDictionary dictionary];
            ch[@"title"] = TRSimpleText([c4[@"title"] isKindOfClass:[NSString class]] ? c4[@"title"] : (TRTextOf(c4[@"title"]) ?: @""));
            if (c4[@"avatar"]) ch[@"avatar"] = c4[@"avatar"];
            if (c4[@"subscriberCountText"]) ch[@"subscriberCountText"] = c4[@"subscriberCountText"];
            id bn = c4[@"mobileBanner"] ?: c4[@"banner"] ?: c4[@"tvBanner"];
            if (bn) { ch[@"bannerFull"] = bn; ch[@"bannerArt"] = bn; }
            id sb = c4[@"subscribeButton"];
            if ([sb isKindOfClass:[NSDictionary class]] && sb[@"subscribeButtonRenderer"]) ch[@"subscribeButton"] = @{ @"subscribeButtonRenderer": sb[@"subscribeButtonRenderer"] };
            gm[@"header"] = @{ @"gamingChannelHeaderRenderer": ch };
            NSArray *ctabs = TRDig(gm, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]);
            if ([ctabs isKindOfClass:[NSArray class]]) {
                NSMutableArray *soft = [NSMutableArray array];
                for (id t in ctabs) {
                    NSDictionary *tr = [t isKindOfClass:[NSDictionary class]] ? t[@"tabRenderer"] : nil;
                    if (![tr isKindOfClass:[NSDictionary class]]) continue;
                    NSMutableDictionary *st = [NSMutableDictionary dictionary];
                    st[@"title"] = tr[@"title"] ?: @"";
                    if (tr[@"selected"]) st[@"selected"] = tr[@"selected"];
                    // only what Gaming's cells can draw (videos, shelves); a tab with nothing left is dropped, since the app cannot lay out an empty one
                    NSMutableArray *keep = [NSMutableArray array];
                    NSArray *secs = TRDig(tr, @[@"content", @"sectionListRenderer", @"contents"]);
                    for (id sec in ([secs isKindOfClass:[NSArray class]] ? secs : @[])) {
                        if (![sec isKindOfClass:[NSDictionary class]]) continue;
                        if (sec[@"shelfRenderer"]) { [keep addObject:sec]; continue; }
                        NSArray *its = TRDig(sec, @[@"itemSectionRenderer", @"contents"]);
                        NSMutableArray *ok = [NSMutableArray array];
                        for (id it in ([its isKindOfClass:[NSArray class]] ? its : @[])) if ([it isKindOfClass:[NSDictionary class]] && (it[@"compactVideoRenderer"] || it[@"gridVideoRenderer"])) [ok addObject:it];
                        if ([ok count]) [keep addObject:@{ @"itemSectionRenderer": @{ @"contents": ok } }];
                    }
                    if (![keep count]) continue;
                    st[@"content"] = @{ @"sectionListRenderer": @{ @"contents": keep } };
                    st[@"tabIdentifier"] = [[tr[@"title"] description] lowercaseString] ?: @"";
                    [soft addObject:@{ @"softTabRenderer": st }];
                }
                BOOL anySel = NO; for (id t in soft) if ([t[@"softTabRenderer"][@"selected"] boolValue]) anySel = YES;
                if (!anySel && [soft count]) { NSMutableDictionary *f = [[soft[0][@"softTabRenderer"] mutableCopy] autorelease]; f[@"selected"] = @YES; soft[0] = @{ @"softTabRenderer": f }; }
                if ([soft count]) gm[@"contents"] = @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": soft } };
            }
            NSLog(@"[TubeReplacer] bridge gaming: channel header converted");
            own = YES;
        }
        if (!own) {
            [gm removeObjectForKey:@"header"];
            if (gTRGamingHome) {
                NSMutableDictionary *hdr = [NSMutableDictionary dictionary];
                if ([gTRProfilePhoto length]) hdr[@"accountPhoto"] = @{ @"thumbnails": @[ @{ @"url": gTRProfilePhoto, @"width": @96, @"height": @96 } ] };
                if ([heroes count]) hdr[@"heroHeaderRenderers"] = heroes;
                gm[@"header"] = @{ @"gamingHomeHeaderRenderer": hdr };
            }
            NSLog(@"[TubeReplacer] bridge gaming: header %@ -> %@", [oh isKindOfClass:[NSDictionary class]] ? [oh allKeys] : @"none", gTRGamingHome ? @"gamingHomeHeaderRenderer" : @"none");
        }
        return gm;
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge gaming: browse failed %@", e); return norm0; }
}

// Live chat for Gaming's watch page: a snapshot of the latest messages (web live_chat/get_live_chat), shown as a "Chat" tab of comment cells
static NSString *TRFindLiveChatToken(id n, int depth) {
    if (depth > 14) return nil;
    if ([n isKindOfClass:[NSDictionary class]]) {
        NSDictionary *lc = n[@"liveChatRenderer"];
        if ([lc isKindOfClass:[NSDictionary class]]) {
            for (id c in ([lc[@"continuations"] isKindOfClass:[NSArray class]] ? lc[@"continuations"] : @[])) {
                NSString *t = TRDig(c, @[@"reloadContinuationData", @"continuation"]) ?: TRDig(c, @[@"timedContinuationData", @"continuation"]);
                if ([t isKindOfClass:[NSString class]] && [t length]) return t;
            }
        }
        for (id k in n) { NSString *r = TRFindLiveChatToken(n[k], depth + 1); if (r) return r; }
    } else if ([n isKindOfClass:[NSArray class]]) {
        for (id v in n) { NSString *r = TRFindLiveChatToken(v, depth + 1); if (r) return r; }
    }
    return nil;
}
static void TRFetchLiveChat(NSString *token, void (^done)(NSArray *threads)) {
    TRPostInnerTube(@"live_chat/get_live_chat", @{ @"continuation": token }, ^(NSDictionary *cj, NSInteger cc, NSError *ce) {
        NSMutableArray *threads = [NSMutableArray array];
        @try {
            NSMutableArray *msgs = [NSMutableArray array];
            if (cj) TRCollectKey(cj, @"liveChatTextMessageRenderer", msgs, 0);
            for (NSDictionary *m in msgs) {
                if (![m isKindOfClass:[NSDictionary class]]) continue;
                NSString *text = TRTextOf(m[@"message"]) ?: @"";
                if (![text length]) continue;
                NSMutableDictionary *cr = [NSMutableDictionary dictionary];
                cr[@"commentId"] = m[@"id"] ?: [NSString stringWithFormat:@"chat%lu", (unsigned long)[threads count]];
                cr[@"authorText"] = TRSimpleText(TRTextOf(m[@"authorName"]) ?: @"");
                if (m[@"authorPhoto"]) cr[@"authorThumbnail"] = m[@"authorPhoto"];
                cr[@"contentText"] = TRSimpleText(text);
                if (m[@"timestampText"]) cr[@"publishedTimeText"] = TRSimpleText(TRTextOf(m[@"timestampText"]) ?: @"");
                [threads addObject:@{ @"commentThreadRenderer": @{ @"comment": @{ @"commentRenderer": cr } } }];
            }
            NSLog(@"[TubeReplacer] bridge gaming chat: http=%ld %lu message(s)", (long)cc, (unsigned long)[threads count]);
        } @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge gaming chat failed %@", e); }
        done(threads);
    });
}
static NSDictionary *TRGamingAddChatTab(NSDictionary *norm, NSArray *threads) {
    @try {
        if (![threads count]) return norm;
        NSMutableDictionary *m = [[norm mutableCopy] autorelease];
        NSMutableDictionary *c = [[m[@"contents"] mutableCopy] autorelease];
        NSMutableDictionary *sc = [[c[@"singleColumnWatchNextResults"] mutableCopy] autorelease];
        NSMutableDictionary *rs = [[sc[@"results"] mutableCopy] autorelease];
        NSMutableArray *tabs = [[rs[@"watchNextTabbedResultsRenderer"][@"tabs"] mutableCopy] autorelease];
        [tabs insertObject:@{ @"tabRenderer": @{ @"title": @"Chat", @"content": @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"commentSectionRenderer": @{ @"itemsArray": threads } } ] } } } } atIndex:1 <= [tabs count] ? 1 : 0];
        rs[@"watchNextTabbedResultsRenderer"] = @{ @"tabs": tabs };
        sc[@"results"] = rs; c[@"singleColumnWatchNextResults"] = sc; m[@"contents"] = c;
        return m;
    } @catch (NSException *e) { return norm; }
}
static BOOL TRIsGamingApp(void) { return [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.youtubegaming"]; }
static BOOL TRIsMusicApp(void) { return [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.youtubemusic"]; }

// ---- YouTube TV (com.google.ios.youtubeunplugged): its own feeds are gone, so it shows the regular recommendations in its own shelf / card renderers ----
static BOOL TRIsTVApp(void) { return [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.youtubeunplugged"]; }
static NSDictionary *TRTVVideo(NSDictionary *vr) {
    NSString *vid = [vr[@"videoId"] description];
    if (![vid length]) vid = TRDig(vr, @[@"navigationEndpoint", @"watchEndpoint", @"videoId"]);
    if (![vid length]) return nil;
    NSMutableDictionary *o = [NSMutableDictionary dictionary];
    id th = vr[@"thumbnail"];
    if ([th isKindOfClass:[NSDictionary class]]) o[@"thumbnail"] = th;
    NSString *title = TRTextOf(vr[@"title"]);
    o[@"title"] = TRSimpleText([title length] ? title : @"Video");
    NSString *owner = TRTextOf(vr[@"shortBylineText"]); if (![owner length]) owner = TRTextOf(vr[@"longBylineText"]); if (![owner length]) owner = TRTextOf(vr[@"ownerText"]);
    NSString *views = TRTextOf(vr[@"shortViewCountText"]); if (![views length]) views = TRTextOf(vr[@"viewCountText"]);
    NSString *when = TRTextOf(vr[@"publishedTimeText"]);
    NSMutableArray *meta = [NSMutableArray array];
    if ([views length]) [meta addObject:views]; if ([when length]) [meta addObject:when];
    if ([owner length]) o[@"primaryText"] = TRSimpleText(owner);
    if ([meta count]) o[@"secondaryText"] = TRSimpleText([meta componentsJoinedByString:@" • "]);
    NSString *dur = TRTextOf(vr[@"lengthText"]);
    if (![dur length]) for (id ov in ([vr[@"thumbnailOverlays"] isKindOfClass:[NSArray class]] ? vr[@"thumbnailOverlays"] : @[])) {
        NSString *t = [ov isKindOfClass:[NSDictionary class]] ? TRTextOf(TRDig(ov, @[@"thumbnailOverlayTimeStatusRenderer", @"text"])) : nil;
        if ([t length]) { dur = t; break; }
    }
    if ([dur length]) o[@"duration"] = TRSimpleText(dur);
    id nav = vr[@"navigationEndpoint"];
    o[@"navigationEndpoint"] = [nav isKindOfClass:[NSDictionary class]] ? nav : @{ @"watchEndpoint": @{ @"videoId": vid } };
    return @{ @"unpluggedGridVideoRenderer": o };
}
static NSMutableArray *TRTVItemsOf(id node, int depth) { // every video renderer below node, in order
    NSMutableArray *out = [NSMutableArray array];
    if (depth > 12) return out;
    if ([node isKindOfClass:[NSArray class]]) { for (id e in node) [out addObjectsFromArray:TRTVItemsOf(e, depth + 1)]; return out; }
    if (![node isKindOfClass:[NSDictionary class]]) return out;
    for (NSString *k in node) {
        id v = node[k];
        if (([k isEqualToString:@"gridVideoRenderer"] || [k isEqualToString:@"compactVideoRenderer"] || [k isEqualToString:@"videoRenderer"]) && [v isKindOfClass:[NSDictionary class]]) {
            NSDictionary *c = TRTVVideo(v); if (c) [out addObject:c];
        } else [out addObjectsFromArray:TRTVItemsOf(v, depth + 1)];
    }
    return out;
}
static void TRTVSectionLists(id n, int depth) { // rewrite every sectionListRenderer's contents into TV home shelves (in place: the tree is mutable)
    if (depth > 30) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id e in n) TRTVSectionLists(e, depth + 1); return; }
    if (![n isKindOfClass:[NSMutableDictionary class]]) return;
    id sl = n[@"sectionListRenderer"];
    if ([sl isKindOfClass:[NSMutableDictionary class]] && [sl[@"contents"] isKindOfClass:[NSArray class]]) {
        NSMutableArray *shelves = [NSMutableArray array];
        int idx = 0;
        for (id c in sl[@"contents"]) {
            NSArray *items = TRTVItemsOf(c, 0);
            if (![items count]) continue;
            NSString *title = nil;
            id sr = [c isKindOfClass:[NSDictionary class]] ? c[@"shelfRenderer"] : nil;
            if ([sr isKindOfClass:[NSDictionary class]]) title = TRTextOf(sr[@"title"]);
            if (![title length]) title = idx == 0 ? @"Recommended" : [NSString stringWithFormat:@"More videos %d", idx + 1];
            idx++;
            [shelves addObject:@{ @"unpluggedHomeShelfRenderer": @{ @"primaryText": TRSimpleText(title),
                @"content": @{ @"horizontalListRenderer": @{ @"items": items } } } }];
        }
        if ([shelves count]) sl[@"contents"] = shelves;
    }
    for (NSString *k in [n allKeys]) TRTVSectionLists(n[k], depth + 1);
}
static NSDictionary *TRTVBrowse(NSDictionary *norm) {
    @try {
        NSData *jd = [NSJSONSerialization dataWithJSONObject:norm options:0 error:nil];
        id m = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
        if (![m isKindOfClass:[NSMutableDictionary class]]) return norm;
        TRTVSectionLists(m, 0);
        NSLog(@"[TubeReplacer] bridge tv: browse converted to TV shelves");
        return m;
    } @catch (NSException *e) { return norm; }
}
// kind: 0 list row, 1 narrow card, 2 wide card
// ---- "music only": the web has no music category filter, so judge a video by its title/channel ----
static BOOL TRMusicish(NSDictionary *c) {
    static NSRegularExpression *tre = nil, *bre = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{
        tre = [[NSRegularExpression regularExpressionWithPattern:@"official\\s*(music\\s*)?(video|audio|lyric|visuali[sz]er|mv)|\\(audio\\)|\\[audio\\]|lyrics?\\b|\\bm/?v\\b|\\b(feat|ft)\\.|\\bremix\\b|\\bacoustic\\b|live (at|from|performance)|\\bsong\\b|\\balbum\\b|\\bcover\\b|\\bplaylist\\b|\\bmix\\b|\\bsoundtrack\\b|\\bpiano\\b|\\binstrumental\\b" options:NSRegularExpressionCaseInsensitive error:nil] retain];
        bre = [[NSRegularExpression regularExpressionWithPattern:@"- topic$|vevo$|\\bmusic\\b|\\brecords?\\b|\\bofficial artist|\\bband$|\\bsound" options:NSRegularExpressionCaseInsensitive error:nil] retain];
    });
    NSString *t = TRTextOf(c[@"title"]) ?: @"";
    NSString *b = TRTextOf(c[@"shortBylineText"]) ?: TRTextOf(c[@"longBylineText"]) ?: TRTextOf(c[@"ownerText"]) ?: @"";
    if ([b length] && [bre numberOfMatchesInString:b options:0 range:NSMakeRange(0, [b length])]) return YES;
    if ([t length] && [tre numberOfMatchesInString:t options:0 range:NSMakeRange(0, [t length])]) return YES;
    // "Artist - Song" titles
    if ([t rangeOfString:@" - "].location != NSNotFound && [t length] < 70) return YES;
    // the web marks songs with the music-note badge / a music length like 3:45
    NSString *badges = [c[@"ownerBadges"] description];
    if ([badges rangeOfString:@"MUSIC"].location != NSNotFound || [badges rangeOfString:@"ARTIST"].location != NSNotFound) return YES;
    return NO;
}
// drop non-music videos from every list that holds at least a few music ones (so a music-poor result is never emptied)
static id TRMusicFilterTree(id n) {
    if ([n isKindOfClass:[NSArray class]]) {
        NSMutableArray *kept = [NSMutableArray array]; NSUInteger vids = 0, good = 0;
        for (id e in n) {
            NSDictionary *c = [e isKindOfClass:[NSDictionary class]] && [e count] == 1 ? e[@"compactVideoRenderer"] : nil;
            if ([c isKindOfClass:[NSDictionary class]]) { vids++; if (TRMusicish(c)) good++; }
        }
        BOOL filter = vids >= 3 && good >= 2;
        for (id e in n) {
            NSDictionary *c = [e isKindOfClass:[NSDictionary class]] && [e count] == 1 ? e[@"compactVideoRenderer"] : nil;
            if (filter && [c isKindOfClass:[NSDictionary class]] && !TRMusicish(c)) continue;
            [kept addObject:TRMusicFilterTree(e)];
        }
        return kept;
    }
    if ([n isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *o = [NSMutableDictionary dictionaryWithCapacity:[n count]];
        [n enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) { o[k] = TRMusicFilterTree(v); }];
        return o;
    }
    return n;
}
static NSDictionary *TRMusicRowFrom(NSDictionary *c, int kind) {
    NSString *vid = c[@"videoId"];
    NSDictionary *nav = c[@"navigationEndpoint"];
    if (![vid length]) vid = TRDig(nav, @[@"watchEndpoint", @"videoId"]);
    if (![nav isKindOfClass:[NSDictionary class]] || !nav[@"watchEndpoint"]) nav = [vid length] ? @{ @"watchEndpoint": @{ @"videoId": vid } } : nil;
    if (!nav) return nil;
    NSArray *th = TRDig(c, @[@"thumbnail", @"thumbnails"]);
    if (![th isKindOfClass:[NSArray class]] || ![th count]) th = TRDig(c, @[@"thumbnailRenderer", @"playlistVideoThumbnailRenderer", @"thumbnail", @"thumbnails"]);
    if ([th isKindOfClass:[NSArray class]] && ![th count]) th = nil;
    if (![th isKindOfClass:[NSArray class]] && [vid length]) th = @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid], @"width": @480, @"height": @360 } ];
    if (![th isKindOfClass:[NSArray class]]) return nil;
    NSString *by = TRTextOf(c[@"shortBylineText"]) ?: TRTextOf(c[@"longBylineText"]) ?: TRTextOf(c[@"ownerText"]) ?: @"";
    NSMutableDictionary *row = [NSMutableDictionary dictionary];
    row[@"thumbnailRenderer"] = @{ @"simpleVideoThumbnailRenderer": @{ @"thumbnail": @{ @"thumbnails": th } } };
    row[@"title"] = TRSimpleText(TRTextOf(c[@"title"]) ?: @"");
    row[@"bylineText"] = TRSimpleText(by);
    row[@"navigationEndpoint"] = nav;
    if (c[@"menu"]) row[@"menu"] = c[@"menu"];
    NSString *key = kind == 1 ? @"musicNarrowVideoRenderer" : (kind == 2 ? @"musicWideVideoRenderer" : @"musicListVideoRenderer");
    return @{ key: row };
}
static NSString *TRMusicRowVid(NSDictionary *row) {
    id inner = [[row allValues] firstObject];
    return [inner isKindOfClass:[NSDictionary class]] ? ([TRDig(inner, [NSArray arrayWithObjects:@"navigationEndpoint", @"watchEndpoint", @"videoId", nil]) description] ?: @"") : @"";
}
static NSArray *TRMusicRowsKind(NSDictionary *wj, int kind, NSUInteger max) {
    NSMutableArray *raw = [NSMutableArray array];
    TRCollectAll(wj, @"videoRenderer", raw, 0); TRCollectAll(wj, @"gridVideoRenderer", raw, 0);
    TRCollectAll(wj, @"playlistVideoRenderer", raw, 0); TRCollectAll(wj, @"compactVideoRenderer", raw, 0);
    NSMutableArray *lk = [NSMutableArray array]; TRCollectAll(wj, @"lockupViewModel", lk, 0);
    for (NSDictionary *l in lk) { NSDictionary *c = TRFromLockup(l)[@"compactVideoRenderer"]; if ([c isKindOfClass:[NSDictionary class]]) [raw addObject:c]; }
    NSMutableArray *rows = [NSMutableArray array]; NSMutableSet *seen = [NSMutableSet set];
    NSMutableArray *good = [NSMutableArray array];
    for (NSDictionary *r in raw) if ([r isKindOfClass:[NSDictionary class]] && TRMusicish(r)) [good addObject:r];
    if ([good count] >= 3) raw = good; // music only (fall back to everything when the source has almost none)
    for (NSDictionary *r in raw) {
        if (![r isKindOfClass:[NSDictionary class]]) continue;
        NSString *vid = r[@"videoId"];
        if (![vid isKindOfClass:[NSString class]] || ![vid length] || [seen containsObject:vid]) continue;
        [seen addObject:vid];
        NSDictionary *row = TRMusicRowFrom(r, kind);
        if (row) [rows addObject:row];
        if ([rows count] >= max) break;
    }
    return rows;
}
// compact* renderers anywhere in a response -> the music rows
static id TRMusicDeep(id n) {
    if ([n isKindOfClass:[NSArray class]]) {
        NSMutableArray *o = [NSMutableArray arrayWithCapacity:[n count]];
        for (id e in n) [o addObject:TRMusicDeep(e)];
        return o;
    }
    if (![n isKindOfClass:[NSDictionary class]]) return n;
    NSDictionary *d = n;
    for (NSString *k in @[ @"compactVideoRenderer", @"playlistVideoRenderer" ]) {
        if ([d[k] isKindOfClass:[NSDictionary class]] && [d count] == 1) { NSDictionary *r = TRMusicRowFrom(d[k], 0); if (r) return r; }
    }
    if ([d[@"compactPlaylistRenderer"] isKindOfClass:[NSDictionary class]] && [d count] == 1) {
        NSDictionary *c = d[@"compactPlaylistRenderer"];
        NSArray *th = TRDig(c, @[@"thumbnailRenderer", @"playlistVideoThumbnailRenderer", @"thumbnail", @"thumbnails"]);
        if (![th isKindOfClass:[NSArray class]]) th = TRDig(c, @[@"thumbnail", @"thumbnails"]);
        if ([th isKindOfClass:[NSArray class]] && [th count] && c[@"navigationEndpoint"]) {
            NSMutableDictionary *p = [NSMutableDictionary dictionary];
            p[@"thumbnailRenderer"] = @{ @"simpleVideoThumbnailRenderer": @{ @"thumbnail": @{ @"thumbnails": th } } };
            p[@"title"] = TRSimpleText(TRTextOf(c[@"title"]) ?: @"");
            NSString *sub = TRTextOf(c[@"shortBylineText"]) ?: TRTextOf(c[@"videoCountText"]) ?: @"";
            if ([sub length]) p[@"description"] = TRSimpleText(sub);
            p[@"navigationEndpoint"] = c[@"navigationEndpoint"];
            return @{ @"musicWidePlaylistRenderer": p };
        }
    }
    NSMutableDictionary *o = [NSMutableDictionary dictionaryWithCapacity:[d count]];
    [d enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) { o[k] = TRMusicDeep(v); }];
    return o;
}
static NSDictionary *TRMusicWatchNext(NSDictionary *norm) {
    NSDictionary *sc = TRDig(norm, @[@"contents", @"singleColumnWatchNextResults"]);
    if (![sc isKindOfClass:[NSDictionary class]]) return norm;
    NSMutableArray *vms = [NSMutableArray array]; TRCollectAll(norm, @"videoMetadataRenderer", vms, 0);
    NSMutableArray *owners = [NSMutableArray array]; TRCollectAll(norm, @"videoOwnerRenderer", owners, 0);
    NSDictionary *vm = [vms count] ? vms[0] : @{}, *ow = [owners count] ? owners[0] : @{};
    NSString *vid = TRDig(norm, @[@"currentVideoEndpoint", @"watchEndpoint", @"videoId"]);
    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    meta[@"title"] = TRSimpleText(TRTextOf(vm[@"title"]) ?: @"");
    meta[@"byline"] = TRSimpleText(TRTextOf(ow[@"title"]) ?: TRTextOf(ow[@"shortBylineText"]) ?: @"");
    if (vm[@"viewCountText"]) meta[@"viewCountText"] = vm[@"viewCountText"];
    if (vm[@"likeButton"]) meta[@"likeButton"] = vm[@"likeButton"];
    NSArray *related = TRMusicRowsKind(norm, 0, 40), *playing = nil, *rest = nil;
    NSMutableArray *rel2 = [NSMutableArray array];
    for (NSDictionary *r in related) { if (![[TRDig(r, @[@"musicListVideoRenderer", @"navigationEndpoint", @"watchEndpoint", @"videoId"]) description] isEqualToString:vid ?: @""]) [rel2 addObject:r]; }
    playing = [rel2 subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)10, [rel2 count]))];
    rest = [rel2 count] > 10 ? [rel2 subarrayWithRange:NSMakeRange(10, [rel2 count] - 10)] : @[];
    NSMutableArray *nowSecs = [NSMutableArray arrayWithObject:@{ @"itemSectionRenderer": @{ @"contents": @[ @{ @"musicWatchMetadataRenderer": meta } ] } }];
    if ([playing count]) [nowSecs addObject:@{ @"musicShelfRenderer": @{ @"title": TRSimpleText(@"Up next"), @"contents": playing } }];
    NSMutableArray *expSecs = [NSMutableArray array];
    if ([rest count]) [expSecs addObject:@{ @"musicShelfRenderer": @{ @"title": TRSimpleText(@"Suggested"), @"contents": rest } }];
    else [expSecs addObject:@{ @"itemSectionRenderer": @{ @"contents": @[ @{ @"messageRenderer": @{ @"text": TRSimpleText(@"Nothing to explore yet.") } } ] } }];
    NSDictionary *tabs = @{ @"watchNextTabbedResultsRenderer": @{ @"tabs": @[
        @{ @"tabRenderer": @{ @"title": @"Playing now", @"selected": @YES, @"content": @{ @"sectionListRenderer": @{ @"contents": nowSecs } } } },
        @{ @"tabRenderer": @{ @"title": @"Explore", @"content": @{ @"sectionListRenderer": @{ @"contents": expSecs } } } } ] } };
    NSMutableDictionary *nsc = [NSMutableDictionary dictionaryWithDictionary:sc];
    nsc[@"results"] = tabs;
    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithDictionary:norm];
    out[@"contents"] = @{ @"singleColumnWatchNextResults": nsc };
    return out;
}
// post-processing of every normalized response for Music
static NSDictionary *TRMusicPostProcess(NSDictionary *norm, NSString *endpoint, NSDictionary *body) {
    if ([endpoint isEqualToString:@"next"] && ![body[@"continuation"] length] && TRDig(norm, @[@"contents", @"singleColumnWatchNextResults"])) {
        NSDictionary *w = TRMusicWatchNext(norm);
        NSLog(@"[TubeReplacer] music next: tabs built (%@)", TRDig(w, @[@"contents", @"singleColumnWatchNextResults", @"results", @"watchNextTabbedResultsRenderer"]) ? @"ok" : @"no");
        return w;
    }
    return TRMusicDeep(TRMusicFilterTree(norm));
}
static void TRMusicBrowse(NSDictionary *body, Class respClass, id parser, NSString *endpoint, void (^completion)(id result, NSError *error)) {
    NSString *bid = [body[@"browseId"] description] ?: @"";
    BOOL root = [bid isEqualToString:@"default"] || [bid isEqualToString:@"FEmusic_home"] || ![bid length];
    NSString *src = @"FEwhat_to_watch", *title = @"Recommended";
    if ([bid isEqualToString:@"FEmusic_liked"]) { src = @"VLLL"; title = @"Liked music"; }
    else if ([bid isEqualToString:@"FEmusic_history"]) { src = @"FEhistory"; title = @"History"; }
    else if ([bid isEqualToString:@"FEmusic_offline"]) { src = nil; title = @"Offline"; }
    NSLog(@"[TubeReplacer] music browse %@ -> %@", bid, root ? @"tabs" : src);
    TRWaitIdentity();
    void (^deliver)(NSDictionary *) = ^(NSDictionary *contents) {
        NSError *pe = nil; id res = TRParseJSONInto(@{ @"contents": contents }, respClass, parser, endpoint, &pe);
        NSLog(@"[TubeReplacer] music browse %@: parse=%@ err=%@", bid, res ? @"ok" : @"nil", pe);
        completion(res, pe);
    };
    NSDictionary *(^shelfOrMsg)(NSString *, NSArray *, NSString *) = ^NSDictionary *(NSString *t, NSArray *rows, NSString *msg) {
        if ([rows count]) return @{ @"musicShelfRenderer": @{ @"title": TRSimpleText(t), @"contents": rows } };
        return @{ @"itemSectionRenderer": @{ @"contents": @[ @{ @"messageRenderer": @{ @"text": TRSimpleText(msg ?: @"Nothing to show here.") } } ] } };
    };
    if (root) {
        __block NSArray *homeRows = nil, *trendRows = nil, *likedRows = nil, *extraRows = nil; // MRC: retained below (autoreleased results would be gone by the time the group fires)
        __block NSString *likedMsg = nil;
        NSLock *lock = [[NSLock alloc] init];
        dispatch_group_t g = dispatch_group_create();
        dispatch_group_enter(g);
        TRPostInnerTube(@"browse", @{ @"browseId": @"FEwhat_to_watch" }, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            // the home page's "Music" chip (what 19.x shows when you tap it): its continuation is the account's music feed
            NSString *mtok = nil;
            @try {
                NSMutableArray *chips = [NSMutableArray array];
                TRCollectKey(wj, @"chipCloudChipRenderer", chips, 0);
                for (NSDictionary *c in chips) {
                    if (![c isKindOfClass:[NSDictionary class]]) continue;
                    NSString *t = [[TRTextOf(c[@"text"]) ?: @"" lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                    if ([t isEqualToString:@"music"] || [t isEqualToString:@"música"] || [t isEqualToString:@"musique"] || [t isEqualToString:@"musik"] || [t isEqualToString:@"musica"]
                        || [t isEqualToString:@"muziek"] || [t isEqualToString:@"müzik"] || [t isEqualToString:@"muzyka"] || [t isEqualToString:@"музыка"] || [t isEqualToString:@"音楽"]
                        || [t isEqualToString:@"音乐"] || [t isEqualToString:@"음악"] || [t isEqualToString:@"מוזיקה"] || [t isEqualToString:@"موسيقى"] || [t isEqualToString:@"âm nhạc"]) {
                        id tk = TRFindKey(c[@"navigationEndpoint"] ?: c, @"token", 0);
                        if ([tk isKindOfClass:[NSString class]] && [tk length]) { mtok = tk; break; }
                    }
                }
            } @catch (NSException *e) {}
            NSLog(@"[TubeReplacer] music home: Music chip %@", mtok ? @"found" : @"not found, using the home feed");
            if (!mtok) {
                NSArray *r = (wj && wc < 400) ? TRMusicRowsKind(wj, 1, 40) : @[]; [lock lock]; homeRows = [r retain]; [lock unlock]; dispatch_group_leave(g);
                return;
            }
            TRPostInnerTube(@"browse", @{ @"continuation": mtok }, ^(NSDictionary *mj, NSInteger mc, NSError *me) {
                NSArray *r = (mj && mc < 400) ? TRMusicRowsKind(mj, 1, 40) : @[];
                if (![r count] && wj && wc < 400) r = TRMusicRowsKind(wj, 1, 40);
                NSLog(@"[TubeReplacer] music home: %lu row(s) from the Music chip (http=%ld)", (unsigned long)[r count], (long)mc);
                [lock lock]; homeRows = [r retain]; [lock unlock]; dispatch_group_leave(g);
            });
        });
        dispatch_group_enter(g);
        TRPostInnerTubeEx(@"search", @{ @"query": @"top songs this week official music video" }, YES, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSArray *r = (wj && wc < 400) ? TRMusicRowsKind(wj, 2, 20) : @[]; [lock lock]; trendRows = [r retain]; [lock unlock]; dispatch_group_leave(g); });
        dispatch_group_enter(g);
        TRPostInnerTubeEx(@"search", @{ @"query": @"new music this week" }, YES, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSArray *r = (wj && wc < 400) ? TRMusicRowsKind(wj, 1, 30) : @[]; [lock lock]; extraRows = [r retain]; [lock unlock]; dispatch_group_leave(g); });
        dispatch_group_enter(g);
        TRPostInnerTube(@"browse", @{ @"browseId": @"VLLL" }, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSArray *r = (wj && wc < 400) ? TRMusicRowsKind(wj, 0, 50) : @[]; [lock lock]; likedRows = [r retain]; if (wc >= 400 || !wj) likedMsg = @"Sign in to see your liked music."; [lock unlock]; dispatch_group_leave(g); });
        dispatch_group_notify(g, dispatch_get_global_queue(0, 0), ^{
            @autoreleasepool {
            if (extraRows) {
                NSMutableArray *m = [NSMutableArray arrayWithArray:homeRows ?: @[]]; NSMutableSet *have = [NSMutableSet set];
                for (NSDictionary *r in m) [have addObject:TRMusicRowVid(r)];
                for (NSDictionary *r in extraRows) { NSString *v = TRMusicRowVid(r); if (![have containsObject:v]) { [have addObject:v]; [m addObject:r]; } }
                homeRows = m;
            }
            if (!homeRows) homeRows = @[]; if (!trendRows) trendRows = @[]; if (!likedRows) likedRows = @[];
            NSLog(@"[TubeReplacer] music home: %lu recommended, %lu trending, %lu liked", (unsigned long)[homeRows count], (unsigned long)[trendRows count], (unsigned long)[likedRows count]);
            NSArray *tabs = @[
                @{ @"tabRenderer": @{ @"title": @"Home", @"icon": @{ @"iconType": @65 }, @"selected": @YES, @"endpoint": TRStBrowseEp(@"FEmusic_home", nil),
                    @"content": @{ @"sectionListRenderer": @{ @"contents": @[ shelfOrMsg(@"Recommended", homeRows, nil) ] } } } },
                @{ @"tabRenderer": @{ @"title": @"Trending", @"icon": @{ @"iconType": @67 }, @"endpoint": TRStBrowseEp(@"FEmusic_trending", nil),
                    @"content": @{ @"sectionListRenderer": @{ @"contents": @[ shelfOrMsg(@"YouTube Music today", trendRows, nil) ] } } } },
                @{ @"tabRenderer": @{ @"title": @"Liked", @"icon": @{ @"iconType": @121 }, @"endpoint": TRStBrowseEp(@"FEmusic_liked", nil),
                    @"content": @{ @"sectionListRenderer": @{ @"contents": @[ shelfOrMsg(@"Liked music", likedRows, likedMsg) ] } } } } ];
            dispatch_release(g); [lock release];
            deliver(@{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": tabs } });
            }
        });
        return;
    }
    if (!src) { deliver(@{ @"sectionListRenderer": @{ @"contents": @[ shelfOrMsg(title, @[], @"Downloads aren't available in this version.") ] } }); return; }
    TRPostInnerTube(@"browse", @{ @"browseId": src }, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
        NSArray *rows = (wj && wc < 400) ? TRMusicRowsKind(wj, 0, 50) : @[];
        deliver(@{ @"sectionListRenderer": @{ @"contents": @[ shelfOrMsg(title, rows, wc >= 400 ? @"Sign in to see this page." : nil) ] } });
    });
}


// ---- YouTube Kids 1.05 (the 10.x code base): FEkids_home is a kidsHomeScreenRenderer of anchored sections (Shows / Music / Learning / Explore) ----
static BOOL TRIsKidsApp(void) { return [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.youtubekids"]; }
static void TRKidsBrowse(NSDictionary *body, Class respClass, id parser, NSString *endpoint, void (^completion)(id result, NSError *error)) {
    NSLog(@"[TubeReplacer] kids browse %@", body[@"browseId"]);
    TRWaitIdentity();
    NSArray *cats = [NSArray arrayWithObjects:
        [NSArray arrayWithObjects:@"Shows", [NSNumber numberWithInt:26], @"cartoons for kids full episodes", nil],
        [NSArray arrayWithObjects:@"Music", [NSNumber numberWithInt:21], @"nursery rhymes and songs for kids", nil],
        [NSArray arrayWithObjects:@"Learning", [NSNumber numberWithInt:27], @"learning videos for preschool kids", nil],
        [NSArray arrayWithObjects:@"Explore", [NSNumber numberWithInt:33], @"science experiments and animals for kids", nil], nil];
    NSMutableArray *results = [[NSMutableArray alloc] init];
    for (NSUInteger i = 0; i < [cats count]; i++) [results addObject:[NSNull null]];
    NSLock *lock = [[NSLock alloc] init];
    dispatch_group_t g = dispatch_group_create();
    for (NSUInteger i = 0; i < [cats count]; i++) {
        dispatch_group_enter(g);
        TRPostInnerTubeEx(@"search", [NSDictionary dictionaryWithObject:cats[i][2] forKey:@"query"], YES, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSMutableArray *vids = [NSMutableArray array];
            if (wj && wc < 400) {
                NSDictionary *norm = TRNormalizeResponse(wj);
                NSMutableArray *raw = [NSMutableArray array]; TRCollectAll(norm, @"compactVideoRenderer", raw, 0);
                NSMutableSet *seen = [NSMutableSet set];
                for (NSDictionary *c in raw) {
                    NSString *vid = [c isKindOfClass:[NSDictionary class]] ? c[@"videoId"] : nil;
                    if (![vid isKindOfClass:[NSString class]] || ![vid length] || [seen containsObject:vid]) continue;
                    [seen addObject:vid]; [vids addObject:[NSDictionary dictionaryWithObject:c forKey:@"compactVideoRenderer"]];
                    if ([vids count] >= 24) break;
                }
            }
            [lock lock]; [results replaceObjectAtIndex:i withObject:vids]; [lock unlock]; dispatch_group_leave(g); });
    }
    dispatch_group_notify(g, dispatch_get_global_queue(0, 0), ^{
        @autoreleasepool {
            NSMutableArray *anchors = [NSMutableArray array];
            for (NSUInteger i = 0; i < [cats count]; i++) {
                NSArray *vids = [results[i] isKindOfClass:[NSArray class]] ? results[i] : [NSArray array];
                NSArray *items = [vids count] ? vids : [NSArray arrayWithObject:[NSDictionary dictionaryWithObject:[NSDictionary dictionaryWithObject:TRSimpleText(@"Nothing to show right now.") forKey:@"text"] forKey:@"messageRenderer"]];
                NSMutableDictionary *a = [NSMutableDictionary dictionary];
                a[@"title"] = cats[i][0]; a[@"icon"] = @{ @"iconType": cats[i][1] }; if (i == 0) a[@"selected"] = @YES;
                a[@"content"] = @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": items } } ] } };
                [anchors addObject:@{ @"anchoredSectionRenderer": a }];
            }
            NSLog(@"[TubeReplacer] kids home: %lu/%lu/%lu/%lu videos", (unsigned long)[results[0] count], (unsigned long)[results[1] count], (unsigned long)[results[2] count], (unsigned long)[results[3] count]);
            NSError *pe = nil;
            id res = TRParseJSONInto(@{ @"contents": @{ @"kidsHomeScreenRenderer": @{ @"anchors": anchors } } }, respClass, parser, endpoint, &pe);
            NSLog(@"[TubeReplacer] kids browse: parse=%@ err=%@", res ? @"ok" : @"nil", pe);
            dispatch_release(g); [lock release]; [results release];
            completion(res, pe);
        }
    });
}

// live_chat/*: the app's request in web spelling, the web's answer fixed up for the app (see TRLiveChatFix)
static id TRLiveChatWebBody(id n, int depth) {
    if (depth > 16) return n;
    if ([n isKindOfClass:[NSArray class]]) { NSMutableArray *o = [NSMutableArray array]; for (id v in n) [o addObject:TRLiveChatWebBody(v, depth + 1)]; return o; }
    if (![n isKindOfClass:[NSDictionary class]]) return n;
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSString *k in n) {
        NSString *wk = ([k hasSuffix:@"Array"] && [k length] > 5) ? [k substringToIndex:[k length] - 5] : k;
        id v = n[k];
        m[wk] = [wk isEqualToString:@"params"] ? (TRLiveChatWebParams(v) ?: v) : TRLiveChatWebBody(v, depth + 1);
    }
    return m;
}
// 12.x has no replay request of its own: it asks live_chat/get_live_chat with the replay's continuation, which the web turns down.
// The replay tokens are remembered (watch page and replay answers) and those requests go to get_live_chat_replay instead.
static NSMutableSet *gTRReplayTokens = nil;
static void TRNoteReplayTokens(id j) {
    @try {
        NSMutableArray *cs = [NSMutableArray array];
        TRCollectKey(j, @"liveChatReplayContinuationData", cs, 0);
        TRCollectKey(j, @"playerSeekContinuationData", cs, 0);
        @synchronized ([NSNull class]) {
            if (!gTRReplayTokens) gTRReplayTokens = [[NSMutableSet alloc] init];
            if ([gTRReplayTokens count] > 400) [gTRReplayTokens removeAllObjects];
            for (id c in cs) if ([c isKindOfClass:[NSDictionary class]] && [c[@"continuation"] isKindOfClass:[NSString class]]) [gTRReplayTokens addObject:c[@"continuation"]];
        }
    } @catch (NSException *e) {}
}
static void TRBridgeLiveChat(NSString *endpoint, NSDictionary *body, Class respClass, id parser, void (^completion)(id result, NSError *error)) {
    NSMutableDictionary *wb = TRLiveChatWebBody(body, 0);
    if ([endpoint isEqualToString:@"live_chat/get_live_chat"]) {
        BOOL rp = NO; NSString *tok = [wb[@"continuation"] isKindOfClass:[NSString class]] ? wb[@"continuation"] : nil;
        @synchronized ([NSNull class]) { rp = tok && [gTRReplayTokens containsObject:tok]; }
        if (rp) { endpoint = @"live_chat/get_live_chat_replay"; NSLog(@"[TubeReplacer] live chat: a replay continuation, asking get_live_chat_replay"); }
    }
    [wb removeObjectForKey:@"context"];
    if ([endpoint isEqualToString:@"live_chat/get_live_chat"] || [endpoint isEqualToString:@"live_chat/get_live_chat_replay"]) {
        // only what the web reads: the app's client state / enums are not the web's
        NSMutableDictionary *g = [NSMutableDictionary dictionary];
        if (wb[@"continuation"]) g[@"continuation"] = wb[@"continuation"];
        if (wb[@"isInvalidationTimeoutRequest"]) g[@"isInvalidationTimeoutRequest"] = wb[@"isInvalidationTimeoutRequest"];
        id ps = wb[@"currentPlayerState"];
        if ([ps isKindOfClass:[NSDictionary class]] && ps[@"playerOffsetMs"]) g[@"currentPlayerState"] = @{ @"playerOffsetMs": [ps[@"playerOffsetMs"] description] };
        wb = g;
    } else if ([endpoint isEqualToString:@"live_chat/send_message"]) {
        NSMutableDictionary *sm = [NSMutableDictionary dictionary];
        if (wb[@"params"]) sm[@"params"] = wb[@"params"];
        sm[@"clientMessageId"] = [wb[@"clientMessageId"] length] ? wb[@"clientMessageId"] : [(NSString *)CFUUIDCreateString(NULL, (CFUUIDRef)[(id)CFUUIDCreate(NULL) autorelease]) autorelease];
        id rm = wb[@"richMessage"];
        if ([rm isKindOfClass:[NSDictionary class]] && [rm[@"textSegments"] isKindOfClass:[NSArray class]] && [rm[@"textSegments"] count]) sm[@"richMessage"] = @{ @"textSegments": rm[@"textSegments"] };
        else if ([wb[@"message"] length]) sm[@"richMessage"] = @{ @"textSegments": @[ @{ @"text": wb[@"message"] } ] };
        wb = sm;
    }
    NSLog(@"[TubeReplacer] live chat %@: %@", endpoint, [wb objectForKey:@"richMessage"] ? @"sending a message" : [[wb allKeys] componentsJoinedByString:@","]);
    TRPostInnerTube(endpoint, wb, ^(NSDictionary *lj, NSInteger lcode, NSError *le) {
        if ([endpoint isEqualToString:@"live_chat/get_live_chat"] && (![lj isKindOfClass:[NSDictionary class]] || lcode >= 400 || !TRDig(lj, @[@"continuationContents", @"liveChatContinuation"])) && wb[@"continuation"]) {
            // not a token we saw: maybe a replay all the same
            NSLog(@"[TubeReplacer] live chat get_live_chat: http=%ld, trying it as a replay", (long)lcode);
            @synchronized ([NSNull class]) { if (!gTRReplayTokens) gTRReplayTokens = [[NSMutableSet alloc] init]; [gTRReplayTokens addObject:wb[@"continuation"]]; }
            TRBridgeLiveChat(@"live_chat/get_live_chat", body, respClass, parser, completion);
            return;
        }
        if ([endpoint isEqualToString:@"live_chat/get_live_chat_replay"]) TRNoteReplayTokens(lj);
        if (![lj isKindOfClass:[NSDictionary class]] || lcode >= 400) {
            NSLog(@"[TubeReplacer] live chat %@: http=%ld err=%@ %@", endpoint, (long)lcode, le, TRDig(lj, @[@"error", @"message"]) ?: @"");
            completion(nil, le ?: TRError(330, [NSString stringWithFormat:@"Chat error %ld.", (long)lcode]));
            return;
        }
        NSMutableDictionary *fixed = TRLiveChatFix(lj, 0);
        id lcc = TRDig(fixed, @[@"continuationContents", @"liveChatContinuation"]);
        if ([lcc isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *c = [[lcc mutableCopy] autorelease];
            [c removeObjectForKey:@"emojis"]; // hundreds of custom emoji the apps cannot draw anyway
            NSMutableDictionary *cc = [[fixed[@"continuationContents"] mutableCopy] autorelease];
            cc[@"liveChatContinuation"] = c; fixed[@"continuationContents"] = cc;
            NSLog(@"[TubeReplacer] live chat %@: %lu action(s)%@", endpoint, (unsigned long)[c[@"actions"] count], c[@"actionPanel"] ? @", input panel" : @"");
        } else NSLog(@"[TubeReplacer] live chat %@: keys %@", endpoint, [[fixed allKeys] componentsJoinedByString:@","]);
        NSError *pe = nil;
        id res = TRParseJSONInto(fixed, respClass, parser, endpoint, &pe);
        completion(res, res ? nil : (pe ?: TRError(331, @"Chat unavailable.")));
    });
}
// "3 minutes ago" from an age in seconds
static NSString *TRAgoText(double secs) {
    if (secs < 0) secs = 0;
    struct { double s; NSString *u; } units[] = { {365 * 86400, @"year"}, {30 * 86400, @"month"}, {7 * 86400, @"week"}, {86400, @"day"}, {3600, @"hour"}, {60, @"minute"}, {1, @"second"} };
    for (int i = 0; i < 7; i++) if (secs >= units[i].s || i == 6) {
        long n = MAX(1, (long)(secs / units[i].s));
        return [NSString stringWithFormat:@"%ld %@%@ ago", n, units[i].u, n == 1 ? @"" : @"s"];
    }
    return @"";
}
// 16.x "Your videos" (Library): the app's own page of the account's uploads: "DATE ADDED (NEWEST)" sort menu, then a row per video
// with its views and age, the account picture and its privacy (globe / link / lock), and the ⋮ menu. Studio's list has the
// private and unlisted ones too; without it the channel's public Videos tab.
static int gTRMyVideosSort = 0; // 0 newest, 1 most popular, 2 oldest
static NSDictionary *TRMyVideosPage(NSArray *vids) {
    NSMutableArray *vs = [NSMutableArray arrayWithArray:vids ?: @[]];
    if (gTRMyVideosSort == 1) [vs sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(id a, id b) { return [b[@"views"] compare:a[@"views"]]; }];
    else if (gTRMyVideosSort == 2) { NSArray *rv = [[vs reverseObjectEnumerator] allObjects]; [vs setArray:rv]; }
    double now = [[NSDate date] timeIntervalSince1970];
    NSMutableArray *rows = [NSMutableArray array];
    for (NSDictionary *v in vs) {
        NSString *vid = v[@"id"]; if (![vid length]) continue;
        long long n = [v[@"views"] longLongValue];
        NSString *views = n == 0 ? @"No views" : (n == 1 ? @"1 view" : [NSString stringWithFormat:@"%@ views", n < 1000 ? [NSString stringWithFormat:@"%lld", n] : TRFormatShortCount(n)]);
        NSString *age = [v[@"created"] doubleValue] > 0 ? TRAgoText(now - [v[@"created"] doubleValue]) : v[@"age"];
        NSMutableDictionary *cv = [NSMutableDictionary dictionaryWithDictionary:@{ @"videoId": vid, @"title": TRSimpleText(v[@"title"] ?: @""),
            @"viewCountText": TRSimpleText(views), @"shortViewCountText": TRSimpleText(views),
            @"navigationEndpoint": @{ @"watchEndpoint": @{ @"videoId": vid } } }];
        if ([age length]) cv[@"publishedTimeText"] = TRSimpleText(age);
        NSArray *th = v[@"thumbs"];
        cv[@"thumbnail"] = @{ @"thumbnails": [th count] ? th : @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", vid], @"width": @320, @"height": @180 } ] };
        if ([v[@"len"] length]) {
            cv[@"lengthText"] = TRSimpleText(v[@"len"]);
            cv[@"thumbnailOverlays"] = @[ @{ @"thumbnailOverlayTimeStatusRenderer": @{ @"text": TRSimpleText(v[@"len"]), @"style": @"DEFAULT" } } ];
        }
        if ([gTRProfilePhoto length]) cv[@"channelThumbnail"] = @{ @"thumbnails": @[ @{ @"url": gTRProfilePhoto, @"width": @88, @"height": @88 } ] };
        int pv = [v[@"privacy"] intValue];
        NSString *pl = pv == 3 ? @"Private" : (pv == 2 ? @"Unlisted" : @"Public");
        int pic = TRIconNamed(pv == 3 ? @[@"PRIVACY_PRIVATE", @"LOCK"] : (pv == 2 ? @[@"PRIVACY_UNLISTED", @"LINK"] : @[@"PRIVACY_PUBLIC", @"PUBLIC"]), 0, pl);
        // as the app's own page: privacy (globe / link / lock), then the likes and the comments
        NSMutableArray *bdg = [NSMutableArray array];
        if (pic) [bdg addObject:@{ @"metadataBadgeRenderer": @{ @"icon": @{ @"iconType": @(pic) }, @"style": @"BADGE_STYLE_TYPE_SIMPLE",
            @"accessibilityData": @{ @"label": pl } } }];
        int lic = TRIconNamed(@[@"LIKE"], 0, @"like"), cic = TRIconNamed(@[@"COMMENT", @"COMMENTS"], 0, @"comment");
        if (v[@"likes"] && lic) [bdg addObject:@{ @"metadataBadgeRenderer": @{ @"icon": @{ @"iconType": @(lic) }, @"label": [NSString stringWithFormat:@"%lld", [v[@"likes"] longLongValue]],
            @"style": @"BADGE_STYLE_TYPE_SIMPLE", @"accessibilityData": @{ @"label": @"Likes" } } }];
        if (v[@"comments"] && cic) [bdg addObject:@{ @"metadataBadgeRenderer": @{ @"icon": @{ @"iconType": @(cic) }, @"label": [NSString stringWithFormat:@"%lld", [v[@"comments"] longLongValue]],
            @"style": @"BADGE_STYLE_TYPE_SIMPLE", @"accessibilityData": @{ @"label": @"Comments" } } }];
        if ([bdg count]) cv[@"badges"] = bdg;
        NSDictionary *mm = TRVideoMenu16(vid); if (mm) cv[@"menu"] = mm;
        [rows addObject:@{ @"compactVideoRenderer": cv }];
    }
    NSDictionary *(^opt)(NSString *, int) = ^NSDictionary *(NSString *t, int k) {
        return @{ @"title": t, @"selected": @(gTRMyVideosSort == k), @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": @"FEmy_videos", @"params": [NSString stringWithFormat:@"trmyv:%d", k] } } };
    };
    NSArray *names = @[ @"Date added (newest)", @"Most popular", @"Date added (oldest)" ];
    NSDictionary *hdr = @{ @"itemSectionMenuHeaderRenderer": @{ @"subMenu": @{ @"sortFilterSubMenuRenderer": @{
        @"title": [names[gTRMyVideosSort] uppercaseString], @"subMenuItems": @[ opt(names[0], 0), opt(names[1], 1), opt(names[2], 2) ] } } } };
    NSMutableDictionary *isr = [NSMutableDictionary dictionaryWithObject:hdr forKey:@"header"];
    isr[@"contents"] = [rows count] ? rows : @[ @{ @"messageRenderer": @{ @"text": TRSimpleText(@"No videos yet") } } ];
    return @{ @"header": @{ @"feedTabbedHeaderRenderer": @{ @"title": TRSimpleText(@"Your videos") } },
              @"contents": @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": @[ @{ @"tabRenderer": @{ @"selected": @YES, @"title": @"Your videos",
                  @"content": @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": isr } ] } } } } ] } } };
}
// 16.x search filter sheet: what the user chose (set by the wrapped select block, used by the next search request)
static NSString *gTRSearchFilterPending = nil; static NSTimeInterval gTRSearchFilterPendingAt = 0;
static NSMutableDictionary *gTRSearchFilterByLabel = nil; // option label -> web search params (from the last search answer)
static NSString *TRMergeSearchParams(NSArray *vals) {
    NSMutableData *merged = [NSMutableData data];
    for (NSString *v in vals) {
        if (![v isKindOfClass:[NSString class]] || ![v length]) continue;
        NSString *b = [v stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: v;
        b = [b stringByReplacingOccurrencesOfString:@"-" withString:@"+"]; b = [b stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
        while ([b length] % 4) b = [b stringByAppendingString:@"="];
        NSData *d = [NSData dataWithBase64EncodedString:b];
        if ([d length]) [merged appendData:d];
    }
    return [merged length] ? [merged base64EncodedString] : @"";
}
static void TRBridgeRun(id service, NSURLRequest *httpReq, id parser, NSString *endpoint, void (^completion)(id result, NSError *error)) {
    if (![endpoint isEqualToString:@"guide"]) TRRefreshSubs();
    Class respClass = parser ? TRProtoClassOfParser(parser) : TRResponseClassFor(service, endpoint);
    if (!respClass) { completion(nil, TRError(300, @"No response class.")); return; }

    // Decode the app's request message into a JSON dictionary.
    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    Class reqClass = TRRequestClassFor(service, endpoint);
    NSData *reqBytes = [httpReq HTTPBody];
    if (reqClass && [reqBytes length]) {
        @try { [body addEntriesFromDictionary:TRDecodeMessage(reqBytes, reqClass, 0)]; }
        @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge %@: request decode failed: %@", endpoint, e); }
    }
    if ([endpoint hasPrefix:@"live_chat/"]) { TRBridgeLiveChat(endpoint, body, respClass, parser, completion); return; }
    if ([endpoint isEqualToString:@"search"] && majorVersion() >= 16 && ![body[@"continuation"] length]) @synchronized ([NSNull class]) {
        static NSString *activeQ = nil, *activeP = nil; // the filters stay on for this query (reloads send the request without them)
        NSString *q = [body[@"query"] isKindOfClass:[NSString class]] ? body[@"query"] : @"";
        if (gTRSearchFilterPending && [NSDate timeIntervalSinceReferenceDate] - gTRSearchFilterPendingAt < 15) {
            body[@"params"] = gTRSearchFilterPending;
            [activeQ release]; activeQ = [q copy]; [activeP release]; activeP = [gTRSearchFilterPending copy];
            NSLog(@"[TubeReplacer] bridge search: filters from the filter sheet -> params %@", gTRSearchFilterPending);
        } else if ([activeP length] && [activeQ isEqualToString:q] && ![[body[@"params"] description] length]) {
            body[@"params"] = activeP;
            NSLog(@"[TubeReplacer] bridge search: kept the filters for \"%@\" -> params %@", q, activeP);
        } else if (![activeQ isEqualToString:q]) { [activeQ release]; activeQ = nil; [activeP release]; activeP = nil; }
        [gTRSearchFilterPending release]; gTRSearchFilterPending = nil;
    }
    if ([endpoint isEqualToString:@"search"] && majorVersion() >= 16) @try {
        // 16.x filter sheet: the chosen options come back as searchFormData.selectedFormValues; each one is the web's search params
        // for that filter (see the search header below). The params are protobuf messages, so their bytes concatenated merge them.
        NSMutableArray *vals = [NSMutableArray array]; NSMutableArray *drop = [NSMutableArray array];
        for (NSString *k in [body allKeys]) {
            if ([k rangeOfString:@"FormData" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
            [drop addObject:k];
            NSMutableArray *found = [NSMutableArray array];
            id fd = body[k];
            if ([fd isKindOfClass:[NSDictionary class]]) for (NSString *fk in fd) if ([fk rangeOfString:@"FormValue" options:NSCaseInsensitiveSearch].location != NSNotFound) [found addObject:fd[fk]];
            for (id v in found) {
                if ([v isKindOfClass:[NSString class]]) [vals addObject:v];
                else if ([v isKindOfClass:[NSArray class]]) for (id s in v) if ([s isKindOfClass:[NSString class]]) [vals addObject:s];
            }
        }
        for (NSString *k in drop) [body removeObjectForKey:k];
        if ([drop count] && [vals count]) {
            NSMutableData *merged = [NSMutableData data];
            for (NSString *v in vals) {
                if (![v length]) continue;
                NSString *b = [v stringByReplacingOccurrencesOfString:@"-" withString:@"+"]; b = [b stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
                while ([b length] % 4) b = [b stringByAppendingString:@"="];
                NSData *d = [NSData dataWithBase64EncodedString:b];
                if ([d length]) [merged appendData:d];
            }
            body[@"params"] = [merged length] ? [merged base64EncodedString] : @"";
            NSLog(@"[TubeReplacer] bridge search: %lu filter value(s) from the filter sheet -> params %@", (unsigned long)[vals count], body[@"params"]);
        }
    } @catch (NSException *e) {}
    if (majorVersion() == 16 && [endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FEmy_videos"] && ![body[@"continuation"] length]) {
        TRWaitIdentity();
        if ([gTRMyChannel length]) {
            NSString *mp = [body[@"params"] description];
            if ([mp hasPrefix:@"trmyv:"]) gTRMyVideosSort = MAX(0, MIN(2, [[mp substringFromIndex:6] intValue]));
            else gTRMyVideosSort = 0;
            void (^done)(id, NSError *) = [[completion copy] autorelease];
            TRStVideosRaw(200, ^(NSArray *vids) {
                NSDictionary *page = TRMyVideosPage(vids);
                NSError *pe = nil;
                id res = TRParseJSONInto(page, respClass, parser, endpoint, &pe);
                NSLog(@"[TubeReplacer] 16.x Your videos: %lu video(s), sort %d, parse %@", (unsigned long)[vids count], gTRMyVideosSort, res ? @"ok" : [pe description]);
                done(res, res ? nil : pe);
            });
            return;
        }
    }
    // FEtrending is gone (HTTP 400). Its first page is always the curated trending playlist (as on 1.x / 2.x and the
    // Trending tab of 11.x+); the home feed is only fetched to carry the request (signed out it is a lone "coming soon" card)
    BOOL trTrendingTab = [endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FEtrending"] && ![body[@"continuation"] length];
    if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FEtrending"])
        body[@"browseId"] = @"FEwhat_to_watch";
    if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:kTRShortsBrowseId] && ![body[@"continuation"] length]) {
        // the Shorts tab (15.30+): short videos from a search, shown as an ordinary video list
        TRPostInnerTubeEx(@"search", @{ @"query": @"#shorts", @"params": @"EgIYAQ==" }, YES, ^(NSDictionary *sj, NSInteger sc, NSError *se) {
            NSMutableArray *vids = [NSMutableArray array];
            @try {
                NSMutableArray *found = [NSMutableArray array];
                if (sj) TRCollectKey(sj, @"videoRenderer", found, 0);
                for (NSDictionary *pv in found) {
                    if (![pv isKindOfClass:[NSDictionary class]] || ![pv[@"videoId"] length]) continue;
                    NSMutableDictionary *v = [NSMutableDictionary dictionary];
                    for (NSString *k in @[@"videoId", @"title", @"thumbnail", @"lengthText", @"ownerText", @"longBylineText", @"shortBylineText", @"viewCountText", @"publishedTimeText"])
                        if (pv[k]) v[k] = pv[k];
                    [vids addObject:@{ @"videoRenderer": v }];
                }
                NSMutableArray *reels = [NSMutableArray array], *lock = [NSMutableArray array];
                if (sj) { TRCollectKey(sj, @"reelItemRenderer", reels, 0); TRCollectKey(sj, @"shortsLockupViewModel", lock, 0); }
                NSMutableSet *have = [NSMutableSet set]; for (NSDictionary *x in vids) [have addObject:x[@"videoRenderer"][@"videoId"] ?: @""];
                for (NSDictionary *r in reels) {
                    NSString *vid = r[@"videoId"]; if (![vid length] || [have containsObject:vid]) continue; [have addObject:vid];
                    id hl = r[@"headline"]; NSString *t = [hl isKindOfClass:[NSDictionary class]] ? (hl[@"simpleText"] ?: TRDig(hl, @[@"runs", @0, @"text"])) : nil;
                    [vids addObject:@{ @"videoRenderer": @{ @"videoId": vid, @"title": TRSimpleText(t ?: @"Short"), @"thumbnail": r[@"thumbnail"] ?: @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid], @"width": @480, @"height": @360 } ] } } }];
                }
                for (NSDictionary *r in lock) {
                    id cmd = TRFindKey(r, @"reelWatchEndpoint", 0); NSString *vid = [cmd isKindOfClass:[NSDictionary class]] ? cmd[@"videoId"] : nil;
                    if (![vid length] || [have containsObject:vid]) continue; [have addObject:vid];
                    NSString *t = TRDig(r, @[@"overlayMetadata", @"primaryText", @"content"]);
                    [vids addObject:@{ @"videoRenderer": @{ @"videoId": vid, @"title": TRSimpleText(t ?: @"Short"), @"thumbnail": @{ @"thumbnails": @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid], @"width": @480, @"height": @360 } ] } } }];
                }
            } @catch (NSException *e) {}
            NSLog(@"[TubeReplacer] bridge browse: shorts tab http=%ld videos=%lu", (long)sc, (unsigned long)[vids count]);
            NSDictionary *fake = @{ @"contents": @{ @"twoColumnSearchResultsRenderer": @{ @"primaryContents": @{ @"sectionListRenderer": @{
                @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": vids } } ] } } } } };
            NSDictionary *tn = [vids count] ? TRNormalizeResponse(fake) : nil;
            NSError *e2 = nil;
            id r2 = tn ? TRParseJSONInto(tn, respClass, parser, endpoint, &e2) : nil;
            completion(r2, r2 ? e2 : (e2 ?: TRError(321, @"No shorts found.")));
        });
        return;
    }
    if ([endpoint isEqualToString:@"reel/reel_watch_sequence"] && TRHasShorts()) {
        // the next shorts: from the queue (signed-in feed shorts first), as reelWatchEndpoint commands the player fetches one by one
        NSArray *q = nil;
        @synchronized ([NSUserDefaults class]) { q = [[gTRShortsQueue copy] autorelease]; }
        NSInteger start = [body[@"continuation"] length] ? [body[@"continuation"] integerValue] : 0;
        NSString *sp = [body[@"sequenceParams"] isKindOfClass:[NSString class]] ? body[@"sequenceParams"] : @"";
        NSString *seedv = [sp hasPrefix:@"trseq:"] ? [sp substringFromIndex:6] : nil;
        NSMutableArray *ents = [NSMutableArray array];
        for (NSInteger i = start; i < (NSInteger)[q count] && [ents count] < 20; i++) {
            if ([q[i] isEqualToString:seedv ?: @""]) continue;
            NSMutableDictionary *en = [NSMutableDictionary dictionaryWithDictionary:TRShortsCommand(q[i])];
            en[@"command"] = TRShortsCommand(q[i]); // whichever shape this app's entry message has
            [ents addObject:en];
        }
        NSMutableDictionary *sj = [NSMutableDictionary dictionaryWithObject:ents forKey:@"entries"];
        if (start + 20 < (NSInteger)[q count]) sj[@"continuation"] = [NSString stringWithFormat:@"%ld", (long)(start + 20)];
        NSLog(@"[TubeReplacer] bridge reel_watch_sequence: %lu short(s) from %ld (queue %lu, seed %@)", (unsigned long)[ents count], (long)start, (unsigned long)[q count], seedv ?: @"-");
        NSError *e2 = nil;
        id r2 = TRParseJSONInto(TRNormalizeResponse(sj), respClass, parser, endpoint, &e2);
        completion(r2, r2 ? e2 : (e2 ?: TRError(323, @"No shorts.")));
        return;
    }
    if ([endpoint isEqualToString:@"reel/reel_item_watch"] && ([body[@"videoId"] length] || [TRDig(body, @[@"playerRequest", @"videoId"]) length])) {
        // a short: the web reply carries a player response whose streams do not play here, so swap in the one the player endpoint builds
        // (15.x+ send the video id only inside playerRequest)
        NSString *rv = [body[@"videoId"] length] ? body[@"videoId"] : TRDig(body, @[@"playerRequest", @"videoId"]);
        // the Shorts tab's starting short was picked when the tab bar was built: start with the signed-in feed's next unseen short instead
        BOOL fromTab = NO;
        @synchronized ([NSUserDefaults class]) { fromTab = gTRShortsPivotSeed && [rv isEqualToString:gTRShortsPivotSeed]; }
        if (fromTab) TRShortsReshuffle();
        if (fromTab) { NSString *fq = TRShortsFirstUnseen(rv); if (fq) { NSLog(@"[TubeReplacer] bridge reel_item_watch: tab short %@ -> feed short %@", rv, fq); rv = fq; } }
        TRShortsMarkSeen(rv);
        // the web wants the playerRequest part (without it the reply has no overlay/header and the app shows "Something went wrong")
        NSString *pp = TRDig(body, @[@"playerRequest", @"params"]);
        NSDictionary *rb = @{ @"params": [body[@"params"] length] ? body[@"params"] : @"CAUwAQ==",
                              @"playerRequest": @{ @"videoId": rv, @"params": [pp length] ? pp : @"8AEB" },
                              @"disablePlayerResponse": @NO };
        TRPostInnerTube(@"reel/reel_item_watch", rb, ^(NSDictionary *rj, NSInteger rc, NSError *re) {
            NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ http=%ld keys=%@", rv, (long)rc, [rj isKindOfClass:[NSDictionary class]] ? [[rj allKeys] componentsJoinedByString:@","] : @"-");
            NSString *askedRV = rv;
            void (^finish)(NSDictionary *, NSString *, NSString *) = [[^(NSDictionary *pj, NSString *failure, NSString *rv) {
                NSMutableDictionary *out = [rj isKindOfClass:[NSDictionary class]] ? [[rj mutableCopy] autorelease] : [NSMutableDictionary dictionary];
                if (pj) out[@"playerResponse"] = pj;
                NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ player %@", rv, pj ? @"from the player clients" : (failure ?: @"missing"));
                // 15.x reads the old overlay (header, like, subscribe, share); the web now sends view models instead. Build it from the video's details.
                @try {
                    NSDictionary *vd = [pj[@"videoDetails"] isKindOfClass:[NSDictionary class]] ? pj[@"videoDetails"] : @{};
                    NSString *title = vd[@"title"] ?: @"", *author = vd[@"author"] ?: @"", *cid = vd[@"channelId"];
                    __block NSString *avatar = nil;
                    __block void (^findAvatar)(id, int);
                    findAvatar = ^(id o, int d) {
                        if (avatar || d > 40) return;
                        if ([o isKindOfClass:[NSString class]]) { if ([o hasPrefix:@"https://yt3."]) avatar = o; return; }
                        if ([o isKindOfClass:[NSDictionary class]]) { for (id k in o) findAvatar(o[k], d + 1); return; }
                        if ([o isKindOfClass:[NSArray class]]) for (id x in o) findAvatar(x, d + 1);
                    };
                    findAvatar(rj, 0); findAvatar = nil;
                    NSMutableDictionary *hdr = [NSMutableDictionary dictionaryWithDictionary:@{ @"reelTitleText": TRSimpleText(title), @"channelTitleText": TRSimpleText(author) }];
                    if ([avatar length]) hdr[@"channelThumbnail"] = @{ @"thumbnails": @[ @{ @"url": avatar, @"width": @88, @"height": @88 } ] };
                    if ([cid length]) hdr[@"channelNavigationEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": cid } };
                    NSMutableDictionary *ov = [NSMutableDictionary dictionaryWithDictionary:@{ @"style": @(kTRVerticalShortsStyle), @"reelPlayerNavigationModel": @2, @"likeOption": @3, // like and dislike
                        @"reelPlayerHeaderSupportedRenderers": @{ @"reelPlayerHeaderRenderer": hdr } }];
                    NSString *dl = TRRYDDislikeText(rv) ?: @"Dislike", *lk = TRRYDLikeText(rv) ?: @"Like";
                    NSMutableDictionary *lb = [NSMutableDictionary dictionaryWithDictionary:@{ @"target": @{ @"videoId": rv }, @"likeStatus": TRLikeStatusNum(@"INDIFFERENT"), @"likesAllowed": @YES,
                        @"likeCountText": TRSimpleText(lk), @"likeCountWithLikeText": TRSimpleText(lk), @"likeCountWithUnlikeText": TRSimpleText(lk),
                        @"dislikeCountText": TRSimpleText(dl), @"dislikeCountWithDislikeText": TRSimpleText(dl), @"dislikeCountWithUndislikeText": TRSimpleText(dl) }];
                    ov[@"likeButton"] = @{ @"likeButtonRenderer": lb };
                    { // the sound button (bottom right: the sound's picture, opens the sound's page)
                        id pv = TRFindKey(rj, @"pivotButtonRenderer", 0);
                        if (![pv isKindOfClass:[NSDictionary class]]) {
                            // the newer reply has no button, only the sound page's link somewhere in its view models: build the button around it
                            NSMutableArray *bes = [NSMutableArray array]; TRCollectKey(rj, @"browseEndpoint", bes, 0);
                            NSDictionary *snd = nil;
                            for (id be in bes) if ([be isKindOfClass:[NSDictionary class]] && [be[@"browseId"] isEqual:@"FEsfv_audio_pivot"]) { snd = be; break; }
                            if (snd) {
                                NSMutableDictionary *pb = [NSMutableDictionary dictionaryWithObject:@{ @"browseEndpoint": snd } forKey:@"onClickCommand"];
                                if ([avatar length]) pb[@"thumbnail"] = @{ @"thumbnails": @[ @{ @"url": avatar, @"width": @88, @"height": @88 } ] };
                                pb[@"contentDescription"] = [NSString stringWithFormat:@"Original sound - %@", author];
                                pb[@"soundAttributionTitle"] = TRSimpleText([NSString stringWithFormat:@"Original sound - %@", author]);
                                pv = pb;
                            }
                        }
                        if ([pv isKindOfClass:[NSDictionary class]]) ov[@"pivotButton"] = @{ @"pivotButtonRenderer": pv };
                        NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ sound button %@", rv, pv ? @"added" : @"not in the reply");
                    }
                    NSDictionary *sb = TRSubscribeButtonFor(cid, NO);
                    if (sb) ov[@"subscribeButtonRenderer"] = sb;
                    NSMutableData *pb = [NSMutableData data]; uint8_t h2[2] = { 0x0a, (uint8_t)[rv length] };
                    [pb appendBytes:h2 length:2]; [pb appendData:[rv dataUsingEncoding:NSUTF8StringEncoding]];
                    NSString *ent = [pb base64EncodedString];
                    ov[@"shareButton"] = @{ @"buttonRenderer": @{ @"isDisabled": @NO, @"text": TRSimpleText(@"Share"),
                        @"icon": @{ @"iconType": @(TRIconNamed(@[@"SHARE", @"SHARE_ARROW"], 0, @"share")) },
                        @"navigationEndpoint": NSClassFromString(@"YTIShareVideoEndpoint")
                            ? @{ @"shareVideoEndpoint": @{ @"videoId": rv, @"videoTitle": title, @"videoShareURL": [@"https://youtube.com/shorts/" stringByAppendingString:rv], @"hack": @YES } }
                            : @{ @"shareEntityEndpoint": @{ @"serializedShareEntity": ent } } } };
                    // comments: the short's comments panel token -> the Shorts comments sheet (it loads the token through "next")
                    {
                        NSString *ctok = nil, *ccount = nil; NSDictionary *cpanel = nil;
                        for (NSDictionary *ep in ([rj[@"engagementPanels"] isKindOfClass:[NSArray class]] ? rj[@"engagementPanels"] : @[])) {
                            NSDictionary *pr = [ep isKindOfClass:[NSDictionary class]] ? ep[@"engagementPanelSectionListRenderer"] : nil;
                            NSString *pid = [pr[@"panelIdentifier"] description] ?: @"", *tid = [pr[@"targetId"] description] ?: @"";
                            if ([pid rangeOfString:@"comment"].location == NSNotFound && [tid rangeOfString:@"comment"].location == NSNotFound) continue;
                            // the first comments page (not the sort menu's tokens): the same finder the watch page uses
                            ctok = TRFindCommentsToken(pr[@"content"], 0);
                            if (![ctok length]) { id cc = TRFindKey(pr[@"content"], @"continuationCommand", 0); if ([cc isKindOfClass:[NSDictionary class]] && [cc[@"token"] length]) ctok = cc[@"token"]; }
                            cpanel = pr;
                            id ci = TRDig(pr, @[@"header", @"engagementPanelTitleHeaderRenderer", @"contextualInfo"]);
                            ccount = [ci isKindOfClass:[NSDictionary class]] ? (ci[@"simpleText"] ?: TRDig(ci, @[@"runs", @0, @"text"])) : nil;
                            if (ctok) break;
                        }
                        if ([ctok length]) {
                            // the sheet does not load its first page itself: fetch it now and hand the sheet the comments (and the next page's token)
                            __block NSArray *preThreads = nil, *preConts = nil;
                            if (![NSThread isMainThread]) {
                                // the panel can hold several tokens (sort menu, header ...): try them until one gives comment threads
                                NSMutableArray *toks = [NSMutableArray arrayWithObject:ctok];
                                NSMutableArray *ccs = [NSMutableArray array];
                                TRCollectKey(cpanel, @"continuationCommand", ccs, 0);
                                for (id c in ccs) { NSString *t = [c isKindOfClass:[NSDictionary class]] ? c[@"token"] : nil; if ([t isKindOfClass:[NSString class]] && [t length] && ![toks containsObject:t]) [toks addObject:t]; }
                                for (NSUInteger ti = 0; ti < [toks count] && ti < 6 && ![preThreads count]; ti++) {
                                    NSString *tk = toks[ti];
                                    dispatch_semaphore_t csem = dispatch_semaphore_create(0);
                                    dispatch_retain(csem);
                                    TRPostInnerTube(@"next", @{ @"continuation": tk }, ^(NSDictionary *cj, NSInteger cc, NSError *ce) {
                                        @try {
                                            NSDictionary *cn = [cj isKindOfClass:[NSDictionary class]] ? TRNormalizeResponse(cj) : nil;
                                            id ic = TRDig(cn, @[@"continuationContents", @"itemSectionContinuation"]);
                                            if ([ic isKindOfClass:[NSDictionary class]] && [ic[@"contents"] count]) { [preThreads release]; [preConts release]; preThreads = [ic[@"contents"] retain]; preConts = [ic[@"continuations"] retain]; }
                                            else if ([cj isKindOfClass:[NSDictionary class]] && cj[@"engagementPanels"]) {
                                                // a Shorts comments token answers with the comments panel itself: the first page's token is inside it
                                                @synchronized (toks) {
                                                    NSString *inner = TRFindCommentsToken(cj[@"engagementPanels"], 0);
                                                    if ([inner length] && ![toks containsObject:inner]) [toks insertObject:inner atIndex:MIN(ti + 1, [toks count])];
                                                    NSMutableArray *ccs2 = [NSMutableArray array];
                                                    TRCollectKey(cj[@"engagementPanels"], @"continuationCommand", ccs2, 0);
                                                    for (id c in ccs2) { NSString *t = [c isKindOfClass:[NSDictionary class]] ? c[@"token"] : nil; if ([t isKindOfClass:[NSString class]] && [t length] && ![toks containsObject:t]) [toks addObject:t]; }
                                                }
                                            }
                                            NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ comments token %lu/%lu http=%ld keys=%@ threads=%lu", rv, (unsigned long)ti + 1, (unsigned long)[toks count], (long)cc,
                                                  [cj isKindOfClass:[NSDictionary class]] ? [[cj allKeys] componentsJoinedByString:@","] : @"-", (unsigned long)[preThreads count]);
                                        } @catch (NSException *e) {}
                                        dispatch_semaphore_signal(csem);
                                        dispatch_release(csem);
                                    });
                                    dispatch_semaphore_wait(csem, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC));
                                    dispatch_release(csem);
                                }
                            }
                            if (![preThreads count] && ![NSThread isMainThread]) {
                                // the Shorts panel tokens only answer with the panel again: take the comments the way the watch page does (the short's own watch page token)
                                dispatch_semaphore_t wsem = dispatch_semaphore_create(0);
                                dispatch_retain(wsem);
                                TRPostInnerTube(@"next", @{ @"videoId": rv }, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
                                    NSString *wt = [wj isKindOfClass:[NSDictionary class]] ? TRFindCommentsToken(wj, 0) : nil;
                                    if (![wt length]) { NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ watch page comments token missing (http=%ld)", rv, (long)wc); dispatch_semaphore_signal(wsem); dispatch_release(wsem); return; }
                                    TRPostInnerTube(@"next", @{ @"continuation": wt }, ^(NSDictionary *cj, NSInteger cc, NSError *ce) {
                                        @try {
                                            NSDictionary *cn = [cj isKindOfClass:[NSDictionary class]] ? TRNormalizeResponse(cj) : nil;
                                            id ic = TRDig(cn, @[@"continuationContents", @"itemSectionContinuation"]);
                                            if ([ic isKindOfClass:[NSDictionary class]] && [ic[@"contents"] count]) { [preThreads release]; [preConts release]; preThreads = [ic[@"contents"] retain]; preConts = [ic[@"continuations"] retain]; }
                                            NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ comments from the watch page token: http=%ld threads=%lu", rv, (long)cc, (unsigned long)[preThreads count]);
                                        } @catch (NSException *e) {}
                                        dispatch_semaphore_signal(wsem);
                                        dispatch_release(wsem);
                                    });
                                });
                                dispatch_semaphore_wait(wsem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
                                dispatch_release(wsem);
                            }
                            NSMutableDictionary *isr = [NSMutableDictionary dictionaryWithDictionary:@{ @"contents": [preThreads isKindOfClass:[NSArray class]] ? preThreads : @[], @"sectionIdentifier": @"comment-item-section" }];
                            if ([preThreads count]) { if ([preConts count]) isr[@"continuations"] = preConts; }
                            else isr[@"continuations"] = TRContinuations(ctok);
                            NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ comments prefilled: %lu thread(s)", rv, (unsigned long)[preThreads count]);
                            [preThreads autorelease]; [preConts autorelease];
                            NSDictionary *csec = @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": isr } ] } };
                            NSDictionary *cmd = @{ @"showReelsCommentsOverlayCommand": @{ @"commentsSection": csec } };
                            if (kTRVerticalShortsStyle == 11) {
                                // the right-side layout opens comments as an engagement panel
                                NSMutableDictionary *pn = [NSMutableDictionary dictionaryWithDictionary:[cpanel isKindOfClass:[NSDictionary class]] ? cpanel : @{}];
                                pn[@"content"] = csec;
                                if (!pn[@"panelIdentifier"]) pn[@"panelIdentifier"] = @"engagement-panel-comments-section";
                                cmd = @{ @"showReelsCommentsOverlayCommand": @{ @"engagementPanel": @{ @"engagementPanelSectionListRenderer": pn } } };
                            }
                            ov[@"viewCommentsButton"] = @{ @"buttonRenderer": @{ @"isDisabled": @NO, @"text": TRSimpleText([ccount length] ? ccount : @"Comments"),
                                @"icon": @{ @"iconType": @(TRIconNamed(@[@"COMMENT"], 0, @"comment")) }, @"navigationEndpoint": cmd, @"command": cmd } };
                        }
                        NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ comments %@ (%@)", rv, ctok ? @"button added" : @"token missing", ccount ?: @"-");
                    }
                    id menu = TRDig(rj, @[@"overlay", @"reelPlayerOverlayRenderer", @"menu"]);
                    if ([menu isKindOfClass:[NSDictionary class]]) ov[@"menu"] = menu;
                    out[@"overlay"] = @{ @"reelPlayerOverlayRenderer": ov };
                    NSString *nx = TRShortsNeighbour(rv, 1), *pv = TRShortsNeighbour(rv, -1);
                    if (nx) out[@"nextEndpoint"] = TRShortsCommand(nx);
                    if (pv) out[@"prevEndpoint"] = TRShortsCommand(pv);
                    NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ overlay built (channel %@, avatar %@), next %@, prev %@", rv, author, avatar ? @"yes" : @"no", nx ?: @"-", pv ?: @"-");
                } @catch (NSException *oe) { NSLog(@"[TubeReplacer] bridge reel_item_watch: overlay failed %@", oe); }
                NSError *e2 = nil;
                id r2 = TRParseJSONInto(TRNormalizeResponse(out), respClass, parser, endpoint, &e2);
                completion(r2, r2 ? e2 : (e2 ?: TRError(322, failure ?: @"No short.")));
            } copy] autorelease];
            // HD for the short (the same local stream as the watch page), then the overlay
            void (^finishHD)(NSDictionary *, NSString *, NSString *) = [[^(NSDictionary *pj, NSString *failure, NSString *v) {
                if (!pj) { finish(pj, failure, v); return; }
                TRFetchHDFormatsJSON(v, pj, ^(NSArray *adaptive, NSString *hls) {
                    NSDictionary *hj = TRWithHDFormats(pj, adaptive, hls);
                    if (hj != pj) NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ in HD", v);
                    finish(hj, failure, v);
                });
            } copy] autorelease];
            // a short whose streams the player clients refuse: play the next one in its place
            TRFetchPlayerJSON(askedRV, ^(NSDictionary *pj0, NSString *f0) {
                if (pj0) { finishHD(pj0, f0, askedRV); return; }
                NSString *nx = TRShortsNeighbour(askedRV, 1);
                if (![nx length]) { finish(nil, f0, askedRV); return; }
                NSLog(@"[TubeReplacer] bridge reel_item_watch: %@ not playable (%@), playing %@ instead", askedRV, f0, nx);
                TRShortsMarkSeen(nx);
                TRFetchPlayerJSON(nx, ^(NSDictionary *pj1, NSString *f1) { finishHD(pj1, pj1 ? f1 : f0, pj1 ? nx : askedRV); });
            });
        });
        return;
    }
    [body removeObjectForKey:@"context"]; // the old client context is meaningless to today's server
    if ([endpoint hasPrefix:@"upload/"] || [endpoint hasPrefix:@"video_manager/"]) NSLog(@"[TubeReplacer] bridge %@: app body %@", endpoint, body);
    if ([endpoint isEqualToString:@"upload/create"]) {
        TRWaitIdentity();
        NSString *sid = TRDig(body, @[@"resourceId", @"scottyResourceId", @"idP"]) ?: TRDig(body, @[@"resourceId", @"scottyResourceId", @"id"]);
        NSString *fid = body[@"frontendUploadId"] ?: @"";
        NSMutableDictionary *sb = [NSMutableDictionary dictionary];
        if ([gTRMyChannel length]) sb[@"channelId"] = gTRMyChannel;
        if ([sid length]) sb[@"resourceId"] = @{ @"scottyResourceId": @{ @"id": sid } };
        if ([fid length]) sb[@"frontendUploadId"] = fid;
        sb[@"initialMetadata"] = @{ @"title": @{ @"newTitle": @"New video" }, @"description": @{ @"newDescription": @"" }, @"privacy": @{ @"newPrivacy": @"PRIVATE" }, @"draftState": @{ @"isMultiplexDraft": @NO } };
        TRPostStudio(@"upload/createvideo", sb, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSString *vid = wj[@"videoId"] ?: TRFindKey(wj, @"videoId", 0);
            if (![vid isKindOfClass:[NSString class]] || ![vid length] || wc >= 400) { completion(nil, we ?: TRError(320, @"Could not create the video.")); return; }
            @synchronized ([NSNumber class]) { if (!gTRUploadVideos) gTRUploadVideos = [[NSMutableDictionary alloc] init]; if ([fid length]) gTRUploadVideos[fid] = vid; gTRUploadVideos[@"last"] = vid; }
            NSDictionary *idd = @{ @"frontendUploadId": fid, @"videoId": vid };
            NSDictionary *out = @{ @"contents": @[ @{ @"uploadFeedbackItem": @{ @"id": idd, @"id_p": idd, @"idP": idd } } ] };
            NSError *pe = nil; id res = TRParseJSONInto(out, respClass, parser, endpoint, &pe);
            NSLog(@"[TubeReplacer] bridge upload/create: video %@ parse=%@ err=%@", vid, res ? @"ok" : @"nil", pe);
            completion(res, pe);
        });
        return;
    }
    if ([endpoint isEqualToString:@"video_manager/metadata_update"]) {
        NSString *vid = body[@"encryptedVideoId"];
        if (![vid length]) @synchronized ([NSNumber class]) { vid = gTRUploadVideos[@"last"]; }
        NSMutableDictionary *sb = [NSMutableDictionary dictionaryWithObject:vid ?: @"" forKey:@"encryptedVideoId"];
        NSString *t = TRStr(body[@"title"]); NSString *d = TRStr(body[@"description_p"]) ?: TRStr(body[@"description"]);
        if (t) sb[@"title"] = @{ @"newTitle": t };
        if (d) sb[@"description"] = @{ @"newDescription": d };
        sb[@"privacy"] = @{ @"newPrivacy": @"PRIVATE" };
        sb[@"tags"] = @{ @"newTags": body[@"tags"] ?: @[] , @"operation": @"UPDATE_TAGS_OPERATION_REPLACE" };
        TRPostStudio(@"video_manager/metadata_update", sb, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSDictionary *out = @{ @"overallResult": @{ @"resultCode": @(wc < 400 ? 1 : 2) } };
            NSError *pe = nil; id res = TRParseJSONInto(out, respClass, parser, endpoint, &pe);
            completion(res, pe);
        });
        return;
    }
    if ([endpoint isEqualToString:@"browse"] && [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.ytcreator"]
        && [[body[@"browseId"] description] hasPrefix:@"FE"]) {
        TRStBrowse(body, respClass, parser, endpoint, completion);
        return;
    }
    if ([endpoint isEqualToString:@"browse"] && TRIsKidsApp() && [[body[@"browseId"] description] isEqualToString:@"FEkids_home"] && ![body[@"continuation"] length]) {
        TRKidsBrowse(body, respClass, parser, endpoint, completion);
        return;
    }
    if ([endpoint isEqualToString:@"browse"] && TRIsMusicApp()
        && ([[body[@"browseId"] description] hasPrefix:@"FEmusic_"] || [[body[@"browseId"] description] isEqualToString:@"FEwhat_to_watch"]
            || [[body[@"browseId"] description] isEqualToString:@"default"]) && ![body[@"continuation"] length]) {
        TRMusicBrowse(body, respClass, parser, endpoint, completion);
        return;
    }
    BOOL gamingHome = NO; // this request is Gaming's home (per request: several browses run at once)
    if ([endpoint isEqualToString:@"browse"] && [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.youtubegaming"]) {
        // YouTube Gaming's own feeds are gone from the web: its home / collections show the regular recommendations, its channel list the subscriptions
        NSString *gb = [body[@"browseId"] description];
        gamingHome = [gb isEqualToString:@"FEgaming_home"];
        if ([gb isEqualToString:@"FEgaming_home"] || [gb isEqualToString:@"FEgaming_collection"]) { body[@"browseId"] = @"FEwhat_to_watch"; NSLog(@"[TubeReplacer] bridge: gaming %@ -> FEwhat_to_watch", gb); }
        else if ([gb hasPrefix:@"FEgaming_channels"]) { body[@"browseId"] = @"FEsubscriptions"; NSLog(@"[TubeReplacer] bridge: gaming %@ -> FEsubscriptions", gb); }
    }
    if ([endpoint isEqualToString:@"browse"] && TRIsTVApp()) {
        // YouTube TV's feeds are not on the web: home / guide show the regular recommendations, the library the user's library
        NSString *tb = [body[@"browseId"] description];
        if ([tb hasPrefix:@"FEunplugged_library"]) { body[@"browseId"] = @"FElibrary"; NSLog(@"[TubeReplacer] bridge: tv %@ -> FElibrary", tb); }
        else if ([tb hasPrefix:@"FEunplugged_"]) { body[@"browseId"] = @"FEwhat_to_watch"; NSLog(@"[TubeReplacer] bridge: tv %@ -> FEwhat_to_watch", tb); }
    }
    if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FEmy_videos"]) {
        // the upload / "my videos" page of the old app: the web has no such browse id (HTTP 400), use the channel's Videos tab
        TRWaitIdentity();
        if ([gTRMyChannel length]) { body[@"browseId"] = gTRMyChannel; body[@"params"] = @"EgZ2aWRlb3PyBgQKAjoA"; NSLog(@"[TubeReplacer] bridge: FEmy_videos -> own channel videos"); }
    }
    if ([endpoint hasPrefix:@"share/"]) {
        NSLog(@"[TubeReplacer] bridge %@ (%@): app body %@", endpoint, NSStringFromClass(respClass), body);
        // The apps' own share panel: the target list comes from get_share_panel, a tap posts send_share and the answer's
        // navigation endpoint (copy / system activity / mail / messages) is carried out by the matching sharer.
        if ([endpoint isEqualToString:@"share/get_share_panel"] || [endpoint isEqualToString:@"share/send_share"]) {
            NSString *vid = TRShareVideoID(body);
            if ([vid length]) {
                NSDictionary *pj = [endpoint isEqualToString:@"share/send_share"] ? TRSendShareJSON(vid, body) : TRSharePanelJSON(vid, body);
                NSError *perr = nil;
                id res = pj ? TRParseJSONInto(pj, respClass, parser, endpoint, &perr) : nil;
                NSLog(@"[TubeReplacer] bridge %@: answered locally for %@ -> %@ (%@)", endpoint, vid, res ? @"ok" : @"no result", perr);
                if (res) { completion(res, nil); return; }
            }
        }
        NSString *svid = body[@"videoId"] ?: TRDig(body, @[@"target", @"videoId"]) ?: TRDig(body, @[@"serializedSharedEntity"]);
        if (![body[@"serializedSharedEntity"] length] && [svid length] < 100 && [svid length]) {
            NSMutableData *pb = [NSMutableData data]; uint8_t hdr[2] = { 0x0a, (uint8_t)[svid length] };
            [pb appendBytes:hdr length:2]; [pb appendData:[svid dataUsingEncoding:NSUTF8StringEncoding]];
            body[@"serializedSharedEntity"] = [pb base64EncodedString];
            body[@"commands"] = @[ @{ @"clickTrackingParams": @"", @"copyLinkCommand": @{} } ];
        }
        NSString *sent = body[@"serializedSharedEntity"];
        NSString *pvid = nil;
        { NSString *e2 = [sent stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: sent;
          e2 = [[e2 stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
          while ([e2 length] % 4) e2 = [e2 stringByAppendingString:@"="];
          NSData *d2 = [[NSData dataWithBase64EncodedString:e2] retain];
          if ([d2 length] > 2) { const uint8_t *b2 = [d2 bytes]; if (b2[0] == 0x0a && (NSUInteger)b2[1] + 2 <= [d2 length]) pvid = [[[NSString alloc] initWithBytes:b2 + 2 length:b2[1] encoding:NSUTF8StringEncoding] autorelease]; }
          [d2 release]; }
        if ([pvid length]) {
            TRPresentSystemShare(pvid);
            id empty = nil;
            if (!parser) empty = [NSData data];
            else @try { empty = [parser performSelector:@selector(parse:) withObject:[NSData data]]; } @catch (NSException *e) {}
            completion(empty, empty ? nil : TRError(306, @"Unsupported request."));
            return;
        }
    }

    if ([endpoint isEqualToString:@"search/get_suggestions"]) {
        // Gaming's search box: suggestions from the public suggest service, as searchSuggestionRenderers
        NSString *q = body[@"input"] ?: body[@"query"] ?: @"";
        NSString *u = [NSString stringWithFormat:@"https://suggestqueries.google.com/complete/search?client=youtube&ds=yt&q=%@", [q stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: @""];
        NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:8];
        [NSURLConnection sendAsynchronousRequest:rq queue:TRBridgeQueue() completionHandler:^(NSURLResponse *r, NSData *d, NSError *err) {
            NSMutableArray *items = [NSMutableArray array];
            @try {
                NSString *t = d ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] : nil;
                NSRange a = [t rangeOfString:@"["], b = [t rangeOfString:@")" options:NSBackwardsSearch];
                if (a.location != NSNotFound && b.location != NSNotFound && b.location > a.location) {
                    NSData *jd = [[t substringWithRange:NSMakeRange(a.location, b.location - a.location)] dataUsingEncoding:NSUTF8StringEncoding];
                    id arr = [NSJSONSerialization JSONObjectWithData:jd options:0 error:nil];
                    id list = [arr isKindOfClass:[NSArray class]] && [arr count] > 1 ? arr[1] : nil;
                    for (id e in ([list isKindOfClass:[NSArray class]] ? list : @[])) {
                        NSString *sg = [e isKindOfClass:[NSArray class]] ? e[0] : e;
                        if ([sg isKindOfClass:[NSString class]] && [sg length])
                            [items addObject:@{ @"searchSuggestionRenderer": @{ @"suggestion": TRSimpleText(sg), @"navigationEndpoint": @{ @"searchEndpoint": @{ @"query": sg } } } }];
                    }
                }
            } @catch (NSException *e) {}
            NSLog(@"[TubeReplacer] bridge search suggestions for '%@': %lu", q, (unsigned long)[items count]);
            NSDictionary *out = @{ @"contents": @[ @{ @"searchSuggestionsSectionRenderer": @{ @"contents": items } } ] };
            NSError *pe = nil; id res = TRParseJSONInto(out, respClass, parser, endpoint, &pe);
            completion(res, res ? nil : pe);
        }];
        return;
    }

    if ([endpoint isEqualToString:@"playlist/get_add_to_playlist"] || [endpoint isEqualToString:@"picker/get_playlists_for_add_to"]) {
        // the "Add to" sheet: the signed-in account's playlists, each marked with whether it already holds the video
        NSMutableDictionary *wb = [NSMutableDictionary dictionary];
        id vids = body[@"videoIds"] ?: body[@"videoIdsArray"];
        if ([vids isKindOfClass:[NSString class]]) vids = @[ vids ];
        if ([vids count]) wb[@"videoIds"] = vids;
        if ([body[@"playlistId"] length]) wb[@"playlistId"] = body[@"playlistId"];
        wb[@"excludeWatchLater"] = @NO;
        BOOL oldPicker = [endpoint hasPrefix:@"picker/"];
        NSLog(@"[TubeReplacer] bridge %@: app body %@", endpoint, body);
        TRPostInnerTube(@"playlist/get_add_to_playlist", wb, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSMutableArray *opts = [NSMutableArray array];
            NSMutableArray *found = [NSMutableArray array];
            TRCollectKey(wj, @"playlistAddToOptionRenderer", found, 0);
            for (NSDictionary *o in found) {
                if (![o isKindOfClass:[NSDictionary class]] || ![o[@"playlistId"] length]) continue;
                NSMutableDictionary *n = [NSMutableDictionary dictionary];
                n[@"playlistId"] = o[@"playlistId"];
                n[@"title"] = TRSimpleText(TRTextOf(o[@"title"]) ?: o[@"playlistId"]);
                if (o[@"shortBylineText"]) n[@"shortBylineText"] = TRSimpleText(TRTextOf(o[@"shortBylineText"]) ?: @"");
                if (o[@"privacy"]) n[@"privacy"] = o[@"privacy"];
                if (o[@"containsSelectedVideos"]) n[@"containsSelectedVideos"] = o[@"containsSelectedVideos"];
                if (o[@"privacyIcon"]) n[@"privacyIcon"] = o[@"privacyIcon"];
                if (o[@"addToPlaylistServiceEndpoint"]) n[@"addToPlaylistServiceEndpoint"] = o[@"addToPlaylistServiceEndpoint"];
                if (o[@"removeFromPlaylistServiceEndpoint"]) n[@"removeFromPlaylistServiceEndpoint"] = o[@"removeFromPlaylistServiceEndpoint"];
                [opts addObject:@{ @"playlistAddToOptionRenderer": n }];
            }
            NSLog(@"[TubeReplacer] bridge %@: http=%ld err=%@ %lu playlist(s)", endpoint, (long)wc, we, (unsigned long)[opts count]);
            if (wc >= 400 || !wj) { completion(nil, we ?: TRError(309, @"Could not load playlists.")); return; }
            NSDictionary *out = oldPicker ? @{ @"playlists": opts } : @{ @"contents": @[ @{ @"addToPlaylistRenderer": @{ @"playlists": opts } } ] };
            NSError *pe = nil; id res = TRParseJSONInto(out, respClass, parser, endpoint, &pe);
            completion(res, res ? nil : pe);
        });
        return;
    }

    if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FEcomment_replies"] && [body[@"params"] length]) {
        // the replies panel of a comment thread: the reply token comes back as params
        TRPostInnerTube(@"next", @{ @"continuation": body[@"params"] }, ^(NSDictionary *rj, NSInteger rc, NSError *re) {
            NSMutableArray *list = [NSMutableArray array];
            NSArray *cmds = rj[@"onResponseReceivedEndpoints"] ?: rj[@"onResponseReceivedCommands"] ?: rj[@"onResponseReceivedActions"];
            for (NSDictionary *c in ([cmds isKindOfClass:[NSArray class]] ? cmds : @[])) {
                NSArray *items = TRDig(c, @[@"appendContinuationItemsAction", @"continuationItems"]) ?: TRDig(c, @[@"reloadContinuationItemsCommand", @"continuationItems"]);
                for (id it in ([items isKindOfClass:[NSArray class]] ? items : @[])) {
                    NSMutableDictionary *cr = TRCommentRendererFrom(it, rj, NULL, NULL);
                    if (cr) { cr[@"isTopLevelComment"] = @NO; [list addObject:@{ @"commentThreadRenderer": @{ @"comment": @{ @"commentRenderer": cr } } }]; }
                }
            }
            NSLog(@"[TubeReplacer] bridge replies panel: http=%ld replies=%lu", (long)rc, (unsigned long)[list count]);
            NSDictionary *sl = @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": list } } ] } };
            NSDictionary *json = @{ @"contents": @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": @[ @{ @"tabRenderer": @{ @"selected": @YES, @"content": sl } } ] } } };
            NSError *pe = nil;
            id res = [list count] ? TRParseJSONInto(json, respClass, parser, endpoint, &pe) : nil;
            completion(res, res ? pe : (re ?: TRError(309, @"Could not load replies.")));
        });
        return;
    }

    if ([endpoint hasPrefix:@"comment/"] || [endpoint hasPrefix:@"comments/"] || [NSStringFromClass(respClass) hasPrefix:@"YTIComment"] || [NSStringFromClass(respClass) hasPrefix:@"YTICreateComment"]) {
        NSString *cls = NSStringFromClass(respClass);
        NSLog(@"[TubeReplacer] bridge comment endpoint %@ (%@): %@", endpoint, cls, body);
        // replies of a comment: the app sends the reply token as `continuation`
        if ([cls isEqualToString:@"YTICommentRepliesResponse"] && [body[@"continuation"] length]) {
            TRPostInnerTube(@"next", @{ @"continuation": body[@"continuation"] }, ^(NSDictionary *rj, NSInteger rc, NSError *re) {
                NSMutableArray *list = [NSMutableArray array];
                NSString *next = nil;
                NSArray *cmds = rj[@"onResponseReceivedEndpoints"] ?: rj[@"onResponseReceivedCommands"] ?: rj[@"onResponseReceivedActions"];
                for (NSDictionary *c in ([cmds isKindOfClass:[NSArray class]] ? cmds : @[])) {
                    NSArray *items = TRDig(c, @[@"appendContinuationItemsAction", @"continuationItems"]) ?: TRDig(c, @[@"reloadContinuationItemsCommand", @"continuationItems"]);
                    for (id it in ([items isKindOfClass:[NSArray class]] ? items : @[])) {
                        NSString *tk = TRContinuationToken(it);
                        if (tk) { next = tk; continue; }
                        NSMutableDictionary *cr = TRCommentRendererFrom(it, rj, NULL, NULL);
                        if (cr) { cr[@"avatarSize"] = @2; cr[@"isTopLevelComment"] = @NO; [list addObject:@{ @"commentRenderer": cr }]; }
                    }
                }
                NSLog(@"[TubeReplacer] bridge replies: http=%ld replies=%lu", (long)rc, (unsigned long)[list count]);
                NSMutableDictionary *rr = [NSMutableDictionary dictionaryWithObject:list forKey:@"contents"];
                if (next) rr[@"continuations"] = TRContinuations(next);
                NSError *pe = nil;
                id res = TRParseJSONInto(@{ @"contents": @{ @"commentRepliesRenderer": rr } }, respClass, parser, endpoint, &pe);
                completion(res, pe);
            });
            return;
        }
        // writes (new comment / reply / vote): replay on the web, answer with the comment as it now exists
        NSMutableDictionary *wb = [body mutableCopy];
        NSString *text = body[@"commentText"];
        NSString *webEndpoint = endpoint;
        TRPostInnerTube(webEndpoint, wb, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSLog(@"[TubeReplacer] bridge %@: http=%ld err=%@ keys=%@", endpoint, (long)wc, we, [wj allKeys]);
            if (!wj || wc >= 400) { completion(nil, we ?: TRError(308, @"Could not post the comment.")); return; }
            NSMutableDictionary *real = nil;
            id vmv = TRFindKey(wj, @"commentViewModel", 0);
            if ([vmv isKindOfClass:[NSDictionary class]]) real = TRCommentRendererFrom(@{ @"commentViewModel": vmv }, wj, NULL, NULL);
            NSLog(@"[TubeReplacer] bridge %@: server comment entity %@", endpoint, real ? @"found" : @"missing");
            NSString *newId = nil;
            id idv = TRFindKey(wj, @"commentId", 0);
            if ([idv isKindOfClass:[NSString class]]) newId = idv;
            NSDictionary *prm = TRAccountParams();
            NSMutableDictionary *cr = [NSMutableDictionary dictionary];
            if ([newId length]) cr[@"commentId"] = newId;
            if ([text length]) cr[@"contentText"] = TRSimpleText(text);
            cr[@"authorText"] = TRSimpleText(prm[@"fullName"] ?: prm[@"userEmail"] ?: @"You");
            NSString *myPh = [gTRProfilePhoto length] ? gTRProfilePhoto : prm[@"avatar"];
            if ([myPh length]) cr[@"authorThumbnail"] = @{ @"thumbnails": @[ @{ @"url": myPh, @"width": @48, @"height": @48 } ] };
            cr[@"publishedTimeText"] = TRSimpleText(@"Just now");
            cr[@"isLiked"] = @NO; cr[@"likeCount"] = @0; cr[@"voteStatus"] = @2;
            cr[@"actionButtons"] = @{ @"commentActionButtonsRenderer": @{ @"likeButton": TRCommentToggle(16, @""), @"dislikeButton": TRCommentToggle(51, @"Dislike"),
                                                                             @"replyButton": @{ @"buttonRenderer": @{ @"text": TRSimpleText(@"Reply") } } } };
            if (real) cr = real;
            NSDictionary *out;
            if ([cls isEqualToString:@"YTICreateCommentReplyResponse"]) out = @{ @"contents": @{ @"commentRenderer": cr } };
            else if ([cls isEqualToString:@"YTICreateCommentResponse"]) out = @{ @"contents": @{ @"commentThreadRenderer": @{ @"comment": @{ @"commentRenderer": cr } } } };
            else out = @{};
            NSError *pe = nil;
            id res = TRParseJSONInto(out, respClass, parser, endpoint, &pe);
            completion(res, pe);
        });
        return;
    }

    if ([endpoint isEqualToString:@"player"]) {
        NSString *videoID = body[@"videoId"];
        if (![videoID length]) { completion(nil, TRError(302, @"No video id.")); return; }
        TRFetchPlayerJSON(videoID, ^(NSDictionary *json00, NSString *failure) {
            if (!json00) { completion(nil, TRError(303, failure ?: @"No playable stream.")); return; }
            TRPrepareLive(json00, ^(NSDictionary *json0) {
            @try { TRReportWatch(videoID, @([[TRDig(json0, @[@"videoDetails", @"lengthSeconds"]) description] intValue]), json0); } @catch (NSException *wex) {}
            // HD (2.3+ ... 13.x): add separate video/audio streams that play, the app merges them; muxed 360p stays as the fallback
            TRFetchHDFormatsJSON(videoID, json0, ^(NSArray *adaptive, NSString *hls) {
            NSDictionary *json = json0;
            if ([adaptive count] && [adaptive[0][@"muxed"] boolValue] && [TRDig(json0, @[@"streamingData", @"formats"]) count]) {
                NSMutableDictionary *mj = [[json0 mutableCopy] autorelease];
                NSMutableDictionary *sd = [[json0[@"streamingData"] mutableCopy] autorelease];
                NSMutableArray *fm = [NSMutableArray arrayWithArray:sd[@"formats"]];
                NSUInteger at = 0;
                for (NSDictionary *a0 in adaptive) { NSMutableDictionary *mf = [NSMutableDictionary dictionaryWithDictionary:a0]; [mf removeObjectForKey:@"muxed"]; [fm insertObject:mf atIndex:at++]; }
                sd[@"formats"] = fm;
                mj[@"streamingData"] = sd;
                json = mj;
                NSLog(@"[TubeReplacer] bridge player: HD for %@: %lu muxed HD format(s)", videoID, (unsigned long)[adaptive count]);
            } else if ([adaptive count] && [TRDig(json0, @[@"streamingData", @"formats"]) count]) {
                NSMutableDictionary *mj = [[json0 mutableCopy] autorelease];
                NSMutableDictionary *sd = [[json0[@"streamingData"] mutableCopy] autorelease];
                sd[@"adaptiveFormats"] = adaptive;
                if (TRHDOnlyMode()) [sd removeObjectForKey:@"formats"]; // explicit HD quality: HD streams only
                mj[@"streamingData"] = sd;
                json = mj;
                NSLog(@"[TubeReplacer] bridge player: HD for %@: %lu adaptive streams", videoID, (unsigned long)[adaptive count]);
            } else if ([hls length] && [TRDig(json0, @[@"streamingData", @"formats"]) count]) {
                NSMutableDictionary *mj = [[json0 mutableCopy] autorelease];
                NSMutableDictionary *sd = [[json0[@"streamingData"] mutableCopy] autorelease];
                sd[@"hlsManifestUrl"] = hls;
                [sd removeObjectForKey:@"formats"]; // the apps take a listed muxed 360p stream before the HLS one
                mj[@"streamingData"] = sd;
                json = mj;
                NSLog(@"[TubeReplacer] bridge player: HD for %@ via HLS", videoID);
            }
            if (![TRDig(json0, @[@"streamingData", @"formats"]) count] && ([adaptive count] || [hls length])) {
                // the answers that get past the bot check have no muxed 360p, so none of the HD branches above applied and the app
                // was left with that answer's own separate streams / HLS link, which never start (endless loading on 12.x):
                // give it the tweak's local HD stream only
                NSMutableDictionary *mj = [[json0 mutableCopy] autorelease];
                NSMutableDictionary *sd = [NSMutableDictionary dictionaryWithDictionary:[json0[@"streamingData"] isKindOfClass:[NSDictionary class]] ? json0[@"streamingData"] : @{}];
                [sd removeObjectForKey:@"dashManifestUrl"];
                NSString *how = nil;
                if ([adaptive count] && [adaptive[0][@"muxed"] boolValue]) {
                    NSMutableArray *fm = [NSMutableArray array];
                    for (NSDictionary *a0 in adaptive) { NSMutableDictionary *mf = [NSMutableDictionary dictionaryWithDictionary:a0]; [mf removeObjectForKey:@"muxed"]; [fm addObject:mf]; }
                    sd[@"formats"] = fm; [sd removeObjectForKey:@"adaptiveFormats"]; [sd removeObjectForKey:@"hlsManifestUrl"];
                    how = [NSString stringWithFormat:@"%lu muxed HD format(s)", (unsigned long)[fm count]];
                } else if ([hls length]) {
                    sd[@"hlsManifestUrl"] = hls; [sd removeObjectForKey:@"adaptiveFormats"];
                    how = @"the local HLS stream";
                } else {
                    sd[@"adaptiveFormats"] = adaptive; [sd removeObjectForKey:@"hlsManifestUrl"];
                    how = [NSString stringWithFormat:@"%lu adaptive stream(s)", (unsigned long)[adaptive count]];
                }
                mj[@"streamingData"] = sd;
                json = mj;
                NSLog(@"[TubeReplacer] bridge player: no muxed 360p for %@, playing %@", videoID, how);
            }
            if (majorVersion() <= 10 && [TRDig(json, @[@"streamingData", @"formats"]) count] && [TRDig(json, @[@"streamingData", @"adaptiveFormats"]) count]
                && !([adaptive count] && ![adaptive[0][@"muxed"] boolValue])) {
                // 10.x on 64-bit devices picks the separate video/audio (adaptive) streams when there are any, and its
                // adaptive player never starts with today's stream URLs (the video sits on the play button). The muxed
                // streams (360p plus the HD ones above) play, so 10.x gets only those.
                NSMutableDictionary *mj = [[json mutableCopy] autorelease];
                NSMutableDictionary *sd = [[json[@"streamingData"] mutableCopy] autorelease];
                [sd removeObjectForKey:@"adaptiveFormats"]; [sd removeObjectForKey:@"dashManifestUrl"];
                mj[@"streamingData"] = sd;
                json = mj;
                NSLog(@"[TubeReplacer] bridge player: 10.x gets the muxed streams only for %@", videoID);
            }
            if (majorVersion() >= 12 && NSClassFromString(@"YTIOfflineabilityRenderer") && ![TRDig(json, @[@"videoDetails", @"isLive"]) boolValue]
                && ![TRDig(json, @[@"playabilityStatus", @"offlineability"]) isKindOfClass:[NSDictionary class]]) @try {
                // the Download button under the video (the watch page's offline placeholder) only turns into the app's download button when
                // the player answer says the video can be saved; the iOS client said so, the answers that get past the bot check do not
                NSMutableDictionary *mj = [[json mutableCopy] autorelease];
                NSMutableDictionary *ps = [NSMutableDictionary dictionaryWithDictionary:[json[@"playabilityStatus"] isKindOfClass:[NSDictionary class]] ? json[@"playabilityStatus"] : @{ @"status": @"OK" }];
                ps[@"offlineability"] = @{ @"offlineabilityRenderer": @{ @"offlineable": @YES, @"formats": @[
                    @{ @"name": TRSimpleText(@"Low (144p)"), @"formatType": @"LD", @"availabilityType": @"OFFLINEABILITY_AVAILABILITY_TYPE_FULL" },
                    @{ @"name": TRSimpleText(@"Medium (360p)"), @"formatType": @"SD", @"availabilityType": @"OFFLINEABILITY_AVAILABILITY_TYPE_FULL" },
                    @{ @"name": TRSimpleText(@"High (720p)"), @"formatType": @"HD", @"availabilityType": @"OFFLINEABILITY_AVAILABILITY_TYPE_FULL" } ] } };
                if (!ps[@"playableOffline"]) ps[@"playableOffline"] = @YES;
                mj[@"playabilityStatus"] = ps;
                json = mj;
            } @catch (NSException *e) {}
            {
                NSDictionary *sdl = [json[@"streamingData"] isKindOfClass:[NSDictionary class]] ? json[@"streamingData"] : @{};
                NSLog(@"[TubeReplacer] bridge player: streamingData for %@: formats=%lu adaptive=%lu hls=%@ dash=%@ live=%d", videoID,
                      (unsigned long)[sdl[@"formats"] count], (unsigned long)[sdl[@"adaptiveFormats"] count],
                      [sdl[@"hlsManifestUrl"] length] ? @"yes" : @"no", [sdl[@"dashManifestUrl"] length] ? @"yes" : @"no",
                      TRDig(json, @[@"videoDetails", @"isLive"]) ? 1 : 0);
            }
            // captions.x answers the app's track requests from this cache. The plain-URL
            // clients (android/ios) hand out no caption list, so ask the web client for it.
            void (^finishNow)(NSDictionary *) = ^(NSDictionary *pj) {
                NSDictionary *outJSON = pj;
                // the apps that read the track list from the player response (10.x: ...TrackListRenderer, 11.x+: ...TracklistRenderer)
                Class ctl = NSClassFromString(@"YTIPlayerCaptionsTracklistRenderer") ?: NSClassFromString(@"YTIPlayerCaptionsTrackListRenderer");
                // 13.x already reads the track list from the player response (its "tracklist" caption classes), like 14.x+
                BOOL native = (ctl != nil && majorVersion() >= 14) ||
                              (ctl != nil && majorVersion() == 13 && (NSClassFromString(@"YTTracklistCaptionDownloadWorker") || NSClassFromString(@"YTOfflineTracklistCaptionController"))) || (ctl != nil &&
                              NSClassFromString(@"YTICaptionService") == nil && NSClassFromString(@"YTCaptionService") != nil &&
                              ([NSClassFromString(@"YTCaptionTrack") instancesRespondToSelector:NSSelectorFromString(@"initWithLanguageCode:trackName:VSSID:URL:trackType:")] ||
                               [NSClassFromString(@"YTCaptionTrack") instancesRespondToSelector:NSSelectorFromString(@"initWithID:languageCode:languageName:trackName:VSSID:URL:trackDisplayName:trackType:")]));
                if (!TRHasCaptionTracks(videoID) && TRHasTranscript(videoID)) {
                    // no usable track list: offer the transcript as a single track
                    TRCacheCaptionTracks(videoID, @[ @{ @"baseUrl": @"https://www.youtube.com/api/timedtext?tr=1", @"languageCode": @"en", @"name": @{ @"simpleText": @"Captions" }, @"vssId": @".en" } ]);
                }
                if (TRHasCaptionTracks(videoID) && !native) {
                    // older apps expect captions.playerCaptionsRenderer.baseUrl (the old timedtext "list" URL)
                    NSMutableDictionary *mj = [[pj mutableCopy] autorelease];
                    mj[@"captions"] = @{ @"playerCaptionsRenderer": @{ @"baseUrl": TRCaptionBaseURL(videoID) ?: @"" } };
                    outJSON = mj;
                } else if (native && TRHasCaptionTracks(videoID)) {
                    NSMutableDictionary *mj = [[pj mutableCopy] autorelease];
                    // keep the player's own list (audio tracks, default audio track, translation languages decide whether captions show up) and swap the URLs
                    NSDictionary *origTl = TRDig(json, @[@"captions", @"playerCaptionsTracklistRenderer"]) ?: TRDig(pj, @[@"captions", @"playerCaptionsTracklistRenderer"]);
                    NSMutableDictionary *tl = [NSMutableDictionary dictionaryWithDictionary:[origTl isKindOfClass:[NSDictionary class]] ? origTl : @{}];
                    tl[@"captionTracks"] = TRCaptionTrackJSON(videoID, [origTl isKindOfClass:[NSDictionary class]] ? origTl[@"captionTracks"] : nil);
                    if (![tl[@"audioTracks"] isKindOfClass:[NSArray class]] || ![tl[@"audioTracks"] count]) {
                        // the newer apps only offer the tracks an audio track points at
                        NSMutableArray *idx = [NSMutableArray array];
                        for (NSUInteger i = 0; i < [tl[@"captionTracks"] count]; i++) [idx addObject:@(i)];
                        tl[@"audioTracks"] = @[ @{ @"captionTrackIndices": idx, @"visibility": @"UNKNOWN", @"hasDefaultTrack": @NO,
                                                   @"captionsInitialState": @"CAPTIONS_INITIAL_STATE_OFF_RECOMMENDED" } ];
                        tl[@"defaultAudioTrackIndex"] = @0;
                    } else {
                        // the swapped list may be shorter than the web's: keep the indices inside it
                        NSUInteger n = [tl[@"captionTracks"] count];
                        NSMutableArray *ats = [NSMutableArray array];
                        for (NSDictionary *at in tl[@"audioTracks"]) {
                            if (![at isKindOfClass:[NSDictionary class]]) continue;
                            NSMutableDictionary *m2 = [[at mutableCopy] autorelease];
                            NSMutableArray *ix = [NSMutableArray array];
                            for (id i in ([at[@"captionTrackIndices"] isKindOfClass:[NSArray class]] ? at[@"captionTrackIndices"] : @[])) if ([i unsignedIntegerValue] < n) [ix addObject:i];
                            if (![ix count]) for (NSUInteger i = 0; i < n; i++) [ix addObject:@(i)];
                            m2[@"captionTrackIndices"] = ix;
                            if ([m2[@"defaultCaptionTrackIndex"] unsignedIntegerValue] >= n) [m2 removeObjectForKey:@"defaultCaptionTrackIndex"];
                            [ats addObject:m2];
                        }
                        tl[@"audioTracks"] = ats;
                    }
                    mj[@"captions"] = @{ @"playerCaptionsTracklistRenderer": tl };
                    outJSON = mj;
                }
                { NSString *sp = TRDig(outJSON, @[@"storyboards", @"playerStoryboardSpecRenderer", @"spec"]);
                  if ([sp isKindOfClass:[NSString class]] && [sp length]) {
                      NSString *fx = TRStoryboardUsesComponents() ? sp : TRFixStoryboardSpec(sp);
                      NSLog(@"[TubeReplacer] bridge player: storyboard spec for %@: %@ -> %@", videoID, sp, fx);
                      NSMutableDictionary *mj2 = [[outJSON mutableCopy] autorelease];
                      NSMutableDictionary *sbs = [[outJSON[@"storyboards"] mutableCopy] autorelease];
                      NSMutableDictionary *sbr = [[sbs[@"playerStoryboardSpecRenderer"] mutableCopy] autorelease];
                      sbr[@"spec"] = fx; sbs[@"playerStoryboardSpecRenderer"] = sbr; mj2[@"storyboards"] = sbs;
                      outJSON = mj2;
                  } }
                // creator end cards (the grey squares over the video on v12): strip the signed ?sqp=&rs= query from the card images, and give video cards the plain 16:9 thumbnail
                if (majorVersion() <= 12) @try {
                    NSData *ed = [NSJSONSerialization dataWithJSONObject:outJSON options:0 error:nil];
                    id emj = ed ? [NSJSONSerialization JSONObjectWithData:ed options:NSJSONReadingMutableContainers error:nil] : nil;
                    NSMutableArray *els = [NSMutableArray array];
                    if (emj) TRCollectKey(emj, @"endscreenElementRenderer", els, 0);
                    int efix = 0;
                    for (id el in els) {
                        if (![el isKindOfClass:[NSMutableDictionary class]]) continue;
                        { NSMutableDictionary *dump = [NSMutableDictionary dictionaryWithDictionary:el]; [dump removeObjectsForKeys:@[@"trackingParams", @"impressionUrls", @"hovercardShowUrls", @"hovercardDismissUrls"]];
                          NSData *dd = [NSJSONSerialization dataWithJSONObject:dump options:0 error:nil];
                          NSLog(@"[TubeReplacer] end card (before): %@", dd ? [[[NSString alloc] initWithData:dd encoding:NSUTF8StringEncoding] autorelease] : @"?"); }
                        { // v12 shows a bare grey button when the parsed style is not 1-4 (it picks the thumbnail view by that number): hand it the number
                          NSDictionary *smap = @{ @"VIDEO": @1, @"PLAYLIST": @2, @"CHANNEL": @3, @"WEBSITE": @4 };
                          NSNumber *sn = [el[@"style"] isKindOfClass:[NSString class]] ? smap[el[@"style"]] : nil;
                          if (sn) { el[@"style"] = sn; efix++; } }
                        NSMutableDictionary *im = el[@"image"];
                        NSMutableArray *ths = [im isKindOfClass:[NSMutableDictionary class]] && [im[@"thumbnails"] isKindOfClass:[NSMutableArray class]] ? im[@"thumbnails"] : nil;
                        NSString *evid = TRDig(el, @[@"endpoint", @"watchEndpoint", @"videoId"]);
                        if ([evid isKindOfClass:[NSString class]] && [evid length] && ([[el[@"style"] description] isEqualToString:@"VIDEO"] || [[el[@"style"] description] isEqualToString:@"1"])) {
                            im[@"thumbnails"] = @[ @{ @"url": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", evid], @"width": @320, @"height": @180 } ];
                            efix++; continue;
                        }
                        for (id t in ths) {
                            NSString *u = [t isKindOfClass:[NSMutableDictionary class]] ? t[@"url"] : nil;
                            NSRange q = [u rangeOfString:@"?"];
                            if (q.location != NSNotFound && [u rangeOfString:@"ytimg.com"].location != NSNotFound) { t[@"url"] = [u substringToIndex:q.location]; efix++; }
                            if (![t[@"width"] intValue] || ![t[@"height"] intValue]) { t[@"width"] = @160; t[@"height"] = @160; efix++; }
                        }
                        { NSData *d2 = [NSJSONSerialization dataWithJSONObject:im ?: @{} options:0 error:nil];
                          NSLog(@"[TubeReplacer] end card (after) image: %@", d2 ? [[[NSString alloc] initWithData:d2 encoding:NSUTF8StringEncoding] autorelease] : @"?"); }
                    }
                    NSLog(@"[TubeReplacer] bridge player: %lu end card(s), %d image(s) simplified", (unsigned long)[els count], efix);
                    if (efix && [emj isKindOfClass:[NSDictionary class]]) outJSON = emj;
                } @catch (NSException *e) {}
                NSLog(@"[TubeReplacer] bridge player: captions for %@: %@ (native=%d)", videoID, TRHasCaptionTracks(videoID) ? @"yes" : @"none", native);
                NSError *err2 = nil;
                if (majorVersion() >= 16) { outJSON = TRStripKeys(outJSON, @[@"featurePlayerOverlayRenderer", @"playerOverlayLayerRenderer", @"elementRenderer"]); if ([outJSON isKindOfClass:[NSDictionary class]]) { NSMutableDictionary *om = [[outJSON mutableCopy] autorelease]; [om removeObjectForKey:@"endscreen"]; [om removeObjectForKey:@"miniplayer"]; [om removeObjectForKey:@"cards"]; outJSON = om; } } // new web overlay layers sit on top of the app's own controls and swallow the taps
                id res2 = TRParseJSONInto(outJSON, respClass, parser, @"player", &err2);
                completion(res2, err2);
            };
            void (^finish)(NSDictionary *) = ^(NSDictionary *pj) { TRAwaitTranscriptInfo(videoID, 25, ^{ finishNow(pj); }); };
            NSArray *tracks0 = [TRJSONUtils arrayFromJSON:json keyPath:@"captions.playerCaptionsTracklistRenderer.captionTracks"];
            TRCacheCaptionTracks(videoID, tracks0);
            // the plain-URL clients hand out no scrubbing previews (storyboards) either: take them from the web answer, like the captions
            BOOL needSB = [json[@"storyboards"] isKindOfClass:[NSDictionary class]] ? NO : (majorVersion() >= 11);
            if (![tracks0 count] || needSB) {
                TRPostInnerTube(@"player", @{ @"videoId": videoID, @"contentCheckOk": @YES, @"racyCheckOk": @YES }, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
                    NSMutableDictionary *merged = [[json mutableCopy] autorelease];
                    if (![tracks0 count]) {
                        NSArray *wt = [TRJSONUtils arrayFromJSON:wj keyPath:@"captions.playerCaptionsTracklistRenderer.captionTracks"];
                        NSLog(@"[TubeReplacer] bridge player: web client caption lookup http=%ld tracks=%lu", (long)wc, (unsigned long)[wt count]);
                        if (![wt count]) wt = TRTXCaptionTracks(videoID); // the web player is often turned down (all versions, 13.x lost its captions): the visionOS / iOS list
                        TRCacheCaptionTracks(videoID, wt);
                        id tl = TRDig(wj, @[@"captions", @"playerCaptionsTracklistRenderer"]);
                        if (tl) merged[@"captions"] = @{ @"playerCaptionsTracklistRenderer": tl };
                    }
                    if (needSB) {
                        id sb = wj[@"storyboards"];
                        NSLog(@"[TubeReplacer] bridge player: storyboards for %@: %@ (web http=%ld)", videoID, [sb isKindOfClass:[NSDictionary class]] ? [[sb allKeys] componentsJoinedByString:@","] : @"none", (long)wc);
                        if ([sb isKindOfClass:[NSDictionary class]]) merged[@"storyboards"] = sb;
                    }
                    finish(merged);
                });
            } else finish(json);
            });
            return;
            });
        });
        return;
    }

    if ([endpoint isEqualToString:@"guide"] && [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.ytcreator"]) {
        // Studio 1.6+ draws its side panel from the guide response: Dashboard / Videos / Comments / Analytics (icon numbers from its own table)
        NSMutableArray *entries = [NSMutableArray array];
        NSArray *rows = @[ @[ @"Dashboard", @"FEdashboard", @39 ], @[ @"Videos", @"FEvideo_manager", @40 ], @[ @"Comments", @"FEcomments", @38 ], @[ @"Analytics", @"FEanalytics", @36 ] ];
        for (NSArray *r in rows)
            [entries addObject:@{ @"guideEntryRenderer": @{ @"formattedTitle": TRSimpleText(r[0]), @"title": r[0], @"icon": @{ @"iconType": r[2] },
                @"navigationEndpoint": TRStBrowseEp(r[1], nil) } }];
        NSError *gerr = nil;
        id gres = TRParseJSONInto(@{ @"items": @[ @{ @"guideSectionRenderer": @{ @"items": entries } } ] }, respClass, parser, @"guide(studio)", &gerr);
        NSLog(@"[TubeReplacer] studio guide: parse=%@ err=%@", gres ? @"ok" : @"nil", gerr);
        completion(gres, gerr);
        return;
    }
    if ([endpoint isEqualToString:@"guide"]) {
        if (majorVersion() <= 11) {
            // old drawer: needs the playlists, channels and Watch Later count, so ask the web first
            TRWaitIdentity();
            TRPostInnerTube(@"guide", @{}, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
                NSInteger cnt = [[NSUserDefaults standardUserDefaults] integerForKey:@"TRWLCount"];
                NSError *derr = nil;
                id dres = TRParseJSONInto(TRDrawerGuide(wc < 400 ? wj : nil, cnt), respClass, parser, @"guide(drawer)", &derr);
                if (!dres) { NSLog(@"[TubeReplacer] drawer guide rejected (%@), plain drawer", derr); derr = nil; dres = TRParseJSONInto(TRSyntheticGuide(), respClass, parser, @"guide(local)", &derr); }
                completion(dres, derr);
                TRPostInnerTube(@"browse", @{ @"browseId": @"VLWL" }, ^(NSDictionary *lj, NSInteger lc, NSError *le) {
                    if (!lj || lc >= 400) return;
                    NSMutableArray *v = [NSMutableArray array]; TRCollectKey(lj, @"playlistVideoRenderer", v, 0);
                    [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)[v count] forKey:@"TRWLCount"];
                });
            });
            return;
        }
        NSError *gerr = nil;
        id gres = TRParseJSONInto(TRSyntheticGuide(), respClass, parser, @"guide(local)", &gerr);
        if (!gres && !gTRGuideLite) { NSLog(@"[TubeReplacer] guide with tab bar rejected (%@), drawer only", gerr); gTRGuideLite = YES; gerr = nil; gres = TRParseJSONInto(TRSyntheticGuide(), respClass, parser, @"guide(local)", &gerr); }
        completion(gres, gerr);
        return;
    }

    // Activity (v13 tab) / notification inbox: the web has no such browse page, build it from the notification menu
    if ([endpoint isEqualToString:@"browse"] && ([body[@"browseId"] isEqualToString:@"FEactivity"] || [body[@"browseId"] isEqualToString:@"FEnotifications_inbox"]) && ![body[@"continuation"] length]) {
        TRPostInnerTube(@"notification/get_notification_menu", @{ @"notificationsMenuRequestType": @"NOTIFICATIONS_MENU_REQUEST_TYPE_INBOX" }, ^(NSDictionary *nj, NSInteger nc, NSError *ne) {
            NSMutableArray *found = [NSMutableArray array], *items = [NSMutableArray array];
            @try { TRCollectKey(nj, @"notificationRenderer", found, 0); } @catch (NSException *e) {}
            for (id n in found) {
                if (![n isKindOfClass:[NSDictionary class]]) continue;
                NSMutableDictionary *nm = [[n mutableCopy] autorelease];
                // tapping a row first sent notification/record_interactions, which these apps can't parse ("error, please try again")
                [nm removeObjectForKey:@"recordClickEndpoint"]; [nm removeObjectForKey:@"recordDismissedEndpoint"];
                NSDictionary *nav = nm[@"navigationEndpoint"];
                if (![nav[@"watchEndpoint"] isKindOfClass:[NSDictionary class]]) {
                    NSString *vid = nil;
                    NSString *url = TRDig(nav, @[@"commandMetadata", @"webCommandMetadata", @"url"]);
                    NSRange vr = [url rangeOfString:@"v="];
                    if (vr.location != NSNotFound) { vid = [url substringFromIndex:vr.location + 2]; NSRange e = [vid rangeOfString:@"&"]; if (e.location != NSNotFound) vid = [vid substringToIndex:e.location]; }
                    if (![vid length]) {
                        NSString *tu = TRDig(nm, @[@"videoThumbnail", @"thumbnails", @0, @"url"]);
                        NSArray *tp = [tu componentsSeparatedByString:@"/vi/"];
                        if ([tp count] > 1) vid = [[tp[1] componentsSeparatedByString:@"/"] firstObject];
                    }
                    if ([vid length] == 11) nm[@"navigationEndpoint"] = @{ @"watchEndpoint": @{ @"videoId": vid } };
                    else {
                        // community posts (and anything else without a video): open the web page
                        NSString *pu = [url length] ? url : TRDig(nav, @[@"urlEndpoint", @"url"]);
                        if (![pu length]) { NSString *pid = TRDig(nav, @[@"browseEndpoint", @"browseId"]); if ([pid length] && ![pid hasPrefix:@"UC"]) pu = [@"/post/" stringByAppendingString:pid]; }
                        if ([pu length] && ![nav[@"browseEndpoint"][@"browseId"] hasPrefix:@"UC"]) {
                            if ([pu hasPrefix:@"/"]) pu = [@"https://www.youtube.com" stringByAppendingString:pu];
                            nm[@"navigationEndpoint"] = @{ @"urlEndpoint": @{ @"url": pu } };
                            NSLog(@"[TubeReplacer] activity: notification -> %@", pu);
                        } else NSLog(@"[TubeReplacer] activity: notification without a target: %@", nav);
                    }
                }
                [items addObject:@{ @"notificationRenderer": nm }];
            }
            NSLog(@"[TubeReplacer] activity: http=%ld %lu notification(s)", (long)nc, (unsigned long)[items count]);
            if (![items count]) [items addObject:@{ @"messageRenderer": @{ @"text": TRSimpleText(@"No notifications") } }];
            NSDictionary *raw = @{ @"contents": @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": @[ @{ @"tabRenderer": @{ @"selected": @YES,
                @"content": @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": items } } ] } } } } ] } } };
            NSError *ae = nil;
            id ares = nil;
            @try { ares = TRParseJSONInto(TRNormalizeResponse(raw), respClass, parser, endpoint, &ae); } @catch (NSException *e) { NSLog(@"[TubeReplacer] activity: %@", e); }
            if (!ares) NSLog(@"[TubeReplacer] activity: page rejected %@", ae);
            completion(ares, ae);
        });
        return;
    }

    // Mix playlists (RD...) have no playlist page: build one from the watch-next playlist panel
    if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] hasPrefix:@"VLRD"] && ![body[@"continuation"] length]) {
        NSString *pid = [body[@"browseId"] substringFromIndex:2];
        NSMutableDictionary *nb = [NSMutableDictionary dictionaryWithObject:pid forKey:@"playlistId"];
        if ([pid length] == 13) nb[@"videoId"] = [pid substringFromIndex:2]; // RD<videoId>
        TRPostInnerTube(@"next", nb, ^(NSDictionary *nj, NSInteger nc, NSError *ne) {
            NSDictionary *panel = TRDig(nj, @[@"contents", @"twoColumnWatchNextResults", @"playlist", @"playlist"]);
            NSArray *pc = [panel isKindOfClass:[NSDictionary class]] ? panel[@"contents"] : nil;
            NSMutableArray *items = [NSMutableArray array];
            for (NSDictionary *e in ([pc isKindOfClass:[NSArray class]] ? pc : @[])) {
                NSDictionary *r = e[@"playlistPanelVideoRenderer"];
                if (![r isKindOfClass:[NSDictionary class]] || ![r[@"videoId"] length]) continue;
                NSMutableDictionary *v = [NSMutableDictionary dictionary];
                for (NSString *k in @[@"videoId", @"title", @"thumbnail", @"longBylineText", @"shortBylineText", @"lengthText", @"navigationEndpoint"])
                    if (r[k]) v[k] = r[k];
                [items addObject:@{ @"compactVideoRenderer": v }];
            }
            if (![items count]) { completion(nil, ne ?: TRError(308, @"This mix can't be loaded.")); return; }
            NSDictionary *fixed = @{ @"contents": @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": @[ @{ @"tabRenderer": @{ @"content": @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": items } } ] } } } } ] } },
                                     @"metadata": @{ @"playlistMetadataRenderer": @{ @"title": panel[@"title"] ?: @"Mix" } } };
            NSError *me = nil;
            id mres = TRParseJSONInto(TRFix(fixed), respClass, parser, @"mix", &me);
            completion(mres, me);
        });
        return;
    }

    // Everything else: a normal InnerTube call. The desktop web client still answers with the
    // classic renderers (videoRenderer, itemSectionRenderer, ...) these app versions understand.
    YoutubeClientType *client = [YoutubeClientType webClient];
    NSMutableDictionary *full = [NSMutableDictionary dictionaryWithObject:[client makeContext] forKey:@"context"];
    NSString *chipTok = nil;
    BOOL chipReload = NO;
    NSArray *chanChips = nil;
    if ([endpoint isEqualToString:@"browse"] && [body[@"continuation"] length]) @synchronized ([NSProcessInfo processInfo]) {
        chipReload = [gTRChipReloadTokens containsObject:body[@"continuation"]];
        chanChips = [[gTRChanChipLists[body[@"continuation"]] retain] autorelease];
        if (chanChips) chipReload = YES;
    }
    if (chanChips) {
        chipTok = body[@"continuation"];
        NSLog(@"[TubeReplacer] channel sort chip tapped: reloading the list in place");
        [full addEntriesFromDictionary:body];
    } else
    if (chipReload) {
        chipTok = body[@"continuation"];
        NSLog(@"[TubeReplacer] home chip tapped: reloading the feed in place%@", [chipTok isEqualToString:kTRChipAllToken] ? @" (All)" : @"");
        [full addEntriesFromDictionary:body];
        if ([chipTok isEqualToString:kTRChipAllToken]) { [full removeObjectForKey:@"continuation"]; full[@"browseId"] = @"FEwhat_to_watch"; }
    } else
    if ([endpoint isEqualToString:@"browse"] && [body[@"params"] hasPrefix:@"trchip:"] && ![body[@"continuation"] length]) {
        chipTok = [body[@"params"] substringFromIndex:7];
        NSLog(@"[TubeReplacer] home chip tapped: loading its feed");
        [full setObject:chipTok forKey:@"continuation"];
    } else
    [full addEntriesFromDictionary:body];
    if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] hasPrefix:@"UC"] && ![body[@"continuation"] length]) TRNoteChannelVisit(body[@"browseId"]);
    if ([endpoint isEqualToString:@"browse"] && [[body[@"params"] description] hasPrefix:@"trsub:"]) { // 13.x iPad split markers
        NSString *sp = [body[@"params"] description];
        if ([sp isEqualToString:@"trsub:az"]) gTRSubsSortAZ = YES; else if ([sp isEqualToString:@"trsub:new"]) gTRSubsSortAZ = NO;
        [full removeObjectForKey:@"params"];
    }
    if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FElibrary"]) { // 13.x library sort menu
        NSString *lp = [body[@"params"] description];
        if ([lp isEqualToString:@"trlib:az"]) gTRLibSortAZ = YES; else if ([lp isEqualToString:@"trlib:new"] || ![lp length]) gTRLibSortAZ = (![lp length] && gTRLibSortAZ);
        if ([lp hasPrefix:@"trlib:"]) [full removeObjectForKey:@"params"];
    }
    NSData *postBody = [NSJSONSerialization dataWithJSONObject:full options:0 error:nil];

    NSString *urlString = [NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/%@?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8&prettyPrint=false", endpoint];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25.0];
    [req setHTTPMethod:@"POST"];
    [req setHTTPBody:postBody];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if ([client.useragent length]) [req setValue:client.useragent forHTTPHeaderField:@"User-Agent"];
    BOOL signedInReq = TRAuthorizeRequest(req);
    if ([endpoint isEqualToString:@"next"] && [body[@"autonavState"] respondsToSelector:@selector(intValue)]) gTRReqAutonav = [body[@"autonavState"] intValue];

    NSLog(@"[TubeReplacer] bridge %@: (%@) -> %@", endpoint, signedInReq ? @"signed in" : @"anonymous",
          [[[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:body options:0 error:nil] encoding:NSUTF8StringEncoding] autorelease]);
    [NSURLConnection sendAsynchronousRequest:req queue:TRBridgeQueue() completionHandler:^(NSURLResponse *resp, NSData *data, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSLog(@"[TubeReplacer] bridge %@: http=%ld bytes=%lu keys=%@ err=%@", endpoint, (long)code, (unsigned long)[data length],
              [json isKindOfClass:[NSDictionary class]] ? [[(NSDictionary *)json allKeys] componentsJoinedByString:@","] : @"-", err);
        if ([endpoint isEqualToString:@"next"] && [body[@"videoId"] length] && [json isKindOfClass:[NSDictionary class]]) TRCacheTranscriptParamsFrom(body[@"videoId"], json);
        if (code == 400 && [endpoint isEqualToString:@"browse"] && body[@"continuation"]) {
            // a continuation token from the "trending" search fallback belongs to the search endpoint
            TRPostInnerTube(@"search", @{ @"continuation": body[@"continuation"] }, ^(NSDictionary *sj, NSInteger sc, NSError *se) {
                if (!sj || sc >= 400) { completion(nil, se ?: TRError(304, @"Server error.")); return; }
                NSError *e3 = nil;
                id r3 = TRParseJSONInto(TRNormalizeResponse(sj), respClass, parser, endpoint, &e3);
                completion(r3, e3);
            });
            return;
        }
        if (![json isKindOfClass:[NSDictionary class]] || code >= 400) {
            completion(nil, err ?: TRError(304, [NSString stringWithFormat:@"Server error %ld.", (long)code]));
            return;
        }
        if (chipTok && [json isKindOfClass:[NSDictionary class]]) { @try {
            NSArray *items = nil;
            for (NSDictionary *c in (json[@"onResponseReceivedActions"] ?: json[@"onResponseReceivedCommands"] ?: @[])) {
                // several reloads come back (the chip bar, then the videos): keep the biggest list
                NSArray *it = TRDig(c, @[@"reloadContinuationItemsCommand", @"continuationItems"]) ?: TRDig(c, @[@"appendContinuationItemsAction", @"continuationItems"]);
                if ([it isKindOfClass:[NSArray class]] && [it count] > [items count]) items = it;
            }
            BOOL all = !chanChips && [chipTok isEqualToString:kTRChipAllToken];
            if (all) { id rg = TRFindKey(json, @"richGridRenderer", 0); items = [rg isKindOfClass:[NSDictionary class]] ? rg[@"contents"] : nil; }
            NSLog(@"[TubeReplacer] home chip feed: %lu items", (unsigned long)[items count]);
            if ([items count]) {
                NSMutableDictionary *grid = [NSMutableDictionary dictionaryWithObject:items forKey:@"contents"];
                // the chips that come back must be tappable ones again (the web's own taps are commands the app drops)
                if (chanChips) grid[@"header"] = @{ @"feedFilterChipBarRenderer": TRChanChipBar(chanChips, chipTok) };
                else if (gTRChipsLast) grid[@"header"] = @{ @"feedFilterChipBarRenderer": TRChipsForApp(gTRChipsLast, all ? nil : chipTok) };
                if (!chanChips) { [gTRChipSel release]; gTRChipSel = all ? nil : [chipTok retain]; }
                json = @{ @"contents": @{ @"twoColumnBrowseResultsRenderer": @{ @"tabs": @[ @{ @"tabRenderer": @{ @"selected": @YES, @"content": @{ @"richGridRenderer": grid } } } ] } } };
                if (!chipReload && !chanChips) { [body removeObjectForKey:@"params"]; body[@"browseId"] = @"FEwhat_to_watch"; }
            }
        } @catch (NSException *e) {} }
        else if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FEwhat_to_watch"] && ![body[@"continuation"] length]) { [gTRChipSel release]; gTRChipSel = nil; }
        NSError *perr = nil;
        @try { NSLog(@"[TubeReplacer] bridge %@: raw: %@", endpoint, TRRendererSummary(json)); } @catch (NSException *e) {}
        if ([endpoint isEqualToString:@"browse"] && [body[@"continuation"] length] && gTRFeedTokens) {
            BOOL mine; @synchronized (gTRFeedTokens) { mine = [gTRFeedTokens containsObject:body[@"continuation"]]; }
            if (mine) json = TRFeedContinuationFromPlaylist(json);
        }
        NSDictionary *norm = TRNormalizeResponse(json);
        if ([endpoint isEqualToString:@"browse"] && [body[@"continuation"] length] && TRWantsBigCards() && !TRWantsGridShelves() && [norm isKindOfClass:[NSDictionary class]]
            && ([body[@"continuation"] rangeOfString:@"RkV3aGF0X3RvX3dhdGNo"].location != NSNotFound || [body[@"continuation"] rangeOfString:@"RkVzdWJzY3JpcHRpb25z"].location != NSNotFound)) {
            // the next pages of Home / Subscriptions (the token names FEwhat_to_watch / FEsubscriptions): the same big cards as the first page
            NSDictionary *bc = TRBigCards(norm);
            if (bc != norm) { norm = bc; NSLog(@"[TubeReplacer] feed page: big cards"); }
        }
        if (chipReload && [norm isKindOfClass:[NSDictionary class]]) @try {
            // the reload answers as a section list continuation: the filtered feed (with the chip bar on top) replaces the list in place
            id sl = TRFindKey(norm[@"contents"], @"sectionListRenderer", 0);
            if (chanChips && [sl isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *s2 = [[sl mutableCopy] autorelease];
                id hc = TRDig(s2, @[@"header", @"feedFilterChipBarRenderer"]);
                [s2 removeObjectForKey:@"header"];
                if (TRWantsSortMenu()) s2[@"subMenu"] = TRChanSortMenu(chanChips, chipTok, @"Videos");
                else s2[@"contents"] = TRWithChipSection(s2[@"contents"], [hc isKindOfClass:[NSDictionary class]] ? hc : TRChanChipBar(chanChips, chipTok));
                sl = s2;
            }
            if ([sl isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *nm = [[norm mutableCopy] autorelease];
                [nm removeObjectForKey:@"contents"];
                [nm removeObjectForKey:@"onResponseReceivedActions"]; [nm removeObjectForKey:@"onResponseReceivedCommands"];
                nm[@"continuationContents"] = @{ @"sectionListContinuation": sl };
                norm = nm;
                NSLog(@"[TubeReplacer] home chip reload: %lu section(s)", (unsigned long)[sl[@"contents"] count]);
            }
        } @catch (NSException *e) {}
        if ([endpoint isEqualToString:@"next"] && majorVersion() >= 16 && [norm isKindOfClass:[NSDictionary class]]) {
            // web-only player bars / overlay layer: since the wrapper messages encode they replace or cover the app's own controls
            NSMutableDictionary *nm = [TRStripKeys(norm, @[@"decoratedPlayerBarRenderer", @"multiMarkersPlayerBarRenderer", @"featurePlayerOverlayRenderer", @"playerOverlayLayerRenderer", @"endScreen"]) mutableCopy];
            [nm removeObjectForKey:@"overlay"]; [nm removeObjectForKey:@"cards"]; // end screen / cards: full-size layers over the player that swallow taps
            // the "Up next" countdown: its play-now / cancel buttons come without labels from the web
            @try {
                id po = nm[@"playerOverlays"];
                NSData *pd = [po isKindOfClass:[NSDictionary class]] ? [NSJSONSerialization dataWithJSONObject:po options:0 error:nil] : nil;
                NSMutableDictionary *pm = pd ? [NSJSONSerialization JSONObjectWithData:pd options:NSJSONReadingMutableContainers error:nil] : nil;
                NSMutableDictionary *ar = [TRFindKey(pm, @"playerOverlayAutoplayRenderer", 0) isKindOfClass:[NSMutableDictionary class]] ? TRFindKey(pm, @"playerOverlayAutoplayRenderer", 0) : nil;
                if (ar) {
                    for (NSArray *bt in @[ @[@"nextButton", @"Play now"], @[@"playButton", @"Play now"], @[@"cancelButton", @"Cancel"] ]) {
                        NSMutableDictionary *br = [TRDig(ar, @[bt[0], @"buttonRenderer"]) isKindOfClass:[NSMutableDictionary class]] ? TRDig(ar, @[bt[0], @"buttonRenderer"]) : nil;
                        if (!br && [bt[0] isEqualToString:@"playButton"]) {
                            id nb = TRDig(ar, @[@"nextButton", @"buttonRenderer"]);
                            if ([nb isKindOfClass:[NSDictionary class]]) { br = [[nb mutableCopy] autorelease]; ar[@"playButton"] = [NSMutableDictionary dictionaryWithObject:br forKey:@"buttonRenderer"]; }
                        }
                        if (br && !TRTextOf(br[@"text"])) br[@"text"] = TRSimpleText(bt[1]);
                    }
                    nm[@"playerOverlays"] = pm;
                }
            } @catch (NSException *e) {}
            // the web page's autoplay state (an autonavStateEntity, always "on" for the web) would switch the app's autoplay back on: keep the app's own setting
            @try {
                NSArray *muts = TRDig(nm, @[@"frameworkUpdates", @"entityBatchUpdate", @"mutations"]);
                if ([muts isKindOfClass:[NSArray class]]) {
                    NSMutableArray *keep = [NSMutableArray array]; NSUInteger dropped = 0;
                    for (id m in muts) { if (TRFindKey(m, @"autonavStateEntity", 0)) dropped++; else [keep addObject:m]; }
                    if (dropped) {
                        NSMutableDictionary *fu = [[nm[@"frameworkUpdates"] mutableCopy] autorelease];
                        NSMutableDictionary *eb = [[fu[@"entityBatchUpdate"] mutableCopy] autorelease];
                        eb[@"mutations"] = keep; fu[@"entityBatchUpdate"] = eb; nm[@"frameworkUpdates"] = fu;
                        NSLog(@"[TubeReplacer] next: dropped the web's autoplay state (%lu)", (unsigned long)dropped);
                    }
                }
            } @catch (NSException *e) {}
            norm = [nm autorelease];
        }
        if (TRIsMusicApp()) norm = TRMusicPostProcess(norm, endpoint, body);
        // 15.x: the web's entity updates (frameworkUpdates.entityBatchUpdate) are written into the app's entity store, which
        // throws on ones it cannot build (-[__NSArrayM insertObject:atIndex:]: object cannot be nil inside
        // YTEntityBatchUpdateProcess) and the whole page is lost (home, library, watch next ...). Their payloads are protobuf
        // extensions, so they cannot be checked one by one: 15.x and older get none of them (only like/subscribe/autoplay
        // state lives there; the page itself carries what it shows).
        // 16.x channel pages: the web's entity updates there (subscription / notification / post states) make the app's store throw in
        // YTAssociationTrackingUtilsDeleteEntitiesForKeys and the page never loads; the header carries what it shows
        BOOL trChannelPage = [endpoint isEqualToString:@"browse"] && [body[@"browseId"] isKindOfClass:[NSString class]] && [body[@"browseId"] hasPrefix:@"UC"];
        if ((majorVersion() <= 15 || trChannelPage) && norm) @try {
            NSUInteger n = 0;
            id stripped = TRStripEntityUpdates(norm, &n, 0);
            if (n) { norm = stripped; NSLog(@"[TubeReplacer] bridge %@: removed %lu entity update block(s) (15.x cannot store them)", endpoint, (unsigned long)n); }
        } @catch (NSException *e) {}
        if ([endpoint isEqualToString:@"search"] && ![body[@"continuation"] length] && [norm isKindOfClass:[NSDictionary class]] && majorVersion() >= 14 && majorVersion() <= 17
            && [TRDig(norm, @[@"contents", @"sectionListRenderer"]) isKindOfClass:[NSDictionary class]] && NSClassFromString(@"YTISearchSubMenuRenderer")) @try {
            // the search filters (Upload date / Type / Duration / Features / Sort by): the web keeps them in its filter dialog;
            // these apps read them as the result list's searchSubMenuRenderer (their filter button opens it)
            NSMutableArray *webGroups = [NSMutableArray array];
            TRCollectKey(json, @"searchFilterGroupRenderer", webGroups, 0);
            NSString *q = [body[@"query"] isKindOfClass:[NSString class]] ? body[@"query"] : @"";
            NSMutableArray *groups = [NSMutableArray array];
            for (NSDictionary *g in webGroups) {
                if (![g isKindOfClass:[NSDictionary class]]) continue;
                NSMutableArray *fs = [NSMutableArray array];
                for (NSDictionary *fw in ([g[@"filters"] isKindOfClass:[NSArray class]] ? g[@"filters"] : @[])) {
                    NSDictionary *f = [fw isKindOfClass:[NSDictionary class]] ? fw[@"searchFilterRenderer"] : nil;
                    NSString *lab = TRTextOf(f[@"label"]);
                    if (![lab length]) continue;
                    NSMutableDictionary *nf = [NSMutableDictionary dictionaryWithObject:TRSimpleText(lab) forKey:@"label"];
                    if ([TRTextOf(f[@"tooltip"]) length] || [f[@"tooltip"] isKindOfClass:[NSString class]]) nf[@"tooltip"] = [f[@"tooltip"] isKindOfClass:[NSString class]] ? f[@"tooltip"] : TRTextOf(f[@"tooltip"]);
                    NSDictionary *se = TRDig(f, @[@"navigationEndpoint", @"searchEndpoint"]);
                    if ([se isKindOfClass:[NSDictionary class]]) {
                        NSMutableDictionary *ns = [NSMutableDictionary dictionaryWithObject:[se[@"query"] length] ? se[@"query"] : q forKey:@"query"];
                        NSString *pr = [se[@"params"] isKindOfClass:[NSString class]] ? ([se[@"params"] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: se[@"params"]) : nil;
                        if ([pr length]) ns[@"params"] = pr;
                        nf[@"navigationEndpoint"] = @{ @"searchEndpoint": ns };
                    }
                    BOOL selected = [[f[@"status"] description] rangeOfString:@"SELECTED"].location != NSNotFound;
                    if (selected) nf[@"status"] = @"FILTER_STATUS_SELECTED";
                    [fs addObject:@{ @"searchFilterRenderer": nf }];
                }
                if ([fs count]) [groups addObject:@{ @"searchFilterGroupRenderer": @{ @"title": TRSimpleText(TRTextOf(g[@"title"]) ?: @""), @"filters": fs } }];
            }
            if ([groups count]) {
                NSDictionary *fi = @{ @"iconType": @(TRIconNamed(@[@"TUNE", @"FILTER", @"FILTER_LIST"], 0, @"filter")) };
                NSDictionary *sub = @{ @"searchSubMenuRenderer": @{ @"title": TRSimpleText(@"Search filters"), @"groups": groups,
                    @"button": @{ @"toggleButtonRenderer": @{ @"isToggled": @NO, @"isDisabled": @NO, @"defaultIcon": fi, @"toggledIcon": fi,
                        @"defaultText": TRSimpleText(@"Filters"), @"toggledText": TRSimpleText(@"Filters"),
                        @"accessibility": @{ @"label": @"Search filters" }, @"accessibilityData": @{ @"accessibilityData": @{ @"label": @"Search filters" } } } } } };
                NSMutableDictionary *nm = [[norm mutableCopy] autorelease];
                NSMutableDictionary *nc = [[nm[@"contents"] mutableCopy] autorelease];
                NSMutableDictionary *sl = [[nc[@"sectionListRenderer"] mutableCopy] autorelease];
                sl[@"subMenu"] = sub; nc[@"sectionListRenderer"] = sl; nm[@"contents"] = nc;
                if (majorVersion() >= 16 && NSClassFromString(@"YTISimpleSearchFilterGroupRenderer")) {
                    // 16.x: the filter button's sheet reads header.searchMobileHeaderRenderer.filters (simpleSearchFilterGroupRenderer);
                    // a chosen option is sent back as its formValue (TRBridgeRun turns those into the search params)
                    NSString *cur = [body[@"params"] isKindOfClass:[NSString class]] ? body[@"params"] : @"";
                    NSMutableArray *sg = [NSMutableArray array];
                    for (NSDictionary *gw in groups) {
                        NSDictionary *g = gw[@"searchFilterGroupRenderer"];
                        NSMutableArray *opts = [NSMutableArray array];
                        for (NSDictionary *fw in g[@"filters"]) {
                            NSDictionary *f = fw[@"searchFilterRenderer"];
                            BOOL sel = [f[@"status"] isEqual:@"FILTER_STATUS_SELECTED"];
                            NSString *pv = TRDig(f, @[@"navigationEndpoint", @"searchEndpoint", @"params"]);
                            NSString *fv = sel ? cur : ([pv isKindOfClass:[NSString class]] ? pv : @"");
                            { NSString *lb = TRTextOf(f[@"label"]); if ([lb length]) @synchronized ([NSNull class]) { if (!gTRSearchFilterByLabel) gTRSearchFilterByLabel = [[NSMutableDictionary alloc] init]; gTRSearchFilterByLabel[lb] = fv ?: @""; } }
                            [opts addObject:@{ @"label": f[@"label"] ?: TRSimpleText(@""), @"status": sel ? @"SEARCH_FILTER_STATUS_SELECTED" : @"SEARCH_FILTER_STATUS_DESELECTED", @"formValue": fv ?: @"" }];
                        }
                        NSString *gt = TRTextOf(g[@"title"]) ?: @"";
                        [sg addObject:@{ @"title": g[@"title"] ?: TRSimpleText(@""), @"allowMultipleSelections": @([gt isEqualToString:@"Features"]), @"searchFilterOptions": opts }];
                    }
                    nm[@"header"] = @{ @"searchMobileHeaderRenderer": @{ @"filters": @{ @"simpleSearchFilterGroupRenderer": @{ @"searchFilterGroups": sg } } } };
                }
                norm = nm;
            }
            NSLog(@"[TubeReplacer] bridge search: %lu filter group(s) for the filter button", (unsigned long)[groups count]);
        } @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge search: filters failed %@", e); }
        if ([endpoint isEqualToString:@"search"] && ![body[@"continuation"] length] && [norm isKindOfClass:[NSDictionary class]]
            && respClass && majorVersion() < 10 && class_getInstanceMethod(respClass, NSSelectorFromString(@"tabs"))) @try {
            // (2.x only: 16.x's search response also has a tabs field, and the tab wrap made its results a tabbed renderer, which
            // hides the filter button: -[YTSearchResultsViewController updateNavBar] shows it for a sectionListRenderer only)
            // 2.x search: the results screen reads response.tabs (contents.tabbedSearchResultsRenderer's list of tabs) and shows an error without it
            id sl = TRDig(norm, @[@"contents", @"sectionListRenderer"]);
            TRPBSchema *ts = TRSchema(NSClassFromString(@"YTITabbedSearchResultsRenderer"));
            TRPBField *listF = nil;
            for (NSNumber *n in [[ts->byNumber allKeys] sortedArrayUsingSelector:@selector(compare:)]) { TRPBField *f = ts->byNumber[n]; if (f->repeated && f->msgClass) { listF = f; break; } }
            NSString *tabKey = @"tabRenderer";
            if (listF) {
                TRPBSchema *is = TRSchema(listF->msgClass);
                for (NSNumber *n in [[is->byNumber allKeys] sortedArrayUsingSelector:@selector(compare:)]) { TRPBField *f = is->byNumber[n]; if (f->msgClass && [NSStringFromClass(f->msgClass) isEqualToString:@"YTITabRenderer"]) { tabKey = f->name; break; } }
            }
            if ([sl isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *nm = [[norm mutableCopy] autorelease];
                NSDictionary *tab = @{ tabKey: @{ @"title": @"Videos", @"selected": @YES, @"content": @{ @"sectionListRenderer": sl } } };
                NSString *lk = listF ? listF->name : @"contents";
                nm[@"contents"] = @{ @"tabbedSearchResultsRenderer": @{ lk: @[ tab ] }, @"sectionListRenderer": sl };
                norm = nm;
                NSLog(@"[TubeReplacer] bridge search: wrapped the results as tabs (list field %@, tab field %@)", lk, tabKey);
            }
        } @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge search: tab wrap failed: %@", e); }
        if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.youtubegaming"] && [endpoint isEqualToString:@"next"] && ![body[@"continuation"] length]) @try {
            // Gaming's watch page is tabbed: the response carries watchNextTabbedResultsRenderer, each tab a section list
            NSDictionary *sc = TRDig(norm, @[@"contents", @"singleColumnWatchNextResults"]);
            NSArray *secs = TRDig(sc, @[@"results", @"results", @"contents"]);
            if ([sc isKindOfClass:[NSDictionary class]] && [secs isKindOfClass:[NSArray class]] && [secs count]) {
                NSMutableDictionary *nsc = [NSMutableDictionary dictionaryWithDictionary:sc];
                NSMutableArray *details = [NSMutableArray array], *suggested = [NSMutableArray array];
                for (id sec in secs) {
                    NSArray *its = [sec isKindOfClass:[NSDictionary class]] ? TRDig(sec, @[@"itemSectionRenderer", @"contents"]) : nil;
                    BOOL rel = NO; for (id it in ([its isKindOfClass:[NSArray class]] ? its : @[])) if ([it isKindOfClass:[NSDictionary class]] && (it[@"compactVideoRenderer"] || it[@"compactPlaylistRenderer"])) rel = YES;
                    if (rel || ([sec isKindOfClass:[NSDictionary class]] && sec[@"shelfRenderer"])) [suggested addObject:sec]; else [details addObject:sec];
                }
                NSMutableArray *gtabs = [NSMutableArray array];
                [gtabs addObject:@{ @"tabRenderer": @{ @"title": @"Details", @"selected": @YES, @"content": @{ @"sectionListRenderer": @{ @"contents": [details count] ? details : secs } } } }];
                if ([suggested count] && [details count]) [gtabs addObject:@{ @"tabRenderer": @{ @"title": @"Suggested", @"content": @{ @"sectionListRenderer": @{ @"contents": suggested } } } }];
                nsc[@"results"] = @{ @"watchNextTabbedResultsRenderer": @{ @"tabs": gtabs } };
                NSMutableDictionary *nn = [NSMutableDictionary dictionaryWithDictionary:norm];
                nn[@"contents"] = @{ @"singleColumnWatchNextResults": nsc };
                norm = nn;
                NSLog(@"[TubeReplacer] bridge gaming: watch page tabbed (%lu section(s))", (unsigned long)[secs count]);
            }
        } @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge gaming: watch tabs failed %@", e); }
        if ([endpoint isEqualToString:@"next"] && majorVersion() <= 11 && ![body[@"continuation"] length] && [body[@"videoId"] length] && !TRIsKidsApp() && !TRIsMusicApp()) @try {
            // 10.x / 11.x open the player's "+" sheet from playerOverlays.playerOverlayRenderer.overflowMenu: Watch later, and the playlist picker
            NSString *mv = body[@"videoId"];
            NSDictionary *menu = @{ @"menuRenderer": @{ @"items": @[
                @{ @"menuServiceItemRenderer": @{ @"text": TRSimpleText(@"Watch later"), @"icon": @{ @"iconType": @0 },
                    @"serviceEndpoint": @{ @"playlistEditEndpoint": @{ @"playlistId": @"WL", @"actions": @[ @{ @"addedVideoId": mv, @"action": @"ACTION_ADD_VIDEO" } ] } } } },
                @{ @"menuNavigationItemRenderer": @{ @"text": TRSimpleText(@"Add to playlist"), @"icon": @{ @"iconType": @0 },
                    @"navigationEndpoint": @{ @"addToPlaylistEndpoint": @{ @"videoId": mv } } } } ] } };
            NSMutableDictionary *mn = [[norm mutableCopy] autorelease];
            NSMutableDictionary *po = [[mn[@"playerOverlays"] mutableCopy] autorelease] ?: [NSMutableDictionary dictionary];
            NSMutableDictionary *pr = [[po[@"playerOverlayRenderer"] mutableCopy] autorelease] ?: [NSMutableDictionary dictionary];
            pr[@"overflowMenu"] = menu; po[@"playerOverlayRenderer"] = pr; mn[@"playerOverlays"] = po;
            norm = mn;
            NSLog(@"[TubeReplacer] next: player add-to menu set for %@", mv);
        } @catch (NSException *ex) {}
        if ([endpoint isEqualToString:@"browse"] && TRIsHomeFeedId(body[@"browseId"]) && !body[@"continuation"] && (trTrendingTab || !TRHasVideos(norm, 0))) {
            // Signed-out YouTube no longer serves a home feed: show the curated trending playlist instead (search as a last resort).
            NSLog(@"[TubeReplacer] bridge browse: %@, using the trending playlist", trTrendingTab ? @"Trending tab" : @"home feed is empty when signed out");
            void (^searchFallback)(void) = ^{
                TRPostInnerTubeEx(@"search", @{ @"query": @"trending" }, YES, ^(NSDictionary *sj, NSInteger sc, NSError *se) {
                    NSDictionary *sn = sj ? TRNormalizeResponse(sj) : nil;
                    NSError *e2 = nil;
                    id r2 = TRParseJSONInto(sn ?: norm, respClass, parser, endpoint, &e2);
                    completion(r2, e2);
                });
            };
            TRPostInnerTube(@"browse", @{ @"browseId": TRTrendingBrowseId() }, ^(NSDictionary *pj, NSInteger pc, NSError *pe) {
                NSDictionary *fake = (pj && pc < 400) ? TRFeedFromPlaylistJSON(pj) : nil;
                NSDictionary *tn = fake ? TRNormalizeResponse(fake) : nil;
                if (tn && TRHasVideos(tn, 0)) {
                    NSError *e2 = nil;
                    id r2 = TRParseJSONInto(tn, respClass, parser, endpoint, &e2);
                    if (r2) { completion(r2, e2); return; }
                }
                NSLog(@"[TubeReplacer] bridge browse: trending playlist page unusable (http=%ld), trying the playlist panel", (long)pc);
                NSString *plid = [TRTrendingBrowseId() hasPrefix:@"VL"] ? [TRTrendingBrowseId() substringFromIndex:2] : TRTrendingBrowseId();
                TRPostInnerTube(@"next", @{ @"playlistId": plid }, ^(NSDictionary *nj, NSInteger nc, NSError *ne) {
                    NSMutableArray *vids = [NSMutableArray array];
                    @try {
                        NSMutableArray *panel = [NSMutableArray array];
                        TRCollectKey(nj, @"playlistPanelVideoRenderer", panel, 0);
                        for (NSDictionary *pv in panel) {
                            if (![pv isKindOfClass:[NSDictionary class]] || ![pv[@"videoId"] length]) continue;
                            NSMutableDictionary *v = [NSMutableDictionary dictionary];
                            v[@"videoId"] = pv[@"videoId"];
                            if (pv[@"title"]) v[@"title"] = pv[@"title"];
                            if (pv[@"thumbnail"]) v[@"thumbnail"] = pv[@"thumbnail"];
                            if (pv[@"lengthText"]) v[@"lengthText"] = pv[@"lengthText"];
                            id by = pv[@"longBylineText"] ?: pv[@"shortBylineText"];
                            if (by) { v[@"ownerText"] = by; v[@"longBylineText"] = by; }
                            [vids addObject:@{ @"videoRenderer": v }];
                        }
                    } @catch (NSException *e) {}
                    NSLog(@"[TubeReplacer] bridge browse: playlist panel http=%ld videos=%lu", (long)nc, (unsigned long)[vids count]);
                    if ([vids count]) {
                        NSDictionary *fake2 = @{ @"contents": @{ @"twoColumnSearchResultsRenderer": @{ @"primaryContents": @{ @"sectionListRenderer": @{
                            @"contents": @[ @{ @"itemSectionRenderer": @{ @"contents": vids } } ] } } } } };
                        NSDictionary *tn2 = TRNormalizeResponse(fake2);
                        NSError *e2 = nil;
                        id r2 = tn2 ? TRParseJSONInto(tn2, respClass, parser, endpoint, &e2) : nil;
                        if (r2) { completion(r2, e2); return; }
                    }
                    searchFallback();
                });
            });
            return;
        }
        // (17.x+ open a channel straight on its Videos tab, with params, and never ask for the other tabs: fill them in either way)
        if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] hasPrefix:@"UC"] && (![body[@"params"] length] || majorVersion() >= 17) && ![body[@"continuation"] length]
            && TRDig(norm, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"])) {
            TRFetchAboutStats(json, ^(NSDictionary *aboutVM) {
            TRInlineChannelTabs(norm, aboutVM, ^(NSDictionary *full) {
                NSError *ie = nil;
                NSDictionary *gfull = TRIsGamingApp() ? TRGamingBrowse(full, body, gamingHome) : TRGridifyChannel(full);
                id ires = TRParseJSONInto(gfull, respClass, parser, endpoint, &ie);
                if (!ires && gfull != full) { NSLog(@"[TubeReplacer] channel grid rejected, using list: %@", ie); ie = nil; ires = TRParseJSONInto(full, respClass, parser, endpoint, &ie); }
                completion(ires, ie);
            });
            });
            return;
        }
        if ([endpoint isEqualToString:@"next"] && TRIsKidsApp() && ![body[@"continuation"] length] && TRDig(norm, @[@"contents", @"singleColumnWatchNextResults"])) {
            // YouTube Kids 1.05 shows its suggestions in a playlist panel (watchNext.playlist.playlistPanelRenderer), not as compact videos
            @try {
                NSMutableArray *cv = [NSMutableArray array];
                TRCollectKey(norm, @"compactVideoRenderer", cv, 0);
                NSMutableArray *items = [NSMutableArray array]; NSMutableSet *seen = [NSMutableSet set];
                for (NSDictionary *v in cv) {
                    NSString *vid = [v isKindOfClass:[NSDictionary class]] ? v[@"videoId"] : nil;
                    if (![vid length] || [seen containsObject:vid]) continue;
                    [seen addObject:vid];
                    NSMutableDictionary *pv = [NSMutableDictionary dictionary];
                    for (NSString *f in @[@"videoId", @"title", @"thumbnail", @"lengthText", @"navigationEndpoint", @"shortBylineText", @"longBylineText", @"shortViewCountText", @"viewCountText", @"trackingParams"])
                        if (v[f]) pv[f] = v[f];
                    if (!pv[@"navigationEndpoint"]) pv[@"navigationEndpoint"] = @{ @"watchEndpoint": @{ @"videoId": vid } };
                    [items addObject:@{ @"playlistPanelVideoRenderer": pv }];
                }
                NSLog(@"[TubeReplacer] kids next: %lu suggested video(s) -> playlist panel", (unsigned long)[items count]);
                if ([items count]) {
                    // contents.singleColumnWatchNextResults.playlist.playlist is the panel the Kids watch page reads
                    NSMutableDictionary *mn = [[norm mutableCopy] autorelease];
                    NSMutableDictionary *mc = [[norm[@"contents"] mutableCopy] autorelease];
                    NSMutableDictionary *ms = [[mc[@"singleColumnWatchNextResults"] mutableCopy] autorelease];
                    ms[@"playlist"] = @{ @"playlist": @{ @"title": @"Suggested", @"contents": items, @"currentIndex": @0, @"isInfinite": @YES, @"totalVideos": @([items count]) } };
                    mc[@"singleColumnWatchNextResults"] = ms; mn[@"contents"] = mc;
                    NSError *ke = nil;
                    id kr = TRParseJSONInto(mn, respClass, parser, endpoint, &ke);
                    NSLog(@"[TubeReplacer] kids next: parse=%@ err=%@", kr ? @"ok" : @"nil", ke);
                    if (kr) { completion(kr, ke); return; }
                }
            } @catch (NSException *ex) { NSLog(@"[TubeReplacer] kids next failed %@", ex); }
        }
        if (TRIsGamingApp() && [endpoint isEqualToString:@"next"] && ![body[@"continuation"] length] && TRDig(norm, @[@"contents", @"singleColumnWatchNextResults", @"results", @"watchNextTabbedResultsRenderer"])) {
            // Gaming's own comment cells (dark): a commentSectionRenderer of threads in the Details tab
            NSString *gct = TRFindCommentsToken(json, 0);
            NSString *gchat = TRFindLiveChatToken(json, 0);
            NSLog(@"[TubeReplacer] bridge gaming next: comments token %@, live chat %@", gct ? @"found" : @"not found", gchat ? @"found" : @"no");
            if (!gct && !gchat) {
                // no comments to load (a live, say): the v10-style comment sections must not be left in the page
                NSMutableDictionary *m = [[norm mutableCopy] autorelease];
                @try {
                    NSMutableDictionary *c = [[m[@"contents"] mutableCopy] autorelease];
                    NSMutableDictionary *sc = [[c[@"singleColumnWatchNextResults"] mutableCopy] autorelease];
                    NSMutableDictionary *rs = [[sc[@"results"] mutableCopy] autorelease];
                    NSMutableArray *tabs = [[rs[@"watchNextTabbedResultsRenderer"][@"tabs"] mutableCopy] autorelease];
                    NSMutableDictionary *t0 = [[tabs[0][@"tabRenderer"] mutableCopy] autorelease];
                    NSMutableArray *cs = [[t0[@"content"][@"sectionListRenderer"][@"contents"] mutableCopy] autorelease];
                    for (NSInteger ci = (NSInteger)[cs count] - 1; ci >= 0; ci--) {
                        BOOL old = NO;
                        for (NSString *ck in @[@"commentsEntryPointHeaderRenderer", @"commentsEntryPointTeaserRenderer", @"commentsHeaderRenderer", @"commentThreadRenderer", @"commentRenderer", @"commentsRenderer", @"continuations", @"continuationItemRenderer"]) {
                            NSMutableArray *hit = [NSMutableArray array]; TRCollectKey(cs[ci], ck, hit, 0);
                            if ([hit count]) { old = YES; break; }
                        }
                        if (old) [cs removeObjectAtIndex:ci];
                    }
                    t0[@"content"] = @{ @"sectionListRenderer": @{ @"contents": cs } };
                    tabs[0] = @{ @"tabRenderer": t0 };
                    rs[@"watchNextTabbedResultsRenderer"] = @{ @"tabs": tabs };
                    sc[@"results"] = rs; c[@"singleColumnWatchNextResults"] = sc; m[@"contents"] = c;
                    norm = m;
                } @catch (NSException *ex) {}
            }
            if (gct || gchat) {
                dispatch_group_t cg = dispatch_group_create();
                __block NSArray *chatThreads = nil;
                if (gchat) { dispatch_group_enter(cg); TRFetchLiveChat(gchat, ^(NSArray *t) { chatThreads = [t retain]; dispatch_group_leave(cg); }); }
                __block NSDictionary *cjson = nil; __block NSInteger ccode = 0;
                if (gct) { dispatch_group_enter(cg); TRPostInnerTube(@"next", @{ @"continuation": gct }, ^(NSDictionary *cj0, NSInteger cc0, NSError *ce0) { cjson = [cj0 retain]; ccode = cc0; dispatch_group_leave(cg); }); }
                dispatch_group_notify(cg, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    NSDictionary *cj = cjson; NSInteger cc = ccode; (void)cc;
                    NSDictionary *n2 = norm;
                    @try {
                        NSString *cnx = nil;
                        NSArray *threads = cj ? TRCommentThreadsIn(cj, &cnx) : nil;
                        NSLog(@"[TubeReplacer] bridge gaming next: %lu comment thread(s)", (unsigned long)[threads count]);
                        if ([threads count]) {
                            NSMutableDictionary *m = [[norm mutableCopy] autorelease];
                            NSMutableDictionary *c = [[m[@"contents"] mutableCopy] autorelease];
                            NSMutableDictionary *sc = [[c[@"singleColumnWatchNextResults"] mutableCopy] autorelease];
                            NSMutableDictionary *rs = [[sc[@"results"] mutableCopy] autorelease];
                            NSMutableArray *tabs = [[rs[@"watchNextTabbedResultsRenderer"][@"tabs"] mutableCopy] autorelease];
                            NSMutableDictionary *t0 = [[tabs[0][@"tabRenderer"] mutableCopy] autorelease];
                            NSMutableArray *cs = [[t0[@"content"][@"sectionListRenderer"][@"contents"] mutableCopy] autorelease];
                            for (NSInteger ci = (NSInteger)[cs count] - 1; ci >= 0; ci--) {
                                BOOL old = NO;
                                for (NSString *ck in @[@"commentsEntryPointHeaderRenderer", @"commentsEntryPointTeaserRenderer", @"commentsHeaderRenderer", @"commentThreadRenderer", @"commentRenderer", @"commentsRenderer", @"commentSectionRenderer", @"continuations", @"continuationItemRenderer"]) {
                                    NSMutableArray *hit = [NSMutableArray array]; TRCollectKey(cs[ci], ck, hit, 0);
                                    if ([hit count]) { old = YES; break; }
                                }
                                if (old) { NSLog(@"[TubeReplacer] bridge gaming next: dropped an old comments section"); [cs removeObjectAtIndex:ci]; }
                            }
                            [cs addObject:@{ @"commentSectionRenderer": @{ @"itemsArray": threads } }];
                            t0[@"content"] = @{ @"sectionListRenderer": @{ @"contents": cs } };
                            tabs[0] = @{ @"tabRenderer": t0 };
                            rs[@"watchNextTabbedResultsRenderer"] = @{ @"tabs": tabs };
                            sc[@"results"] = rs; c[@"singleColumnWatchNextResults"] = sc; m[@"contents"] = c;
                            n2 = m;
                        }
                    } @catch (NSException *ex) { NSLog(@"[TubeReplacer] bridge gaming next: comments failed %@", ex); }
                    NSDictionary *n3 = TRGamingAddChatTab(n2, chatThreads);
                    NSError *e3 = nil;
                    id r3 = TRParseJSONInto(n3, respClass, parser, endpoint, &e3);
                    if (!r3 && n3 != norm) { e3 = nil; r3 = TRParseJSONInto(norm, respClass, parser, endpoint, &e3); }
                    [cjson release]; [chatThreads release];
                    completion(r3, e3);
                });
                dispatch_release(cg);
                return;
            }
        }
        if (TRIsGamingApp() && [endpoint isEqualToString:@"browse"] && ![body[@"continuation"] length]) {
            NSDictionary *gn = TRGamingBrowse(norm, body, gamingHome);
            NSArray *gt = TRDig(gn, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]);
            NSString *chId = [body[@"browseId"] hasPrefix:@"UC"] ? body[@"browseId"] : nil;
            NSMutableArray *tparams = [NSMutableArray array];
            for (id t in ([TRDig(norm, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]) isKindOfClass:[NSArray class]] ? TRDig(norm, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]) : @[])) {
                NSDictionary *tr = [t isKindOfClass:[NSDictionary class]] ? t[@"tabRenderer"] : nil;
                if (![tr isKindOfClass:[NSDictionary class]]) continue;
                NSString *pp = TRDig(tr, @[@"endpoint", @"browseEndpoint", @"params"]);
                [tparams addObject:[pp isKindOfClass:[NSString class]] ? pp : @""];
            }
            if (chId && [gt isKindOfClass:[NSArray class]]) {
                // channel tabs are loaded lazily: fetch each empty one, and drop what stays empty (the app cannot lay out a tab without content)
                NSMutableArray *soft = [NSMutableArray array];
                for (id t in gt) [soft addObject:[[t[@"softTabRenderer"] mutableCopy] autorelease]];
                dispatch_group_t grp = dispatch_group_create();
                for (NSUInteger i = 0; i < [soft count]; i++) {
                    NSMutableDictionary *st = soft[i];
                    if ([TRDig(st, @[@"content", @"sectionListRenderer", @"contents"]) count]) continue;
                    NSString *pp = i < [tparams count] ? tparams[i] : @"";
                    if (![pp length]) { if (i == 0 || [st[@"selected"] boolValue]) pp = @"EgZ2aWRlb3PyBgQKAjoA"; else continue; }
                    dispatch_group_enter(grp);
                    TRPostInnerTube(@"browse", @{ @"browseId": chId, @"params": pp }, ^(NSDictionary *vj, NSInteger vc, NSError *ve) {
                        @try {
                            NSMutableArray *cards = [NSMutableArray array];
                            for (NSDictionary *v in (vj ? TRVideosOf(TRNormalizeResponse(vj)) : @[])) if ([v isKindOfClass:[NSDictionary class]] && [v[@"videoId"] length] && [cards count] < 30) {
                                NSMutableDictionary *gv = TRHCard(v);
                                NSString *vc2 = [TRTextOf(gv[@"viewCountText"]) lowercaseString] ?: @"";
                                if ([vc2 rangeOfString:@"watching"].location != NSNotFound) gv[@"badges"] = @[ @{ @"liveBadge": @{ @"label": TRSimpleText(@"LIVE") } } ];
                                [cards addObject:@{ @"gridVideoRenderer": gv }];
                            }
                            NSLog(@"[TubeReplacer] bridge gaming channel tab %@: http=%ld %lu card(s)", st[@"title"], (long)vc, (unsigned long)[cards count]);
                            if ([cards count]) @synchronized (soft) { st[@"content"] = @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"shelfRenderer": @{ @"title": TRSimpleText([st[@"title"] description] ?: @"Videos"), @"content": @{ @"horizontalListRenderer": @{ @"items": cards } } } } ] } }; }
                        } @catch (NSException *ex) { NSLog(@"[TubeReplacer] bridge gaming channel tab failed %@", ex); }
                        dispatch_group_leave(grp);
                    });
                }
                dispatch_group_notify(grp, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    NSMutableArray *nt = [NSMutableArray array];
                    for (NSMutableDictionary *st in soft) if ([TRDig(st, @[@"content", @"sectionListRenderer", @"contents"]) count]) [nt addObject:@{ @"softTabRenderer": st }];
                    BOOL anySel = NO; for (id t in nt) if ([t[@"softTabRenderer"][@"selected"] boolValue]) anySel = YES;
                    if (!anySel && [nt count]) { NSMutableDictionary *f = [[nt[0][@"softTabRenderer"] mutableCopy] autorelease]; f[@"selected"] = @YES; nt[0] = @{ @"softTabRenderer": f }; }
                    NSMutableDictionary *m = [[gn mutableCopy] autorelease];
                    if ([nt count]) m[@"contents"] = @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": nt } };
                    else [m removeObjectForKey:@"contents"];
                    NSLog(@"[TubeReplacer] bridge gaming channel: %lu of %lu tab(s) kept", (unsigned long)[nt count], (unsigned long)[soft count]);
                    NSError *e3 = nil;
                    id r3 = TRParseJSONInto(m, respClass, parser, endpoint, &e3);
                    completion(r3, e3);
                });
                dispatch_release(grp);
                return;
            }
            norm = gn;
        }
        if ([endpoint isEqualToString:@"next"] && ![body[@"continuation"] length] && TRDig(norm, @[@"contents", @"singleColumnWatchNextResults"])) {
            if ([body[@"videoId"] length]) { [gTRCommentVideoID release]; gTRCommentVideoID = [body[@"videoId"] copy]; }
            NSString *ctoken = TRFindCommentsToken(json, 0);
            NSLog(@"[TubeReplacer] bridge next: comments token %@", ctoken ? @"found" : @"not found");
            if (ctoken && NSClassFromString(@"YTCommentThreadCellController")) {
                TRPostInnerTube(@"next", @{ @"continuation": ctoken }, ^(NSDictionary *cj, NSInteger cc, NSError *ce) {
                    NSDictionary *n2 = norm;
                    @try {
                        NSDictionary *cn = cj ? TRNormalizeResponse(cj) : nil;
                        NSDictionary *pg = TRDig(cn, @[@"continuationContents", @"itemSectionContinuation"]);
                        NSLog(@"[TubeReplacer] bridge next: comments page http=%ld threads=%lu", (long)cc, (unsigned long)[[pg isKindOfClass:[NSDictionary class]] ? pg[@"contents"] : nil count]);
                        if ([pg isKindOfClass:[NSDictionary class]]) {
                            TRFillTeasers(pg, ^(NSDictionary *pg2) {
                                NSDictionary *n3 = norm;
                                @try {
                                    if (majorVersion() >= 15 && majorVersion() <= 19 && NSClassFromString(@"YTCommentsHeaderCellController") && NSClassFromString(@"YTEngagementPanelMultipleStacksContainerViewController")) { // 15.x - 19.x: the "Comments N" teaser that opens the comments panel
                                        id ce = TRFindKey(json, @"commentsEntryPointHeaderRenderer", 0);
                                        NSString *cnt = [ce isKindOfClass:[NSDictionary class]] ? TRTextOf(ce[@"commentCount"]) : nil;
                                        if (![cnt length]) // the web's comments panel header carries the count ("13")
                                            for (id pn in ([json[@"engagementPanels"] isKindOfClass:[NSArray class]] ? json[@"engagementPanels"] : @[])) {
                                                NSDictionary *ep = [pn isKindOfClass:[NSDictionary class]] ? pn[@"engagementPanelSectionListRenderer"] : nil;
                                                if (![[ep[@"panelIdentifier"] description] hasPrefix:@"engagement-panel-comments"]) continue;
                                                cnt = TRTextOf(TRDig(ep, @[@"header", @"engagementPanelTitleHeaderRenderer", @"contextualInfo"]));
                                                if ([cnt length]) break;
                                            }
                                        n3 = TRWithCommentsPanel(norm, pg2, cnt);
                                    } else n3 = TRWithComments(norm, pg2);
                                } @catch (NSException *ex) { NSLog(@"[TubeReplacer] bridge next: comments failed %@", ex); }
                                NSError *e4 = nil;
                                id r4 = TRParseJSONInto(n3, respClass, parser, endpoint, &e4);
                                if (!r4 && n3 != norm) r4 = TRParseJSONInto(norm, respClass, parser, endpoint, &e4);
                                completion(r4, e4);
                            });
                            return;
                        }
                    } @catch (NSException *ex) { NSLog(@"[TubeReplacer] bridge next: comments failed %@", ex); }
                    NSError *e3 = nil;
                    id r3 = TRParseJSONInto(n2, respClass, parser, endpoint, &e3);
                    if (!r3 && n2 != norm) r3 = TRParseJSONInto(norm, respClass, parser, endpoint, &e3); // never lose the video over comments
                    completion(r3, e3);
                });
                return;
            }
        }
        BOOL subsLeft13 = TRSubsSplit13() && gTRSubsSplitLive && [body[@"browseId"] isEqualToString:@"FEsubscriptions"] && ![body[@"continuation"] length] && ![[body[@"params"] description] isEqualToString:@"trsub:all"];
        BOOL subsRight13 = TRSubsSplit13() && [[body[@"params"] description] isEqualToString:@"trsub:all"];
        if (subsRight13) { // the "All channels" pane of the 13.x iPad split: the plain feed, no strip above it
            NSError *e6 = nil;
            id r6 = TRParseJSONInto(norm, respClass, parser, endpoint, &e6);
            completion(r6, e6);
            return;
        }
        if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FEsubscriptions"] && ![body[@"continuation"] length] && majorVersion() >= 11) {
            // the subscriptions page of 11.x - 13.x opens with a strip of channel icons (a channelListSubMenu);
            // the web no longer sends one, so build it from the guide's subscription list
            TRPostInnerTube(@"guide", @{}, ^(NSDictionary *gj, NSInteger gc, NSError *ge) {
                NSDictionary *n2 = norm;
                @try {
                    NSMutableArray *entries = [NSMutableArray array];
                    TRCollectKey(gj, @"guideEntryRenderer", entries, 0);
                    NSMutableArray *avs = [NSMutableArray array]; NSMutableSet *seen = [NSMutableSet set];
                    int unread = 0, guideMarks = 0;
                    NSDictionary *feedStatus = TRStripStatuses(norm);
                    for (NSDictionary *en in entries) {
                        if (![en isKindOfClass:[NSDictionary class]]) continue;
                        NSString *cid = TRDig(en, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]);
                        NSArray *th = TRDig(en, @[@"thumbnail", @"thumbnails"]);
                        if (![cid hasPrefix:@"UC"] || ![th isKindOfClass:[NSArray class]] || ![th count] || [seen containsObject:cid]) continue;
                        [seen addObject:cid];
                        NSString *nm = TRTextOf(en[@"formattedTitle"]) ?: TRTextOf(en[@"title"]) ?: @"";
                        // the blue dot (new videos) / red ring (live): the guide marks channels with new content in presentationStyle
                        NSString *ps = [en[@"presentationStyle"] description];
                        BOOL live = [TRDig(en, @[@"badges", @"liveBroadcasting"]) boolValue];
                        NSString *status = live ? @"CHANNEL_STATUS_LIVE" : ([ps rangeOfString:@"NEW_CONTENT"].location != NSNotFound ? @"CHANNEL_STATUS_UNREAD" : nil);
                        if (status) guideMarks++;
                        if (!status || [feedStatus[cid] isEqualToString:@"CHANNEL_STATUS_LIVE"]) status = feedStatus[cid];
                        if (status) unread++;
                        // live: the app's own CHANNEL_STATUS_LIVE marker (a red dot)
                        if ([status isEqualToString:@"CHANNEL_STATUS_LIVE"]) { @synchronized (TRLiveStripCids()) { [TRLiveStripCids() addObject:cid]; } }
                        else @synchronized (TRLiveStripCids()) { [TRLiveStripCids() removeObject:cid]; }
                        [avs addObject:@{ @"channelListSubMenuAvatarRenderer": @{
                            @"status": status ?: @"CHANNEL_STATUS_UNKNOWN",
                            @"thumbnail": @{ @"thumbnails": th },
                            @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": cid } },
                            @"title": TRSimpleText(nm),   // 17.x+ draw the name under each picture
                            @"accessibility": @{ @"accessibilityData": @{ @"label": nm } } } }];
                        if ([avs count] >= 25) break;
                    }
                    NSLog(@"[TubeReplacer] bridge browse: subscriptions strip http=%ld channels=%lu (marked: %d; guide marks %d, from the feed %lu)", (long)gc, (unsigned long)[avs count], unread, guideMarks, (unsigned long)[feedStatus count]);
                    if (subsLeft13 && [avs count]) {
                        // 13.x iPad: the left pane of the split, like the app had it: "New activity", "All channels", then each channel
                        // with its number of new videos and the blue dot, most new videos first; the feed opens on the right
                        NSDictionary *counts = TRStripCounts(norm);
                        NSMutableArray *chans = [NSMutableArray array];
                        int total = 0;
                        for (NSDictionary *a in avs) {
                            NSDictionary *r = a[@"channelListSubMenuAvatarRenderer"];
                            NSString *cid = TRDig(r, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]);
                            int n = [counts[cid] intValue];
                            NSMutableDictionary *it = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": r[@"title"] ?: TRSimpleText(@""),
                                @"thumbnail": r[@"thumbnail"] ?: @{}, @"navigationEndpoint": r[@"navigationEndpoint"] ?: @{}, @"channelId": cid ?: @"" }];
                            // the number of new videos on the right; the blue dot only for a channel marked new without a count
                            // (13.14 crashed sizing rows with a count but no style, and "All channels" with a count: keep 2.0.576's shapes)
                            if (n > 0) it[@"activityCount"] = TRSimpleText([NSString stringWithFormat:@"%d", n]);
                            if (n > 0 || [r[@"status"] isEqualToString:@"CHANNEL_STATUS_UNREAD"]) it[@"presentationStyle"] = @{ @"style": @1 };
                            total += n;
                            if ([r[@"status"] isEqualToString:@"CHANNEL_STATUS_LIVE"]) it[@"liveStatus"] = TRSimpleText(@"LIVE");
                            [chans addObject:@{ @"n": @(n), @"r": @{ @"channelListItemRenderer": it } }];
                        }
                        if (gTRSubsSortAZ) [chans sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(id x, id y) {
                            return [(TRTextOf(x[@"r"][@"channelListItemRenderer"][@"title"]) ?: @"") localizedCaseInsensitiveCompare:(TRTextOf(y[@"r"][@"channelListItemRenderer"][@"title"]) ?: @"")]; }];
                        else [chans sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(id x, id y) { return [y[@"n"] compare:x[@"n"]]; }];
                        NSMutableArray *items = [NSMutableArray array];
                        // "All channels": the total of new videos, drawn inside its circle (see the YTChannelListItemCell hook)
                        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": TRSimpleText(@"All channels"),
                            @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": @"FEsubscriptions", @"params": @"trsub:all" } } }];
                        [gTRSubsAllTotal release]; gTRSubsAllTotal = total > 0 ? [(total > 99 ? @"99+" : [NSString stringWithFormat:@"%d", total]) copy] : nil;
                        [items addObject:@{ @"channelListItemRenderer": all }];
                        for (NSDictionary *c in chans) [items addObject:c[@"r"]];
                        // "New activity v": the header is a sort menu, as in the app (New activity / A-Z)
                        NSDictionary *(^opt)(NSString *, NSString *, BOOL) = ^NSDictionary *(NSString *t, NSString *pa, BOOL sel) {
                            return @{ @"title": t, @"selected": @(sel), @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": @"FEsubscriptions", @"params": pa } } };
                        };
                        // the menu header carries its own title too (an untitled one is the prime suspect of the 13.14 crash)
                        NSDictionary *hdr = TRSubsSafeMode() ? @{ @"itemSectionHeaderRenderer": @{ @"title": TRSimpleText(@"New activity") } }
                            : @{ @"itemSectionMenuHeaderRenderer": @{ @"title": TRSimpleText(gTRSubsSortAZ ? @"A-Z" : @"New activity"),
                            @"subMenu": @{ @"sortFilterSubMenuRenderer": @{ @"title": gTRSubsSortAZ ? @"A-Z" : @"New activity", @"subMenuItems": @[
                                opt(@"New activity", @"trsub:new", !gTRSubsSortAZ), opt(@"A-Z", @"trsub:az", gTRSubsSortAZ) ] } } } };
                        if (!TRSubsSafeMode()) {
                            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"TRSubsListPending4"];
                            [[NSUserDefaults standardUserDefaults] synchronize];
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                                [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"TRSubsListPending4"];
                                NSLog(@"[TubeReplacer] 13.x iPad subscriptions list: shown fine");
                            });
                        }
                        n2 = @{ @"contents": @{ @"sectionListRenderer": @{ @"contents": @[ @{ @"itemSectionRenderer": @{
                            @"header": hdr, @"contents": items } } ] } } };
                        NSLog(@"[TubeReplacer] bridge browse: 13.x iPad subscriptions list, %lu channel(s), %lu with new videos (%d in all)%@", (unsigned long)[chans count], (unsigned long)[counts count], total, gTRSubsSortAZ ? @", A-Z" : @"");
                        NSError *e7 = nil;
                        id r7 = TRParseJSONInto(n2, respClass, parser, endpoint, &e7);
                        if (r7) { completion(r7, e7); return; }
                        NSLog(@"[TubeReplacer] bridge browse: 13.x iPad subscriptions list did not parse (%@), showing the feed", e7);
                        n2 = norm;
                    }
                    // 17.x+: the feed itself is the big video cards of the home page
                    NSDictionary *base = norm;
                    if (majorVersion() >= 17 && TRWantsBigCards()) { gTRGridTitle = @"New videos"; base = TRBigCards(norm); gTRGridTitle = nil; }
                    if (![avs count] && base != norm) n2 = base;
                    if ([avs count]) {
                        NSData *jd = [NSJSONSerialization dataWithJSONObject:base options:0 error:nil];
                        NSMutableDictionary *mn = jd ? [NSJSONSerialization JSONObjectWithData:jd options:NSJSONReadingMutableContainers error:nil] : nil;
                        id sl = mn ? TRFindKey(mn, @"sectionListRenderer", 0) : nil;
                        if ([sl isKindOfClass:[NSMutableDictionary class]]) {
                            NSDictionary *allEp = @{ @"browseEndpoint": @{ @"browseId": @"FEchannels" } };
                            ((NSMutableDictionary *)sl)[@"subMenu"] = @{ @"channelListSubMenuRenderer": @{ @"contents": avs, @"channelsEndpoint": allEp,
                                @"channelsButton": @{ @"buttonRenderer": @{ @"text": TRSimpleText(@"ALL"), @"isDisabled": @NO, @"navigationEndpoint": allEp } } } };
                            n2 = mn;
                        }
                    }
                } @catch (NSException *ex) { NSLog(@"[TubeReplacer] bridge browse: subscriptions strip failed %@", ex); }
                NSError *e5 = nil;
                if (majorVersion() >= 16) n2 = TRWrapSingleColumn(n2);
                id r5 = TRParseJSONInto(n2, respClass, parser, endpoint, &e5);
                if (!r5 && n2 != norm) r5 = TRParseJSONInto(norm, respClass, parser, endpoint, &e5);
                completion(r5, e5);
            });
            return;
        }
        if ([endpoint isEqualToString:@"browse"] && ([body[@"browseId"] isEqualToString:@"VLWL"] || [body[@"browseId"] isEqualToString:@"VLLL"]) && ![body[@"continuation"] length] && majorVersion() >= 10) {
            // the list page of 10.2x/11.x only reads rows inside a one-tab wrapper (like the playlists that work)
            id wsl = TRDig(norm, @[@"contents", @"sectionListRenderer"]);
            if ([wsl isKindOfClass:[NSDictionary class]] && !TRDig(norm, @[@"contents", @"singleColumnBrowseResultsRenderer"])) {
                NSMutableDictionary *wn = [[norm mutableCopy] autorelease];
                wn[@"contents"] = @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": @[ @{ @"tabRenderer": @{ @"content": @{ @"sectionListRenderer": wsl } } } ] } };
                NSError *we = nil;
                id wres = TRParseJSONInto(wn, respClass, parser, endpoint, &we);
                NSLog(@"[TubeReplacer] bridge browse: %@ wrapped in a tab: %@", body[@"browseId"], wres ? @"ok" : @"rejected");
                if (wres) { completion(wres, we); return; }
            }
        }
        if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FEwhat_to_watch"] && ![body[@"continuation"] length] && majorVersion() == 11) {
            // 11.x's front page is a tabbed browse: Home, Trending, Subscriptions and Account as icon tabs
            @try {
                NSArray *t0 = TRDig(norm, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]);
                id slr = TRDig(norm, @[@"contents", @"sectionListRenderer"]);
                NSLog(@"[TubeReplacer] v11 home tabs: tabs=%lu sectionList=%d", (unsigned long)([t0 isKindOfClass:[NSArray class]] ? [t0 count] : 0), [slr isKindOfClass:[NSDictionary class]]);
                if (TRWantsBigCards()) { norm = TRBigCardsHome(norm); t0 = TRDig(norm, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]); slr = TRDig(norm, @[@"contents", @"sectionListRenderer"]); }
                NSMutableDictionary *home = nil;
                if ([t0 isKindOfClass:[NSArray class]] && [t0 count] == 1 && [TRDig(t0[0], @[@"tabRenderer", @"content"]) isKindOfClass:[NSDictionary class]])
                    home = [[t0[0][@"tabRenderer"] mutableCopy] autorelease];
                else if ([slr isKindOfClass:[NSDictionary class]]) // the web's home feed is a bare section list: it becomes the Home tab
                    home = [NSMutableDictionary dictionaryWithObject:@{ @"sectionListRenderer": slr } forKey:@"content"];
                if (home) {
                    home[@"title"] = @"Home"; home[@"selected"] = @YES; home[@"icon"] = @{ @"iconType": @65 }; home[@"tabIdentifier"] = @"FEwhat_to_watch"; // 65 = the tab-bar house (5 is the drawer one)
                    home[@"endpoint"] = @{ @"browseEndpoint": @{ @"browseId": @"FEwhat_to_watch" } };
                    NSMutableArray *nt = [NSMutableArray arrayWithObject:@{ @"tabRenderer": home }];
                    // icon numbers come from the v11 tab-icon switch: 65 home, 66 subscriptions, 67 trending, 68 library, 69 account
                    NSArray *more = @[ @[@"Trending", TRTrendingBrowseId(), @67], @[@"Subscriptions", @"FEsubscriptions", @66], @[@"Account", @"FElibrary", @69] ];
                    dispatch_group_t tg = dispatch_group_create();
                    for (NSArray *m in more) {
                        NSMutableDictionary *tab = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": m[0], @"selected": @NO,
                            @"tabIdentifier": m[1], @"endpoint": @{ @"browseEndpoint": @{ @"browseId": m[1] } } }];
                        if ([m[2] intValue]) tab[@"icon"] = @{ @"iconType": m[2] };
                        [nt addObject:@{ @"tabRenderer": tab }];
                        // the app never asks for a tab's page itself (no request in the logs): put every tab's content in the reply
                        dispatch_group_enter(tg);
                        NSString *bid = m[1], *ttl = m[0]; NSMutableDictionary *tabRef = tab;
                        TRPostInnerTube(@"browse", @{ @"browseId": bid }, ^(NSDictionary *tj, NSInteger tc, NSError *te2) {
                            @try {
                                if (tj && tc < 400) {
                                    NSDictionary *tn = TRNormalizeResponse(tj);
                                    id content = nil;
                                    id tsl = TRDig(tn, @[@"contents", @"sectionListRenderer"]);
                                    if ([tsl isKindOfClass:[NSDictionary class]]) content = @{ @"sectionListRenderer": tsl };
                                    if (!content) for (NSDictionary *tt in ([TRDig(tn, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]) isKindOfClass:[NSArray class]] ? TRDig(tn, @[@"contents", @"singleColumnBrowseResultsRenderer", @"tabs"]) : @[])) {
                                        id c = TRDig(tt, @[@"tabRenderer", @"content"]);
                                        if ([c isKindOfClass:[NSDictionary class]]) { content = c; break; }
                                    }
                                    if (content && [ttl isEqualToString:@"Subscriptions"]) {
                                        // the strip of channel icons above the feed (built from the guide's subscription list)
                                        id contentIn = content;
                                        TRPostInnerTube(@"guide", @{}, ^(NSDictionary *gj, NSInteger gc, NSError *ge) {
                                            id c2 = contentIn;
                                            @try {
                                                NSMutableArray *avs = [NSMutableArray array]; NSMutableSet *seen = [NSMutableSet set];
                                                NSMutableArray *entries = [NSMutableArray array];
                                                if (gj) TRCollectKey(gj, @"guideEntryRenderer", entries, 0);
                                                for (NSDictionary *en in entries) {
                                                    if (![en isKindOfClass:[NSDictionary class]]) continue;
                                                    NSString *cid = TRDig(en, @[@"navigationEndpoint", @"browseEndpoint", @"browseId"]);
                                                    NSArray *th = TRDig(en, @[@"thumbnail", @"thumbnails"]);
                                                    if (![cid hasPrefix:@"UC"] || ![th isKindOfClass:[NSArray class]] || ![th count] || [seen containsObject:cid]) continue;
                                                    [seen addObject:cid];
                                                    NSString *nm = TRTextOf(en[@"formattedTitle"]) ?: TRTextOf(en[@"title"]) ?: @"";
                                                    [avs addObject:@{ @"channelListSubMenuAvatarRenderer": @{ @"thumbnail": @{ @"thumbnails": th },
                                                        @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": cid } },
                                                        @"accessibility": @{ @"accessibilityData": @{ @"label": nm } } } }];
                                                    if ([avs count] >= 25) break;
                                                }
                                                NSLog(@"[TubeReplacer] v11 subscriptions strip: %lu channel(s) (http=%ld)", (unsigned long)[avs count], (long)gc);
                                                id csl = c2[@"sectionListRenderer"];
                                                if ([avs count] && [csl isKindOfClass:[NSDictionary class]]) {
                                                    NSMutableDictionary *ms = [[csl mutableCopy] autorelease];
                                                    ms[@"subMenu"] = @{ @"channelListSubMenuRenderer": @{ @"contents": avs } };
                                                    c2 = @{ @"sectionListRenderer": ms };
                                                }
                                            } @catch (NSException *e4) { NSLog(@"[TubeReplacer] v11 subscriptions strip: %@", e4); }
                                            @synchronized (tabRef) { tabRef[@"content"] = c2; }
                                            NSLog(@"[TubeReplacer] v11 tab %@: loaded (http=%ld)", ttl, (long)tc);
                                            dispatch_group_leave(tg);
                                        });
                                        return;
                                    }
                                    if (content && ![ttl isEqualToString:@"Account"] && !([ttl isEqualToString:@"Subscriptions"] && TRIsPad()) && TRWantsBigCards()) { NSDictionary *bc = TRBigCards(@{ @"c": content }); content = bc[@"c"] ?: content; }
                                    if (content) @synchronized (tabRef) { tabRef[@"content"] = content; }
                                    NSLog(@"[TubeReplacer] v11 tab %@: %@ (http=%ld)", ttl, content ? @"loaded" : @"no content", (long)tc);
                                } else NSLog(@"[TubeReplacer] v11 tab %@: failed http=%ld", ttl, (long)tc);
                            } @catch (NSException *e3) { NSLog(@"[TubeReplacer] v11 tab %@: %@", ttl, e3); }
                            dispatch_group_leave(tg);
                        });
                    }
                    NSDictionary *baseNorm = norm;
                    dispatch_group_notify(tg, dispatch_get_main_queue(), ^{
                      void (^finishTabs)(NSArray *) = ^(NSArray *accPlaylists) {
                        for (NSDictionary *tw in nt) {
                            NSMutableDictionary *tabD = tw[@"tabRenderer"];
                            if (![tabD[@"title"] isEqual:@"Account"]) continue;
                            // Account tab like the official app: account header (photo, name), then History / My videos / Watch Later, then Liked videos
                            NSDictionary *prm = TRAccountParams();
                            NSString *nm = gTRProfileName ?: prm[@"fullName"] ?: prm[@"userEmail"] ?: @"Account";
                            NSMutableDictionary *hdr = [NSMutableDictionary dictionaryWithObject:TRSimpleText(nm) forKey:@"accountName"];
                            NSString *ph = [gTRProfilePhoto length] ? gTRProfilePhoto : prm[@"avatar"];
                            if ([ph length]) hdr[@"accountPhoto"] = @{ @"thumbnails": @[ @{ @"url": ph, @"width": @96, @"height": @96 } ] };
                            if ([gTRMyChannel length]) hdr[@"channelEndpoint"] = @{ @"browseEndpoint": @{ @"browseId": gTRMyChannel } };
                            hdr[@"fab"] = @{ @"headerFabRenderer": @{ @"icon": @{ @"iconType": @140 }, @"navigationEndpoint": @{ @"cameraEndpoint": @{ @"hack": @YES } },
            @"accessibility": @{ @"accessibilityData": @{ @"label": @"Record" } } } }; // the red record / upload button (iconType 140 = fabUploadIcon)
                            tabD[@"header"] = @{ @"activeAccountHeaderRenderer": hdr };
                            NSDictionary *(^link)(NSString *, int, NSString *) = ^NSDictionary *(NSString *t, int icon, NSString *bid) {
                                return @{ @"compactLinkRenderer": @{ @"title": TRSimpleText(t), @"icon": @{ @"iconType": @(icon) },
                                    @"navigationEndpoint": @{ @"browseEndpoint": @{ @"browseId": bid } } } };
                            };
                            NSMutableArray *secs = [NSMutableArray array];
                            [secs addObject:@{ @"itemSectionRenderer": @{ @"contents": @[ link(@"History", 2, @"FEhistory"),
                                link(@"My videos", TRModernIcon(@"MY_VIDEOS", 658, 10), [gTRMyChannel length] ? gTRMyChannel : @"FElibrary"), link(@"Notifications", TRModernIcon(@"TAB_ACTIVITY", 355, 29), @"FEnotifications_inbox"), link(@"Watch Later", 3, @"VLWL"),
                                @{ @"compactLinkRenderer": @{ @"title": TRSimpleText(@"Settings"), @"icon": @{ @"iconType": @44 }, @"navigationEndpoint": @{ @"applicationSettingsEndpoint": @{ @"hack": @YES } } } } ] } }];
                            NSArray *old = TRDig(tabD, @[@"content", @"sectionListRenderer", @"contents"]);
                            if ([accPlaylists count]) [secs addObject:@{ @"itemSectionRenderer": @{ @"header": @{ @"itemSectionHeaderRenderer": @{ @"title": TRSimpleText(@"Playlists (A-Z)") } }, @"contents": accPlaylists } }]; // the account's playlists, A-Z like the official app
                            else if ([old isKindOfClass:[NSArray class]]) [secs addObjectsFromArray:old]; // keep the library's own playlists below
                            tabD[@"content"] = @{ @"sectionListRenderer": @{ @"contents": secs } };
                        }
                        NSMutableDictionary *r2 = [[baseNorm mutableCopy] autorelease];
                        r2[@"contents"] = @{ @"singleColumnBrowseResultsRenderer": @{ @"tabs": nt } };
                        NSError *te = nil;
                        id tres = TRParseJSONInto(r2, respClass, parser, endpoint, &te);
                        NSLog(@"[TubeReplacer] v11 home tabs: %@", tres ? @"ok" : @"rejected");
                        if (!tres) { te = nil; tres = TRParseJSONInto(baseNorm, respClass, parser, endpoint, &te); }
                        completion(tres, te);
                      };
                      BOOL hasAcc = NO; for (NSDictionary *tw in nt) if ([tw[@"tabRenderer"][@"title"] isEqual:@"Account"]) hasAcc = YES;
                      if (!hasAcc) { finishTabs(nil); return; }
                      TRPostInnerTube(@"browse", @{ @"browseId": @"FEplaylist_aggregation" }, ^(NSDictionary *pj, NSInteger pc, NSError *pe) {
                          NSMutableArray *items = [NSMutableArray array];
                          @try {
                              NSMutableArray *lks = [NSMutableArray array];
                              TRCollectKey(pj, @"lockupViewModel", lks, 0);
                              NSMutableSet *seenIds = [NSMutableSet set];
                              for (id l in lks) {
                                  NSDictionary *it = [l isKindOfClass:[NSDictionary class]] ? TRFromLockup(l) : nil;
                                  NSDictionary *pr = it[@"compactPlaylistRenderer"];
                                  NSString *pid = pr[@"playlistId"];
                                  if (!pr || [pid isEqualToString:@"WL"] || [pid isEqualToString:@"LL"] || [seenIds containsObject:pid]) continue;
                                  if (pid) [seenIds addObject:pid];
                                  it = TRSquarePlaylistThumbs(it);
                                  [items addObject:it];
                              }
                          } @catch (NSException *pex) { NSLog(@"[TubeReplacer] v11 account playlists: %@", pex); }
                          NSLog(@"[TubeReplacer] v11 account playlists: http=%ld count=%lu", (long)pc, (unsigned long)[items count]);
                          // A-Z, with "N videos" and the total running time as the Account rows show them (the cell reads this marker, see AccountPlaylists)
                          [items sortUsingComparator:^NSComparisonResult(id a, id b) {
                              NSString *ta = TRTextOf(TRDig(a, @[@"compactPlaylistRenderer", @"title"])) ?: @"", *tb = TRTextOf(TRDig(b, @[@"compactPlaylistRenderer", @"title"])) ?: @"";
                              return [ta caseInsensitiveCompare:tb];
                          }];
                          NSMutableArray *marked = [NSMutableArray arrayWithArray:items];
                          dispatch_group_t dg = dispatch_group_create();
                          NSLock *dl = [[NSLock alloc] init];
                          for (NSUInteger i = 0; i < [items count]; i++) {
                              NSDictionary *pr0 = items[i][@"compactPlaylistRenderer"];
                              NSString *pid0 = pr0[@"playlistId"];
                              NSString *cnt = TRTextOf(pr0[@"videoCountText"]) ?: @"";
                              NSString *(^put)(NSString *) = ^NSString *(NSString *dur) { return [NSString stringWithFormat:@"TRACC|%@|%@", cnt, dur ?: @""]; };
                              void (^store)(NSString *) = ^(NSString *dur) {
                                  NSMutableDictionary *np = [NSMutableDictionary dictionaryWithDictionary:pr0];
                                  np[@"publishedTimeText"] = TRSimpleText(put(dur));
                                  [dl lock]; marked[i] = @{ @"compactPlaylistRenderer": np }; [dl unlock];
                              };
                              store(nil);
                              if (![pid0 length] || [cnt rangeOfString:@"No "].location == 0) continue;
                              dispatch_group_enter(dg);
                              TRPostInnerTube(@"browse", @{ @"browseId": [@"VL" stringByAppendingString:pid0] }, ^(NSDictionary *vj, NSInteger vc, NSError *ve) {
                                  long total = 0;
                                  @try {
                                      NSMutableArray *ls = [NSMutableArray array];
                                      TRCollectAll(vj, @"lengthSeconds", ls, 0);
                                      for (id v in ls) total += [[v description] longLongValue];
                                      if (!total) {
                                          NSMutableArray *bs = [NSMutableArray array];
                                          TRCollectAll(vj, @"thumbnailBadgeViewModel", bs, 0);
                                          for (id b in bs) {
                                              NSString *tx = [TRDig(b, @[@"text"]) description];
                                              NSArray *pp = [tx componentsSeparatedByString:@":"];
                                              if ([pp count] < 2 || [pp count] > 3) continue;
                                              long sec = 0; BOOL okp = YES;
                                              for (NSString *c in pp) { NSScanner *sc = [NSScanner scannerWithString:c]; int n; if (![sc scanInt:&n] || ![sc isAtEnd]) { okp = NO; break; } sec = sec * 60 + n; }
                                              if (okp) total += sec;
                                          }
                                      }
                                  } @catch (NSException *dex) {}
                                  if (total > 0) store(total >= 3600 ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", total / 3600, (total / 60) % 60, total % 60] : [NSString stringWithFormat:@"%ld:%02ld", total / 60, total % 60]);
                                  dispatch_group_leave(dg);
                              });
                          }
                          dispatch_group_notify(dg, dispatch_get_main_queue(), ^{
                              [dl lock]; NSArray *fin = [marked copy]; [dl unlock];
                              finishTabs([fin autorelease]);
                              dispatch_release(dg); [dl release];
                          });
                      });
                    });
                    dispatch_release(tg);
                    return;
                }
            } @catch (NSException *ex) { NSLog(@"[TubeReplacer] v11 home tabs failed %@", ex); }
        }
        if ([endpoint isEqualToString:@"browse"] && majorVersion() == 10 && [body[@"browseId"] isEqualToString:@"FEsubscriptions"] && ![body[@"continuation"] length]) {
            NSDictionary *ssn = TRSubsShelves(norm);
            NSError *sse = nil;
            id ssres = ssn != norm ? TRParseJSONInto(ssn, respClass, parser, endpoint, &sse) : nil;
            NSLog(@"[TubeReplacer] v10 subscription shelves: %@", ssres ? @"ok" : @"not used");
            if (ssres) { completion(ssres, sse); return; }
        }
        if ([endpoint isEqualToString:@"browse"] && TRWantsShelves() && TRIsHomeFeedId(body[@"browseId"]) && ![body[@"continuation"] length]) {
            if (majorVersion() == 10) {
                // "Watch it again" needs the watch history: wait briefly for it (off the main thread), else it appears on the next refresh
                dispatch_semaphore_t hs = dispatch_semaphore_create(0);
                BOOL main = [NSThread isMainThread];
                dispatch_retain(hs);
                TRFetchHistoryItems(^{ dispatch_semaphore_signal(hs); dispatch_release(hs); });
                if (!main) dispatch_semaphore_wait(hs, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC));
                dispatch_release(hs);
            }
            NSDictionary *sn = TRShelvesHome(norm);
            if (TRIsGamingApp() && sn != norm) sn = TRGamingBrowse(sn, body, gamingHome);
            if (TRIsTVApp() && sn != norm) sn = TRTVBrowse(sn);
            NSError *se = nil;
            id sres = sn != norm ? TRParseJSONInto(sn, respClass, parser, endpoint, &se) : nil;
            NSLog(@"[TubeReplacer] v10 home shelves: %@", sres ? @"ok" : @"not used");
            if (sres) { completion(sres, se); return; }
        }
        BOOL isSubsFeed = [body[@"browseId"] isEqualToString:@"FEsubscriptions"];
        if ([endpoint isEqualToString:@"browse"] && TRWantsBigCards() && TRIsHomeFeedId(body[@"browseId"]) && ![body[@"continuation"] length]) {
            gTRGridTitle = isSubsFeed ? @"New videos" : nil;
            NSDictionary *bn = [body[@"browseId"] isEqualToString:@"FEwhat_to_watch"] ? TRBigCardsHome(norm) : TRBigCards(norm);
            gTRGridTitle = nil;
            { id hc = TRFindKey(json, @"feedFilterChipBarRenderer", 0); gTRHomeChips = (!isSubsFeed && [hc isKindOfClass:[NSDictionary class]]) ? hc : nil; if (gTRHomeChips) { [gTRChipsLast release]; gTRChipsLast = [gTRHomeChips retain]; } }
            if (majorVersion() >= 16 && bn != norm) bn = TRWrapSingleColumn(bn);
            gTRHomeChips = nil;
            if (TRIsGamingApp() && bn != norm) bn = TRGamingBrowse(bn, body, gamingHome);
            if (TRIsTVApp() && bn != norm) bn = TRTVBrowse(bn);
            NSError *be = nil;
            id bres = bn != norm ? TRParseJSONInto(bn, respClass, parser, endpoint, &be) : nil;
            NSLog(@"[TubeReplacer] big video cards: %@", bres ? @"ok" : @"not used");
            if (bres) { completion(bres, be); return; }
        }
        if ([endpoint isEqualToString:@"browse"] && [body[@"browseId"] isEqualToString:@"FEsubscriptions"] && ![body[@"continuation"] length]) {
            @try { TRNoteSubsFeed(TRVideosOf(norm), YES); } @catch (NSException *e) {}
        }
        if ([endpoint isEqualToString:@"browse"] && majorVersion() >= 12 && [body[@"browseId"] isEqualToString:@"FElibrary"] && ![body[@"continuation"] length]) {
            // the app's Library page: the account header on top, then History / Watch later / Liked videos, then the playlists
            NSDictionary *ln = TRLibraryPage(norm);
            NSError *le = nil;
            id lres = ln != norm ? TRParseJSONInto(ln, respClass, parser, endpoint, &le) : nil;
            NSLog(@"[TubeReplacer] library page: %@", lres ? @"ok" : @"not used");
            if (lres) { completion(lres, le); return; }
        }
        if ([endpoint isEqualToString:@"next"] && [body[@"continuation"] length] && NSClassFromString(@"YTCommentThreadCellController")) {
            // later pages of comments: every thread with replies gets its replies strip and "View all replies" button too
            NSDictionary *cpg = TRDig(norm, @[@"continuationContents", @"itemSectionContinuation"]);
            BOOL hasTok = NO;
            for (id th in ([cpg isKindOfClass:[NSDictionary class]] && [cpg[@"contents"] isKindOfClass:[NSArray class]] ? cpg[@"contents"] : @[]))
                if (TRDig(th, @[@"commentThreadRenderer", @"replies", @"commentRepliesRenderer", @"_replyToken"])) { hasTok = YES; break; }
            if (hasTok) {
                TRFillTeasers(cpg, ^(NSDictionary *pg2) {
                    NSMutableDictionary *n3 = [[norm mutableCopy] autorelease];
                    n3[@"continuationContents"] = @{ @"itemSectionContinuation": pg2 };
                    NSError *e6 = nil;
                    id r6 = TRParseJSONInto(n3, respClass, parser, endpoint, &e6);
                    if (!r6) { e6 = nil; r6 = TRParseJSONInto(norm, respClass, parser, endpoint, &e6); }
                    completion(r6, e6);
                });
                return;
            }
        }
        id res = TRParseJSONInto(norm, respClass, parser, endpoint, &perr);
        completion(res, perr);
    }];
}


#pragma mark - v3 (youtube/v3, alt=proto) feeds built from InnerTube

static void TRDumpSchema(Class cls, int depth, NSString *indent, NSMutableSet *seen) {
    TRPBSchema *sc = TRSchema(cls);
    if (!sc || depth > 4 || [seen containsObject:NSStringFromClass(cls)]) return;
    [seen addObject:NSStringFromClass(cls)];
    NSMutableString *line = [NSMutableString string];
    for (NSNumber *n in [[sc->byNumber allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        TRPBField *f = sc->byNumber[n];
        [line appendFormat:@"%@%@(t%d)%@ ", f->name, f->repeated ? @"[]" : @"", f->type, f->msgClass ? [@"=" stringByAppendingString:NSStringFromClass(f->msgClass)] : @""];
    }
    NSLog(@"[TubeReplacer] schema %@%@: %@", indent, NSStringFromClass(cls), line);
    for (TRPBField *f in [sc->byNumber allValues]) if (f->msgClass) TRDumpSchema(f->msgClass, depth + 1, [indent stringByAppendingString:@" "], seen);
}

static NSString *TRActISODate(NSString *ago) {
    NSDate *dt = [ago length] ? [TRJSONUtils dateFromTimeAgo:[[ago stringByReplacingOccurrencesOfString:@"Streamed " withString:@""] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]] : nil;
    if (!dt) return nil;
    NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
    [f setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
    [f setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
    [f setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss.000'Z'"];
    return [f stringFromDate:dt];
}
static void TRCollectVideos(id node, NSMutableArray *out, NSMutableSet *ids, int depth) {
    if (depth > 40 || [out count] >= 60) return;
    if ([node isKindOfClass:[NSArray class]]) { for (id e in node) TRCollectVideos(e, out, ids, depth + 1); return; }
    if (![node isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = node;
    // today's home feed is made of lockupViewModels (no videoId/title keys): the 1.3.0 activity reads the same feed
    if ([d[@"lockupViewModel"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *lv = d[@"lockupViewModel"];
        NSString *vid = [lv[@"contentId"] isKindOfClass:[NSString class]] ? lv[@"contentId"] : nil;
        NSString *ctype = [lv[@"contentType"] description];
        NSString *title = TRTextOf(TRDig(lv, @[@"metadata", @"lockupMetadataViewModel", @"title"]));
        if ([vid length] == 11 && [title length] && ![ids containsObject:vid] && (!ctype || [ctype rangeOfString:@"VIDEO"].location != NSNotFound)) {
            [ids addObject:vid];
            NSArray *rows = TRDig(lv, @[@"metadata", @"lockupMetadataViewModel", @"metadata", @"contentMetadataViewModel", @"metadataRows"]);
            NSString *chan = @"", *ago = nil, *cid = nil;
            if ([rows isKindOfClass:[NSArray class]]) {
                for (NSUInteger r = 0; r < [rows count]; r++) {
                    NSArray *parts = [rows[r] isKindOfClass:[NSDictionary class]] ? rows[r][@"metadataParts"] : nil;
                    if (![parts isKindOfClass:[NSArray class]]) continue;
                    for (NSDictionary *pt in parts) {
                        NSString *t = TRTextOf([pt isKindOfClass:[NSDictionary class]] ? pt[@"text"] : nil);
                        if (![t length]) continue;
                        if (r == 0 && ![chan length]) chan = t;
                        if ([t hasSuffix:@" ago"]) ago = t;
                    }
                }
            }
            id onTap = TRDig(lv, @[@"metadata", @"lockupMetadataViewModel", @"image", @"decoratedAvatarViewModel", @"rendererContext", @"commandContext", @"onTap", @"innertubeCommand", @"browseEndpoint", @"browseId"]);
            if ([onTap isKindOfClass:[NSString class]]) cid = onTap;
            NSArray *srcs = TRDig(lv, @[@"contentImage", @"thumbnailViewModel", @"image", @"sources"]);
            NSString *turl = [[srcs lastObject] isKindOfClass:[NSDictionary class]] ? [srcs lastObject][@"url"] : nil;
            if (![turl length]) turl = [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid];
            NSDictionary *tn = @{ @"url": turl };
            NSMutableDictionary *sn = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": title, @"channelTitle": chan, @"channelId": cid ?: @"", @"type": @"upload",
                @"thumbnails": @{ @"default": tn, @"medium": tn, @"high": tn, @"standard": tn } }];
            NSString *iso = TRActISODate(ago);
            if (iso) sn[@"publishedAt"] = iso;
            [out addObject:@{ @"kind": @"youtube#activity", @"snippet": sn, @"contentDetails": @{ @"upload": @{ @"videoId": vid } } }];
        }
        return;
    }
    NSString *vid = [d[@"videoId"] isKindOfClass:[NSString class]] ? d[@"videoId"] : nil;
    NSString *title = TRTextOf(d[@"title"]);
    if ([vid length] && [title length] && ![ids containsObject:vid] && (d[@"thumbnail"] || d[@"lengthText"] || d[@"shortBylineText"] || d[@"ownerText"])) {
        [ids addObject:vid];
        NSString *chan = TRTextOf(d[@"shortBylineText"] ?: d[@"ownerText"] ?: d[@"longBylineText"]) ?: @"";
        NSString *cid = TRDig(d, @[@"shortBylineText", @"runs", @0, @"navigationEndpoint", @"browseEndpoint", @"browseId"]);
        NSArray *thumbs = TRDig(d, @[@"thumbnail", @"thumbnails"]);
        NSString *turl = [[thumbs lastObject] isKindOfClass:[NSDictionary class]] ? [thumbs lastObject][@"url"] : [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid];
        NSDictionary *tn = @{ @"url": turl ?: @"" };
        NSMutableDictionary *sn = [NSMutableDictionary dictionaryWithDictionary:@{ @"title": title, @"channelTitle": chan, @"channelId": cid ?: @"", @"type": @"upload",
                           @"thumbnails": @{ @"default": tn, @"medium": tn, @"high": tn, @"standard": tn } }];
        NSString *iso = TRActISODate(TRTextOf(d[@"publishedTimeText"]));
        if (iso) sn[@"publishedAt"] = iso;
        [out addObject:@{ @"kind": @"youtube#activity", @"snippet": sn, @"contentDetails": @{ @"upload": @{ @"videoId": vid } } }];
        return;
    }
    for (id v in [d allValues]) TRCollectVideos(v, out, ids, depth + 1);
}

// activities?home=true (the 2.3.1 home feed) -> youtubei browse FEwhat_to_watch -> activityListResponse
static void TRRunV3Activities(Class respClass, id parser, void (^completion)(id, NSError *)) {
    static BOOL dumped = NO;
    if (!dumped) { dumped = YES; TRDumpSchema(respClass, 0, @"", [NSMutableSet set]); }
    YoutubeClientType *client = [YoutubeClientType webClient];
    NSDictionary *full = @{ @"context": [client makeContext], @"browseId": @"FEwhat_to_watch" };
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8&prettyPrint=false"]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25.0];
    [req setHTTPMethod:@"POST"];
    [req setHTTPBody:[NSJSONSerialization dataWithJSONObject:full options:0 error:nil]];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if ([client.useragent length]) [req setValue:client.useragent forHTTPHeaderField:@"User-Agent"];
    TRAuthorizeRequest(req);
    [NSURLConnection sendAsynchronousRequest:req queue:TRBridgeQueue() completionHandler:^(NSURLResponse *resp, NSData *data, NSError *err) {
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![json isKindOfClass:[NSDictionary class]]) { completion(nil, err ?: TRError(304, @"Server error.")); return; }
        NSMutableArray *items = [NSMutableArray array];
        TRCollectVideos(TRNormalizeResponse(json), items, [NSMutableSet set], 0);
        NSLog(@"[TubeReplacer] bridge activities: %lu video(s) from home feed", (unsigned long)[items count]);
        void (^finishWith)(NSArray *) = ^(NSArray *its) {
            NSDictionary *res = @{ @"kind": @"youtube#activityListResponse", @"items": its };
            NSError *perr = nil;
            id out = TRParseJSONInto(res, respClass, parser, @"activities", &perr);
            completion(out, perr);
        };
        if ([items count]) { finishWith(items); return; }
        TRPostInnerTubeEx(@"search", @{ @"query": @"trending" }, YES, ^(NSDictionary *sj, NSInteger sc, NSError *se) {
            NSMutableArray *its = [NSMutableArray array];
            if (sj) TRCollectVideos(TRNormalizeResponse(sj), its, [NSMutableSet set], 0);
            NSLog(@"[TubeReplacer] bridge activities: %lu video(s) from search fallback", (unsigned long)[its count]);
            finishWith(its);
        });
    }];
}


#pragma mark - youtube/v3 playlistItems / playlists / channels via InnerTube (2.3.x apps)

static NSDictionary *TRQueryDict(NSURL *u) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *pair in [[u query] componentsSeparatedByString:@"&"]) {
        NSRange r = [pair rangeOfString:@"="];
        if (r.location == NSNotFound) continue;
        NSString *k = [pair substringToIndex:r.location];
        NSString *v = [[pair substringFromIndex:r.location + 1] stringByReplacingOccurrencesOfString:@"+" withString:@" "];
        d[k] = [v stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: v;
    }
    return d;
}

static void TRCollectKey(id n, NSString *key, NSMutableArray *out, int depth) {
    if (depth > 40 || [out count] >= 200) return;
    if ([n isKindOfClass:[NSArray class]]) { for (id e in n) TRCollectKey(e, key, out, depth + 1); return; }
    if (![n isKindOfClass:[NSDictionary class]]) return;
    if (n[key]) { [out addObject:n[key]]; return; }
    for (id v in [n allValues]) TRCollectKey(v, key, out, depth + 1);
}

static NSDictionary *TRThumbSet(NSArray *thumbs, NSString *fallbackVideoId) {
    NSString *url = [[thumbs lastObject] isKindOfClass:[NSDictionary class]] ? [thumbs lastObject][@"url"] : nil;
    if (!url && fallbackVideoId) url = [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", fallbackVideoId];
    if (!url) return @{};
    NSDictionary *t = @{ @"url": url };
    return @{ @"default": t, @"medium": t, @"high": t, @"standard": t };
}

static long long TRParseCount(NSString *s) {
    if (![s length]) return 0;
    double v = 0; NSScanner *sc = [NSScanner scannerWithString:[s stringByReplacingOccurrencesOfString:@"," withString:@""]];
    if (![sc scanDouble:&v]) return 0;
    NSString *rest = [[[s substringFromIndex:MIN([s length], [sc scanLocation])] lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([rest hasPrefix:@"k"]) v *= 1e3; else if ([rest hasPrefix:@"m"]) v *= 1e6; else if ([rest hasPrefix:@"b"]) v *= 1e9;
    return (long long)v;
}

static BOOL TRBridgeV3(NSURL *u, Class rc, id parser, void (^completion)(id, NSError *)) {
    NSString *path = [u path];
    NSDictionary *q = TRQueryDict(u);
    NSString *resource = [path lastPathComponent];
    static NSMutableSet *dumped = nil; if (!dumped) dumped = [[NSMutableSet alloc] init];
    if (![dumped containsObject:NSStringFromClass(rc)]) { [dumped addObject:NSStringFromClass(rc)]; TRDumpSchema(rc, 0, @"v3 ", [NSMutableSet set]); }

    void (^finish)(NSDictionary *) = ^(NSDictionary *res) {
        NSError *perr = nil;
        id out = TRParseJSONInto(res, rc, parser, [@"v3 " stringByAppendingString:resource], &perr);
        completion(out, perr);
    };

    if ([resource isEqualToString:@"playlistItems"] && ([q[@"playlistId"] length] || [q[@"pageToken"] length])) {
        NSString *pid = q[@"playlistId"] ?: @"";
        NSDictionary *body = [q[@"pageToken"] length] ? @{ @"continuation": q[@"pageToken"] } : @{ @"browseId": [@"VL" stringByAppendingString:pid] };
        NSLog(@"[TubeReplacer] bridge v3 playlistItems: -> %@", body);
        TRPostInnerTube(@"browse", body, ^(NSDictionary *j, NSInteger code, NSError *err) {
            if (!j || code >= 400) { completion(nil, err ?: TRError(304, @"Server error.")); return; }
            NSMutableArray *vids = [NSMutableArray array];
            TRCollectKey(j, @"playlistVideoRenderer", vids, 0);
            NSMutableArray *conts = [NSMutableArray array];
            TRCollectKey(j, @"continuationCommand", conts, 0);
            NSString *next = [conts count] ? conts[0][@"token"] : nil;
            NSMutableArray *items = [NSMutableArray array];
            int pos = 0;
            for (NSDictionary *v in vids) {
                NSString *vid = v[@"videoId"]; if (![vid length]) continue;
                NSString *title = TRTextOf(v[@"title"]) ?: @"";
                NSString *chan = TRTextOf(v[@"shortBylineText"]) ?: @"";
                NSString *cid = TRDig(v, @[@"shortBylineText", @"runs", @0, @"navigationEndpoint", @"browseEndpoint", @"browseId"]) ?: @"";
                [items addObject:@{ @"kind": @"youtube#playlistItem",
                    @"snippet": @{ @"title": title, @"channelTitle": chan, @"channelId": cid, @"playlistId": pid, @"position": @(pos++),
                                   @"resourceId": @{ @"kind": @"youtube#video", @"videoId": vid },
                                   @"thumbnails": TRThumbSet(TRDig(v, @[@"thumbnail", @"thumbnails"]), vid) },
                    @"contentDetails": @{ @"videoId": vid } }];
            }
            NSLog(@"[TubeReplacer] bridge v3 playlistItems: %lu item(s), next=%@", (unsigned long)[items count], next ? @"yes" : @"no");
            NSMutableDictionary *res = [@{ @"kind": @"youtube#playlistItemListResponse", @"items": items,
                                           @"pageInfo": @{ @"totalResults": @([items count]), @"resultsPerPage": @([items count]) } } mutableCopy];
            if (next) res[@"nextPageToken"] = next;
            finish([res autorelease]);
        });
        return YES;
    }

    if (([resource isEqualToString:@"playlists"] && [q[@"id"] length]) || ([resource isEqualToString:@"channels"] && [q[@"id"] length])) {
        BOOL isPlaylist = [resource isEqualToString:@"playlists"];
        NSArray *ids = [q[@"id"] componentsSeparatedByString:@","];
        NSMutableArray *items = [NSMutableArray array];
        dispatch_group_t g = dispatch_group_create();
        NSObject *lock = [[[NSObject alloc] init] autorelease];
        for (NSString *rid in ids) {
            dispatch_group_enter(g);
            NSString *bid = isPlaylist ? [rid hasPrefix:@"VL"] ? rid : [@"VL" stringByAppendingString:rid] : rid;
            TRPostInnerTube(@"browse", @{ @"browseId": bid }, ^(NSDictionary *j, NSInteger code, NSError *err) {
                if (j && code < 400) {
                    NSDictionary *item = nil;
                    if (isPlaylist) {
                        id md = TRDig(j, @[@"metadata", @"playlistMetadataRenderer"]);
                        NSString *title = [md isKindOfClass:[NSDictionary class]] ? md[@"title"] : nil;
                        NSString *desc = [md isKindOfClass:[NSDictionary class]] ? md[@"description"] : nil;
                        NSMutableArray *vids = [NSMutableArray array]; TRCollectKey(j, @"playlistVideoRenderer", vids, 0);
                        NSString *thumbVid = [vids count] ? vids[0][@"videoId"] : nil;
                        id header = TRFindKey(j, @"playlistHeaderRenderer", 0);
                        NSString *count = header ? TRTextOf(header[@"numVideosText"]) : nil;
                        if (!count) { id st = TRFindKey(j, @"stats", 0); if ([st isKindOfClass:[NSArray class]] && [st count]) count = TRTextOf(st[0]); }
                        NSString *owner = header ? TRTextOf(header[@"ownerText"]) : nil;
                        item = @{ @"kind": @"youtube#playlist", @"id": rid,
                                  @"snippet": @{ @"title": title ?: @"", @"description": desc ?: @"", @"channelTitle": owner ?: @"",
                                                 @"thumbnails": TRThumbSet(nil, thumbVid) },
                                  @"contentDetails": @{ @"itemCount": @(TRParseCount(count) ?: (long long)[vids count]) } };
                    } else {
                        id md = TRDig(j, @[@"metadata", @"channelMetadataRenderer"]);
                        NSString *title = [md isKindOfClass:[NSDictionary class]] ? md[@"title"] : nil;
                        NSString *desc = [md isKindOfClass:[NSDictionary class]] ? md[@"description"] : nil;
                        NSArray *av = [md isKindOfClass:[NSDictionary class]] ? TRDig(md, @[@"avatar", @"thumbnails"]) : nil;
                        id subs = TRFindKey(j, @"subscriberCountText", 0);
                        NSString *subText = subs ? TRTextOf(subs) : nil;
                        if (!subText) {
                            NSMutableArray *rows = [NSMutableArray array]; TRCollectKey(j, @"metadataParts", rows, 0);
                            for (id parts in rows) for (id p in ([parts isKindOfClass:[NSArray class]] ? parts : @[])) {
                                NSString *t = TRTextOf(p[@"text"]);
                                if ([t rangeOfString:@"subscriber"].location != NSNotFound) subText = t;
                            }
                        }
                        NSString *uploads = [rid hasPrefix:@"UC"] ? [@"UU" stringByAppendingString:[rid substringFromIndex:2]] : @"";
                        item = @{ @"kind": @"youtube#channel", @"id": rid,
                                  @"snippet": @{ @"title": title ?: @"", @"description": desc ?: @"", @"thumbnails": TRThumbSet(av, nil) },
                                  @"statistics": @{ @"subscriberCount": @(TRParseCount(subText)) },
                                  @"contentDetails": @{ @"relatedPlaylists": @{ @"uploads": uploads } } };
                    }
                    @synchronized (lock) { [items addObject:item]; }
                }
                dispatch_group_leave(g);
            });
        }
        dispatch_group_notify(g, dispatch_get_global_queue(0, 0), ^{
            NSLog(@"[TubeReplacer] bridge v3 %@: %lu item(s) for %@", resource, (unsigned long)[items count], q[@"id"]);
            finish(@{ @"kind": isPlaylist ? @"youtube#playlistListResponse" : @"youtube#channelListResponse", @"items": items,
                      @"pageInfo": @{ @"totalResults": @([items count]), @"resultsPerPage": @([items count]) } });
            dispatch_release(g);
        });
        return YES;
    }

    if ([resource isEqualToString:@"subscriptions"] || ([resource isEqualToString:@"activities"] && ![q[@"home"] isEqualToString:@"true"])
        || ([resource isEqualToString:@"playlists"] && [q[@"mine"] length]) || ([resource isEqualToString:@"channels"] && ([q[@"mine"] length] || [q[@"forUsername"] length]))) {
        NSLog(@"[TubeReplacer] bridge v3 %@: not available signed-out -> empty list", resource);
        finish(@{ @"kind": @"youtube#listResponse", @"items": @[] });
        return YES;
    }
    return NO;
}

// strings (printable, 16+ chars) of a protobuf message, searched through nested messages
static void TRProtoStrings(NSData *d, NSMutableArray *out, int depth) {
    const uint8_t *b = [d bytes]; NSUInteger n = [d length], i = 0;
    while (i < n) {
        uint64_t key = 0; int sh = 0;
        while (i < n) { uint8_t c = b[i++]; key |= (uint64_t)(c & 0x7f) << sh; sh += 7; if (!(c & 0x80)) break; }
        int wt = key & 7;
        if (wt == 0) { while (i < n && (b[i++] & 0x80)); }
        else if (wt == 1) i += 8;
        else if (wt == 5) i += 4;
        else if (wt == 2) {
            uint64_t len = 0; sh = 0;
            while (i < n) { uint8_t c = b[i++]; len |= (uint64_t)(c & 0x7f) << sh; sh += 7; if (!(c & 0x80)) break; }
            if (i + len > n) return;
            BOOL printable = len >= 16;
            for (uint64_t k = 0; k < len && printable; k++) if (b[i + k] < 0x20 || b[i + k] > 0x7e) printable = NO;
            if (printable) { NSString *t = [[[NSString alloc] initWithBytes:b + i length:(NSUInteger)len encoding:NSASCIIStringEncoding] autorelease]; if (t) [out addObject:t]; }
            else if (depth < 4 && len > 2) TRProtoStrings([d subdataWithRange:NSMakeRange(i, (NSUInteger)len)], out, depth + 1);
            i += len;
        } else return;
    }
}
// Returns YES if handled (the original must then NOT be called).
static BOOL TRBridgeIntercept(id service, NSURLRequest *httpReq, id parser, void (^deliver)(id), void (^fail)(NSError *)) {
    TRRememberUserAuth(service);
    if (!TRBridgeEnabled()) return NO;
    NSString *endpoint = TREndpointFromURL([httpReq URL]);
    if ([endpoint hasPrefix:@"playlist"] || [[[httpReq URL] path] rangeOfString:@"live_chat"].location != NSNotFound)
        NSLog(@"[TubeReplacer] bridge intercept: %@ (%@, %@, parser %@)", endpoint ?: [[httpReq URL] path], NSStringFromClass([service class]), [httpReq HTTPMethod], parser ? NSStringFromClass(TRProtoClassOfParser(parser)) : @"-");
    if (!endpoint) {
        NSURL *u = [httpReq URL];
        if ([[u path] hasSuffix:@"/youtube/v3/activities"] && [[u query] rangeOfString:@"home=true"].location != NSNotFound && parser) {
            Class rc = TRProtoClassOfParser(parser);
            if (rc) {
                NSLog(@"[TubeReplacer] bridge: v3 home activities -> InnerTube (%@)", NSStringFromClass(rc));
                void (^d1)(id) = [deliver copy]; void (^f1)(NSError *) = [fail copy]; id p1 = [parser retain];
                TRRunV3Activities(rc, p1, ^(id result, NSError *error) {
                    dispatch_async(dispatch_get_main_queue(), ^{ if (result) d1(result); else f1(error ?: TRError(305, @"Request failed.")); [d1 release]; [f1 release]; [p1 release]; });
                });
                return YES;
            }
        }
        if ([[u path] rangeOfString:@"/youtube/v3/"].location != NSNotFound && parser) {
            Class rc0 = TRProtoClassOfParser(parser);
            if (rc0) {
                void (^d2)(id) = [deliver copy]; void (^f2)(NSError *) = [fail copy]; id p2 = [parser retain];
                BOOL took = TRBridgeV3(u, rc0, p2, ^(id result, NSError *error) {
                    dispatch_async(dispatch_get_main_queue(), ^{ if (result) d2(result); else f2(error ?: TRError(305, @"Request failed.")); [d2 release]; [f2 release]; [p2 release]; });
                });
                if (took) return YES;
                [d2 release]; [f2 release]; [p2 release];
            }
            Class rc = TRProtoClassOfParser(parser);
            static NSMutableSet *dumpedClasses = nil;
            if (!dumpedClasses) dumpedClasses = [[NSMutableSet alloc] init];
            if (rc && ![dumpedClasses containsObject:NSStringFromClass(rc)]) {
                [dumpedClasses addObject:NSStringFromClass(rc)];
                TRDumpSchema(rc, 0, @"v3 ", [NSMutableSet set]);
            }
        }
        NSLog(@"[TubeReplacer] bridge: not InnerTube, passing through: %@", u); return NO;
    }
    if ([endpoint isEqualToString:@"browse/edit_playlist"]) {
        // add to / remove from a playlist or Watch later: replay on the web, answer with its result
        Class rq = NSClassFromString(@"YTIPlaylistEditActionRequest");
        Class rs = NSClassFromString(@"YTIPlaylistEditActionResponse");
        NSMutableDictionary *wb = [NSMutableDictionary dictionary];
        NSData *rb = [httpReq HTTPBody];
        if (rq && [rb length]) @try { [wb addEntriesFromDictionary:TRDecodeMessage(rb, rq, 0)]; } @catch (NSException *e) {}
        [wb removeObjectForKey:@"context"];
        NSLog(@"[TubeReplacer] bridge edit_playlist: app request %@", wb);
        NSMutableArray *wacts = [NSMutableArray array];
        for (id a in ([wb[@"actions"] isKindOfClass:[NSArray class]] ? wb[@"actions"] : @[])) {
            if (![a isKindOfClass:[NSDictionary class]]) continue;
            NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:a];
            NSString *an = nil;
            if ([a[@"addedVideoId"] length]) an = @"ACTION_ADD_VIDEO";
            else if ([a[@"removedVideoId"] length] && [a[@"setVideoId"] length]) an = @"ACTION_REMOVE_VIDEO";
            else if ([a[@"removedVideoId"] length]) an = @"ACTION_REMOVE_VIDEO_BY_VIDEO_ID";
            else if ([a[@"movedSetVideoIdSuccessor"] length] || ([a[@"setVideoId"] length])) an = @"ACTION_MOVE_VIDEO_AFTER";
            else if ([a[@"playlistName"] length]) an = @"ACTION_SET_PLAYLIST_NAME";
            else if ([a[@"playlistDescription"] length]) an = @"ACTION_SET_PLAYLIST_DESCRIPTION";
            if (an) m[@"action"] = an;
            [wacts addObject:m];
        }
        if ([wacts count]) wb[@"actions"] = wacts;
        void (^d3)(id) = [deliver copy]; void (^f3)(NSError *) = [fail copy]; id p3 = [parser retain];
        TRPostInnerTube(@"browse/edit_playlist", wb, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSLog(@"[TubeReplacer] bridge edit_playlist: http=%ld err=%@ keys=%@ status=%@", (long)wc, we, [wj allKeys], wj[@"status"]);
            id res = nil; NSError *pe = nil;
            if (wj && wc < 400 && rs) {
                // the web now answers with a snackbar command; the apps want the old success status
                NSMutableDictionary *wm = [[wj mutableCopy] autorelease];
                wm[@"status"] = @1; // the apps test status == 1
                res = TRParseJSONInto(wm, rs, p3, @"edit_playlist", &pe);
                if (res) @try {
                    // the old apps test the enum itself; make sure it reads 1 whatever the name mapping did
                    int before = ((int (*)(id, SEL))objc_msgSend)(res, @selector(status));
                    if (before != 1) @try { ((void (*)(id, SEL, int))objc_msgSend)(res, @selector(setStatus:), 1); } @catch (NSException *e1) { [res setValue:@1 forKey:@"status"]; }
                    NSLog(@"[TubeReplacer] bridge edit_playlist: %@ status %d -> %d", NSStringFromClass([res class]), before, ((int (*)(id, SEL))objc_msgSend)(res, @selector(status)));
                } @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge edit_playlist: status fix threw %@", e); }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (res) d3(res);
                else f3((wc >= 400 || !wj) ? (we ?: TRError(309, @"Could not update the playlist.")) : (pe ?: TRError(309, @"Could not update the playlist.")));
                [d3 release]; [f3 release]; [p3 release];
            });
        });
        return YES;
    }
    Class respClass = parser ? TRProtoClassOfParser(parser) : TRResponseClassFor(service, endpoint);
    if (!respClass && !parser && [endpoint isEqualToString:@"comment/perform_comment_action"]) {
        // 11.x has no response class for votes: replay the like / dislike token on the web, answer with an empty message
        NSMutableArray *toks = [NSMutableArray array];
        TRProtoStrings([httpReq HTTPBody], toks, 0);
        NSLog(@"[TubeReplacer] bridge %@: %lu action token(s)", endpoint, (unsigned long)[toks count]);
        void (^dv)(id) = [deliver copy];
        NSString *key = [toks componentsJoinedByString:@"|"];
        static NSString *lastKey = nil; static NSDate *lastAt = nil;
        BOOL dup = [key isEqualToString:lastKey ?: @""] && lastAt && [[NSDate date] timeIntervalSinceDate:lastAt] < 1.5; // the app fires each tap twice
        [lastKey release]; lastKey = [key copy]; [lastAt release]; lastAt = [[NSDate date] retain];
        if ([toks count] && !dup) {
            TRPostInnerTube(@"comment/perform_comment_action", @{ @"actions": toks }, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
                NSLog(@"[TubeReplacer] bridge comment vote: http=%ld err=%@", (long)wc, we);
            });
        }
        dispatch_async(dispatch_get_main_queue(), ^{ dv([NSData data]); [dv release]; });
        return YES;
    }
    if (!respClass && !parser) {
        // e.g. config: the app parses the bytes itself; an empty message means "no changes"
        NSLog(@"[TubeReplacer] bridge %@: no response class, answering with an empty message", endpoint);
        void (^d0)(id) = [deliver copy];
        dispatch_async(dispatch_get_main_queue(), ^{ d0([NSData data]); [d0 release]; });
        return YES;
    }
    if (!respClass) { NSLog(@"[TubeReplacer] bridge %@: no response class (parser %@), passing through", endpoint, [parser class]); return NO; }
    NSLog(@"[TubeReplacer] bridge %@: intercepted (%@)", endpoint, NSStringFromClass(respClass));

    void (^d)(id) = [deliver copy];
    void (^f)(NSError *) = [fail copy];
    id svc = [service retain];
    id par = [parser retain];
    NSURLRequest *hr = [httpReq retain];

    void (^finish)(id, NSError *) = ^(id result, NSError *error) {
        if (result) d(result); else f(error ?: TRError(305, @"Request failed."));
        [d release]; [f release]; [svc release]; [par release]; [hr release];
    };

    TRRememberUserAuth(svc); if (!gTRGauth) TRRememberIdentity(svc, nil);
    if ([endpoint isEqualToString:@"account/accounts_list"] && !TRAccountParams()) {
        // nothing to answer with: an error is safe, an empty list crashes the app (it reads item 0)
        NSLog(@"[TubeReplacer] bridge accounts_list: no signed-in account found (gauth=%@ userAuth=%@)", gTRGauth, gTRUserAuth);
        dispatch_async(dispatch_get_main_queue(), ^{ finish(nil, TRError(307, @"Accounts unavailable.")); });
        return YES;
    }
    if ([endpoint isEqualToString:@"account/accounts_list"] && TRAccountParams()) {
        // the signed-in account, answered locally: an empty list crashes the app (it reads item 0)
        NSDictionary *p = TRAccountParams();
        NSLog(@"[TubeReplacer] accounts_list: account parameter keys: %@", [p allKeys]);
        TRPostInnerTube(@"account/accounts_list", @{}, ^(NSDictionary *aj, NSInteger ac, NSError *ae) {
        NSString *wName = nil, *wByline = nil, *wPhoto = nil, *wSync = nil;
        @try {
            NSMutableArray *items = [NSMutableArray array];
            TRCollectKey(aj, @"accountItem", items, 0);
            NSLog(@"[TubeReplacer] accounts_list: web http=%ld accountItems=%lu", (long)ac, (unsigned long)[items count]);
            NSDictionary *pick = nil;
            for (NSDictionary *it in items) if ([it isKindOfClass:[NSDictionary class]] && [it[@"isSelected"] boolValue]) { pick = it; break; }
            if (!pick && [items count]) pick = items[0];
            wName = TRTextOf(pick[@"accountName"]); wByline = TRTextOf(pick[@"accountByline"]);
            // 13.3x matches the signed-in identity to its list entry by the datasync id token
            for (id tk in ([TRDig(pick, @[@"serviceEndpoint", @"selectActiveIdentityEndpoint", @"supportedTokens"]) isKindOfClass:[NSArray class]] ? TRDig(pick, @[@"serviceEndpoint", @"selectActiveIdentityEndpoint", @"supportedTokens"]) : @[])) {
                id v = [tk isKindOfClass:[NSDictionary class]] ? TRDig(tk, @[@"datasyncIdToken", @"datasyncIdToken"]) : nil;
                if ([v isKindOfClass:[NSString class]] && [v length]) { wSync = v; break; }
            }
            NSArray *th = TRDig(pick, @[@"accountPhoto", @"thumbnails"]);
            if ([th isKindOfClass:[NSArray class]] && [th count]) wPhoto = [th lastObject][@"url"];
        } @catch (NSException *e) {}
        if ([wName length] && !gTRAccountName) gTRAccountName = [wName copy];
        NSString *name = wName ?: p[@"fullName"] ?: p[@"userEmail"] ?: @"Account";
        NSMutableDictionary *item = [@{
            @"accountName": @{ @"simpleText": name },
            @"accountByline": @{ @"simpleText": wByline ?: p[@"userEmail"] ?: @"" },
            @"isSelected": @YES,
            @"serviceEndpoint": @{ @"selectActiveIdentityEndpoint": @{ @"supportedTokens": @[] } }
        } mutableCopy];
        NSString *photo = wPhoto ?: p[@"avatar"];
        if ([photo length]) item[@"accountPhoto"] = @{ @"thumbnails": @[ @{ @"url": photo, @"width": @88, @"height": @88 } ] };
        if ([p[@"PAGE_ID"] length]) item[@"serviceEndpoint"] = @{ @"selectActiveIdentityEndpoint": @{ @"supportedTokens": @[ @{ @"pageIdToken": @{ @"pageId": p[@"PAGE_ID"] } } ] } };
        {
            NSString *sync = [p[@"DATASYNC_ID"] length] ? p[@"DATASYNC_ID"] : wSync;
            NSMutableArray *toks = [NSMutableArray arrayWithArray:item[@"serviceEndpoint"][@"selectActiveIdentityEndpoint"][@"supportedTokens"] ?: @[]];
            if ([sync length]) [toks addObject:@{ @"datasyncIdToken": @{ @"datasyncIdToken": sync } }];
            item[@"serviceEndpoint"] = @{ @"selectActiveIdentityEndpoint": @{ @"supportedTokens": toks } };
            NSLog(@"[TubeReplacer] accounts_list: datasync token %@ (web %@)", [sync length] ? @"set" : @"missing", wSync ? @"had it" : @"none");
        }
        NSDictionary *json = @{ @"contents": @[ @{ @"accountSectionListRenderer": @{ @"contents": @[ @{ @"accountItemSectionRenderer": @{ @"contents": @[ @{ @"accountItem": item } ] } } ] } } ] };
        NSError *aerr = nil;
        id ares = TRParseJSONInto(json, respClass, par, @"accounts_list(local)", &aerr);
        if ([ares isKindOfClass:[NSData class]]) @try {
            NSError *pe = nil;
            id back = [respClass performSelector:NSSelectorFromString(@"parseFromData:error:") withObject:ares withObject:(id)&pe];
            id sec = [back respondsToSelector:@selector(itemSection)] ? [back performSelector:@selector(itemSection)] : nil;
            NSUInteger n = [[back performSelector:@selector(accountItemRenderers)] count];
            NSLog(@"[TubeReplacer] bridge accounts_list(local): self-check parse=%@ err=%@ itemSection=%@ items=%lu", back ? @"ok" : @"nil", pe, sec ? NSStringFromClass([sec class]) : @"nil", (unsigned long)n);
            // the app reads item 0 of this list unguarded, so never hand over one without it
            if (!back || !sec || !n) { ares = nil; aerr = TRError(307, @"Accounts unavailable."); }
        } @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge accounts_list(local): self-check threw %@", e); }
        dispatch_async(dispatch_get_main_queue(), ^{ finish(ares, aerr); });
        });
        return YES;
    }

    if (TRIsReadEndpoint(endpoint) || ([endpoint hasPrefix:@"upload/"] && ![endpoint isEqualToString:@"upload/feedback"]) || [endpoint hasPrefix:@"video_manager/"] || [endpoint isEqualToString:@"player"] || [endpoint hasPrefix:@"comment/"] || [endpoint hasPrefix:@"comments/"] || [endpoint hasPrefix:@"live_chat/"]) {
        TRBridgeRun(svc, hr, par, endpoint, [[finish copy] autorelease]);
    } else if ([endpoint isEqualToString:@"notification/modify_channel_preference"]) {
        // the bell: replay the chosen setting on the web, answer with the toggle button for the state that is now set
        NSMutableDictionary *wb = [NSMutableDictionary dictionary];
        Class rq = TRRequestClassFor(svc, endpoint);
        NSData *rb = [hr HTTPBody];
        if (rq && [rb length]) @try { [wb addEntriesFromDictionary:TRDecodeMessage(rb, rq, 0)]; } @catch (NSException *e) {}
        [wb removeObjectForKey:@"context"];
        void (^fin)(id, NSError *) = [[finish copy] autorelease];
        void (^send)(void) = ^{
            NSString *prm = wb[@"params"];
            NSString *bcid = nil, *bkind = nil;
            @synchronized ([NSNumber class]) {
                for (NSString *c in gTRBells) for (NSString *k in @[ @"all", @"pers", @"none" ]) if ([gTRBells[c][k] isEqualToString:prm]) { bcid = c; bkind = k; }
            }
            NSLog(@"[TubeReplacer] bridge %@: channel=%@ -> %@ (%lu params)", endpoint, bcid ?: @"unknown", bkind ?: @"?", (unsigned long)[prm length]);
            TRPostInnerTube(endpoint, wb, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
                NSLog(@"[TubeReplacer] bridge %@: http=%ld err=%@ keys=%@", endpoint, (long)wc, we, [wj allKeys]);
                NSMutableDictionary *out = [NSMutableDictionary dictionary];
                if (bcid && bkind && wc < 400) {
                    TRSetBellCur(bcid, bkind);
                    NSDictionary *bell; @synchronized ([NSNumber class]) { bell = [[gTRBells[bcid] copy] autorelease]; }
                    out[@"newToggleButton"] = TRBellToggleFor(bell, bkind);
                    out[@"channelId"] = bcid;
                }
                Class rc = TRResponseClassFor(svc, endpoint);
                NSError *pe = nil; id res = rc ? TRParseJSONInto(out, rc, par, endpoint, &pe) : nil;
                if (!res) @try { res = par ? [par performSelector:@selector(parse:) withObject:[NSData data]] : [NSData data]; } @catch (NSException *e) {}
                dispatch_async(dispatch_get_main_queue(), ^{ fin(res, res ? nil : TRError(306, @"Unsupported request.")); });
            });
        };
        NSString *prm0 = [wb[@"params"] isKindOfClass:[NSString class]] ? wb[@"params"] : nil;
        if ([prm0 hasPrefix:@"trbell:"]) {
            // a bell drawn before the web's preference params were known: look the channel up now (TRScanBells keeps what the
            // answer carries), then send the real params
            NSArray *pp = [prm0 componentsSeparatedByString:@":"];
            NSString *pc = [pp count] == 3 ? pp[1] : @"", *pk = [pp count] == 3 ? pp[2] : @"";
            void (^go)(void) = ^{
                NSDictionary *bell; @synchronized ([NSNumber class]) { bell = [[gTRBells[pc] copy] autorelease]; }
                NSString *real = bell[pk];
                NSLog(@"[TubeReplacer] bridge %@: bell for %@ -> %@ (%@)", endpoint, pc, pk, [real length] ? @"params found" : @"no params from the web");
                if (![real length]) { dispatch_async(dispatch_get_main_queue(), ^{ fin(nil, TRError(306, @"The notification setting could not be changed.")); }); return; }
                wb[@"params"] = real;
                send();
            };
            BOOL have; @synchronized ([NSNumber class]) { have = gTRBells[pc] != nil; }
            if (have) go();
            else TRFetchBellsFromSubscriptions(^{ go(); });
        } else send();
    } else if ([endpoint isEqualToString:@"playlist/create"] || [endpoint isEqualToString:@"playlist/delete"]) {
        // create / delete a playlist: replay on the web; create answers with the new playlist id
        NSMutableDictionary *wb = [NSMutableDictionary dictionary];
        Class rq = TRRequestClassFor(svc, endpoint);
        NSData *rb = [hr HTTPBody];
        if (rq && [rb length]) @try { [wb addEntriesFromDictionary:TRDecodeMessage(rb, rq, 0)]; } @catch (NSException *e) {}
        [wb removeObjectForKey:@"context"];
        if (!wb[@"videoIds"] && wb[@"videoIdsArray"]) wb[@"videoIds"] = wb[@"videoIdsArray"];
        [wb removeObjectForKey:@"videoIdsArray"];
        id ps = wb[@"privacyStatus"];
        if ([ps isKindOfClass:[NSNumber class]]) { // old enum: 0 public, 1 unlisted, 2 private (as the app declares it)
            int pv = [ps intValue];
            wb[@"privacyStatus"] = pv == 2 ? @"PRIVATE" : (pv == 1 ? @"UNLISTED" : @"PUBLIC");
        }
        if ([ps isKindOfClass:[NSString class]] && [ps length]) wb[@"privacyStatus"] = [ps uppercaseString];
        NSLog(@"[TubeReplacer] bridge %@: forwarding %@", endpoint, wb);
        TRPostInnerTube(endpoint, wb, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSLog(@"[TubeReplacer] bridge %@: http=%ld err=%@ keys=%@ playlistId=%@", endpoint, (long)wc, we, [wj allKeys], wj[@"playlistId"]);
            Class rc = TRResponseClassFor(svc, endpoint);
            NSError *pe = nil; id res = nil;
            if (wj && wc < 400) {
                NSMutableDictionary *out = [NSMutableDictionary dictionary];
                if ([wj[@"playlistId"] length]) out[@"playlistId"] = wj[@"playlistId"];
                res = rc ? TRParseJSONInto(out, rc, par, endpoint, &pe) : nil;
                if (!res && !rc) res = par ? nil : [NSData data];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ finish(res, res ? nil : ((wc >= 400 || !wj) ? (we ?: TRError(309, @"Could not update the playlist.")) : (pe ?: TRError(309, @"Could not update the playlist.")))); });
        });
    } else if ([endpoint hasPrefix:@"subscription/"] || [endpoint hasPrefix:@"like/"]) {
        // real writes: replay them against the web InnerTube, then answer the app with an empty message
        NSMutableDictionary *wb = [NSMutableDictionary dictionary];
        Class rq = TRRequestClassFor(svc, endpoint);
        NSData *rb = [hr HTTPBody];
        if (rq && [rb length]) @try { [wb addEntriesFromDictionary:TRDecodeMessage(rb, rq, 0)]; } @catch (NSException *e) {}
        [wb removeObjectForKey:@"context"];
        NSLog(@"[TubeReplacer] bridge %@: forwarding %@", endpoint, wb);
        TRPostInnerTube(endpoint, wb, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
            NSLog(@"[TubeReplacer] bridge %@: http=%ld err=%@ keys=%@", endpoint, (long)wc, we, [wj allKeys]);
            id empty = nil;
            if (!par) empty = [NSData data];
            else @try { empty = [par performSelector:@selector(parse:) withObject:[NSData data]]; } @catch (NSException *e) {}
            dispatch_async(dispatch_get_main_queue(), ^{ finish(empty, empty ? nil : TRError(306, @"Unsupported request.")); });
        });
    } else if ([endpoint isEqualToString:@"navigation/resolve_url"] && ({
        // the upload flow checks the account's identity by resolving youtube.com/upload?local_path=...; the server used to answer with
        // the upload endpoint (or the channel creation form). An empty answer shows "could not load channel information".
        NSMutableDictionary *rb2 = [NSMutableDictionary dictionary];
        Class rq2 = TRRequestClassFor(svc, endpoint);
        NSData *rd2 = [hr HTTPBody];
        if (rq2 && [rd2 length]) @try { [rb2 addEntriesFromDictionary:TRDecodeMessage(rd2, rq2, 0)]; } @catch (NSException *e) {}
        NSString *ru = rb2[@"url"] ?: rb2[@"URL"];
        NSLog(@"[TubeReplacer] bridge navigation/resolve_url: %@", ru);
        [ru rangeOfString:@"youtube.com/upload"].location != NSNotFound;
    })) {
        NSError *rerr = nil;
        // upload/metadata?client_video_id=<asset url> -> the metadata editor for that new video; anything else keeps the upload picker
        NSString *ru2 = nil;
        { NSMutableDictionary *rb3 = [NSMutableDictionary dictionary]; Class rq3 = TRRequestClassFor(svc, endpoint); NSData *rd3 = [hr HTTPBody];
          if (rq3 && [rd3 length]) @try { [rb3 addEntriesFromDictionary:TRDecodeMessage(rd3, rq3, 0)]; } @catch (NSException *e) {}
          ru2 = rb3[@"url"] ?: rb3[@"URL"]; }
        NSRange cr = [ru2 rangeOfString:@"client_video_id="];
        NSDictionary *rep = cr.location != NSNotFound
            ? @{ @"endpoint": @{ @"editVideoMetadataEndpoint": @{ @"clientVideoId": [ru2 substringFromIndex:cr.location + cr.length] } } }
            : @{ @"endpoint": @{ @"uploadEndpoint": @{ @"hack": @YES } } };
        id rres = TRParseJSONInto(rep, respClass, par, @"resolve_url(upload)", &rerr);
        NSLog(@"[TubeReplacer] bridge navigation/resolve_url: upload identity check answered locally (%@)", rres ? @"ok" : rerr);
        dispatch_async(dispatch_get_main_queue(), ^{ finish(rres, rres ? nil : rerr); });
    } else {
        // telemetry, configuration, account writes, ...: nothing to fetch. Answer with an
        // empty message so the app carries on instead of waiting on a dead server.
        id empty = nil;
        if (!par) empty = [NSData data];
        else @try { empty = [par performSelector:@selector(parse:) withObject:[NSData data]]; } @catch (NSException *e) {}
        // the 14.x offline sync asks again the moment an answer arrives: an immediate empty answer made it loop hundreds of times a
        // second and starve the main thread (nothing could be tapped). Answer those slowly.
        double delay = [endpoint hasPrefix:@"offline/"] ? 60.0 : 0.0;
        if (delay == 0.0) NSLog(@"[TubeReplacer] bridge %@: not an InnerTube read endpoint -> empty response", endpoint);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ finish(empty, empty ? nil : TRError(306, @"Unsupported request.")); });
    }
    return YES;
}

#pragma mark - Hooks (installed only for the methods that exist)

static void (*orig_data)(id, SEL, id, id, id, id, id, BOOL);          // ...parser:dataBlock:errorBlock:retryEnabled:   (10.x / 11.x)
static void (*orig_resp_retry)(id, SEL, id, id, id, id, id, BOOL);    // ...parser:responseBlock:errorBlock:retryEnabled: (2.9.3)
static void (*orig_resp)(id, SEL, id, id, id, id, id);                // ...parser:responseBlock:errorBlock:   (2.3.1)

// IMPORTANT: the block parameters are declared `id`, so capturing them in another block only
// *retains* them, and retaining a stack block does nothing: it would be gone by the time the
// network reply arrives (the callback would then message freed stack memory). Every block that
// must outlive the hooked call is therefore explicitly copied to the heap first. The copies are
// then retained by the blocks that capture them (and released with them).
static id TRHeapBlock(id block) { return block ? [[block copy] autorelease] : nil; }

// The app's own callbacks can throw on an answer they do not expect (15.40 throws on a streamed request's error).
// Catch it here: an uncaught exception on the network queue aborts the whole app.
static void TRSafeBlock1(id b, id a) {
    if (!b) return;
    @try { ((void (^)(id))b)(a); }
    @catch (NSException *e) { NSArray *cs = [e callStackSymbols]; NSLog(@"[TubeReplacer] bridge: the app's callback threw %@: %@ (answer %@) stack=%@", [e name], [e reason], a ? NSStringFromClass([a class]) : @"nil", [cs subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)16, [cs count]))]); }
}
static void TRSafeBlock2(id b, id a, id c) {
    if (!b) return;
    @try { ((void (^)(id, id))b)(a, c); }
    @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge: the app's callback threw %@: %@", [e name], [e reason]); }
}
static void TRSafeBlock3(id b, id a, id c, id d) {
    if (!b) return;
    @try { ((void (^)(id, id, id))b)(a, c, d); }
    @catch (NSException *e) { NSLog(@"[TubeReplacer] bridge: the app's callback threw %@: %@", [e name], [e reason]); }
}
static void TRDeliverViaService(id svc, NSString *sel, id block, id obj) {
    SEL s = NSSelectorFromString(sel);
    if ([svc respondsToSelector:s]) ((void (*)(id, SEL, id, id))objc_msgSend)(svc, s, block, obj);
    else TRSafeBlock1(block, obj); // 18.x+ dropped the perform*Block helpers
}

static void tr_data(id self_, SEL _cmd, id httpReq, id apiaryReq, id parser, id dataBlock, id errorBlock, BOOL retry) {
    id db = TRHeapBlock(dataBlock), eb = TRHeapBlock(errorBlock);
    BOOL handled = TRBridgeIntercept(self_, httpReq, parser,
        ^(id result) { TRSafeBlock1(db, result); },
        ^(NSError *e) { TRSafeBlock1(eb, e); });
    if (!handled) orig_data(self_, _cmd, httpReq, apiaryReq, parser, dataBlock, errorBlock, retry);
}

static void tr_resp_retry(id self_, SEL _cmd, id httpReq, id apiaryReq, id parser, id responseBlock, id errorBlock, BOOL retry) {
    id rb = TRHeapBlock(responseBlock), eb = TRHeapBlock(errorBlock);
    BOOL handled = TRBridgeIntercept(self_, httpReq, parser,
        ^(id result) { TRDeliverViaService(self_, @"performResponseBlock:response:", rb, result); },
        ^(NSError *e) { TRDeliverViaService(self_, @"performErrorBlock:error:", eb, e); });
    if (!handled) orig_resp_retry(self_, _cmd, httpReq, apiaryReq, parser, responseBlock, errorBlock, retry);
}

// 12.x: YTBaseInnerTubeService hands the app's protobuf request over as a plain NSURLRequest and
// wants the raw response bytes back through the dataBlock (its parser runs afterwards).
static void (*orig_v12)(id, SEL, id, id, id, id, BOOL);
static void tr_v12(id self_, SEL _cmd, id httpReq, id identity, id dataBlock, id errorBlock, BOOL retry) {
    id db = TRHeapBlock(dataBlock), eb = TRHeapBlock(errorBlock);
    TRRememberIdentity(self_, identity);
    BOOL handled = TRBridgeIntercept(self_, httpReq, nil,
        ^(id result) { TRSafeBlock1(db, result); },
        ^(NSError *e) { TRSafeBlock1(eb, e); });
    if (!handled) orig_v12(self_, _cmd, httpReq, identity, dataBlock, errorBlock, retry);
}

// 11.47+ (before the 12.x split): same raw-bytes dataBlock as 12.x, but the call also carries the parser
static void (*orig_v1147)(id, SEL, id, id, id, id, id, BOOL);
static void tr_v1147(id self_, SEL _cmd, id httpReq, id identity, id parser, id dataBlock, id errorBlock, BOOL retry) {
    id db = TRHeapBlock(dataBlock), eb = TRHeapBlock(errorBlock);
    TRRememberIdentity(self_, identity);
    BOOL handled = TRBridgeIntercept(self_, httpReq, nil,
        ^(id result) { TRSafeBlock1(db, result); },
        ^(NSError *e) { TRSafeBlock1(eb, e); });
    if (!handled) orig_v1147(self_, _cmd, httpReq, identity, parser, dataBlock, errorBlock, retry);
}

static void tr_resp(id self_, SEL _cmd, id httpReq, id apiaryReq, id parser, id responseBlock, id errorBlock) {
    id rb = TRHeapBlock(responseBlock), eb = TRHeapBlock(errorBlock);
    BOOL handled = TRBridgeIntercept(self_, httpReq, parser,
        ^(id result) { TRDeliverViaService(self_, @"performResponseBlock:response:", rb, result); },
        ^(NSError *e) { TRDeliverViaService(self_, @"performErrorBlock:error:", eb, e); });
    if (!handled) orig_resp(self_, _cmd, httpReq, apiaryReq, parser, responseBlock, errorBlock);
}

// 11.x: any YTIdentity whose authorization gets read is a candidate account (the active one is read on every request)
static id (*orig_ytid_authorization)(id, SEL);
static id tr_ytid_authorization(id self_, SEL _cmd) {
    id az = orig_ytid_authorization(self_, _cmd);
    @try {
        id sso = [az respondsToSelector:@selector(identity)] ? [az performSelector:@selector(identity)] : nil;
        id g = [sso respondsToSelector:@selector(auth)] ? [sso performSelector:@selector(auth)] : nil;
        if (g && g != gTRGauth && [g respondsToSelector:@selector(parameters)]) {
            id old = gTRGauth; gTRGauth = [g retain]; [old release];
            NSLog(@"[TubeReplacer] auth captured from %@", [self_ class]);
        }
    } @catch (NSException *e) {}
    return az;
}

// 11.x: the identity the app signs its own requests with is read through SSOIdentityPrivate.auth on every call
static id (*orig_sso_auth)(id, SEL);
static id tr_sso_auth(id self_, SEL _cmd) {
    id g = orig_sso_auth(self_, _cmd);
    @try {
        if (g && g != gTRGauth && [g respondsToSelector:@selector(parameters)] && [[g performSelector:@selector(parameters)] count]) {
            id old = gTRGauth; gTRGauth = [g retain]; [old release];
            NSLog(@"[TubeReplacer] auth captured from SSOIdentityPrivate (%@)", [self_ respondsToSelector:@selector(userEmail)] ? [self_ performSelector:@selector(userEmail)] : @"?");
        }
    } @catch (NSException *e) {}
    return g;
}
static BOOL gTRFetchingName = NO;
static void TRFetchAccountName(void) {
    if (gTRAccountName || gTRFetchingName) return;
    gTRFetchingName = YES;
    TRPostInnerTube(@"account/accounts_list", @{}, ^(NSDictionary *aj, NSInteger ac, NSError *ae) {
        @try {
            NSMutableArray *items = [NSMutableArray array];
            TRCollectKey(aj, @"accountItem", items, 0);
            NSDictionary *pick = nil;
            for (NSDictionary *it in items) if ([it isKindOfClass:[NSDictionary class]] && [it[@"isSelected"] boolValue]) { pick = it; break; }
            if (!pick && [items count]) pick = items[0];
            NSString *n = TRTextOf(pick[@"accountName"]);
            if ([n length]) { gTRAccountName = [n copy]; NSLog(@"[TubeReplacer] account name: %@", n); }
        } @catch (NSException *e) {}
        gTRFetchingName = NO;
    });
}
static id (*orig_sso_fullName)(id, SEL);
static id tr_sso_fullName(id self_, SEL _cmd) {
    id n = orig_sso_fullName(self_, _cmd);
    if ([n isKindOfClass:[NSString class]] && [n length]) return n;
    if (gTRAccountName) return gTRAccountName;
    dispatch_async(dispatch_get_main_queue(), ^{ TRFetchAccountName(); });
    return n;
}
static void (*orig_sso_setAuth)(id, SEL, id);
static void tr_sso_setAuth(id self_, SEL _cmd, id g) {
    orig_sso_setAuth(self_, _cmd, g);
    @try {
        if (g && [g respondsToSelector:@selector(parameters)] && [[g performSelector:@selector(parameters)] count] && !gTRGauth) {
            gTRGauth = [g retain];
            NSLog(@"[TubeReplacer] auth captured from SSOIdentityPrivate setAuth");
        }
    } @catch (NSException *e) {}
}


// ======================================================================================================
// Comments for 2.3.1 - 10.x: those apps read comments from the (long gone) "distiller" service. Intercept its list
// requests and answer them with YTDistillerPage objects built from the web's comments.
// ======================================================================================================
static const char kDistillerTag;

static NSDate *TRDateFromAgo(NSString *t) {
    NSString *l = [[t lowercaseString] stringByReplacingOccurrencesOfString:@"(edited)" withString:@""];
    NSScanner *sc = [NSScanner scannerWithString:l]; int n = 0;
    [sc scanUpToCharactersFromSet:[NSCharacterSet decimalDigitCharacterSet] intoString:NULL];
    if (![sc scanInt:&n]) n = 1;
    double unit = 86400;
    if ([l rangeOfString:@"second"].location != NSNotFound) unit = 1;
    else if ([l rangeOfString:@"minute"].location != NSNotFound) unit = 60;
    else if ([l rangeOfString:@"hour"].location != NSNotFound) unit = 3600;
    else if ([l rangeOfString:@"week"].location != NSNotFound) unit = 7 * 86400;
    else if ([l rangeOfString:@"month"].location != NSNotFound) unit = 30 * 86400;
    else if ([l rangeOfString:@"year"].location != NSNotFound) unit = 365 * 86400;
    return [NSDate dateWithTimeIntervalSinceNow:-(double)n * unit];
}
static NSMutableDictionary *TRDistillerReplyTokens(void) {
    static NSMutableDictionary *m; static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [[NSMutableDictionary alloc] init]; });
    return m;
}

static id TRDistillerSegments(NSString *text) {
    Class seg = NSClassFromString(@"YTDistillerCommentSegment");
    id s0 = [seg alloc];
    s0 = ((id (*)(id, SEL, int, id, id))objc_msgSend)(s0, @selector(initWithType:URL:text:), 0, nil, text ?: @"");
    return s0 ? @[ [s0 autorelease] ] : @[];
}
// one web comment renderer (as built by TRCommentRendererFrom) -> a distiller comment / top comment
// Calls an initializer with arguments laid out by its *real* type encoding. The distiller comment initializers differ
// between the 32-bit and 64-bit builds of the same app version (counts as unsigned vs NSUInteger ...); with a hard-coded
// objc_msgSend cast the 64-bit stack arguments land at the wrong offsets and the app crashes on a bogus object pointer.
// args: NSNull for nil objects, NSNumber for scalars.
static id TRSendInit(id obj, SEL sel, NSArray *args) {
    NSMethodSignature *sig = obj ? [obj methodSignatureForSelector:sel] : nil;
    if (!sig || [sig numberOfArguments] != [args count] + 2) { [obj release]; return nil; }
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:obj]; [inv setSelector:sel];
    for (NSUInteger i = 0; i < [args count]; i++) {
        const char *t = [sig getArgumentTypeAtIndex:i + 2];
        while (*t && strchr("rnNoORV", *t)) t++;
        id a = args[i]; if (a == [NSNull null]) a = nil;
        NSNumber *n = [a isKindOfClass:[NSNumber class]] ? a : nil;
        switch (*t) {
            case '@': case '#': { id v = a; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'c': { char v = [n charValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'C': { unsigned char v = [n unsignedCharValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'B': { bool v = [n boolValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 's': { short v = [n shortValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'S': { unsigned short v = [n unsignedShortValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'i': { int v = [n intValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'I': { unsigned int v = [n unsignedIntValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'l': { long v = [n longValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'L': { unsigned long v = [n unsignedLongValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'q': { long long v = [n longLongValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'Q': { unsigned long long v = [n unsignedLongLongValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'f': { float v = [n floatValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            case 'd': { double v = [n doubleValue]; [inv setArgument:&v atIndex:i + 2]; break; }
            default:
                NSLog(@"[TubeReplacer] init %@: argument %lu has type %s, not supported", NSStringFromSelector(sel), (unsigned long)i, t);
                [obj release]; return nil;
        }
    }
    [inv invoke];
    id r = nil; [inv getReturnValue:&r];
    return r;
}
#define TRNil(x) ((id)(x) ?: (id)[NSNull null])

static id TRDistillerComment(NSDictionary *cr, BOOL top, NSArray *replies, unsigned nrep) {
    NSString *cid = cr[@"commentId"] ?: @"";
    NSString *name = TRTextOf(cr[@"authorText"]) ?: @"";
    NSString *text = TRTextOf(cr[@"contentText"]) ?: @"";
    NSString *when = TRTextOf(cr[@"publishedTimeText"]) ?: @"";
    NSString *av = TRDig(cr, @[@"authorThumbnail", @"thumbnails", @0, @"url"]);
    NSURL *avURL = [av length] ? [NSURL URLWithString:av] : nil;
    NSString *chan = TRDig(cr, @[@"authorEndpoint", @"browseEndpoint", @"browseId"]);
    NSURL *authURL = [chan length] ? [NSURL URLWithString:[@"https://www.youtube.com/channel/" stringByAppendingString:chan]] : nil;
    NSDate *date = TRDateFromAgo(when);
    unsigned likes = (unsigned)[cr[@"likeCount"] intValue];
    Class topCls = NSClassFromString(@"YTDistillerTopComment"), cls = NSClassFromString(@"YTDistillerComment");
    id segs = TRDistillerSegments(text);
    id o = nil;
    // accessType > 3: no Google+ audience icon (0 draws a green circle)
    if (top) {
        SEL full = @selector(initWithCommentID:authorName:authorURL:accessText:accessType:commentSegments:publishTime:avatarURL:canEdit:canLike:liked:likeCount:canReply:replies:numReplies:resharedComment:);
        SEL full2 = @selector(initWithCommentID:authorName:authorURL:authorID:accessText:accessType:commentSegments:publishTime:avatarURL:canEdit:canLike:liked:likeCount:canReply:replies:numReplies:resharedComment:); // 10.2x
        SEL old = @selector(initWithCommentID:authorName:commentText:publishTime:avatarURL:canLike:replies:numReplies:);
        if ([topCls instancesRespondToSelector:full2])
            o = TRSendInit([topCls alloc], full2, @[ cid, name, TRNil(authURL), chan ?: @"", @"", @100, TRNil(segs), TRNil(date), TRNil(avURL),
                                                      @NO, @NO, @NO, @(likes), @NO, replies ?: @[], @(nrep), [NSNull null] ]);
        else if ([topCls instancesRespondToSelector:full])
            o = TRSendInit([topCls alloc], full, @[ cid, name, TRNil(authURL), @"", @100, TRNil(segs), TRNil(date), TRNil(avURL),
                                                     @NO, @NO, @NO, @(likes), @NO, replies ?: @[], @(nrep), [NSNull null] ]);
        else if ([topCls instancesRespondToSelector:old])
            o = TRSendInit([topCls alloc], old, @[ cid, name, text, TRNil(date), TRNil(avURL), @NO, replies ?: @[], @(nrep) ]);
    } else {
        SEL full = @selector(initWithCommentID:commentType:authorName:authorURL:accessText:commentSegments:publishTime:avatarURL:canEdit:liked:likeCount:canReply:);
        SEL full2 = @selector(initWithCommentID:commentType:authorName:authorURL:authorID:accessText:commentSegments:publishTime:avatarURL:canEdit:liked:likeCount:canReply:); // 10.2x
        SEL old = @selector(initWithCommentID:authorName:commentText:publishTime:avatarURL:canLike:);
        if ([cls instancesRespondToSelector:full2])
            o = TRSendInit([cls alloc], full2, @[ cid, @1, name, TRNil(authURL), chan ?: @"", @"", TRNil(segs), TRNil(date), TRNil(avURL), @NO, @NO, @(likes), @NO ]);
        else if ([cls instancesRespondToSelector:full])
            o = TRSendInit([cls alloc], full, @[ cid, @1, name, TRNil(authURL), @"", TRNil(segs), TRNil(date), TRNil(avURL), @NO, @NO, @(likes), @NO ]);
        else if ([cls instancesRespondToSelector:old])
            o = TRSendInit([cls alloc], old, @[ cid, name, text, TRNil(date), TRNil(avURL), @NO ]);
    }
    return [o autorelease];
}
static id TRDistillerPage(NSArray *entries, NSString *next) {
    Class pc = NSClassFromString(@"YTDistillerPage");
    id pg = [pc alloc];
    pg = TRSendInit(pg, @selector(initWithEntries:totalResults:entriesPerPage:nextToken:previousToken:canInsert:),
            @[ entries ?: @[], @([entries count]), @([entries count]), TRNil(next), [NSNull null], @NO ]);
    return [pg autorelease];
}

static void TRDistillerFetch(NSDictionary *tag, void (^ok)(id page), void (^fail)(NSError *err)) {
    NSString *kind = tag[@"kind"];
    if ([kind isEqualToString:@"replies"]) {
        NSString *tok = tag[@"token"] ?: TRDistillerReplyTokens()[tag[@"commentId"] ?: @""];
        if (![tok length]) { ok(TRDistillerPage(@[], nil)); return; }
        TRPostInnerTube(@"next", @{ @"continuation": tok }, ^(NSDictionary *rj, NSInteger rc, NSError *re) {
            if (!rj || rc >= 400) { fail(re ?: TRError(309, @"Could not load replies.")); return; }
            NSMutableArray *list = [NSMutableArray array]; NSString *next = nil;
            NSArray *cmds = rj[@"onResponseReceivedEndpoints"] ?: rj[@"onResponseReceivedCommands"] ?: rj[@"onResponseReceivedActions"];
            for (NSDictionary *c in ([cmds isKindOfClass:[NSArray class]] ? cmds : @[])) {
                NSArray *items = TRDig(c, @[@"appendContinuationItemsAction", @"continuationItems"]) ?: TRDig(c, @[@"reloadContinuationItemsCommand", @"continuationItems"]);
                for (id it in ([items isKindOfClass:[NSArray class]] ? items : @[])) {
                    NSString *tk = TRContinuationToken(it);
                    if (tk) { next = tk; continue; }
                    NSMutableDictionary *cr = TRCommentRendererFrom(it, rj, NULL, NULL);
                    id c2 = cr ? TRDistillerComment(cr, NO, nil, 0) : nil;
                    if (c2) [list addObject:c2];
                }
            }
            NSLog(@"[TubeReplacer] distiller replies: %lu", (unsigned long)[list count]);
            ok(TRDistillerPage(list, next));
        });
        return;
    }
    void (^page)(NSString *) = ^(NSString *tok) {
        TRPostInnerTube(@"next", @{ @"continuation": tok }, ^(NSDictionary *cj, NSInteger cc, NSError *ce) {
            if (!cj || cc >= 400) { fail(ce ?: TRError(309, @"Could not load comments.")); return; }
            NSString *next = nil;
            NSArray *threads = TRCommentThreadsIn(cj, &next);
            NSMutableArray *list = [NSMutableArray array];
            for (NSDictionary *th in threads) {
                NSDictionary *t = th[@"commentThreadRenderer"];
                NSDictionary *cr = TRDig(t, @[@"comment", @"commentRenderer"]);
                if (!cr) continue;
                NSString *rtok = TRDig(t, @[@"replies", @"commentRepliesRenderer", @"_replyToken"]);
                unsigned nrep = [TRTextOf(t[@"totalRepliesCountLabel"]) intValue];
                if ([rtok length] && cr[@"commentId"]) { @synchronized (TRDistillerReplyTokens()) { TRDistillerReplyTokens()[cr[@"commentId"]] = rtok; } if (!nrep) nrep = 1; }
                id o = TRDistillerComment(cr, YES, @[], nrep);
                if (o) [list addObject:o];
            }
            NSLog(@"[TubeReplacer] distiller comments: %lu threads, next=%@", (unsigned long)[list count], next ? @"yes" : @"no");
            ok(TRDistillerPage(list, next));
        });
    };
    if ([tag[@"token"] length]) { page(tag[@"token"]); return; }
    NSString *vid = tag[@"videoId"];
    if (![vid length]) { ok(TRDistillerPage(@[], nil)); return; }
    TRPostInnerTube(@"next", @{ @"videoId": vid }, ^(NSDictionary *nj, NSInteger nc, NSError *ne) {
        NSString *tok = nj ? TRFindCommentsToken(nj, 0) : nil;
        NSLog(@"[TubeReplacer] distiller: comments token %@ (http=%ld)", tok ? @"found" : @"missing", (long)nc);
        if (!tok) { ok(TRDistillerPage(@[], nil)); return; }
        page(tok);
    });
}


// Writes (like / unlike / playlist edits / subscriptions) that reach the lower network layer without
// passing the InnerTube service hook: replay them on the web the same way.
static BOOL TRWriteEndpoint(NSURLRequest *req) {
    NSString *e = TREndpointFromURL([req URL]);
    if (!e) return NO;
    NSLog(@"[TubeReplacer] network layer: %@", e);
    return [e hasPrefix:@"like/"] || [e hasPrefix:@"subscription/"] || [e isEqualToString:@"browse/edit_playlist"] || [e isEqualToString:@"playlist/create"] || [e isEqualToString:@"playlist/delete"];
}
%hook YTBaseNetworkService
- (void)performHTTPRequest:(id)request parser:(id)parser responseBlock:(id)responseBlock errorBlock:(id)errorBlock retryConfig:(id)retryConfig {
    if (majorVersion() >= 11 && TRWriteEndpoint(request)) {
        id rb = TRHeapBlock(responseBlock), eb = TRHeapBlock(errorBlock); id svc = self;
        if (TRBridgeIntercept(svc, request, parser, ^(id r) { TRDeliverViaService(svc, @"performResponseBlock:response:", rb, r); }, ^(NSError *e) { TRDeliverViaService(svc, @"performErrorBlock:error:", eb, e); })) return;
    }
    %orig;
}
- (void)performHTTPRequest:(id)request parser:(id)parser responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    if (majorVersion() >= 11 && TRWriteEndpoint(request)) {
        id rb = TRHeapBlock(responseBlock), eb = TRHeapBlock(errorBlock); id svc = self;
        if (TRBridgeIntercept(svc, request, parser, ^(id r) { TRDeliverViaService(svc, @"performResponseBlock:response:", rb, r); }, ^(NSError *e) { TRDeliverViaService(svc, @"performErrorBlock:error:", eb, e); })) return;
    }
    %orig;
}
- (void)performHTTPRequest:(id)request dataBlock:(id)dataBlock errorBlock:(id)errorBlock retryConfig:(id)retryConfig {
    if (majorVersion() >= 11 && TRWriteEndpoint(request)) {
        id db = TRHeapBlock(dataBlock), eb = TRHeapBlock(errorBlock);
        if (TRBridgeIntercept(self, request, nil, ^(id r) { TRSafeBlock1(db, r); }, ^(NSError *e) { TRSafeBlock1(eb, e); })) return;
    }
    %orig;
}
- (void)performHTTPRequest:(id)request dataBlock:(id)dataBlock errorBlock:(id)errorBlock {
    if (majorVersion() >= 11 && TRWriteEndpoint(request)) {
        id db = TRHeapBlock(dataBlock), eb = TRHeapBlock(errorBlock);
        if (TRBridgeIntercept(self, request, nil, ^(id r) { TRSafeBlock1(db, r); }, ^(NSError *e) { TRSafeBlock1(eb, e); })) return;
    }
    %orig;
}
%end

// Icons the apps draw as fixed black artwork (My channel, the iOS style share box) sit unreadable on the dark pages.
// Tint them like their neighbours, and give the Share button the arrow icon instead of the action sheet's share box.
static UIColor *TRIconGray(void) { return [UIColor colorWithWhite:0.60 alpha:1]; }
static UIImage *TRTintImage(UIImage *img, UIColor *c) {
    if (![img isKindOfClass:[UIImage class]] || !c) return img;
    UIGraphicsBeginImageContextWithOptions(img.size, NO, img.scale);
    CGRect r = CGRectMake(0, 0, img.size.width, img.size.height);
    [img drawInRect:r];
    CGContextRef g = UIGraphicsGetCurrentContext();
    CGContextSetBlendMode(g, kCGBlendModeSourceIn);
    [c setFill];
    CGContextFillRect(g, r);
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out ?: img;
}
static int TRIconTypeOf(id icon) { return ((int (*)(id, SEL))objc_msgSend)(icon, @selector(iconType)); }
static UIImage *TRShareArrow(UIColor *c) {
    Class R = NSClassFromString(@"YTUIResources");
    // yt_ic_share is the YouTube arrow the older apps used for Share; ic_share (material) is the fallback
    if ([R respondsToSelector:@selector(shareImageWithColor:)]) { id i = ((id (*)(id, SEL, id))objc_msgSend)(R, @selector(shareImageWithColor:), c); if (i) return i; }
    if ([R respondsToSelector:@selector(materialShareImageWithColor:)]) return ((id (*)(id, SEL, id))objc_msgSend)(R, @selector(materialShareImageWithColor:), c);
    return nil;
}
// the grey My channel / share arrow is for 13.37+ only; older apps keep their own icons
static BOOL TRGreyIconsApp(void) {
    static int v = -1;
    if (v < 0) {
        int maj = majorVersion(), min = 0;
        NSArray *parts = [version() componentsSeparatedByString:@"."];
        if ([parts count] > 1) min = [parts[1] intValue];
        v = (maj >= 14 || (maj == 13 && min >= 14)) ? 1 : 0;
        NSLog(@"[TubeReplacer] grey icons: version=%@ major=%d minor=%d -> %@", version(), maj, min, v ? @"on" : @"off");
    }
    return v == 1;
}
%hook YTIIcon
-(id)iconImageWithSelected:(BOOL)sel {
    id img = %orig;
    if (!TRGreyIconsApp()) return img;
    @try {
        int t = TRIconTypeOf(self);
        if (t == 1) return TRTintImage(img, TRIconGray());
        if (t == 48 || t == 313) { UIImage *a = TRShareArrow(TRIconGray()); return a ?: TRTintImage(img, TRIconGray()); }
    } @catch (NSException *e) {}
    return img;
}
-(id)iconImageWithColor:(id)color {
    id img = %orig;
    if (!TRGreyIconsApp()) return img;
    @try {
        int t = TRIconTypeOf(self);
        if (t == 48 || t == 313) { UIImage *a = TRShareArrow(color ?: TRIconGray()); return a ?: TRTintImage(img, color ?: TRIconGray()); }
    } @catch (NSException *e) {}
    return img;
}
%end

// v10 posts comments through the Google+ comment controller (a Google+ popup that ends in an error now that Google+ is gone).
// Skip it: our own composer screen inside the app, then the text is posted on the web.
static void TRV10PostComment(NSString *vid, NSString *text, void (^done)(NSError *err, NSString *cid)) {
    TRPostInnerTube(@"next", @{ @"videoId": vid }, ^(NSDictionary *nj, NSInteger nc, NSError *ne) {
        NSString *tok = nj ? TRFindCommentsToken(nj, 0) : nil;
        if (!tok) { done(ne ?: TRError(310, @"Comments are not available for this video."), nil); return; }
        TRPostInnerTube(@"next", @{ @"continuation": tok }, ^(NSDictionary *cj, NSInteger cc, NSError *ce) {
            NSString *params = cj ? TRFindKey(cj, @"createCommentParams", 0) : nil;
            if (![params isKindOfClass:[NSString class]] || ![params length]) { done(ce ?: TRError(311, @"Could not start the comment."), nil); return; }
            TRPostInnerTube(@"comment/create_comment", @{ @"createCommentParams": params, @"commentText": text }, ^(NSDictionary *wj, NSInteger wc, NSError *we) {
                NSLog(@"[TubeReplacer] v10 comment: http=%ld err=%@", (long)wc, we);
                if (!wj || wc >= 400) { done(we ?: TRError(308, @"Could not post the comment."), nil); return; }
                id idv = TRFindKey(wj, @"commentId", 0);
                done(nil, [idv isKindOfClass:[NSString class]] ? idv : @"");
            });
        });
    });
}

@interface TRCommentComposer : UIViewController <UITextViewDelegate> {
    UITextView *_tv; UILabel *_hint; NSString *_vid; id _ok; id _fail; BOOL _busy;
}
- (id)initWithVideo:(NSString *)vid success:(id)ok failure:(id)fail;
@end
@implementation TRCommentComposer
- (id)initWithVideo:(NSString *)vid success:(id)ok failure:(id)fail {
    if ((self = [super init])) { _vid = [vid copy]; _ok = [ok retain]; _fail = [fail retain]; }
    return self;
}
- (void)dealloc { [_tv release]; [_hint release]; [_vid release]; [_ok release]; [_fail release]; [super dealloc]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Add a public comment";
    self.view.backgroundColor = [UIColor whiteColor];
    self.navigationItem.leftBarButtonItem = [[[UIBarButtonItem alloc] initWithTitle:@"Cancel" style:UIBarButtonItemStyleBordered target:self action:@selector(cancel)] autorelease];
    UIBarButtonItem *post = [[[UIBarButtonItem alloc] initWithTitle:@"Post" style:UIBarButtonItemStyleDone target:self action:@selector(post)] autorelease];
    post.enabled = NO;
    self.navigationItem.rightBarButtonItem = post;
    _tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    _tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _tv.font = [UIFont systemFontOfSize:16];
    _tv.delegate = self;
    [self.view addSubview:_tv];
    _hint = [[UILabel alloc] initWithFrame:CGRectMake(12, 8, 280, 22)];
    _hint.text = @"Add a public comment...";
    _hint.textColor = [UIColor lightGrayColor]; _hint.font = [UIFont systemFontOfSize:16]; _hint.backgroundColor = [UIColor clearColor];
    _hint.userInteractionEnabled = NO;
    [_tv addSubview:_hint];
}
- (void)viewDidAppear:(BOOL)a { [super viewDidAppear:a]; [_tv becomeFirstResponder]; }
- (void)textViewDidChange:(UITextView *)tv {
    NSString *t = [tv.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    _hint.hidden = [tv.text length] > 0;
    self.navigationItem.rightBarButtonItem.enabled = [t length] > 0 && !_busy;
}
- (void)cancel { [_tv resignFirstResponder]; [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)post {
    NSString *text = [_tv.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (![text length] || _busy) return;
    _busy = YES;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    _tv.editable = NO;
    id ok = [[_ok retain] autorelease], fail = [[_fail retain] autorelease];
    [self retain];
    TRV10PostComment(_vid, text, ^(NSError *err, NSString *cid) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [_tv resignFirstResponder];
            [self dismissViewControllerAnimated:YES completion:^{
                if (err) { TRSafeBlock1(fail, err); }
                else if (ok) {
                    Class gc = NSClassFromString(@"GPPComment");
                    id c = gc ? [[[gc alloc] init] autorelease] : nil;
                    if ([c respondsToSelector:@selector(setTextContent:)]) [c performSelector:@selector(setTextContent:) withObject:text];
                    if ([c respondsToSelector:@selector(setIdentifier:)]) [c performSelector:@selector(setIdentifier:) withObject:cid];
                    ((void (^)(id))ok)(c);
                }
            }];
            [self release];
        });
    });
}
@end

%group Distiller
%hook YTGooglePlusSharer
- (void)commentOnVideoID:(id)vid successBlock:(id)ok errorBlock:(id)fail {
    id okb = TRHeapBlock(ok), failb = TRHeapBlock(fail);
    NSString *v = [[vid copy] autorelease];
    NSLog(@"[TubeReplacer] v10 comment: composer for %@", v);
    dispatch_async(dispatch_get_main_queue(), ^{
        TRCommentComposer *vc = [[[TRCommentComposer alloc] initWithVideo:v success:okb failure:failb] autorelease];
        UINavigationController *nav = [[[UINavigationController alloc] initWithRootViewController:vc] autorelease];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        UIViewController *top = [[[UIApplication sharedApplication] keyWindow] rootViewController];
        while (top.presentedViewController) top = top.presentedViewController;
        [top presentViewController:nav animated:YES completion:nil];
    });
}
%end


%hook YTApiaryRequestFactory
// 10.x
- (id)requestForDistillerCommentsWithVideoID:(id)vid authentication:(id)auth sortBy:(int)sort linkedCommentID:(id)linked {
    id r = %orig;
    if (r) objc_setAssociatedObject(r, &kDistillerTag, @{ @"kind": @"comments", @"videoId": vid ?: @"" }, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return r;
}
// 2.9.x
- (id)requestForDistillerCommentsWithVideoID:(id)vid authentication:(id)auth sortBy:(int)sort {
    id r = %orig;
    if (r) objc_setAssociatedObject(r, &kDistillerTag, @{ @"kind": @"comments", @"videoId": vid ?: @"" }, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return r;
}
- (id)requestForDistillerRepliesWithCommentID:(id)cid authentication:(id)auth {
    id r = %orig;
    if (r) objc_setAssociatedObject(r, &kDistillerTag, @{ @"kind": @"replies", @"commentId": cid ?: @"" }, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return r;
}
%end

%hook YTDistillerDataSource
- (id)generateNextRequestFromRequest:(id)req page:(id)page {
    NSDictionary *prev = req ? objc_getAssociatedObject(req, &kDistillerTag) : nil;
    id r = %orig;
    NSString *tok = nil;
    @try { tok = [page respondsToSelector:@selector(nextToken)] ? [page performSelector:@selector(nextToken)] : nil; } @catch (NSException *e) {}
    if (r && prev && [tok length]) {
        NSMutableDictionary *t = [NSMutableDictionary dictionaryWithDictionary:prev];
        t[@"token"] = tok;
        objc_setAssociatedObject(r, &kDistillerTag, t, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return r;
}
%end

// diagnostics for posting a comment on 10.x: what the app calls, and any alert it shows
%hook UIAlertView
- (void)show {
    NSLog(@"[TubeReplacer] alert: title='%@' message='%@' buttons=%@/%@", [self title], [self message], [self buttonTitleAtIndex:0], [self numberOfButtons] > 1 ? [self buttonTitleAtIndex:1] : @"-");
    %orig;
}
%end

%hook YTDistillerCommentsFeedSectionController
- (void)addCommentWithAuth:(id)auth {
    NSLog(@"[TubeReplacer] distiller addCommentWithAuth: %@", auth ? @"auth" : @"nil auth");
    %orig;
}
- (void)loadWithModel:(id)model {
    NSLog(@"[TubeReplacer] distiller section loadWithModel: %@ (video=%@ channel=%@ privacy=%@)", NSStringFromClass([model class]),
          [model respondsToSelector:@selector(videoId)] ? [model performSelector:@selector(videoId)] : @"?",
          [model respondsToSelector:@selector(channelId)] ? [model performSelector:@selector(channelId)] : @"?",
          [model respondsToSelector:@selector(privacyStatus)] ? @"y" : @"?");
    %orig;
}
%end

%hook YTInnerTubeCollectionViewController
- (id)sectionControllersForSectionRenderers:(id)renderers {
    @try {
        NSMutableArray *names = [NSMutableArray array];
        for (id r in renderers) [names addObject:NSStringFromClass([r class])];
        NSLog(@"[TubeReplacer] sections: %@", [names componentsJoinedByString:@","]);
    } @catch (NSException *e) {}
    return %orig;
}
%end

%hook YTDistillerService
// 10.2x builds the comment / reply requests on the service itself (older apps: the request factory)
- (id)requestForDistillerCommentsWithVideoID:(id)vid authentication:(id)auth sortBy:(int)sort linkedCommentID:(id)linked {
    id r = %orig;
    if (r) objc_setAssociatedObject(r, &kDistillerTag, @{ @"kind": @"comments", @"videoId": vid ?: @"" }, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSLog(@"[TubeReplacer] distiller comments request built for %@ (%@)", vid, r ? @"ok" : @"nil");
    return r;
}
- (id)requestForDistillerRepliesWithCommentID:(id)cid authentication:(id)auth {
    id r = %orig;
    if (r) objc_setAssociatedObject(r, &kDistillerTag, @{ @"kind": @"replies", @"commentId": cid ?: @"" }, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return r;
}
// 10.x asks for permissions (canInsert) before it requests any comments
- (void)makeDistillerPermissionsRequest:(id)request responseBlock:(void (^)(id))responseBlock errorBlock:(void (^)(NSError *))errorBlock {
    NSLog(@"[TubeReplacer] distiller permissions request answered locally");
    void (^rb)(id) = [responseBlock copy];
    BOOL can = gTRGauth != nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        Class pc = NSClassFromString(@"YTDistillerPage");
        id pg = [pc alloc];
        pg = TRSendInit(pg, @selector(initWithEntries:totalResults:entriesPerPage:nextToken:previousToken:canInsert:), @[ @[], @0, @0, [NSNull null], [NSNull null], @(can) ]);
        if (rb) rb(pg);
        [pg release]; [rb release];
    });
}
- (void)makeListRequest:(id)request responseBlock:(void (^)(id))responseBlock errorBlock:(void (^)(NSError *))errorBlock {
    NSDictionary *tag = request ? objc_getAssociatedObject(request, &kDistillerTag) : nil;
    if (!tag) { %orig; return; }
    NSLog(@"[TubeReplacer] distiller request: %@", tag);
    void (^rb)(id) = [responseBlock copy]; void (^eb)(NSError *) = [errorBlock copy];
    TRDistillerFetch(tag, ^(id pg) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (rb) rb(pg); [rb release]; [eb release]; });
    }, ^(NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (eb) eb(err); [rb release]; [eb release]; });
    });
}
%end
%end

// ---- "View all replies" (v11/12 thread cells): the app has no replies page for these threads, so show the replies in a list ----
@interface TRRepliesController : UITableViewController
@property (nonatomic, retain) NSArray *items;
@end
@implementation TRRepliesController
@synthesize items = _items;
- (void)dealloc { [_items release]; [super dealloc]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Replies";
    self.navigationItem.rightBarButtonItem = [[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(done)] autorelease];
}
- (void)done { [self dismissViewControllerAnimated:YES completion:nil]; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return [_items count]; }
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    NSString *t = _items[ip.row][@"text"];
    CGSize sz = [t sizeWithFont:[UIFont systemFontOfSize:15] constrainedToSize:CGSizeMake(tv.bounds.size.width - 32, 4000) lineBreakMode:NSLineBreakByWordWrapping];
    return 36 + sz.height + 12;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"r"];
    if (!c) {
        c = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"r"] autorelease];
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        c.textLabel.font = [UIFont boldSystemFontOfSize:13];
        c.detailTextLabel.font = [UIFont systemFontOfSize:15];
        c.detailTextLabel.textColor = [UIColor blackColor];
        c.detailTextLabel.numberOfLines = 0;
    }
    NSDictionary *d = _items[ip.row];
    c.textLabel.text = [NSString stringWithFormat:@"%@  %@", d[@"author"], d[@"when"]];
    c.detailTextLabel.text = d[@"text"];
    return c;
}
@end

static void TRViewAllReplies(id self, void (^orig)(void)) {
    NSString *cid = nil;
    @try {
        id e = [self respondsToSelector:@selector(entry)] ? [self performSelector:@selector(entry)] : nil;
        id c = [e respondsToSelector:@selector(comment)] ? [e performSelector:@selector(comment)] : nil;
        id cr = [c respondsToSelector:@selector(commentRenderer)] ? [c performSelector:@selector(commentRenderer)] : nil;
        cid = [cr respondsToSelector:@selector(commentId)] ? [cr performSelector:@selector(commentId)] : nil;
    } @catch (NSException *ex) {}
    NSString *tok = nil;
    if ([cid length]) @synchronized (TRReplyTokenByComment()) { tok = TRReplyTokenByComment()[cid]; }
    NSLog(@"[TubeReplacer] view all replies: comment=%@ token=%@", cid, [tok length] ? @"yes" : @"no");
    if (![tok length]) { if (orig) orig(); return; }
    TRPostInnerTube(@"next", @{ @"continuation": tok }, ^(NSDictionary *rj, NSInteger rc, NSError *re) {
        NSMutableArray *items = [NSMutableArray array];
        NSArray *cmds = rj[@"onResponseReceivedEndpoints"] ?: rj[@"onResponseReceivedCommands"] ?: rj[@"onResponseReceivedActions"];
        for (NSDictionary *c in ([cmds isKindOfClass:[NSArray class]] ? cmds : @[])) {
            NSArray *its = TRDig(c, @[@"appendContinuationItemsAction", @"continuationItems"]) ?: TRDig(c, @[@"reloadContinuationItemsCommand", @"continuationItems"]);
            for (id it in ([its isKindOfClass:[NSArray class]] ? its : @[])) {
                NSMutableDictionary *r = TRCommentRendererFrom(it, rj, NULL, NULL);
                if (!r) continue;
                [items addObject:@{ @"author": TRTextOf(r[@"authorText"]) ?: @"", @"when": TRTextOf(r[@"publishedTimeText"]) ?: @"", @"text": TRTextOf(r[@"contentText"]) ?: @"" }];
            }
        }
        NSLog(@"[TubeReplacer] view all replies: %lu loaded (http=%ld)", (unsigned long)[items count], (long)rc);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![items count]) return;
            TRRepliesController *vc = [[[TRRepliesController alloc] initWithStyle:UITableViewStylePlain] autorelease];
            vc.items = items;
            UINavigationController *nav = [[[UINavigationController alloc] initWithRootViewController:vc] autorelease];
            nav.modalPresentationStyle = UIModalPresentationFormSheet;
            UIViewController *top = [[[UIApplication sharedApplication] keyWindow] rootViewController];
            while (top.presentedViewController) top = top.presentedViewController;
            [top presentViewController:nav animated:YES completion:nil];
        });
    });
}

%group Replies11
%hook YTCommentThreadCellController
- (void)didPressViewAllReplies:(id)sender buttonRenderer:(id)br {
    // the in-app replies page (browse endpoint on the button); the popup list is only the fallback
    BOOL hasEp = NO;
    @try { hasEp = [br respondsToSelector:@selector(hasNavigationEndpoint)] && ((BOOL (*)(id, SEL))objc_msgSend)(br, @selector(hasNavigationEndpoint)); } @catch (NSException *e) {}
    if (hasEp) { %orig; return; }
    TRViewAllReplies(self, ^{ %orig; });
}
// 12.x and later renamed the handler
- (void)didTapViewAllReplies:(id)sender buttonRenderer:(id)br {
    if (NSClassFromString(@"YTCommentRepliesEngagementPanelContentViewController")) { %orig; return; } // the app's own panel
    TRViewAllReplies(self, ^{ %orig; });
}
%end
%end

// v11/12: the replies strip under a comment shows only the "View all replies" button (the teaser replies are hidden, and the button is blue)
// v11 Account playlists: rows like the official app: small square thumbnail, title + owner, then "N videos" and the total running time in columns
static NSArray *TRAccPlaylistInfo(id obj) {
    @try {
        id r = obj;
        if (![r respondsToSelector:@selector(publishedTimeText)]) {
            for (NSString *k in @[@"compactPlaylistRenderer", @"item", @"renderer"]) {
                if ([r respondsToSelector:NSSelectorFromString(k)]) { id x = [r performSelector:NSSelectorFromString(k)]; if ([x respondsToSelector:@selector(publishedTimeText)]) { r = x; break; } }
            }
        }
        if (![r respondsToSelector:@selector(publishedTimeText)]) return nil;
        id f = [r performSelector:@selector(publishedTimeText)];
        NSString *t = [f respondsToSelector:@selector(stringWithFormattingRemoved)] ? [f performSelector:@selector(stringWithFormattingRemoved)] : nil;
        if (![t hasPrefix:@"TRACC|"]) return nil;
        NSArray *p = [t componentsSeparatedByString:@"|"];
        return [p count] >= 3 ? p : nil;
    } @catch (NSException *e) {}
    return nil;
}
static char kTRAccThumb;
static UILabel *TRAccLabel(UIView *cv, NSInteger tag) {
    UILabel *l = (UILabel *)[cv viewWithTag:tag];
    if (!l) {
        l = [[[UILabel alloc] init] autorelease]; l.tag = tag;
        l.font = [UIFont systemFontOfSize:14]; l.textColor = [UIColor colorWithWhite:0.45 alpha:1];
        l.backgroundColor = [UIColor clearColor]; l.textAlignment = NSTextAlignmentRight;
        [cv addSubview:l];
    }
    return l;
}
%group AccountPlaylists
%hook YTPlaylistCellController
- (CGSize)cellSizeWithSize:(id)size {
    CGSize s = %orig;
    id e = nil; @try { e = [self respondsToSelector:@selector(entry)] ? [self performSelector:@selector(entry)] : nil; } @catch (NSException *x) {}
    if (TRAccPlaylistInfo(e)) s.height = 64;
    return s;
}
%end
%hook YTPlaylistThumbnailView
- (void)layoutSubviews {
    %orig;
    if (!objc_getAssociatedObject(self, &kTRAccThumb)) return;
    @try {
        for (NSString *k in @[@"partialOverlayView", @"videoCountLabel", @"playlistIconImageView", @"hairlineSeparatorView", @"radioImageView"]) {
            id v = [self valueForKey:k]; if ([v isKindOfClass:[UIView class]]) [(UIView *)v setHidden:YES];
        }
        UIImageView *iv = [self valueForKey:@"thumbnailView"];
        if ([iv isKindOfClass:[UIView class]]) { iv.frame = [(UIView *)self bounds]; iv.contentMode = UIViewContentModeScaleAspectFill; iv.clipsToBounds = YES; }
    } @catch (NSException *e) {}
}
%end
%hook YTCompactPlaylistCell
- (void)layoutSubviews {
    %orig;
    id ent = nil; @try { ent = [self respondsToSelector:@selector(entry)] ? [self performSelector:@selector(entry)] : nil; } @catch (NSException *x) {}
    NSArray *info = TRAccPlaylistInfo(ent);
    if (!info) {
        @try {
            UIView *th0 = [self valueForKey:@"_thumbnailView"];
            if (objc_getAssociatedObject(th0, &kTRAccThumb)) { // a reused cell: back to the stock look
                objc_setAssociatedObject(th0, &kTRAccThumb, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                UIView *cv0 = [(UICollectionViewCell *)self contentView];
                [[cv0 viewWithTag:7001] removeFromSuperview]; [[cv0 viewWithTag:7002] removeFromSuperview];
                for (NSString *k in @[@"partialOverlayView", @"videoCountLabel", @"playlistIconImageView", @"hairlineSeparatorView"]) { id v = [th0 valueForKey:k]; if ([v isKindOfClass:[UIView class]]) [(UIView *)v setHidden:NO]; }
                id cl0 = [[self valueForKey:@"_metadataView"] valueForKey:@"_videoCountLabel"]; if ([cl0 isKindOfClass:[UIView class]]) [(UIView *)cl0 setHidden:NO];
            }
        } @catch (NSException *e) {}
        return;
    }
    @try {
        UIView *cv = [(UICollectionViewCell *)self contentView];
        CGFloat W = cv.bounds.size.width, H = cv.bounds.size.height, T = 52;
        UIView *th = [self valueForKey:@"_thumbnailView"];
        objc_setAssociatedObject(th, &kTRAccThumb, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        th.frame = CGRectMake(20, (H - T) / 2, T, T);
        [th setNeedsLayout]; [th layoutIfNeeded];
        UIView *mv = [self valueForKey:@"_metadataView"];
        CGFloat mx = 20 + T + 14, mh = 44;
        mv.frame = CGRectMake(mx, (H - mh) / 2, MAX(80, W * 0.60 - mx), mh);
        [mv setNeedsLayout]; [mv layoutIfNeeded];
        id cl = [mv valueForKey:@"_videoCountLabel"]; if ([cl isKindOfClass:[UIView class]]) [(UIView *)cl setHidden:YES];
        UILabel *c = TRAccLabel(cv, 7001), *d = TRAccLabel(cv, 7002);
        c.text = info[1]; d.text = info[2];
        c.frame = CGRectMake(W * 0.82 - 110, (H - 20) / 2, 110, 20);
        d.frame = CGRectMake(W * 0.92 - 80, (H - 20) / 2, 80, 20);
        UIView *ab = [self valueForKey:@"_actionButton"];
        if ([ab isKindOfClass:[UIView class]]) { CGPoint ctr = ab.center; ctr.y = H / 2; ab.center = ctr; }
    } @catch (NSException *e) {}
}
%end
%end

%group EndCardImages
// v12's creator end cards never get their images from the app's thumbnail controller (grey squares, the data is fine): fetch them here
static void TRFillEndCardImages(UIView *root, int depth) {
    if (depth > 4) return;
    for (UIView *v in [[root subviews] copy]) {
        if ([NSStringFromClass([v class]) isEqualToString:@"YTEndscreenElementView"]) {
            if (objc_getAssociatedObject(v, "trEndImg")) continue;
            id r = [v respondsToSelector:@selector(endscreenElementRenderer)] ? [v performSelector:@selector(endscreenElementRenderer)] : nil;
            id img = [r respondsToSelector:@selector(image)] ? [r performSelector:@selector(image)] : nil;
            NSArray *ths = [img respondsToSelector:@selector(thumbnailsArray)] ? [img performSelector:@selector(thumbnailsArray)] : nil;
            id last = [ths count] ? [ths lastObject] : nil;
            NSString *u = [last respondsToSelector:@selector(URL)] ? [last performSelector:@selector(URL)] : nil;
            if (![u isKindOfClass:[NSString class]] || ![u length]) continue;
            __block UIView *iv = nil;
            __block void (^find)(UIView *) = nil;
            find = ^(UIView *x) { for (UIView *c in [x subviews]) { if (!iv && [c isKindOfClass:[UIImageView class]]) iv = (UIImageView *)c; else find(c); } };
            // the thumbnail view (YTSimpleEndscreenElementView) owns the picture; the first UIImageView found is the title gradient
            find = ^(UIView *x) { for (UIView *c in [x subviews]) { if (iv) return; if ([NSStringFromClass([c class]) isEqualToString:@"YTSimpleEndscreenElementView"] && [c respondsToSelector:@selector(imageView)]) { id t = [c performSelector:@selector(imageView)]; if ([t isKindOfClass:[UIView class]]) { iv = t; return; } } find(c); } };
            find(v);
            if (!iv) { NSMutableString *d = [NSMutableString string]; for (UIView *c in [v subviews]) [d appendFormat:@"%@ ", NSStringFromClass([c class])]; NSLog(@"[TubeReplacer] end card: no thumbnail view, style=%d in %@", [r respondsToSelector:@selector(style)] ? ((int (*)(id, SEL))objc_msgSend)(r, @selector(style)) : -1, d); find = nil; continue; }
            objc_setAssociatedObject(v, "trEndImg", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UIView *target = [iv retain];
            NSLog(@"[TubeReplacer] end card image fetch: %@ (%@)", u, NSStringFromClass([iv class]));
            NSURLRequest *rq = [NSURLRequest requestWithURL:[NSURL URLWithString:u]];
            [NSURLConnection sendAsynchronousRequest:rq queue:[NSOperationQueue mainQueue] completionHandler:^(NSURLResponse *resp, NSData *data, NSError *err) {
                UIImage *im = data ? [UIImage imageWithData:data] : nil;
                NSLog(@"[TubeReplacer] end card image: %lu bytes, image=%d err=%@", (unsigned long)[data length], im != nil, err);
                if (im) { if ([target respondsToSelector:@selector(setImage:animated:)]) ((void (*)(id, SEL, id, BOOL))objc_msgSend)(target, @selector(setImage:animated:), im, NO); else if ([target isKindOfClass:[UIImageView class]]) ((UIImageView *)target).image = im; target.hidden = NO; target.alpha = 1; target.contentMode = UIViewContentModeScaleAspectFill; target.clipsToBounds = YES; NSLog(@"[TubeReplacer] end card image set on %@ frame=%@", NSStringFromClass([target class]), NSStringFromCGRect(target.frame)); }
                [target release];
            }];
            find = nil;
        } else TRFillEndCardImages(v, depth + 1);
    }
}
%hook YTCreatorEndscreenViewController
- (void)activateEndscreen {
    %orig;
    @try {
        UIView *vw = [(UIViewController *)self isViewLoaded] ? [(UIViewController *)self view] : nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (vw) TRFillEndCardImages(vw, 0); });
    } @catch (NSException *e) {}
}
%end
%end

%group AddToDiag
%hook YTAddToPlaylistController
- (void)loadWithModel:(id)m fromView:(id)v { NSLog(@"[TubeReplacer] add-to: loadWithModel %@", [m class]); %orig; }
- (void)handleModelAfterAuthChecks { NSLog(@"[TubeReplacer] add-to: auth ok, video=%@", [(id)self performSelector:@selector(videoID)]); %orig; }
- (void)makePlaylistsRequest:(id)r { NSLog(@"[TubeReplacer] add-to: playlists request"); %orig; }
- (void)setPlaylistAddToOptionRenderers:(NSArray *)a { NSLog(@"[TubeReplacer] add-to: %lu playlist option(s)", (unsigned long)[a count]); %orig; }
- (void)prepareAndShowSheetInRotatedView:(id)v { NSLog(@"[TubeReplacer] add-to: showing sheet"); %orig; }
%end
%end

%group SheetDiag
%hook GOOActionSheet
- (void)showGooActionSheetFromView_iPhone:(id)v {
    NSMutableString *st = [NSMutableString string];
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    for (NSNumber *a in [NSThread callStackReturnAddresses]) [st appendFormat:@"%lx ", (unsigned long)((intptr_t)[a unsignedLongValue] - slide)];
    id tgt = nil; @try { tgt = [self valueForKey:@"_target"]; } @catch (NSException *e) {}
    NSLog(@"[TubeReplacer] action sheet: delegate=%@ target=%@ frames(unslid)=%@", [(id)self performSelector:@selector(delegate)] ? NSStringFromClass([[(id)self performSelector:@selector(delegate)] class]) : @"nil", tgt ? NSStringFromClass([tgt class]) : @"nil", st);
    %orig;
}
%end
%end

// home Shorts shelf (15.30-17.x): in the tall-thumbnail layout the old story circle (reelThumbnail) still sits on each card
%group ShortsShelfLook
%hook YTReelShelfItemView
- (void)layoutSubviews {
    %orig;
    @try {
        UIView *tv = [self respondsToSelector:@selector(thumbnailView)] ? [self performSelector:@selector(thumbnailView)] : nil;
        UIView *circle = [self respondsToSelector:@selector(reelThumbnail)] ? [self performSelector:@selector(reelThumbnail)] : nil;
        if ([tv isKindOfClass:[UIView class]] && ![tv isHidden] && [circle isKindOfClass:[UIView class]] && circle != tv) [circle setHidden:YES];
        // the circle is the story ring's channel picture (the thumbnail's accessory view): hide any round view smaller than the card
        UIView *me = (UIView *)self;
        CGFloat cw = me.bounds.size.width;
        if ([circle respondsToSelector:@selector(accessoryView)]) { id acc = [circle performSelector:@selector(accessoryView)]; if ([acc isKindOfClass:[UIView class]]) [(UIView *)acc setHidden:YES]; }
        NSMutableArray *stack = [NSMutableArray arrayWithArray:me.subviews];
        int guard = 0;
        while ([stack count] && guard++ < 200) {
            UIView *v = [stack lastObject]; [stack removeLastObject];
            CGSize sz = v.bounds.size; CGFloat cr = v.layer.cornerRadius, mn = MIN(sz.width, sz.height);
            if (mn >= 16 && sz.width < cw * 0.8 && fabs(sz.width - sz.height) < 3 && ((cr > 0 && fabs(cr - mn / 2) < 3) || v.layer.mask || [NSStringFromClass([v class]) rangeOfString:@"Avatar"].location != NSNotFound)) { [v setHidden:YES]; continue; }
            [stack addObjectsFromArray:v.subviews];
        }
        static int dumped = 0;
        if (dumped < 2 && [tv isKindOfClass:[UIView class]] && ![tv isHidden]) {
            dumped++;
            NSMutableString *tree = [NSMutableString string];
            __block void (^walk)(UIView *, int) = nil;
            walk = ^(UIView *x, int dd) {
                if (dd > 4) return;
                for (UIView *c in [x subviews]) {
                    CGRect f = [c frame];
                    NSString *txt = [c respondsToSelector:@selector(text)] ? [[c performSelector:@selector(text)] description] : nil;
                    [tree appendFormat:@"\n%*s%@(%d,%d %dx%d%@)%@", dd * 2, "", NSStringFromClass([c class]), (int)f.origin.x, (int)f.origin.y, (int)f.size.width, (int)f.size.height, [c isHidden] ? @" hidden" : @"", txt ? [@" " stringByAppendingString:txt] : @""];
                    walk(c, dd + 1);
                }
            };
            walk((UIView *)self, 0);
            NSLog(@"[TubeReplacer] shorts shelf card views (circle %@):%@", circle ? NSStringFromClass([circle class]) : @"-", tree);
        }
    } @catch (NSException *e) {}
}
%end
%end
// autoplay off (outside a playlist): no countdown and no next video when one ends, whatever the page handed over earlier
%group AutoplayGate
%hook YTWatchPlaybackController
- (void)autonavController:(id)c didChangeAutoplayEnabled:(BOOL)on {
    %orig;
    gTRAutoplayOn = on ? 1 : 0; gTRAutoplayExplicit = YES;
    [[NSUserDefaults standardUserDefaults] setInteger:gTRAutoplayOn forKey:@"TRAutoplayOn"];
    NSLog(@"[TubeReplacer] autoplay switch -> %d", gTRAutoplayOn);
}
- (BOOL)shouldAutonavToNextVideo {
    if (gTRAutoplayOn == 0 && !gTRWatchInPlaylist) { NSLog(@"[TubeReplacer] autoplay off: staying on this video"); return NO; }
    return %orig;
}
%end
%hook YTMainAppVideoPlayerOverlayViewController
- (void)maybeAutonavEndScreenHandleVideoDidFinish {
    if (gTRAutoplayOn == 0 && !gTRWatchInPlaylist) return;
    %orig;
}
- (BOOL)shouldShowAutonavEndscreen {
    if (gTRAutoplayOn == 0 && !gTRWatchInPlaylist) return NO;
    return %orig;
}
%end
%end
// 12.x / 13.x: the Autoplay switch is YTSettings' autonavSettingsState; the countdown and the jump to the next video are
// YTAutonavEndscreenController / YTAutonavController. With the switch off (outside a playlist) neither runs.
@interface NSObject (TRAutonav13)
- (BOOL)isEndscreenReady;
- (BOOL)isBackground;
- (BOOL)countdownActive;
@end
static BOOL TRAutonavOff13(void) {
    if (gTRWatchInPlaylist) return NO;
    if (gTRAutonavSetting >= 1) return gTRAutonavSetting == 3; // autonav state: 1 on (default), 2 on (switched on), 3 off
    return gTRReqAutonav == 3 || gTRAutoplayOn == 0;
}
%group Autoplay13
%hook YTSettings
- (int)autonavSettingsState { int r = %orig; if (r != gTRAutonavSetting) NSLog(@"[TubeReplacer] autoplay setting (autonavSettingsState) = %d", r); gTRAutonavSetting = r; return r; }
- (void)setAutonavSettingsState:(int)st { %orig; gTRAutonavSetting = st; NSLog(@"[TubeReplacer] autoplay switch -> autonavSettingsState %d", st); }
%end
%hook YTAutonavEndscreenController
- (BOOL)isAutonavEnabled { return TRAutonavOff13() ? NO : %orig; }
- (BOOL)shouldShowEndscreen { if (TRAutonavOff13()) return NO; BOOL r = %orig; NSLog(@"[TubeReplacer] endscreen: shouldShowEndscreen=%d", r); return r; }
- (BOOL)shouldStartCountdown { if (TRAutonavOff13()) return NO; BOOL r = %orig; NSLog(@"[TubeReplacer] endscreen: shouldStartCountdown=%d", r); return r; }
- (void)videoDidFinish { NSLog(@"[TubeReplacer] endscreen: video finished"); %orig; }
- (void)showEndscreen { NSLog(@"[TubeReplacer] endscreen: shown"); %orig; }

- (void)playAutonav { if (TRAutonavOff13()) { NSLog(@"[TubeReplacer] autoplay off: no next video (endscreen)"); return; } %orig; }
- (void)playAutonavEndscreenCountdown { if (TRAutonavOff13()) return; %orig; }
%end
%hook YTAutonavController
- (void)playAutonav { if (TRAutonavOff13()) { NSLog(@"[TubeReplacer] autoplay off: no next video"); return; } NSLog(@"[TubeReplacer] autonav: playAutonav"); %orig; }
- (void)setAutoplayRenderer:(id)a playerOverlayAutoplayRenderer:(id)b { %orig; NSLog(@"[TubeReplacer] autonav: renderers autoplay=%d overlay=%d", a != nil, b != nil); }
- (void)playAutonavEndscreenCountdown { if (TRAutonavOff13()) return; %orig; }
- (void)startCountdown { if (TRAutonavOff13()) return; %orig; }
%end
%end
// the app's autoplay switch, so the watch page only hands it an autoplay video when autoplay is on
%group AutoplaySettings
%hook YTSettings
- (BOOL)isAutoplayEnabled { BOOL r = %orig; if (!gTRAutoplayExplicit) gTRAutoplayOn = r ? 1 : 0; return r; }
%end
%end
%group AutoplayEntity
%hook YTAutonavStateEntityModel
- (BOOL)isAutonavOn { BOOL r = %orig; if (!gTRAutoplayExplicit) gTRAutoplayOn = r ? 1 : 0; return r; }
%end
%end
%group AutoplayOverlay
%hook YTMainAppVideoPlayerOverlayViewController
- (BOOL)isAutoplayEnabled { BOOL r = %orig; if (!gTRAutoplayExplicit) gTRAutoplayOn = r ? 1 : 0; return r; }
- (void)didToggleAutoplay:(id)sender autonavSettingsState:(int)state {
    %orig;
    gTRAutoplayExplicit = NO; // read the new state from the app
    @try { if ([self respondsToSelector:@selector(isAutoplayEnabled)]) gTRAutoplayOn = ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(isAutoplayEnabled)) ? 1 : 0; } @catch (NSException *e) {}
    gTRAutoplayExplicit = YES;
    [[NSUserDefaults standardUserDefaults] setInteger:gTRAutoplayOn forKey:@"TRAutoplayOn"];
    NSLog(@"[TubeReplacer] autoplay switch -> %d (state %d)", gTRAutoplayOn, state);
}
%end
%end
// Shorts player errors: why the vertical player shows "Something went wrong"
%group ReelDiag
%hook YTReelPlayerViewController
- (void)showErrorViewWithError:(id)error errorType:(int)type {
    NSArray *st = [NSThread callStackSymbols];
    NSLog(@"[TubeReplacer] shorts error view: type=%d error=%@ stack=%@", type, error, [st subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)14, [st count]))]);
    %orig;
}
- (void)playbackController:(id)c didFailWithError:(id)error { NSLog(@"[TubeReplacer] shorts playback failed: %@", error); %orig; }
%end
%end
static void TRApplySwitchLook(id self);
%group SwitchLook
%hook YTSubscribeSwitchController
- (void)updateSubscribeSwitchContainerWithToggleButtonAnimated:(BOOL)animated { %orig; TRApplySwitchLook(self); }
%end
%end
%group SwitchLook15
%hook YTSubscribeSwitchController
- (void)updateSubscribeSwitchContainerWithNotificationButtonAnimated:(BOOL)animated { %orig; TRApplySwitchLook(self); }
%end
%end

// 17.33+ watch page: the action row drawn as pills (the real app gets them from server-side Elements templates the bridge cannot send).
// Our own drawing over the app's native buttons: each YTSlimVideoDetailsActionView becomes icon + label side by side on a rounded
// background, Like and Dislike share one pill with a divider, the row scrolls sideways.
// setters that only touch a label when the value changes: a label told its font / text again asks its superview for
// another layout pass, and doing that from layoutSubviews never settles (the channel page froze)
static void TRSetText(UILabel *l, NSString *t) { if (![[l text] isEqualToString:t ?: @""] && !(t == nil && [l text] == nil)) [l setText:t]; }
static void TRSetTextColor(UILabel *l, UIColor *c) { if (c && ![[l textColor] isEqual:c]) [l setTextColor:c]; }
static void TRSetFont(UILabel *l, UIFont *f) { if (f && ![[l font] isEqual:f]) [l setFont:f]; }
static void TRSetFrame(UIView *v, CGRect f) { if (!CGRectEqualToRect([v frame], f)) [v setFrame:f]; }
static void TRSetHidden(UIView *v, BOOL h) { if ([v isHidden] != h) [v setHidden:h]; }
static const NSInteger kTRPillTag = 0x7150;
static const CGFloat kTRPillH = 36.0, kTRPillPadX = 12.0, kTRPillIcon = 24.0, kTRPillGap = 6.0, kTRPillSpacing = 8.0;
static char kTRPillRole; // 0 plain, 1 left half (like), 2 right half (dislike)
static char kTRPillRowWidth;
static char kTRTeaserCtl;
static BOOL TRWantsPills(void) {
    static int c = -1;
    if (c < 0) {
        NSArray *p = [version() componentsSeparatedByString:@"."];
        int maj = [p count] ? [p[0] intValue] : 0, mn = [p count] > 1 ? [p[1] intValue] : 0;
        c = (maj > 17 || (maj == 17 && mn >= 33)) ? 1 : 0;
    }
    return c == 1;
}
static UIColor *TRPillTextColor(UIView *label) {
    UIColor *c = nil;
    @try {
        NSAttributedString *a = [label respondsToSelector:@selector(attributedText)] ? [(UILabel *)label attributedText] : nil;
        if ([a length]) c = [a attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL];
        if (!c && [label respondsToSelector:@selector(textColor)]) c = [(UILabel *)label textColor];
    } @catch (NSException *e) {}
    return c ?: [UIColor whiteColor];
}
static BOOL TRPillDark(UIColor *text) {
    CGFloat r = 1, g = 1, b = 1, a = 1, w = 1;
    if ([text getRed:&r green:&g blue:&b alpha:&a]) return (0.299 * r + 0.587 * g + 0.114 * b) > 0.5;
    if ([text getWhite:&w alpha:&a]) return w > 0.5;
    return YES;
}
static UIView *TRPillIconView(UIView *v) {
    UIView *b = nil;
    @try { b = [v valueForKey:@"_button"]; } @catch (NSException *e) {}
    if (![b isKindOfClass:[UIView class]] || [b isHidden] || ![b superview]) { b = nil; @try { b = [v valueForKey:@"_transferButton"]; } @catch (NSException *e) {} }
    return [b isKindOfClass:[UIView class]] && [b superview] ? b : nil;
}
static UIView *TRPillLabel(UIView *v) { // the app's own label (hidden by the collapsed 19.x layout, so only its text is used)
    UIView *l = nil;
    @try { l = [v valueForKey:@"_label"]; } @catch (NSException *e) {}
    return [l isKindOfClass:[UIView class]] ? l : nil;
}
static BOOL TRPillUsable(UIView *v) {
    id ev = nil;
    @try { ev = [v valueForKey:@"_elementView"]; } @catch (NSException *e) {}
    return !ev && ![v isHidden] && TRPillIconView(v);
}
static NSString *TRFSString(id fs) {
    if (!fs) return nil;
    if ([fs respondsToSelector:@selector(stringWithFormattingRemoved)]) return [fs performSelector:@selector(stringWithFormattingRemoved)];
    if ([fs respondsToSelector:@selector(simpleText)]) return [fs performSelector:@selector(simpleText)];
    return nil;
}
static id TRPerform(id o, NSString *sel) { SEL s = NSSelectorFromString(sel); return [o respondsToSelector:s] ? [o performSelector:s] : nil; }
static NSString *TRPillText(UIView *v) {
    // the text the button carries: the label's (it follows like / unlike), else the renderer's
    UIView *l = TRPillLabel(v);
    NSString *t = nil;
    if ([l respondsToSelector:@selector(attributedText)]) t = [[(UILabel *)l attributedText] string];
    if (![t length] && [l respondsToSelector:@selector(text)]) t = [(UILabel *)l text];
    if (![t length]) {
        id r = nil;
        @try { r = [v valueForKey:@"_supportedRenderer"]; } @catch (NSException *e) {}
        id tg = TRPerform(TRPerform(TRPerform(r, @"slimMetadataToggleButtonRenderer"), @"button"), @"toggleButtonRenderer");
        if (tg) {
            BOOL on = NO; @try { on = [[v valueForKey:@"_toggled"] boolValue]; } @catch (NSException *e) {}
            t = TRFSString(TRPerform(tg, on ? @"toggledText" : @"defaultText"));
        } else t = TRFSString(TRPerform(TRPerform(TRPerform(TRPerform(r, @"slimMetadataButtonRenderer"), @"button"), @"buttonRenderer"), @"text"));
    }
    if ([t isEqualToString:@"Dislike"] || [t isEqualToString:@"Like"]) t = nil; // icon only, like the app
    return t;
}
static UILabel *TRPillOwnLabel(UIView *v, BOOL create) {
    UILabel *l = (UILabel *)[v viewWithTag:kTRPillTag + 2];
    if (!l && create) {
        l = [[[UILabel alloc] init] autorelease];
        [l setTag:kTRPillTag + 2];
        [l setUserInteractionEnabled:NO];
        UIFont *f = [UIFont respondsToSelector:@selector(systemFontOfSize:weight:)] ? [UIFont systemFontOfSize:14 weight:UIFontWeightMedium] : [UIFont boldSystemFontOfSize:14];
        [l setFont:f];
        [v addSubview:l];
    }
    return l;
}
static CGFloat TRPillWidth(UIView *v, int role) {
    NSString *t = TRPillText(v);
    UILabel *l = TRPillOwnLabel(v, YES);
    TRSetText((UILabel *)l, t);
    CGFloat lw = [t length] ? ceil([l sizeThatFits:CGSizeMake(400, kTRPillH)].width) : 0;
    return kTRPillPadX + kTRPillIcon + (lw > 0 ? kTRPillGap + lw : 0) + kTRPillPadX;
}


static UIImage *TRIconImage(int type, UIColor *c) {
    Class ic = NSClassFromString(@"YTIIcon");
    if (!ic || type <= 0) return nil;
    id i = [[[ic alloc] init] autorelease];
    if (![i respondsToSelector:@selector(setIconType:)]) return nil;
    ((void (*)(id, SEL, int))objc_msgSend)(i, @selector(setIconType:), type);
    UIImage *img = nil;
    if ([i respondsToSelector:@selector(iconImageWithColor:)]) img = [i performSelector:@selector(iconImageWithColor:) withObject:c];
    return img;
}
static int TRPillSubscribeContext(UIView *sw) { // 1 watch owner row, 2 channel header, 0 elsewhere
    if (!TRWantsPills()) return 0;
    Class o = NSClassFromString(@"YTSlimVideoOwnerView"), h = NSClassFromString(@"YTC4TabbedHeaderView");
    int depth = 0;
    for (UIView *v = [sw superview]; v && depth < 8; v = [v superview], depth++) {
        if (o && [v isKindOfClass:o]) return 1;
        if (h && [v isKindOfClass:h]) return 2;
        // search results, a channel's Channels tab, subscription lists
        NSString *cn = NSStringFromClass([v class]);
        if ([cn hasSuffix:@"ChannelCell"] || [cn rangeOfString:@"ChannelListItem"].location != NSNotFound) return 1;
    }
    return 0;
}
static BOOL TRPillSubscribed(UIView *sw) {
    long long st = 0;
    @try { st = [[sw valueForKey:@"_subscribeState"] longLongValue]; } @catch (NSException *e) {}
    return st == 1 || st == 4;
}
static CGFloat TRPillSubscribeTextWidth(void) {
    UIFont *f = [UIFont respondsToSelector:@selector(systemFontOfSize:weight:)] ? [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold] : [UIFont boldSystemFontOfSize:14];
    return ceil([@"Subscribe" sizeWithAttributes:@{ NSFontAttributeName: f }].width);
}
static void TRPillSubscribe(UIView *sw) {
    int ctx = TRPillSubscribeContext(sw);
    UIView *mine = [sw viewWithTag:kTRPillTag + 10];
    if (!ctx) { [mine removeFromSuperview]; return; }
    @try {
        BOOL subd = TRPillSubscribed(sw);
        UIView *bgIV = [sw valueForKey:@"_backgroundImageView"], *status = [sw valueForKey:@"_statusLabel"];
        TRSetHidden((UIView *)bgIV, YES);
        TRSetHidden((UIView *)status, YES);
        // page colours: the owner's / title text colour tells dark from light
        UIColor *text = nil;
        for (UIView *v = [sw superview]; v && !text; v = [v superview]) {
            id tl = nil; @try { tl = [v valueForKey:@"_titleLabel"]; } @catch (NSException *e) {}
            if ([tl isKindOfClass:[UIView class]]) text = TRPillTextColor(tl);
        }
        BOOL dark = TRPillDark(text ?: [UIColor whiteColor]);
        UIColor *fg = subd ? (dark ? [UIColor whiteColor] : [UIColor blackColor]) : (dark ? [UIColor blackColor] : [UIColor whiteColor]);
        UIColor *bg = subd ? (dark ? [UIColor colorWithWhite:1 alpha:0.1] : [UIColor colorWithWhite:0 alpha:0.05]) : (dark ? [UIColor whiteColor] : [UIColor colorWithWhite:0.06 alpha:1]);
        if (!mine) {
            mine = [[[UIView alloc] init] autorelease];
            [mine setTag:kTRPillTag + 10];
            [mine setUserInteractionEnabled:NO];
            [sw insertSubview:mine atIndex:0];
            UIImageView *bell = [[[UIImageView alloc] init] autorelease]; [bell setTag:1]; [bell setContentMode:UIViewContentModeScaleAspectFit]; [mine addSubview:bell];
            UIImageView *chev = [[[UIImageView alloc] init] autorelease]; [chev setTag:2]; [chev setContentMode:UIViewContentModeScaleAspectFit]; [mine addSubview:chev];
            UILabel *l = [[[UILabel alloc] init] autorelease]; [l setTag:3];
            [l setFont:[UIFont respondsToSelector:@selector(systemFontOfSize:weight:)] ? [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold] : [UIFont boldSystemFontOfSize:14]];
            [mine addSubview:l];
        }
        CGRect b = [sw bounds];
        TRSetFrame((UIView *)mine, b);
        // the press highlight (ink) follows the pill
        if ([[sw layer] cornerRadius] != MIN(b.size.height, kTRPillH) / 2) [[sw layer] setCornerRadius:MIN(b.size.height, kTRPillH) / 2];
        if (![[sw layer] masksToBounds]) [[sw layer] setMasksToBounds:YES];
        [mine setBackgroundColor:bg];
        [[mine layer] setCornerRadius:MIN(b.size.height, kTRPillH) / 2];
        [sw setBackgroundColor:[UIColor clearColor]];
        UIImageView *bell = (UIImageView *)[mine viewWithTag:1], *chev = (UIImageView *)[mine viewWithTag:2];
        UILabel *l = (UILabel *)[mine viewWithTag:3];
        TRSetTextColor((UILabel *)l, fg);
        if (!subd) {
            TRSetHidden((UIView *)bell, YES); TRSetHidden((UIView *)chev, YES);
            TRSetText((UILabel *)l, @"Subscribe");
            [l sizeToFit];
            [l setCenter:CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b))];
            TRSetHidden((UIView *)l, NO);
        } else {
            [bell setImage:[TRIconImage(TRIconNamed(@[@"TAB_ACTIVITY", @"NOTIFICATIONS"], 355, @"bell"), fg) imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
            [chev setImage:[TRIconImage(TRIconNamed(@[@"EXPAND_MORE", @"CHEVRON_DOWN", @"ARROW_DROP_DOWN"], 0, @"chevron"), fg) imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
            [bell setTintColor:fg]; [chev setTintColor:fg];
            TRSetHidden((UIView *)bell, NO); TRSetHidden((UIView *)chev, ![chev image]);
            CGFloat midY = CGRectGetMidY(b);
            if (ctx == 2) {
                // channel header: full width, "🔔 Subscribed ⌄" centred
                TRSetText((UILabel *)l, @"Subscribed"); [l sizeToFit]; TRSetHidden((UIView *)l, NO);
                CGFloat w = 20 + 6 + l.bounds.size.width + 4 + 18, x = floor(CGRectGetMidX(b) - w / 2);
                TRSetFrame((UIView *)bell, CGRectMake(x, midY - 10, 20, 20));
                [l setCenter:CGPointMake(x + 26 + l.bounds.size.width / 2, midY)];
                TRSetFrame((UIView *)chev, CGRectMake(x + 26 + l.bounds.size.width + 4, midY - 9, 18, 18));
            } else {
                TRSetHidden((UIView *)l, YES);
                TRSetFrame((UIView *)bell, CGRectMake(14, midY - 11, 22, 22));
                TRSetFrame((UIView *)chev, CGRectMake(b.size.width - 14 - 18, midY - 9, 18, 18));
            }
        }
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] subscribe pill: %@", e); }
}

// a safety valve for our layout hooks: a view laid out over and over (a layout loop) stops getting our layout, so the app
// keeps running with the stock look instead of freezing
static char kTRLayoutCount;
static BOOL TRLayoutRunaway(UIView *v, NSString *what) {
    NSArray *st = objc_getAssociatedObject(v, &kTRLayoutCount);
    double now = CFAbsoluteTimeGetCurrent();
    double t0 = [st count] == 2 ? [st[0] doubleValue] : now; int n = [st count] == 2 ? [st[1] intValue] : 0;
    if (n < 0) return YES;
    if (now - t0 > 1.0) { t0 = now; n = 0; }
    n++;
    if (n > 400) { NSLog(@"[TubeReplacer] %@: layout loop, using the app's own layout", what); n = -1; }
    objc_setAssociatedObject(v, &kTRLayoutCount, @[@(t0), @(n)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return n < 0;
}
static UIView *TRIvarView(id o, NSString *k) {
    id v = nil; @try { v = [o valueForKey:k]; } @catch (NSException *e) {}
    return [v isKindOfClass:[UIView class]] ? v : nil;
}
static BOOL TRVisible(UIView *v) { return v && ![v isHidden] && [v alpha] > 0.01 && [v superview]; }
static NSString *TRLabelText(UIView *l) {
    NSString *t = nil;
    if ([l respondsToSelector:@selector(attributedText)]) t = [[(UILabel *)l attributedText] string];
    if (![t length] && [l respondsToSelector:@selector(text)]) t = [(UILabel *)l text];
    return t;
}
// the phone header hides some of its labels (subscribers, description); show the ones that have text
static BOOL TRShowIfText(UIView *l, UIView *hv, BOOL apply) {
    if (!l || ![TRLabelText(l) length]) return NO;
    if (apply) {
        if (![l superview]) [hv addSubview:l];
        TRSetHidden(l, NO);
        if ([l alpha] < 1) [l setAlpha:1];
    }
    return YES;
}
// lays the header out (apply) or only measures it; returns the height, 0 when it cannot
static CGFloat TRC4Layout(UIView *hv, CGFloat W, BOOL apply) {
    if (W < 200) return 0;
    @try {
        UIView *banner = TRIvarView(hv, @"_bannerImageView"), *avatar = TRIvarView(hv, @"_avatarImageView"), *title = TRIvarView(hv, @"_titleLabel");
        UIView *handle = TRIvarView(hv, @"_handleLabel"), *subs = TRIvarView(hv, @"_subscriberCountLabel"), *desc = TRIvarView(hv, @"_descriptionLabel");
        UIView *sw = TRIvarView(hv, @"_subscribeSwitch"), *sep = TRIvarView(hv, @"_descriptionSeparator"), *ring = TRIvarView(hv, @"_channelReelAvatarButton") ?: TRIvarView(hv, @"_reelAvatarButton");
        UIView *badge = TRIvarView(hv, @"_verifiedChannelBadgeView");
        NSArray *links = nil; @try { links = [hv valueForKey:@"_primaryLinkLabels"]; } @catch (NSException *e) {}
        if (!title || !avatar) return 0;
        BOOL hasBanner = NO; @try { hasBanner = [[hv valueForKey:@"_hasBannerImage"] boolValue]; } @catch (NSException *e) {}
        const CGFloat P = 16, AV = 72;
        CGFloat y = 0;
        if (hasBanner && banner) {
            CGFloat bw = W - 2 * P, bh = floor(bw / 3.8);
            if (apply) { TRSetFrame((UIView *)banner, CGRectMake(P, 8, bw, bh)); [banner setClipsToBounds:YES]; [[banner layer] setCornerRadius:12]; TRSetHidden((UIView *)banner, NO); }
            y = 8 + bh + 16;
        } else {
            if (apply) TRSetHidden((UIView *)banner, YES);
            y = 12;
        }
        CGFloat tx = P + AV + 16, tw = W - tx - P;
        if (apply) {
            TRSetFrame((UIView *)avatar, CGRectMake(P, y, AV, AV));
            [avatar setClipsToBounds:YES]; [[avatar layer] setCornerRadius:AV / 2];
            if (ring) TRSetFrame((UIView *)ring, CGRectInset([avatar frame], -4, -4));
            if ([title respondsToSelector:@selector(setFont:)])
                TRSetFont((UILabel *)title, [UIFont respondsToSelector:@selector(systemFontOfSize:weight:)] ? [UIFont systemFontOfSize:24 weight:UIFontWeightBold] : [UIFont boldSystemFontOfSize:24]);
            if ([title respondsToSelector:@selector(setNumberOfLines:)] && [(UILabel *)title numberOfLines] != 1) [(UILabel *)title setNumberOfLines:1];
        }
        CGFloat ty = y + 2;
        CGSize ts = [title sizeThatFits:CGSizeMake(tw, 40)];
        if (apply) {
            CGFloat bwid = TRVisible(badge) ? [badge bounds].size.width + 4 : 0;
            CGFloat w = MIN(ceil(ts.width), tw - bwid);
            TRSetFrame((UIView *)title, CGRectMake(tx, ty, w, ceil(ts.height)));
            if (TRVisible(badge)) [badge setCenter:CGPointMake(tx + w + 4 + [badge bounds].size.width / 2, ty + ceil(ts.height) / 2)];
        }
        ty += ceil(ts.height) + 2;
        for (UIView *l in @[handle ?: [NSNull null], subs ?: [NSNull null]]) {
            if (![l isKindOfClass:[UIView class]] || !TRShowIfText(l, hv, apply)) continue;
            CGSize ls = [l sizeThatFits:CGSizeMake(tw, 40)];
            if (apply) TRSetFrame((UIView *)l, CGRectMake(tx, ty, MIN(tw, ceil(ls.width)), ceil(ls.height)));
            ty += ceil(ls.height) + 2;
        }
        y = MAX(y + AV, ty) + 12;
        if (TRShowIfText(desc, hv, apply)) {
            if (apply && [desc respondsToSelector:@selector(setNumberOfLines:)] && [(UILabel *)desc numberOfLines] != 1) [(UILabel *)desc setNumberOfLines:1];
            CGSize ds = [desc sizeThatFits:CGSizeMake(W - 2 * P, 40)];
            CGFloat dh = MIN(ceil(ds.height), 22);
            if (apply) TRSetFrame((UIView *)desc, CGRectMake(P, y, W - 2 * P, dh));
            y += dh + 6;
        }
        if (apply) TRSetHidden((UIView *)sep, YES);
        for (UIView *l in ([links isKindOfClass:[NSArray class]] ? links : @[])) {
            if (![l isKindOfClass:[UIView class]] || !TRVisible(l)) continue;
            CGSize ls = [l sizeThatFits:CGSizeMake(W - 2 * P, 40)];
            if (apply) TRSetFrame((UIView *)l, CGRectMake(P, y, MIN(W - 2 * P, ceil(ls.width)), ceil(ls.height)));
            y += ceil(ls.height) + 4;
            break; // one links line ("site and N more links")
        }
        if (apply) for (NSUInteger i = 1; i < [links count]; i++) if ([links[i] isKindOfClass:[UIView class]]) [links[i] setHidden:YES];
        y += 8;
        if (TRVisible(sw)) {
            if (apply) TRSetFrame((UIView *)sw, CGRectMake(P, y, W - 2 * P, kTRPillH));
            for (NSString *k in @[@"_notificationMultiToggleButton", @"_notificationToggleButton"]) {
                UIView *b = TRIvarView(hv, k);
                if (apply && b && TRPillSubscribed(sw) && TRIvarView(hv, @"_notificationMultiToggleButton")) TRSetHidden((UIView *)b, YES);
            }
            y += kTRPillH + 12;
        }
        // Join / channel buttons: one row under it
        NSMutableArray *row = [NSMutableArray array];
        UIView *sp = TRIvarView(hv, @"_sponsorButton"); if (TRVisible(sp)) [row addObject:sp];
        NSArray *nb = nil; @try { nb = [hv valueForKey:@"_channelNavigationButtons"]; } @catch (NSException *e) {}
        for (UIView *b in ([nb isKindOfClass:[NSArray class]] ? nb : @[])) if ([b isKindOfClass:[UIView class]] && TRVisible(b)) [row addObject:b];
        if ([row count]) {
            CGFloat x = P, rh = 0;
            for (UIView *b in row) {
                CGSize bs = [b sizeThatFits:CGSizeMake(W - 2 * P, kTRPillH)];
                CGFloat bw = MIN(MAX(ceil(bs.width), 60), W - 2 * P), bh = MAX(ceil(bs.height), 32);
                if (x + bw > W - P) { x = P; y += rh + 8; rh = 0; }
                if (apply) TRSetFrame((UIView *)b, CGRectMake(x, y, bw, bh));
                x += bw + 8; rh = MAX(rh, bh);
            }
            y += rh + 12;
        }
        return ceil(y);
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] channel header: %@", e); }
    return 0;
}

static BOOL TRChanChipReload(id cmd, id view) {
    @try {
        NSData *d = [cmd respondsToSelector:@selector(data)] ? [cmd performSelector:@selector(data)] : nil;
        if (![d length]) return NO;
        NSString *tok = nil;
        @synchronized ([NSProcessInfo processInfo]) {
            for (NSString *t in gTRChanChipLists) {
                NSData *td = [t dataUsingEncoding:NSUTF8StringEncoding];
                if ([td length] && [d rangeOfData:td options:0 range:NSMakeRange(0, [d length])].location != NSNotFound) { tok = [[t retain] autorelease]; break; }
            }
        }
        if (!tok) return NO;
        Class rc = NSClassFromString(@"YTIReloadContinuationData");
        id rcd = [[[rc alloc] init] autorelease];
        if (![rcd respondsToSelector:@selector(setContinuation:)]) return NO;
        [rcd performSelector:@selector(setContinuation:) withObject:tok];
        Class slc = NSClassFromString(@"YTSectionListViewController");
        for (UIResponder *r = [view isKindOfClass:[UIResponder class]] ? view : nil; r; r = [r nextResponder]) {
            if ((slc && [r isKindOfClass:slc]) && [r respondsToSelector:@selector(reloadWithContinuation:)]) {
                NSLog(@"[TubeReplacer] channel sort chip: reloading %@", NSStringFromClass([r class]));
                [r performSelector:@selector(reloadWithContinuation:) withObject:rcd];
                return YES;
            }
        }
        NSLog(@"[TubeReplacer] channel sort chip: no section list found from %@", NSStringFromClass([view class]));
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] channel sort chip: %@", e); }
    return NO;
}

// Channel sort chips sit in a chip cloud section of the tab's list; a sectionReloadCommand from there reaches no one (only the
// list *header* controller handles reloads, and channel tabs draw no header). Reload the tab's list ourselves with the chip's token.

// The 16.x - 17.32 watch page comments teaser (our commentsHeaderRenderer marked "tr-comments-teaser"): the look of the old app
// (small picture, rounded "Add a comment..." box, the ⌃⌄ mark after the count) and a tap anywhere opens the comments panel.
static BOOL TRIsCommentsTeaser(id entry) {
    @try { return [entry respondsToSelector:@selector(sectionIdentifier)] && [[entry performSelector:@selector(sectionIdentifier)] isEqual:@"tr-comments-teaser"]; } @catch (NSException *e) {}
    return NO;
}
static void TROpenCommentsPanel(UIView *from, id responder) {
    @try {
        TRStats *st = [[[TRStats alloc] init] autorelease];
        NSMutableData *b = [NSMutableData data];
        Class cc = NSClassFromString(@"YTICommand");
        NSString *pid = gTRCommentsPanelID ?: @"engagement-panel-comments-section";
        NSDictionary *panelJ = nil;
        @synchronized ([NSProcessInfo processInfo]) { panelJ = [[gTRCommentsPanelJSON retain] autorelease]; }
        if (majorVersion() >= 15 && majorVersion() <= 19 && panelJ) {
            // 16.x: -[YTEngagementPanelMultipleStacksContainerViewController handleShowEngagementPanelCommand:exitFullscreen:] builds a panel
            // it has not opened yet only from the command's own engagementPanel (it returns NO without one)
            TREncodeMessage(@{ @"showEngagementPanelEndpoint": @{ @"panelIdentifier": pid, @"engagementPanel": @{ @"engagementPanelSectionListRenderer": panelJ } } }, cc, b, st, 0);
            NSLog(@"[TubeReplacer] comments teaser: the show command carries the panel (%lu bytes)", (unsigned long)[b length]);
        } else
        TREncodeMessage(@{ @"showEngagementPanelEndpoint": @{ @"panelIdentifier": pid } }, cc, b, st, 0);
        // with the app's global extension registry: parsed without one, the showEngagementPanelEndpoint extension stays an unknown
        // field and 16.45 sees a command with no panel id and no panel (handleShowEngagementPanelCommand: answers NO)
        Class greg = NSClassFromString(@"GoogleGlobalExtensionRegistry");
        id reg = [greg respondsToSelector:@selector(extensionRegistry)] ? [greg performSelector:@selector(extensionRegistry)] : nil;
        id (^parseCmd)(NSData *) = ^id(NSData *d) {
            if (reg && [cc respondsToSelector:@selector(parseFromData:extensionRegistry:error:)])
                return ((id (*)(id, SEL, id, id, NSError **))objc_msgSend)(cc, @selector(parseFromData:extensionRegistry:error:), d, reg, NULL);
            return ((id (*)(id, SEL, id, NSError **))objc_msgSend)(cc, @selector(parseFromData:error:), d, NULL);
        };
        id cmd = parseCmd(b);
        NSLog(@"[TubeReplacer] comments teaser: command parsed %@ the global registry", reg ? @"with" : @"without");
        if (!cmd) return;
        // straight to the watch page's panel container (the responder event reached no one on 17.15)
        Class pc = NSClassFromString(@"YTEngagementPanelMultipleStacksContainerViewController");
        Class wc = NSClassFromString(@"YTWatchViewController");
        __block UIViewController *found = nil;
        __block void (^walk)(UIViewController *, int);
        walk = ^(UIViewController *vc, int d) {
            if (!vc || found || d > 30) return;
            // the watch page's own container (there can be others)
            if (wc && [vc isKindOfClass:wc]) { id c = nil; @try { c = [vc valueForKey:@"_engagementPanelContainerController"]; } @catch (NSException *e) {} if (c) { found = c; return; } }
            if (pc && [vc isKindOfClass:pc] && !found) { found = vc; }
            for (UIViewController *c in [vc childViewControllers]) walk(c, d + 1);
            if ([vc presentedViewController]) walk([vc presentedViewController], d + 1);
        };
        for (UIWindow *w in [[UIApplication sharedApplication] windows]) walk([w rootViewController], 0);
        walk = nil;
        if (found && [found respondsToSelector:@selector(handleShowEngagementPanelCommand:)]) {
            BOOL has = [found respondsToSelector:@selector(hasEngagementPanelWithPanelIdentifier:)] ? ((BOOL (*)(id, SEL, id))objc_msgSend)(found, @selector(hasEngagementPanelWithPanelIdentifier:), pid) : NO;
            if (!has) for (NSString *t in @[@"engagement-panel-structured-description", @"engagement-panel-comments-section", @"engagement-panel-searchable-transcript"])
                NSLog(@"[TubeReplacer] comments teaser: container has %@ = %d", t, ((BOOL (*)(id, SEL, id))objc_msgSend)(found, @selector(hasEngagementPanelWithPanelIdentifier:), t));
            // which panels it knows (keyed by panel identifier objects)
            @try {
                NSDictionary *mp = [found valueForKey:@"_engagementPanelRendererMap"];
                NSMutableArray *ks = [NSMutableArray array];
                id hit = nil;
                for (id k in mp) {
                    NSString *ks1 = [k respondsToSelector:@selector(identifierString)] ? [k performSelector:@selector(identifierString)] : [k description];
                    [ks addObject:ks1 ?: @"?"];
                    if (!hit && [ks1 hasPrefix:@"engagement-panel-comments"]) hit = ks1;
                }
                NSLog(@"[TubeReplacer] comments teaser: container knows %@", ks);
                if (hit && ![hit isEqual:pid]) {
                    b = [NSMutableData data];
                    if (majorVersion() >= 15 && majorVersion() <= 19 && panelJ) TREncodeMessage(@{ @"showEngagementPanelEndpoint": @{ @"panelIdentifier": hit, @"engagementPanel": @{ @"engagementPanelSectionListRenderer": panelJ } } }, cc, b, st, 0); else
                    TREncodeMessage(@{ @"showEngagementPanelEndpoint": @{ @"panelIdentifier": hit } }, cc, b, st, 0);
                    cmd = parseCmd(b);
                }
            } @catch (NSException *e) {}
            BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(found, @selector(handleShowEngagementPanelCommand:), cmd);
            NSLog(@"[TubeReplacer] comments teaser: panel container %@ has comments panel=%d shown=%d", NSStringFromClass([found class]), has, ok);
            if (ok) return;
        } else NSLog(@"[TubeReplacer] comments teaser: no panel container found");
        Class ev = NSClassFromString(@"YTCommandResponderEvent");
        if (!ev) return;
        id e = ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(ev, @selector(eventWithCommand:fromView:displayTitle:firstResponder:), cmd, from, nil, responder);
        [e performSelector:@selector(send)];
        NSLog(@"[TubeReplacer] comments teaser: opening the comments panel");
    } @catch (NSException *x) { NSLog(@"[TubeReplacer] comments teaser: %@", x); }
}
// send the app a navigation command (browseEndpoint) as if a link was tapped in `from`
static void TRSendBrowseCommand(NSString *browseId, UIView *from, id responder) {
    @try {
        TRStats *st = [[[TRStats alloc] init] autorelease];
        NSMutableData *b = [NSMutableData data];
        Class cc = NSClassFromString(@"YTICommand");
        TREncodeMessage(@{ @"browseEndpoint": @{ @"browseId": browseId } }, cc, b, st, 0);
        Class greg = NSClassFromString(@"GoogleGlobalExtensionRegistry");
        id reg = [greg respondsToSelector:@selector(extensionRegistry)] ? [greg performSelector:@selector(extensionRegistry)] : nil;
        id cmd = reg ? ((id (*)(id, SEL, id, id, NSError **))objc_msgSend)(cc, @selector(parseFromData:extensionRegistry:error:), b, reg, NULL)
                     : ((id (*)(id, SEL, id, NSError **))objc_msgSend)(cc, @selector(parseFromData:error:), b, NULL);
        Class ev = NSClassFromString(@"YTCommandResponderEvent");
        if (!cmd || !ev) return;
        id e = ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(ev, @selector(eventWithCommand:fromView:displayTitle:firstResponder:), cmd, from, nil, responder);
        [e performSelector:@selector(send)];
    } @catch (NSException *x) { NSLog(@"[TubeReplacer] browse command %@: %@", browseId, x); }
}

// iPad 16.x home grid: the real app's cards have the channel picture left of the title. 16.45's grid card (YTGridVideoView) only
// draws it in its wide "expanded" layout (cells over 492 pt), so it is added to the regular layout here: a round picture at
// the title's left, the title and the line under it moved over to make room
static const char kTRLiveDotKey = 0;
static const char kTRLiveRingKey = 0;
// live channels: a red ring around the picture (the app's own "live" status draws a red dot instead)
static void TRPaintLiveDot(UIView *av) {
    @try {
        BOOL live = [objc_getAssociatedObject(av, &kTRLiveDotKey) boolValue];
        CAShapeLayer *ring = objc_getAssociatedObject(av, &kTRLiveRingKey);
        Ivar ii = class_getInstanceVariable([av class], "_avatarImageView");
        UIView *img = ii ? object_getIvar(av, ii) : nil;
        if (!live || ![img isKindOfClass:[UIView class]]) { ring.hidden = YES; return; }
        if (!ring) {
            ring = [CAShapeLayer layer];
            ring.fillColor = [UIColor clearColor].CGColor;
            ring.strokeColor = [UIColor colorWithRed:0.9 green:0.13 blue:0.13 alpha:1].CGColor;
            ring.lineWidth = 2;
            [av.layer addSublayer:ring];
            objc_setAssociatedObject(av, &kTRLiveRingKey, ring, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        CGRect f = [img convertRect:img.bounds toView:av];
        CGRect rr = CGRectInset(f, -2.5, -2.5);
        ring.frame = av.bounds;
        ring.path = [UIBezierPath bezierPathWithOvalInRect:rr].CGPath;
        ring.hidden = NO;
        Ivar si = class_getInstanceVariable([av class], "_statusView");
        UIView *dot = si ? object_getIvar(av, si) : nil;
        if ([dot isKindOfClass:[UIView class]]) dot.hidden = YES;
    } @catch (NSException *e) {}
}
%group SubStripLive
%hook YTChannelListSubMenuAvatarViewController
- (void)loadWithModel:(id)model {
    %orig;
    @try {
        NSString *cid = nil;
        id ep = [model respondsToSelector:@selector(navigationEndpoint)] ? [model performSelector:@selector(navigationEndpoint)] : nil;
        id be = [ep respondsToSelector:@selector(browseEndpoint)] ? [ep performSelector:@selector(browseEndpoint)] : nil;
        if ([be respondsToSelector:@selector(browseId)]) cid = [be performSelector:@selector(browseId)];
        BOOL live; @synchronized (TRLiveStripCids()) { live = [cid length] && [TRLiveStripCids() containsObject:cid]; }
        UIView *v = [(UIViewController *)self view];
        if (v) { objc_setAssociatedObject(v, &kTRLiveDotKey, @(live), OBJC_ASSOCIATION_RETAIN_NONATOMIC); TRPaintLiveDot(v); [v setNeedsLayout]; }
    } @catch (NSException *e) {}
}
%end
%hook YTChannelListSubMenuAvatarView
- (void)layoutSubviews { %orig; TRPaintLiveDot((UIView *)self); }
- (void)setStatus:(int)st { %orig; TRPaintLiveDot((UIView *)self); }
- (void)pageStyleDidChange:(NSInteger)st { %orig; TRPaintLiveDot((UIView *)self); }
%end
%end
// 13.x iPad: the app opens Library in its split view (a list on the left, the chosen page on the right) and only Library:
// open Subscriptions the same way (channel list left, "All channels" feed right), as the 13.x iPad app once did
static NSString *gTRSplitAsLibrary = nil;
%group SubsSplit13
%hook YTIBrowseRequest
+ (id)browseIDForLibraryTab { return gTRSplitAsLibrary ?: %orig; }
%end
%hook YTAppInnerTubeControllerFactory
- (id)controllerForNavigationEndpoint:(id)ep parentResponder:(id)pr {
    NSString *bid = nil, *params = nil;
    @try {
        id be = [ep respondsToSelector:@selector(browseEndpoint)] ? [ep performSelector:@selector(browseEndpoint)] : nil;
        if ([be respondsToSelector:@selector(browseId)]) bid = [be performSelector:@selector(browseId)];
        if ([be respondsToSelector:@selector(params)]) params = [be performSelector:@selector(params)];
    } @catch (NSException *e) {}
    BOOL subs = [bid isEqualToString:@"FEsubscriptions"] && ![params length];
    BOOL split = subs; // 13.14 builds the split whenever it is an iPad and signed in (any orientation)
    if (split) gTRSplitAsLibrary = @"FEsubscriptions";
    id r = nil;
    @try { r = %orig; } @finally { if (split) gTRSplitAsLibrary = nil; }
    if (subs) {
        gTRSubsSplitLive = split && [r isKindOfClass:NSClassFromString(@"YTWrapperSplitViewController")];
        NSLog(@"[TubeReplacer] 13.x iPad subscriptions: %@ (%@)", NSStringFromClass([r class]), gTRSubsSplitLive ? @"split: channel list left" : @"no split: the normal page");
    }
    return r;
}
%end
// the channel rows of the left list: compact (smaller pictures and rows), the number of new videos on the right,
// and the "All channels" total inside its grey circle
%hook YTChannelListItemCell
// +thumbnailSize returns a float ("f8@0:4" on 13.14 and 13.37), the side of the square picture. 2.0.577 - 2.0.581 declared it as CGSize:
// on armv7 that makes the hook write an 8-byte struct through r0 (the class itself), which corrupted YTChannelListItemCell and crashed
+ (CGFloat)thumbnailSize { CGFloat z = %orig; return (!TRSubsSafeMode() && z > 44) ? 40 : z; }
+ (CGSize)cellSizeForEntry:(id)entry size:(CGSize)size { CGSize z = %orig; if (!TRSubsSafeMode() && z.height > 60) z.height = 56; return z; }
- (void)layoutSubviews {
    %orig;
    if (TRSubsSafeMode()) return;
    @try {
        UIView *me = (UIView *)self;
        id entry = [self respondsToSelector:@selector(entry)] ? [self performSelector:@selector(entry)] : nil;
        Ivar ti = class_getInstanceVariable([me class], "_thumbnailImageView"), ai = class_getInstanceVariable([me class], "_activityLabel"),
             ui = class_getInstanceVariable([me class], "_unreadIndicatorView"), li = class_getInstanceVariable([me class], "_titleLabel");
        UIView *thumb = ti ? object_getIvar(me, ti) : nil, *label = ai ? object_getIvar(me, ai) : nil, *dot = ui ? object_getIvar(me, ui) : nil, *title = li ? object_getIvar(me, li) : nil;
        if (!entry || !thumb || !label || ![entry isKindOfClass:NSClassFromString(@"YTIChannelListItemRenderer")]) return;
        if (![thumb isKindOfClass:[UIView class]] || ![label isKindOfClass:[UIView class]] || (dot && ![dot isKindOfClass:[UIView class]]) || (title && ![title isKindOfClass:[UIView class]])) return;
        CGFloat h = me.bounds.size.height, w = me.bounds.size.width;
        // the picture: 40pt, centred in the row; the title right after it
        CGFloat side = MIN(40, h - 12);
        thumb.frame = CGRectMake(MAX(thumb.frame.origin.x, 12), floor((h - side) / 2), side, side);
        thumb.layer.cornerRadius = side / 2; thumb.clipsToBounds = YES;
        NSString *count = nil;
        if ([entry respondsToSelector:@selector(hasActivityCount)] && [[entry valueForKey:@"hasActivityCount"] boolValue])
            count = TRFSString([entry valueForKey:@"activityCount"]);
        NSString *name = [entry respondsToSelector:@selector(title)] ? TRFSString([entry valueForKey:@"title"]) : nil;
        BOOL isAll = [name isEqualToString:@"All channels"];
        if (isAll) count = gTRSubsAllTotal;
        if (title) {
            CGFloat tx = CGRectGetMaxX(thumb.frame) + 16;
            CGRect f = title.frame; f.origin.x = tx; f.size.width = MAX(40, w - tx - 64); f.origin.y = floor((h - f.size.height) / 2);
            title.frame = f;
        }
        static const char kAllCountKey = 0;
        UILabel *allLbl = objc_getAssociatedObject(me, &kAllCountKey);
        if (isAll) { // the total in the circle (our own label: the row carries no count field), nothing when there is nothing new
            thumb.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.35];
            label.hidden = YES;
            if (!allLbl) {
                allLbl = [[[UILabel alloc] initWithFrame:CGRectZero] autorelease];
                allLbl.textAlignment = NSTextAlignmentCenter; allLbl.backgroundColor = [UIColor clearColor];
                allLbl.font = [UIFont boldSystemFontOfSize:15]; allLbl.adjustsFontSizeToFitWidth = YES;
                [me addSubview:allLbl];
                objc_setAssociatedObject(me, &kAllCountKey, allLbl, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            allLbl.textColor = title && [title respondsToSelector:@selector(textColor)] && [(UILabel *)title textColor] ? [(UILabel *)title textColor] : [UIColor whiteColor];
            allLbl.text = count; allLbl.hidden = ![count length];
            allLbl.frame = CGRectInset(thumb.frame, 3, 3);
            [me bringSubviewToFront:allLbl];
            if (dot) dot.hidden = YES;
        } else if ([count length]) { // the count on the right, no dot
            allLbl.hidden = YES;
            label.hidden = NO; label.alpha = 1;
            [label sizeToFit];
            CGSize ls = label.bounds.size;
            label.frame = CGRectMake(w - 24 - ls.width, floor((h - ls.height) / 2), ls.width, ls.height);
            if (dot) dot.hidden = YES;
        } else {
            label.hidden = YES; allLbl.hidden = YES;
            if (dot && !dot.hidden) { CGRect df = dot.frame; df.origin.x = w - 24 - df.size.width; df.origin.y = floor((h - df.size.height) / 2); dot.frame = df; }
        }
    } @catch (NSException *e) {}
}
%end
// opening a channel from the list: it is seen now, so its dot and count go (and stay gone until it uploads again)
%hook YTChannelListItemCellController
- (void)didSelectItem {
    %orig;
    @try {
        Ivar ci = class_getInstanceVariable([self class], "_cell");
        UIView *cell = ci ? object_getIvar(self, ci) : TRPerform(self, @"cell");
        id entry = TRPerform(cell, @"entry") ?: TRPerform(self, @"entry");
        NSString *cid = [entry respondsToSelector:@selector(channelId)] ? [entry valueForKey:@"channelId"] : nil;
        if ([cid hasPrefix:@"UC"]) {
            TRNoteChannelVisit(cid);
            if ([self respondsToSelector:@selector(hideUnreadIndicator)]) [self performSelector:@selector(hideUnreadIndicator)];
            Ivar ai = cell ? class_getInstanceVariable([cell class], "_activityLabel") : NULL;
            UIView *label = ai ? object_getIvar(cell, ai) : nil;
            label.hidden = YES;
            if ([entry respondsToSelector:@selector(setActivityCount:)]) [entry performSelector:@selector(setActivityCount:) withObject:nil];
            [cell setNeedsLayout];
        }
    } @catch (NSException *e) {}
}
%end
%end

// 11.x - 13.x subscriptions strip in the dark theme: the app's pageStyleDidChange: repaints only the background, so the fade at the
// right edge stays white and the "all channels" arrow stays black. Repaint both from the strip's own background colour.
static void TRFixSubStripColors(UIView *v) {
    @try {
        UIColor *bg = v.backgroundColor;
        CGFloat r = 1, g = 1, b = 1, a = 1, w = 1;
        if (!bg) return;
        if (![bg getRed:&r green:&g blue:&b alpha:&a]) { if ([bg getWhite:&w alpha:&a]) r = g = b = w; else return; }
        BOOL dark = (0.299 * r + 0.587 * g + 0.114 * b) < 0.5;
        Ivar gi = class_getInstanceVariable([v class], "_gradient");
        CAGradientLayer *gl = gi ? object_getIvar(v, gi) : nil;
        if ([gl isKindOfClass:[CAGradientLayer class]] && [gl.colors count]) {
            NSMutableArray *cs = [NSMutableArray array];
            for (id c in gl.colors) [cs addObject:(id)[[UIColor colorWithRed:r green:g blue:b alpha:CGColorGetAlpha((CGColorRef)c)] CGColor]];
            gl.colors = cs;
        }
        Ivar ai = class_getInstanceVariable([v class], "_channelArrow");
        UIButton *arrow = ai ? object_getIvar(v, ai) : nil;
        if ([arrow isKindOfClass:[UIButton class]]) {
            UIImage *im = [arrow imageForState:UIControlStateNormal];
            if (im && [im respondsToSelector:@selector(imageWithRenderingMode:)]) {
                if (im.renderingMode != UIImageRenderingModeAlwaysTemplate) [arrow setImage:[im imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
                arrow.tintColor = dark ? [UIColor colorWithWhite:0.67 alpha:1] : [UIColor colorWithWhite:0.38 alpha:1];
            }
        }
    } @catch (NSException *e) {}
}
%group SubStripDark
%hook YTChannelListSubMenuView
- (void)layoutSubviews { %orig; TRFixSubStripColors((UIView *)self); }
- (void)pageStyleDidChange:(NSInteger)style { %orig; TRFixSubStripColors((UIView *)self); }
%end
%end

// 16.x search: the filter button is the top bar's right button, unless the feedback overflow (iosEnableGfeedbackFromSerp) takes
// that place; the filters then hide in the overflow menu
// 10.x: the stream list is cut to the screen size (-[MLStreamManifest filterStreamsByScreenSizeAndNetworkStatus:...]), so on a
// small screen 1080p never reached the quality menu; keep every stream the tweak lists
%group AllQualities10
%hook MLStreamManifest
- (id)filterStreamsByScreenSizeAndNetworkStatus:(id)status requiresHLSOnCellNetworks:(BOOL)hls {
    id r = %orig;
    @try {
        NSUInteger all = [self respondsToSelector:@selector(remoteStreams)] ? [[self performSelector:@selector(remoteStreams)] count] : 0;
        NSUInteger kept = [r respondsToSelector:@selector(remoteStreams)] ? [[r performSelector:@selector(remoteStreams)] count] : 0;
        if (all > kept) { static int n = 0; if (n++ < 6) NSLog(@"[TubeReplacer] quality menu: the app kept %lu of %lu stream(s) for this screen, listing all", (unsigned long)kept, (unsigned long)all); return self; }
    } @catch (NSException *e) {}
    return r;
}
%end
%end

// 11.x / 12.x: the same screen-size cut as 10.x, as a format constraint (MLScreenSizeFormatConstraint): a small screen kept
// 480p as the highest quality in the menu
%group ScreenSizeAny
%hook MLScreenSizeFormatConstraint
- (BOOL)acceptsFormat:(id)format {
    BOOL ok = %orig;
    if (!ok) { static int n = 0; if (n++ < 4) NSLog(@"[TubeReplacer] quality menu: the app's screen-size rule refused a quality, keeping it"); }
    return YES;
}
%end
%end

%group SearchNav16
%hook YTSearchFilters
- (void)setSelectFilterBlock:(id)block {
    if (!block) { %orig; return; }
    void (^orig)(id) = [[block copy] autorelease];
    %orig(^(id opts) {
        @try {
            NSMutableArray *vals = [NSMutableArray array], *desc = [NSMutableArray array];
            for (id o in ([opts isKindOfClass:[NSArray class]] ? opts : @[])) {
                NSString *fv = [o respondsToSelector:@selector(formValue)] ? [o performSelector:@selector(formValue)] : nil;
                NSString *lb = [o respondsToSelector:@selector(label)] ? [o performSelector:@selector(label)] : nil;
                if (![fv isKindOfClass:[NSString class]] || ![fv length]) @synchronized ([NSNull class]) { fv = [lb isKindOfClass:[NSString class]] ? gTRSearchFilterByLabel[lb] : nil; }
                if ([fv length]) [vals addObject:fv];
                [desc addObject:[NSString stringWithFormat:@"%@=%@", lb ?: @"?", [fv length] ? @"params" : @"-"]];
            }
            NSString *merged = TRMergeSearchParams(vals);
            @synchronized ([NSNull class]) { [gTRSearchFilterPending release]; gTRSearchFilterPending = [merged copy]; gTRSearchFilterPendingAt = [NSDate timeIntervalSinceReferenceDate]; }
            NSLog(@"[TubeReplacer] search filters chosen: %@ -> %@", [desc componentsJoinedByString:@", "], [merged length] ? merged : @"(none)");
        } @catch (NSException *e) {}
        if (orig) orig(opts);
    });
}
%end
static const char kTRFiltersApplied = 0;
static void TRNoteSheetFilters(id searchFilters) {
    @try {
        NSArray *opts = [searchFilters respondsToSelector:@selector(selectedFilterOptions)] ? [searchFilters performSelector:@selector(selectedFilterOptions)] : nil;
        NSMutableArray *vals = [NSMutableArray array], *desc = [NSMutableArray array];
        for (id o in ([opts isKindOfClass:[NSArray class]] ? opts : @[])) {
            NSString *fv = [o respondsToSelector:@selector(formValue)] ? [o performSelector:@selector(formValue)] : nil;
            NSString *lb = [o respondsToSelector:@selector(label)] ? [o performSelector:@selector(label)] : nil;
            if (![fv isKindOfClass:[NSString class]] || ![fv length]) @synchronized ([NSNull class]) { fv = [lb isKindOfClass:[NSString class]] ? gTRSearchFilterByLabel[lb] : nil; }
            if ([fv length]) [vals addObject:fv];
            [desc addObject:lb ?: @"?"];
        }
        NSString *merged = TRMergeSearchParams(vals);
        @synchronized ([NSNull class]) { [gTRSearchFilterPending release]; gTRSearchFilterPending = [merged copy]; gTRSearchFilterPendingAt = [NSDate timeIntervalSinceReferenceDate]; }
        NSLog(@"[TubeReplacer] search filter sheet closed: %@ -> %@", [desc componentsJoinedByString:@", "], [merged length] ? merged : @"(none)");
    } @catch (NSException *e) {}
}
%hook YTSearchFiltersViewController
- (void)didPressDoneButton { objc_setAssociatedObject(self, &kTRFiltersApplied, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC); %orig; }
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    if ([objc_getAssociatedObject(self, &kTRFiltersApplied) boolValue]) return;
    objc_setAssociatedObject(self, &kTRFiltersApplied, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // closed without Done (the back button): apply the choices anyway, so the results reload with them
    @try {
        Ivar sf = class_getInstanceVariable([self class], "_searchFilters");
        id filters = sf ? object_getIvar(self, sf) : nil;
        TRNoteSheetFilters(filters);
        Ivar bi = class_getInstanceVariable([self class], "_selectFilterBlock");
        id blk = bi ? object_getIvar(self, bi) : nil;
        if (blk && [self respondsToSelector:@selector(applyFiltersIfNecessary)]) [self performSelector:@selector(applyFiltersIfNecessary)];
        else if (filters && [filters respondsToSelector:@selector(selectFilterBlock)]) {
            void (^b)(id) = [filters performSelector:@selector(selectFilterBlock)];
            if (b) b([filters performSelector:@selector(selectedFilterOptions)]);
        }
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] search filter sheet: apply failed %@", e); }
}
%end
%hook YTSearchResultsViewController
- (void)updateNavBar {
    @try {
        Ivar ov = class_getInstanceVariable([self class], "_overflowButtonEnabled");
        if (ov) { BOOL *p = (BOOL *)((char *)self + ivar_getOffset(ov)); if (*p) { *p = NO; NSLog(@"[TubeReplacer] search: feedback overflow off (the filter button takes its place)"); } }
    } @catch (NSException *e) {}
    %orig;
    @try {
        BOOL cs = [self respondsToSelector:@selector(useClientSideFiltering)] ? ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(useClientSideFiltering)) : NO;
        BOOL sl = [self respondsToSelector:@selector(useSectionListForResults)] ? ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(useSectionListForResults)) : NO;
        Ivar fb = class_getInstanceVariable([self class], "_filterButton");
        static int n = 0; if (n++ < 6) NSLog(@"[TubeReplacer] search: nav bar clientFiltering=%d sectionList=%d filterButton=%@", cs, sl, fb ? (object_getIvar(self, fb) ? @"yes" : @"no") : @"-");
    } @catch (NSException *e) {}
}
%end
%end

static const char kTRGridAvatarKey, kTRGridAvatarURLKey;
static NSCache *TRAvatarCache(void) { static NSCache *c = nil; if (!c) c = [[NSCache alloc] init]; return c; }
%group GridAvatars
%hook YTGridVideoView
- (void)layoutSubviews {
    %orig;
    @try {
        UIView *me = (UIView *)self;
        // the wide ("expanded") layout, used for search results, draws its own channel picture next to the channel name:
        // adding ours there doubled it and pushed the title right
        Ivar cti = class_getInstanceVariable([me class], "_channelThumbnailView");
        UIView *ownCT = cti ? object_getIvar(me, cti) : nil;
        BOOL expanded = [[me class] respondsToSelector:@selector(isExpandedLayoutWithWidth:)]
            && ((BOOL (*)(id, SEL, CGFloat))objc_msgSend)([me class], @selector(isExpandedLayoutWithWidth:), me.bounds.size.width);
        if (expanded || ([ownCT isKindOfClass:[UIView class]] && !ownCT.hidden && ownCT.superview)) {
            UIImageView *av0 = objc_getAssociatedObject(self, &kTRGridAvatarKey);
            av0.hidden = YES;
            return;
        }
        id entry = [self respondsToSelector:@selector(entry)] ? [self performSelector:@selector(entry)] : nil;
        NSString *u = nil;
        if ([entry respondsToSelector:@selector(channelThumbnail)]) {
            id ct = [entry performSelector:@selector(channelThumbnail)];
            NSArray *ts = [ct respondsToSelector:@selector(thumbnailsArray)] ? [ct performSelector:@selector(thumbnailsArray)] : nil;
            id t = [ts firstObject];
            u = [t respondsToSelector:@selector(URL)] ? [[t performSelector:@selector(URL)] description] : ([t respondsToSelector:@selector(url)] ? [[t performSelector:@selector(url)] description] : nil);
        }
        UIImageView *av = objc_getAssociatedObject(self, &kTRGridAvatarKey);
        UIView *title = [self respondsToSelector:@selector(titleLabel)] ? [self performSelector:@selector(titleLabel)] : nil;
        UIView *sub = [self respondsToSelector:@selector(subtitleView)] ? [self performSelector:@selector(subtitleView)] : nil;
        if (![u length] || !title) {
            static int nl = 0; if (nl++ < 3) NSLog(@"[TubeReplacer] 16.x grid card: no channel picture to draw (url %@, title %@, entry %@)", u ? @"yes" : @"no", title ? @"yes" : @"no", NSStringFromClass([entry class]));
            av.hidden = YES; return;
        }
        if ([u hasPrefix:@"//"]) u = [@"https:" stringByAppendingString:u];
        CGFloat d = 36, gap = 12;
        if (!av) {
            av = [[[UIImageView alloc] initWithFrame:CGRectZero] autorelease];
            av.contentMode = UIViewContentModeScaleAspectFill;
            av.clipsToBounds = YES; av.layer.cornerRadius = d / 2;
            av.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.25];
            [me addSubview:av];
            objc_setAssociatedObject(self, &kTRGridAvatarKey, av, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        av.hidden = NO;
        CGRect tf = title.frame;
        av.frame = CGRectMake(tf.origin.x, tf.origin.y + 2, d, d);
        title.frame = CGRectMake(tf.origin.x + d + gap, tf.origin.y, MAX(0, tf.size.width - d - gap), tf.size.height);
        if (sub) { CGRect sf = sub.frame; sub.frame = CGRectMake(sf.origin.x + d + gap, sf.origin.y, MAX(0, sf.size.width - d - gap), sf.size.height); }
        if (![objc_getAssociatedObject(self, &kTRGridAvatarURLKey) isEqual:u]) {
            objc_setAssociatedObject(self, &kTRGridAvatarURLKey, u, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UIImage *cached = [TRAvatarCache() objectForKey:u];
            av.image = cached;
            if (!cached) {
                NSURLRequest *rq = [NSURLRequest requestWithURL:[NSURL URLWithString:u] cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:15];
                [NSURLConnection sendAsynchronousRequest:rq queue:[NSOperationQueue mainQueue] completionHandler:^(NSURLResponse *r, NSData *dt, NSError *e) {
                    UIImage *img = [dt length] ? [UIImage imageWithData:dt] : nil;
                    if (!img) return;
                    [TRAvatarCache() setObject:img forKey:u];
                    if ([objc_getAssociatedObject(self, &kTRGridAvatarURLKey) isEqual:u]) av.image = img;
                }];
            }
        }
    } @catch (NSException *e) {}
}
%end
%end

// iPad 16.x Library in two panes, like the real app: the library list on the left, the page it opens (History first) on the right.
// 16.45 only builds its split screen (YTRefactoredWrapperSplitViewController) for Settings; built here the same way for the
// Library page, after which the app's navigation shows the pages the list opens in the split's right pane.
static const char kTRLibrarySplitKey;
%group LibrarySplit
%hook YTBrowseViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    @try {
        if (objc_getAssociatedObject(self, &kTRLibrarySplitKey)) return;
        NSString *bid = [self respondsToSelector:@selector(browseIdentifier)] ? [[self performSelector:@selector(browseIdentifier)] description] : nil;
        if (![bid isEqualToString:@"FElibrary"]) return;
        objc_setAssociatedObject(self, &kTRLibrarySplitKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIViewController *me = (UIViewController *)self;
        UINavigationController *nav = me.navigationController;
        Class sc = NSClassFromString(@"YTRefactoredWrapperSplitViewController");
        if (!nav || !sc || [nav.viewControllers count] != 1) { NSLog(@"[TubeReplacer] library split: not the tab's own page (%lu)", (unsigned long)[nav.viewControllers count]); return; }
        for (UIViewController *p = me.parentViewController; p; p = p.parentViewController) if ([p isKindOfClass:sc]) return;
        id pr = [self respondsToSelector:@selector(parentResponder)] ? [self performSelector:@selector(parentResponder)] : nil;
        id split = [[[sc alloc] performSelector:@selector(initWithParentResponder:) withObject:pr] autorelease];
        if (!split) return;
        [me retain];
        [me willMoveToParentViewController:nil];
        [me.view removeFromSuperview];
        [me removeFromParentViewController];
        if ([me respondsToSelector:@selector(setShowViewControllerDelegate:)]) [me performSelector:@selector(setShowViewControllerDelegate:) withObject:split];
        [split performSelector:@selector(setContent:) withObject:me];
        if ([split respondsToSelector:@selector(setDisableDefaultNavigationBarItem:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(split, @selector(setDisableDefaultNavigationBarItem:), YES);
        [(UIViewController *)split setTitle:@"Library"];
        [nav setViewControllers:@[ split ] animated:NO];
        [me release];
        NSLog(@"[TubeReplacer] library split: library list on the left, opening History on the right");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            TRSendBrowseCommand(@"FEhistory", me.view, me);
        });
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] library split: %@", e); }
}
%end
%end

%group CommentsTeaser
%hook YTCommentsHeaderCellController
- (void)setCell:(id)cell {
    %orig;
    // the teaser's header view opens the comments through this controller (it has the responder chain to the watch page)
    if ([cell isKindOfClass:[UIView class]]) {
        UIView *hv = nil;
        for (UIView *v in ([cell respondsToSelector:@selector(contentView)] ? [[cell performSelector:@selector(contentView)] subviews] : @[])) if ([v isKindOfClass:NSClassFromString(@"YTCommentsHeaderView")]) hv = v;
        if (!hv && [cell isKindOfClass:NSClassFromString(@"YTCommentsHeaderView")]) hv = cell;
        if (!hv) hv = cell;
        objc_setAssociatedObject(hv, &kTRTeaserCtl, self, OBJC_ASSOCIATION_ASSIGN);
        objc_setAssociatedObject(cell, &kTRTeaserCtl, self, OBJC_ASSOCIATION_ASSIGN);
    }
}
%end
%hook YTCommentsHeaderView
- (void)layoutSubviews {
    %orig;
    UIView *me = (UIView *)self;
    id entry = nil; @try { entry = [self valueForKey:@"entry"]; } @catch (NSException *e) {}
    if (!TRIsCommentsTeaser(entry)) { [[me viewWithTag:0x7160] removeFromSuperview]; return; }
    @try {
        CGFloat W = me.bounds.size.width;
        UIView *title = [self valueForKey:@"titleTextLabel"], *count = [self valueForKey:@"commentsCountLabel"];
        UIView *thumb = [self valueForKey:@"userThumbnailView"], *input = [self valueForKey:@"commentInputButton"];
        UIView *label = [self valueForKey:@"inputLabel"], *line = [self valueForKey:@"commentInputLine"];
        UIView *sort = [self valueForKey:@"sortMenuButton"];
        TRSetHidden(sort, YES); TRSetHidden(line, YES);
        // "Comments  N  ⌃⌄"
        CGFloat y = 12;
        if (title) { CGSize ts = [title sizeThatFits:CGSizeMake(W, 30)]; TRSetFrame(title, CGRectMake(16, y, ceil(ts.width), ceil(ts.height))); }
        CGFloat cx = title ? CGRectGetMaxX(title.frame) + 8 : 16;
        if (count) { CGSize cs = [count sizeThatFits:CGSizeMake(W, 30)]; TRSetFrame(count, CGRectMake(cx, y + floor(([title bounds].size.height - ceil(cs.height)) / 2), ceil(cs.width), ceil(cs.height))); }
        UIImageView *chev = (UIImageView *)[me viewWithTag:0x7160];
        UIColor *tc = TRPillTextColor(title ?: count);
        if (!chev) {
            chev = [[[UIImageView alloc] init] autorelease]; [chev setTag:0x7160]; [chev setContentMode:UIViewContentModeScaleAspectFit];
            UIImage *img = TRIconImage(TRIconNamed(@[@"UNFOLD_MORE", @"EXPAND"], 0, @"unfold"), tc);
            [chev setImage:[img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
            [me addSubview:chev];
        }
        [chev setTintColor:tc];
        TRSetFrame(chev, CGRectMake(W - 16 - 20, y + floor(([title bounds].size.height - 20) / 2), 20, 20));
        // small round picture and a rounded input box under it
        CGFloat ry = (title ? CGRectGetMaxY(title.frame) : y + 20) + 12, AV = 28, BH = 36;
        if (thumb) { TRSetFrame(thumb, CGRectMake(16, ry + (BH - AV) / 2, AV, AV)); [thumb setClipsToBounds:YES]; if ([[thumb layer] cornerRadius] != AV / 2) [[thumb layer] setCornerRadius:AV / 2]; }
        CGFloat bx = 16 + AV + 12;
        if (input) {
            TRSetFrame(input, CGRectMake(bx, ry, W - bx - 16, BH));
            BOOL dark = TRPillDark(tc);
            UIColor *bg = dark ? [UIColor colorWithWhite:1 alpha:0.1] : [UIColor colorWithWhite:0 alpha:0.05];
            if (![[input backgroundColor] isEqual:bg]) [input setBackgroundColor:bg];
            if ([[input layer] cornerRadius] != 8) [[input layer] setCornerRadius:8];
        }
        if (label) {
            CGSize ls = [label sizeThatFits:CGSizeMake(W, BH)];
            CGRect lf = CGRectMake(bx + 12, ry + floor((BH - ceil(ls.height)) / 2), MIN(ceil(ls.width), W - bx - 40), ceil(ls.height));
            if ([label superview] == input) lf = [me convertRect:lf toView:input];
            TRSetFrame(label, lf);
        }
        // the "Comments N ⌃⌄" line opens the comments (the box below it still writes one)
        UIButton *hit = (UIButton *)[me viewWithTag:0x7161];
        if (!hit) {
            hit = [UIButton buttonWithType:UIButtonTypeCustom]; [hit setTag:0x7161];
            [hit addTarget:self action:@selector(tr_teaserTap:) forControlEvents:UIControlEventTouchUpInside];
            [me addSubview:hit];
        }
        TRSetFrame(hit, CGRectMake(0, 0, W, (majorVersion() >= 15 && majorVersion() <= 19) ? me.bounds.size.height : ry - 2)); // 15-19: the whole teaser (box too) opens the comments
        [me bringSubviewToFront:hit];
    } @catch (NSException *e) {}
}
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize r = %orig;
    id entry = nil; @try { entry = [self valueForKey:@"entry"]; } @catch (NSException *e) {}
    if (TRIsCommentsTeaser(entry)) r.height = 12 + 24 + 12 + 36 + 14;
    return r;
}
+ (CGSize)cellSizeForEntry:(id)entry size:(CGSize)size {
    CGSize r = %orig;
    if (TRIsCommentsTeaser(entry)) r.height = 12 + 24 + 12 + 36 + 14;
    return r;
}
%new
- (void)tr_teaserTap:(id)sender {
    id ctl = nil;
    for (UIView *v = (UIView *)self; v && !ctl; v = [v superview]) ctl = objc_getAssociatedObject(v, &kTRTeaserCtl);
    id pr = ctl; if (!pr) { @try { pr = [self valueForKey:@"parentResponder"]; } @catch (NSException *e) {} }
    NSLog(@"[TubeReplacer] comments teaser: tapped (responder %@)", pr ? NSStringFromClass([pr class]) : @"none");
    TROpenCommentsPanel((UIView *)self, pr);
}
%end
%end
%group AboutTap
%hook YTC4TabbedHeaderViewController
- (void)didTapDescription {
    // "More about this channel ›": the About tab (the last one), like the 17.33+ header
    @try {
        Class tc = NSClassFromString(@"YTTabsViewController");
        for (UIViewController *vc = [(UIViewController *)self parentViewController]; vc; vc = [vc parentViewController]) {
            if (tc && [vc isKindOfClass:tc] && [vc respondsToSelector:@selector(tabsCount)] && [vc respondsToSelector:@selector(didTouchTitleAtIndex:)]) {
                NSUInteger n = ((NSUInteger (*)(id, SEL))objc_msgSend)(vc, @selector(tabsCount));
                if (n > 0) { ((void (*)(id, SEL, NSUInteger))objc_msgSend)(vc, @selector(didTouchTitleAtIndex:), n - 1); return; }
            }
        }
    } @catch (NSException *e) {}
    %orig;
}
%end
%end
// 12.x only shows the channel sort control when this cold-config flag is on
%group ChannelSortFlag
%hook YTColdConfig
- (BOOL)isChannelSortEnabled { return YES; }
%end
%end

// YouTube Kids: it has no quality menu, and its automatic choice first drops every stream bigger than the screen (and HD on
// cellular), so the HD streams the tweak adds never got picked. Keep them all: it then takes the best one (up to its own cap),
// the way the main app plays HD
// 14.x: the home page's big video cards sit tight one under the other; a little more room below each card
// 14.x fullscreen: the related videos strip that peeks under the player bar ("swipe up for more videos").
// The app decides from its server config, which no longer comes: turn on the flags that let it show (and place it
// inside the safe area on notched phones), and log what the strip is given.
static BOOL TRYes(id self, SEL _cmd) { return YES; }
static BOOL TRNo(id self, SEL _cmd) { return NO; }
static void TRForceConfigFlag(NSString *cls, NSString *sel, BOOL on) {
    Class c = NSClassFromString(cls);
    SEL s = NSSelectorFromString(sel);
    if (!c) return;
    // protobuf getters are added on first use: putting ours in first means the app reads this value
    Method m = class_getInstanceMethod(c, s);
    if (m) method_setImplementation(m, on ? (IMP)TRYes : (IMP)TRNo);
    else class_addMethod(c, s, on ? (IMP)TRYes : (IMP)TRNo, "c@:");
}
%group V14Relateds
%hook YTRelatedVideosViewController
// the app switches the strip off (enabled=0) for want of the server's fullscreen-engagement config: keep it on whenever
// it has videos to show
- (void)setEnabled:(BOOL)e {
    BOOL has = NO;
    @try { has = [[[self valueForKey:@"relatedVideosRenderer"] valueForKey:@"resultsArray"] count] > 0; } @catch (NSException *ex) {}
    static int n = 0;
    if (n++ < 6) NSLog(@"[TubeReplacer] fullscreen relateds: app says enabled=%d, videos=%d -> %d", e, has, e || has);
    %orig(e || has);
}
- (void)setRelatedVideosRenderer:(id)r {
    static int n = 0;
    NSUInteger cnt = 0;
    @try { cnt = [[r valueForKey:@"resultsArray"] count]; } @catch (NSException *e) {}
    if (n++ < 6) NSLog(@"[TubeReplacer] fullscreen relateds: %lu video(s)", (unsigned long)cnt);
    %orig;
    if (cnt && [self respondsToSelector:@selector(setEnabled:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(self, @selector(setEnabled:), YES);
    if (cnt && [self respondsToSelector:@selector(showRelatedVideosIfEnabled)]) ((void (*)(id, SEL))objc_msgSend)(self, @selector(showRelatedVideosIfEnabled));
    if (cnt) {
        // where the strip is (diagnostic): attached to a window? hidden? its size?
        id me = [self retain];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try {
                UIView *v = [me respondsToSelector:@selector(relatedVideosView)] ? [me performSelector:@selector(relatedVideosView)] : nil;
                if (!v && [me isKindOfClass:[UIViewController class]]) v = [(UIViewController *)me view];
                CGRect f = v ? [v convertRect:[v bounds] toView:nil] : CGRectZero;
                NSMutableString *chain = [NSMutableString string];
                int d = 0; for (UIView *x = [v superview]; x && d < 6; x = [x superview], d++) [chain appendFormat:@" < %@", NSStringFromClass([x class])];
                NSLog(@"[TubeReplacer] fullscreen relateds view: %@ window=%@ frame=(%d,%d %dx%d) hidden=%d alpha=%.2f%@", v ? NSStringFromClass([v class]) : @"none",
                      [v window] ? @"yes" : @"no", (int)f.origin.x, (int)f.origin.y, (int)f.size.width, (int)f.size.height, [v isHidden], [v alpha], chain);
            } @catch (NSException *e) {}
            [me release];
        });
    }
}
%end
%end

%group V14CardSpace
%hook YTVideoWithContextNode
+ (CGSize)cellSizeForEntry:(id)entry size:(CGSize)size {
    CGSize r = %orig;
    if (r.height > 0) r.height += 14;
    return r;
}
%end
%end

%group KidsHD
%hook MLStreamManifest
- (id)filterStreamsByScreenSizeAndNetworkStatus:(id)status requiresHLSOnCellNetworks:(BOOL)hls {
    id r = %orig;
    static int logged = 0;
    if (logged++ < 3) NSLog(@"[TubeReplacer] kids HD: keeping every stream (not filtered by screen size)");
    return self ?: r;
}
%end
%hook MLStream
- (BOOL)fitsSizeOfPrimaryScreen { return YES; }
%end
%end

%group ChanChipReload
%hook YTSectionReloadCommandHandler
- (void)executeWithCommand:(id)cmd entry:(id)entry fromView:(id)view sender:(id)sender completionBlock:(id)cb {
    if (TRChanChipReload(cmd, view)) { if (cb) ((void (^)(id))cb)(nil); return; }
    %orig;
}
- (void)executeWithCommand:(id)cmd entry:(id)entry fromView:(id)view sender:(id)sender {
    if (TRChanChipReload(cmd, view)) return;
    %orig;
}
%end
%end
%group PillBar
%hook YTSlimVideoDetailsActionView
- (void)layoutSubviews {
    %orig;
    NSNumber *roleN = objc_getAssociatedObject(self, &kTRPillRole);
    UIView *me = (UIView *)self;
    if (TRLayoutRunaway(me, @"pill button")) return;
    if (!roleN) { [[me viewWithTag:kTRPillTag] removeFromSuperview]; [TRPillOwnLabel(me, NO) removeFromSuperview]; return; }
    int role = [roleN intValue];
    UIView *icon = TRPillIconView(me), *appLabel = TRPillLabel(me);
    CGRect bnd = [me bounds];
    CGFloat x = kTRPillPadX;
    if (icon) {
        CGFloat isz = MIN(kTRPillIcon + 8, bnd.size.height);   // the app's buttons carry a little touch padding around the glyph
        TRSetFrame((UIView *)icon, CGRectMake(x - 4, floor((bnd.size.height - isz) / 2), isz, isz));
        // the icon button has its own round press highlight: let the whole pill take the touch (and draw the highlight)
        if ([icon isUserInteractionEnabled]) [icon setUserInteractionEnabled:NO];
        x += kTRPillIcon + kTRPillGap;
    }
    UIColor *tc = TRPillTextColor(appLabel ?: icon);
    if (icon && [icon tintColor] && !appLabel) tc = [icon tintColor];
    TRSetHidden((UIView *)appLabel, YES);
    UILabel *own = TRPillOwnLabel(me, YES);
    NSString *t = TRPillText(me);
    TRSetText((UILabel *)own, t);
    TRSetTextColor((UILabel *)own, tc);
    TRSetHidden((UIView *)own, ![t length]);
    if ([t length]) {
        CGSize ls = [own sizeThatFits:CGSizeMake(400, kTRPillH)];
        TRSetFrame((UIView *)own, CGRectMake(x, floor((bnd.size.height - ls.height) / 2), ceil(ls.width), ceil(ls.height)));
    }
    BOOL dark = TRPillDark(tc);
    UIView *bg = [me viewWithTag:kTRPillTag];
    if (!bg) {
        bg = [[[UIView alloc] init] autorelease];
        [bg setTag:kTRPillTag];
        [bg setUserInteractionEnabled:NO];
        [me insertSubview:bg atIndex:0];
    }
    [bg setBackgroundColor:dark ? [UIColor colorWithWhite:1.0 alpha:0.1] : [UIColor colorWithWhite:0.0 alpha:0.05]];
    // halves of the like / dislike pill: draw the whole capsule and clip it to this button's side
    CGRect pf = bnd;
    if (role == 1) pf.size.width += kTRPillH;
    if (role == 2) { pf.origin.x -= kTRPillH; pf.size.width += kTRPillH; }
    TRSetFrame((UIView *)bg, pf);
    [[bg layer] setCornerRadius:kTRPillH / 2];
    // clip to the pill (or its half) so the press highlight (ink) has the pill's shape too
    CALayer *ml = [me layer];
    if ([ml cornerRadius] != kTRPillH / 2) [ml setCornerRadius:kTRPillH / 2];
    if ([ml respondsToSelector:@selector(setMaskedCorners:)]) {
        NSUInteger mc = role == 1 ? (kCALayerMinXMinYCorner | kCALayerMinXMaxYCorner) : role == 2 ? (kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner)
                      : (kCALayerMinXMinYCorner | kCALayerMinXMaxYCorner | kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner);
        if (((NSUInteger (*)(id, SEL))objc_msgSend)(ml, @selector(maskedCorners)) != mc) ((void (*)(id, SEL, NSUInteger))objc_msgSend)(ml, @selector(setMaskedCorners:), mc);
    }
    if (![me clipsToBounds]) [me setClipsToBounds:YES];
    UIView *div = [bg viewWithTag:kTRPillTag + 1];
    if (role == 2) {
        if (!div) { div = [[[UIView alloc] init] autorelease]; [div setTag:kTRPillTag + 1]; [bg addSubview:div]; }
        [div setBackgroundColor:[tc colorWithAlphaComponent:0.2]];
        TRSetFrame((UIView *)div, CGRectMake(kTRPillH, floor((kTRPillH - 24) / 2), 1.0 / [[UIScreen mainScreen] scale], 24));
    } else [div removeFromSuperview];
}
- (void)setToggled:(BOOL)t { %orig; [(UIView *)self setNeedsLayout]; }
%end
%hook YTSlimVideoScrollableDetailsActionsView
// the app re-sets its (narrower) content width on every layout pass, also while the row is being dragged, which pins the
// row at the start: keep the pills' width
- (void)setContentSize:(CGSize)cs {
    NSNumber *w = objc_getAssociatedObject(self, &kTRPillRowWidth);
    if (w && cs.width < [w doubleValue]) cs.width = [w doubleValue];
    %orig(cs);
}
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize s = %orig;
    s.height = kTRPillH + 24;   // 16 above (room from the channel row), 8 below
    return s;
}
- (void)layoutSubviews {
    %orig;
    @try {
        NSArray *views = [self valueForKey:@"_actionViews"];
        UIView *likeV = [self valueForKey:@"_likeActionView"], *dislikeV = [self valueForKey:@"_dislikeActionView"];
        CGRect bnd = [(UIView *)self bounds];
        CGFloat x = 12.0, y = MAX(0, floor(bnd.size.height - kTRPillH - 8));
        BOOL rtl = NO;
        for (UIView *v in views) {
            if (![v isKindOfClass:[UIView class]] || [v superview] != (UIView *)self) continue;
            if (!TRPillUsable(v)) { objc_setAssociatedObject(v, &kTRPillRole, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); continue; }
            int role = 0;
            if (v == likeV && dislikeV && TRPillUsable(dislikeV) && [dislikeV superview] == (UIView *)self) role = 1;
            else if (v == dislikeV && likeV && TRPillUsable(likeV) && [likeV superview] == (UIView *)self) role = 2;
            objc_setAssociatedObject(v, &kTRPillRole, @(role), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            CGFloat w = TRPillWidth(v, role);
            TRSetFrame((UIView *)v, CGRectMake(x, y, w, kTRPillH));
            [v setNeedsLayout];
            x += w + (role == 1 ? 0 : kTRPillSpacing);
        }
        if ([self respondsToSelector:@selector(setContentSize:)]) {
            UIScrollView *sv = (UIScrollView *)self;
            CGSize cs = CGSizeMake(x - kTRPillSpacing + 12.0, bnd.size.height);
            objc_setAssociatedObject(sv, &kTRPillRowWidth, @(cs.width), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!CGSizeEqualToSize([sv contentSize], cs)) [sv setContentSize:cs];
            if (![sv isScrollEnabled]) [sv setScrollEnabled:YES];
            if (![sv alwaysBounceHorizontal]) [sv setAlwaysBounceHorizontal:YES];
            if ([sv alwaysBounceVertical]) [sv setAlwaysBounceVertical:NO];
            if ([sv showsHorizontalScrollIndicator]) [sv setShowsHorizontalScrollIndicator:NO];
            [sv setDirectionalLockEnabled:YES];
        }
        (void)rtl;
    } @catch (NSException *e) { NSLog(@"[TubeReplacer] pill row: %@", e); }
}
%end
// Channel header like 17.33+ (the real one is a server-side Elements page header): rounded banner, avatar beside the name,
// @handle, "subscribers • videos", the description line and links, then a full-width subscribe pill.
%hook YTC4TabbedHeaderView
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize r = %orig;
    CGFloat h = TRC4Layout((UIView *)self, size.width > 0 ? size.width : [(UIView *)self bounds].size.width, NO);
    if (h > 0) r.height = h;
    return r;
}
- (CGFloat)headerHeight:(CGFloat)w {
    CGFloat h = TRC4Layout((UIView *)self, w, NO);
    return h > 0 ? h : %orig;
}
- (void)layoutSubviews {
    %orig;
    if (TRLayoutRunaway((UIView *)self, @"channel header")) return;
    TRC4Layout((UIView *)self, [(UIView *)self bounds].size.width, YES);
}
%end
%hook YTSlimVideoScrollableActionBarCellController
- (CGSize)cellSizeWithSize:(CGSize)size { CGSize r = %orig; if (r.height < kTRPillH + 24) r.height = kTRPillH + 24; return r; }
%end
%hook YTSlimVideoScrollableActionBarCell
- (void)layoutSubviews {
    %orig;
    // the row of pills scrolls sideways: the scroll view must span the cell (not shrink to its old buttons)
    @try {
        UIView *row = [self valueForKey:@"_videoDetailsActionsView"];
        CGRect cb = [(UIView *)self bounds];
        if (row) TRSetFrame(row, CGRectMake(0, 0, cb.size.width, cb.size.height));
    } @catch (NSException *e) {}
}
%end
// a little more room above the title / views line (the app's own "top padding" variant)
%hook YTSlimVideoInformationCellController
- (BOOL)shouldAddTopPadding { return YES; }
- (BOOL)styleContextNeedsTopPadding { return YES; }
%end
%hook YTSlimVideoInformationCell
- (BOOL)shouldAddTopPadding { return YES; }
- (void)setShouldAddTopPadding:(BOOL)b { %orig(YES); }
%end
%hook YTSlimVideoInformationCellController
- (CGSize)cellSizeWithSize:(CGSize)size { CGSize r = %orig; r.height += 12; return r; }
%end

// Subscribe button as a pill: "Subscribe" on an inverted capsule, or a grey capsule with the bell and a chevron once subscribed
// (the bell's menu). On the watch page owner row and the channel header.
%hook YTSubscribeSwitch
- (void)layoutSubviews {
    %orig;
    if (TRLayoutRunaway((UIView *)self, @"subscribe pill")) return;
    TRPillSubscribe((UIView *)self);
}
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize r = %orig;
    int ctx = TRPillSubscribeContext((UIView *)self);
    if (!ctx) return r;
    if (ctx == 2) return CGSizeMake(120, kTRPillH); // the header lays it out full width itself
    return CGSizeMake(TRPillSubscribed((UIView *)self) ? 72 : TRPillSubscribeTextWidth() + 32, kTRPillH);
}
- (CGSize)intrinsicContentSize {
    CGSize r = %orig;
    int ctx = TRPillSubscribeContext((UIView *)self);
    if (ctx == 1) return CGSizeMake(TRPillSubscribed((UIView *)self) ? 72 : TRPillSubscribeTextWidth() + 32, kTRPillH);
    return r;
}
- (void)setSubscribeState:(long long)st buttonText:(id)t { %orig; [(UIView *)self setNeedsLayout]; }
%end
%hook YTSubscribeSwitchController
- (void)didPressSubscribeSwitch:(id)sw {
    // subscribed: the pill opens the bell menu (all / personalized / none / unsubscribe), like the 17.33+ app
    if ([sw isKindOfClass:[UIView class]] && TRPillSubscribeContext((UIView *)sw) && TRPillSubscribed((UIView *)sw)
        && [self respondsToSelector:@selector(notificationMultiToggleRenderer)] && [self performSelector:@selector(notificationMultiToggleRenderer)]
        && [self respondsToSelector:@selector(didPressNotificationMultiToggleButton)]) {
        [self performSelector:@selector(didPressNotificationMultiToggleButton)];
        return;
    }
    %orig;
}
%end
%hook YTSlimVideoOwnerView
- (void)layoutSubviews {
    %orig;
    @try {
        UIView *sw = [self valueForKey:@"_subscribeSwitch"];
        if (!sw) return;
        // the separate bell lives inside the pill now
        BOOL hasMenu = NO;
        for (NSString *k in @[@"_notificationMultiToggleButton"]) { UIView *b = [self valueForKey:k]; if (b) hasMenu = YES; }
        for (NSString *k in @[@"_notificationMultiToggleButton", @"_notificationToggleButton"]) {
            UIView *b = [self valueForKey:k];
            if (hasMenu && TRPillSubscribed(sw)) TRSetHidden((UIView *)b, YES);
        }
        CGSize sz = [sw sizeThatFits:CGSizeZero];
        CGRect f = [sw frame];
        CGFloat right = [(UIView *)self bounds].size.width - 12;
        TRSetFrame((UIView *)sw, CGRectMake(right - sz.width, floor(CGRectGetMidY(f) - kTRPillH / 2), sz.width, kTRPillH));
    } @catch (NSException *e) {}
}
%end
%end
%group CompactChannelLook
%hook YTCompactChannelCell
- (void)enableSubscribeSwitch {
    %orig;
    @try {
        id sw = [self valueForKey:@"_subscribeSwitch"];
        if ([sw respondsToSelector:@selector(setStyle:)]) {
            // YTSlimVideoOwnerView's style: 2 on 12.x / 13.x, 13 on 15.30 - 19.19
            ((void (*)(id, SEL, long))objc_msgSend)(sw, @selector(setStyle:), majorVersion() >= 15 ? 13 : 2);
            if ([sw respondsToSelector:@selector(sizeToFit)]) [sw sizeToFit];
        }
    } @catch (NSException *e) {}
}
%end
%end
static void TRApplySwitchLook(id self) {
    @try {
        id r = [self valueForKey:@"_subscribeButtonRenderer"];
        id st = [r respondsToSelector:@selector(hasStyle)] && ((BOOL (*)(id, SEL))objc_msgSend)(r, @selector(hasStyle)) ? [r performSelector:@selector(style)] : nil;
        int t = [st respondsToSelector:@selector(styleType)] ? ((int (*)(id, SEL))objc_msgSend)(st, @selector(styleType)) : 0;
        id box = [self valueForKey:@"_subscribeSwitchContainer"];
        // 11.x - 14.x: channel lists (search results, a channel's Channels tab, the subscriptions list from the channel header)
        // build their switch in the old v10 look; give them the video owner row's style (2) like 15+ does on its own
        NSString *cn = box ? NSStringFromClass([box class]) : @"";
        BOOL list = majorVersion() < 15 && ([cn hasSuffix:@"ChannelCell"] || [cn rangeOfString:@"ChannelListItem"].location != NSNotFound || [cn rangeOfString:@"ChannelRecommendation"].location != NSNotFound);
        if (t != 9 && !list) return;
        id sw = [box respondsToSelector:@selector(subscribeSwitch)] ? [box performSelector:@selector(subscribeSwitch)] : box;
        if ([sw respondsToSelector:@selector(setStyle:)]) ((void (*)(id, SEL, int))objc_msgSend)(sw, @selector(setStyle:), majorVersion() < 15 ? 2 : 3);
        if (list && [sw respondsToSelector:@selector(sizeToFit)]) { [sw sizeToFit]; if ([box respondsToSelector:@selector(setNeedsLayout)]) [box setNeedsLayout]; }
    } @catch (NSException *e) {}
}

// 16.x top bar bell: the header's own notifications button (made with +[YTUIResources bellOutline]) gets the server's button
// renderer in -loadTopbar:, whose icon 16.45 cannot draw: give it back the app's bell image
static void TRFixHeaderBell(id hdr) {
    @try {
        Ivar iv = class_getInstanceVariable([hdr class], "_notificationButton");
        UIButton *btn = iv ? object_getIvar(hdr, iv) : nil;
        if (![btn isKindOfClass:[UIButton class]]) { static int m = 0; if (m++ < 3) NSLog(@"[TubeReplacer] top bar bell: %@ has no notifications button", NSStringFromClass([hdr class])); return; }
        Class res = NSClassFromString(@"YTUIResources");
        UIImage *img = nil;
        if ([res respondsToSelector:@selector(bellOutline)]) img = [res performSelector:@selector(bellOutline)];
        if (!img && [res respondsToSelector:@selector(notificationsImage)]) img = [res performSelector:@selector(notificationsImage)];
        if (img) [btn setImage:img forState:UIControlStateNormal];
        [btn setBackgroundColor:[UIColor clearColor]];
        static int n = 0;
        if (n++ < 3) NSLog(@"[TubeReplacer] top bar bell: %@ image on the notifications button (hidden=%d, background %@, layer %@ r=%.0f)", img ? @"app's bell" : @"no", [btn isHidden], [btn backgroundColor], [[btn layer] backgroundColor] ? @"filled" : @"clear", [[btn layer] cornerRadius]);
    } @catch (NSException *e) {}
}
%group TopbarBell16
// the refactored header (YTRefactoredHeaderContentComboViewController) hands the server's top bar buttons to the right-hand
// buttons as "dynamic" buttons: give the notifications one the app's bell image
%hook YTRightNavigationButtons
- (void)setDynamicButtons:(NSArray *)b {
    %orig;
    static int n = 0;
    for (id x in ([b isKindOfClass:[NSArray class]] ? b : @[])) {
        if (![x isKindOfClass:[UIButton class]]) continue;
        NSString *lab = [x accessibilityLabel];
        if (n < 6) { n++; NSLog(@"[TubeReplacer] top bar dynamic button %@ label=%@", NSStringFromClass([x class]), lab); }
        if ([lab rangeOfString:@"otification"].location == NSNotFound) continue;
        Class res = NSClassFromString(@"YTUIResources");
        UIImage *img = [res respondsToSelector:@selector(bellOutline)] ? [res performSelector:@selector(bellOutline)] : nil;
        if (!img && [res respondsToSelector:@selector(notificationsImage)]) img = [res performSelector:@selector(notificationsImage)];
        if (img) [(UIButton *)x setImage:img forState:UIControlStateNormal];
        [(UIButton *)x setBackgroundColor:[UIColor clearColor]];
    }
}
%end
%hook YTHeaderContentComboViewController
- (void)loadTopbar:(id)t { %orig; TRFixHeaderBell(self); }
%end
%hook YTHeaderViewController
- (void)loadTopbar:(id)t { %orig; TRFixHeaderBell(self); }
%end
%end

// 15.x/16.x: -[YTMainAppVideoPlayerOverlayViewController didPressPlay:] does nothing while _playerState is 8 (error) and the
// error is not "recoverable": the play button is dead after a failed first stream even though another one could play.
// Send the app's own tap-to-retry event then (what it does for a recoverable error).
static long long TROverlayState(id vc) {
    Ivar iv = class_getInstanceVariable([vc class], "_playerState");
    return iv ? *(long long *)((char *)(__bridge void *)vc + ivar_getOffset(iv)) : -1;
}
%group PlayRetry
%hook YTMainAppVideoPlayerOverlayViewController
- (void)didPressPlay:(id)sender {
    long long stt = TROverlayState(self);
    id err = nil; @try { Ivar ei = class_getInstanceVariable([self class], "_error"); err = ei ? object_getIvar(self, ei) : nil; } @catch (NSException *e) {}
    BOOL rec = [err respondsToSelector:@selector(playbackErrorIsRecoverable)] ? ((BOOL (*)(id, SEL))objc_msgSend)(err, @selector(playbackErrorIsRecoverable)) : NO;
    NSLog(@"[TubeReplacer] play button: state=%lld error=%@ recoverable=%d", stt, err ? [err description] : @"-", rec);
    if (stt == 8 && !rec) {
        Class ev = NSClassFromString(@"YTPlayerTapToRetryResponderEvent");
        if ([ev respondsToSelector:@selector(eventWithFirstResponder:)]) {
            id e = [ev performSelector:@selector(eventWithFirstResponder:) withObject:self];
            [e performSelector:@selector(send)];
            NSLog(@"[TubeReplacer] play button: error state, sent tap-to-retry");
            return;
        }
    }
    %orig;
}
- (void)didPressPause:(id)sender { NSLog(@"[TubeReplacer] pause button: state=%lld", TROverlayState(self)); %orig; }
// the center play / pause button: 15.x/16.x pick a controls visibility without it while the full screen engagement overlay
// (the bar the bridge adds) says it is available / expanded, so the button never shows outside full screen
- (BOOL)shouldShowCenterControls {
    BOOL r = %orig;
    if (r) return r;
    BOOL end = [self respondsToSelector:@selector(isAutonavEndscreenActivated)] && ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(isAutonavEndscreenActivated));
    long long vis = -1; @try { Ivar iv = class_getInstanceVariable([self class], "_videoControlsVisibility"); if (iv) vis = *(long long *)((char *)(__bridge void *)self + ivar_getOffset(iv)); } @catch (NSException *e) {}
    static int n = 0;
    if (n++ < 6) NSLog(@"[TubeReplacer] center controls: app says hidden (visibility %lld, end screen %d, state %lld)%@", vis, end, TROverlayState(self), end ? @"" : @" -> shown");
    return !end;
}
- (void)playerDidFailWithError:(id)error { NSLog(@"[TubeReplacer] player overlay: failed %@", error); %orig; }
%end
%end
// the center play / pause button only takes touches inside a rectangle of its _currentTapTargetSize around its middle; that size
// comes from a server setting that no longer arrives, so it stays 0x0 and the button never gets a tap (15.x/16.x): use its bounds then
%group PlaybackTapTarget
%hook YTPlaybackButton
- (BOOL)pointInside:(CGPoint)pt withEvent:(id)ev {
    BOOL r = %orig;
    if (r) return r;
    CGSize ts = CGSizeZero;
    @try { Ivar iv = class_getInstanceVariable([self class], "_currentTapTargetSize"); if (iv) ts = *(CGSize *)((char *)(__bridge void *)self + ivar_getOffset(iv)); } @catch (NSException *e) {}
    if (ts.width >= 1 && ts.height >= 1) return r;
    BOOL in = CGRectContainsPoint([(UIView *)self bounds], pt);
    static int n = 0;
    if (in && n++ < 3) NSLog(@"[TubeReplacer] play button: no tap target size (%.0fx%.0f), using its bounds", ts.width, ts.height);
    return in;
}
%end
%end
// 16.x: at launch the Library tab is first answered by the app itself (its offline library, the phone list) instead of the server's
// page: no local answer for the Library, it always loads from the bridge
%group LibraryNoLocal
%hook YTAppBrowseServiceLibraryResponseProvider
- (void)getInitialResponseForBrowseRequest:(id)req withBrowseID:(NSString *)bid continuationToken:(id)tok withProviderBlock:(void (^)(id))block {
    if (!tok && block) {
        NSLog(@"[TubeReplacer] library: no local first answer for %@, loading it from the bridge", bid ?: @"(library)");
        block(nil);
        return;
    }
    %orig;
}
%end
%end

// The Shorts tab opens the Shorts player on top instead of a page, but the tab bar still marks Shorts as the selected tab.
// Tapping a selected tab does nothing, so after closing the player Shorts could not be opened again: hand the tap the previous tab's state.
%group ShortsPivot
%hook YTPivotBarViewController
- (void)didTapItemWithRenderer:(id)r {
    static NSString *lastTab = nil;
    NSString *pid = [r respondsToSelector:@selector(pivotIdentifier)] ? [r performSelector:@selector(pivotIdentifier)] : nil;
    NSString *sel = [self respondsToSelector:@selector(selectedPivotIdentifier)] ? [self performSelector:@selector(selectedPivotIdentifier)] : nil;
    if ([pid isEqualToString:@"FEshorts"] || [pid isEqualToString:@"FEuploads"]) {
        // the tab bar keeps each tab's screens: with a cache for Shorts it shows that instead of sending the reelWatchEndpoint again
        SEL rc = @selector(resetViewControllersCacheForPivotIdentifiers:);
        if ([self respondsToSelector:rc]) [self performSelector:rc withObject:@[pid]];
        BOOL onTop = [sel isEqualToString:@"FEshorts"] || [sel isEqualToString:@"FEuploads"];
        if ([sel length] && !onTop) { [lastTab release]; lastTab = [sel copy]; }
        if (onTop && [lastTab length] && [self respondsToSelector:@selector(setSelectedPivotIdentifier:)]) {
            NSLog(@"[TubeReplacer] shorts tab: tapped again, reopening the player");
            [self performSelector:@selector(setSelectedPivotIdentifier:) withObject:lastTab];
        }
    } else if ([pid length]) { [lastTab release]; lastTab = [pid copy]; }
    %orig;
}
%end
%end

%group TeaserReplies
%hook YTTeaserRepliesView
- (void)layoutSubviews {
    %orig;
    @try {
        UIButton *b = [self valueForKey:@"allRepliesButton"];
        if ([b isKindOfClass:[UIView class]]) {
            UIColor *blue = [UIColor colorWithRed:0.09 green:0.47 blue:0.78 alpha:1.0];
            if ([b respondsToSelector:@selector(setTitleColor:forState:)]) {
                [b setTitleColor:blue forState:UIControlStateNormal];
                [b setTitleColor:[blue colorWithAlphaComponent:0.6] forState:UIControlStateHighlighted];
            }
            if ([b respondsToSelector:@selector(titleLabel)] && b.titleLabel) b.titleLabel.textColor = blue;
        }
    } @catch (NSException *e) {}
}
%end
%end


// 18.x / 19.x: the InnerTube transport is YTInnerTubeServiceImpl (and YTAccountScopedInnerTubeServiceImpl). Two entry points:
//   performHTTPRequest:service:withIdentity:...:fetcherCompletionBlock:  block(NSData *data, id response, NSError *error)
//   performHTTPRequest:withIdentity:...valueHandler:completionHandler:... valueHandler(NSData *), completionHandler(NSError *)
// The argument lists differ per class and version, so read the positions from the selector (as the 14.44 generic hook does).
typedef struct { IMP orig; NSArray *parts; BOOL stream; } TRITSlot;
static TRITSlot gIT[6];
static NSInteger TRITIndex(NSArray *parts, NSString *suffix) {
    for (NSUInteger i = 0; i < [parts count] && i < 8; i++) if ([parts[i] hasSuffix:suffix]) return (NSInteger)i;
    return -1;
}
static BOOL TRITIntercept(int slot, id self_, id *args) {
    NSArray *parts = gIT[slot].parts;
    if (!args[0]) return NO;
    NSInteger iId = TRITIndex(parts, @"withIdentity");
    if (iId >= 0) TRRememberIdentity(self_, args[iId]);
    if (gIT[slot].stream) {
        NSInteger iV = TRITIndex(parts, @"valueHandler"), iC = TRITIndex(parts, @"completionHandler");
        if (iV < 0 || iC < 0) return NO;
        id vh = TRHeapBlock(args[iV]), ch = TRHeapBlock(args[iC]);
        NSURLRequest *req0 = args[0];
        return TRBridgeIntercept(self_, args[0], nil,
            ^(id result) { if (result) TRSafeBlock1(vh, result); TRSafeBlock1(ch, nil); },
            ^(NSError *e) { NSLog(@"[TubeReplacer] bridge: streamed %@ failed: %@", [[req0 URL] path], e); TRSafeBlock1(ch, e ?: TRError(305, @"Request failed.")); });
    }
    NSInteger iB = TRITIndex(parts, @"fetcherCompletionBlock");
    if (iB < 0) return NO;
    id fb = TRHeapBlock(args[iB]);
    return TRBridgeIntercept(self_, args[0], nil,
        ^(id result) { TRSafeBlock3(fb, result ?: [NSData data], nil, nil); },
        ^(NSError *e) { TRSafeBlock3(fb, nil, nil, e ?: TRError(305, @"Request failed.")); });
}
#define TR_IT_HOOK(N) \
static void tr_it##N(id self_, SEL _cmd, id a0, id a1, id a2, id a3, id a4, id a5, id a6, id a7) { \
    id args[8] = { a0, a1, a2, a3, a4, a5, a6, a7 }; \
    if (TRITIntercept(N, self_, args)) return; \
    ((void (*)(id, SEL, id, id, id, id, id, id, id, id))gIT[N].orig)(self_, _cmd, a0, a1, a2, a3, a4, a5, a6, a7); \
}
TR_IT_HOOK(0) TR_IT_HOOK(1) TR_IT_HOOK(2) TR_IT_HOOK(3) TR_IT_HOOK(4) TR_IT_HOOK(5)
static IMP gITFns[6] = { (IMP)tr_it0, (IMP)tr_it1, (IMP)tr_it2, (IMP)tr_it3, (IMP)tr_it4, (IMP)tr_it5 };
static int TRInstallV18Transport(void) {
    int used = 0;
    for (NSString *cn in @[@"YTInnerTubeServiceImpl", @"YTAccountScopedInnerTubeServiceImpl"]) {
        Class k = NSClassFromString(cn);
        if (!k) continue;
        unsigned n = 0; Method *ms = class_copyMethodList(k, &n);
        for (unsigned i = 0; i < n && used < 6; i++) {
            NSString *nm = NSStringFromSelector(method_getName(ms[i]));
            if (![nm hasPrefix:@"performHTTPRequest:"] || [nm rangeOfString:@"withIdentity:"].location == NSNotFound) continue;
            BOOL stream = [nm rangeOfString:@"valueHandler:"].location != NSNotFound && [nm rangeOfString:@"completionHandler:"].location != NSNotFound;
            BOOL fetch = [nm hasSuffix:@"fetcherCompletionBlock:"];
            if (!stream && !fetch) continue;
            NSArray *parts = [nm componentsSeparatedByString:@":"];
            if ([parts count] - 1 > 8) { NSLog(@"[TubeReplacer] InnerTube bridge: %@ has too many arguments", nm); continue; }
            gIT[used].parts = [parts retain]; gIT[used].stream = stream;
            MSHookMessageEx(k, method_getName(ms[i]), gITFns[used], &gIT[used].orig);
            NSLog(@"[TubeReplacer] InnerTube bridge installed (18.x %@ transport %@ on %@)", stream ? @"streamed" : @"fetcher", nm, cn);
            used++;
        }
        free(ms);
    }
    return used;
}

// 14.44+ moved the InnerTube transport selector again. Find the method by its shape (performHTTPRequest:withIdentity:...dataBlock:errorBlock:...)
// and read the positions of the arguments from the selector, so a new variant does not need a new hook.
static IMP gGenOrig = NULL; static NSArray *gGenParts = nil;
static void tr_gen(id self_, SEL _cmd, id a0, id a1, id a2, id a3, id a4, id a5, id a6, id a7) {
    id args[8] = { a0, a1, a2, a3, a4, a5, a6, a7 };
    NSInteger iDB = -1, iEB = -1, iId = -1;
    for (NSUInteger i = 0; i < [gGenParts count] && i < 8; i++) {
        NSString *pt = gGenParts[i];
        if ([pt hasSuffix:@"dataBlock"]) iDB = i; else if ([pt hasSuffix:@"errorBlock"]) iEB = i; else if ([pt hasSuffix:@"withIdentity"]) iId = i;
    }
    if (iDB >= 0 && iEB >= 0 && a0) {
        id db = TRHeapBlock(args[iDB]), eb = TRHeapBlock(args[iEB]);
        if (iId >= 0) TRRememberIdentity(self_, args[iId]);
        BOOL handled = TRBridgeIntercept(self_, a0, nil, ^(id result) { TRSafeBlock1(db, result); }, ^(NSError *e) { TRSafeBlock1(eb, e); });
        if (handled) return;
    }
    ((void (*)(id, SEL, id, id, id, id, id, id, id, id))gGenOrig)(self_, _cmd, a0, a1, a2, a3, a4, a5, a6, a7);
}
// 14.x streamed InnerTube requests (watch next / player ...): performHTTPRequest:withIdentity:valueHandler:completionHandler:retryEnabled:
// The valueHandler takes the response bytes, the completionHandler the error (nil on success).
static IMP gStrOrig = NULL; static NSArray *gStrParts = nil;
static void tr_gen_stream(id self_, SEL _cmd, id a0, id a1, id a2, id a3, id a4, id a5, id a6, id a7) {
    id args[8] = { a0, a1, a2, a3, a4, a5, a6, a7 };
    NSInteger iV = -1, iC = -1, iId = -1;
    for (NSUInteger i = 0; i < [gStrParts count] && i < 8; i++) {
        NSString *pt = gStrParts[i];
        if ([pt hasSuffix:@"valueHandler"]) iV = i; else if ([pt hasSuffix:@"completionHandler"]) iC = i; else if ([pt hasSuffix:@"withIdentity"]) iId = i;
    }
    if (iV >= 0 && iC >= 0 && a0) {
        id vh = TRHeapBlock(args[iV]), ch = TRHeapBlock(args[iC]);
        if (iId >= 0) TRRememberIdentity(self_, args[iId]);
        BOOL handled = TRBridgeIntercept(self_, a0, nil,
            ^(id result) { if (result) TRSafeBlock1(vh, result); TRSafeBlock1(ch, nil); },
            ^(NSError *e) { TRSafeBlock1(ch, e); });
        if (handled) return;
    }
    ((void (*)(id, SEL, id, id, id, id, id, id, id, id))gStrOrig)(self_, _cmd, a0, a1, a2, a3, a4, a5, a6, a7);
}
static void TRInstallStreamTransport(Class cls) {
    for (Class k = cls; k; k = class_getSuperclass(k)) {
        unsigned n = 0; Method *ms = class_copyMethodList(k, &n);
        for (unsigned i = 0; i < n; i++) {
            NSString *nm = NSStringFromSelector(method_getName(ms[i]));
            if ([nm hasPrefix:@"performHTTPRequest:"]) NSLog(@"[TubeReplacer] InnerTube stream candidate on %s: %@", class_getName(k), nm);
            if (![nm hasPrefix:@"performHTTPRequest:"] || [nm rangeOfString:@"withIdentity:"].location == NSNotFound || [nm rangeOfString:@"valueHandler:"].location == NSNotFound || [nm rangeOfString:@"completionHandler:"].location == NSNotFound) continue;
            NSArray *parts = [nm componentsSeparatedByString:@":"];
            if ([parts count] - 1 > 8) continue;
            gStrParts = [parts retain];
            MSHookMessageEx(k, method_getName(ms[i]), (IMP)tr_gen_stream, &gStrOrig);
            NSLog(@"[TubeReplacer] InnerTube bridge installed (streamed transport %@ on %s)", nm, class_getName(k));
            free(ms); return;
        }
        free(ms);
    }
}
static BOOL TRInstallGenericTransport(Class cls) {
    for (Class k = cls; k; k = class_getSuperclass(k)) {
        unsigned n = 0; Method *ms = class_copyMethodList(k, &n);
        for (unsigned i = 0; i < n; i++) {
            NSString *nm = NSStringFromSelector(method_getName(ms[i]));
            if (![nm hasPrefix:@"performHTTPRequest:"]) continue;
            NSLog(@"[TubeReplacer] InnerTube transport candidate on %s: %@", class_getName(k), nm);
            if ([nm rangeOfString:@"withIdentity:"].location == NSNotFound || [nm rangeOfString:@"dataBlock:"].location == NSNotFound || [nm rangeOfString:@"errorBlock:"].location == NSNotFound) continue;
            NSArray *parts = [nm componentsSeparatedByString:@":"];
            if ([parts count] - 1 > 8) continue;
            gGenParts = [parts retain];
            MSHookMessageEx(k, method_getName(ms[i]), (IMP)tr_gen, &gGenOrig);
            NSLog(@"[TubeReplacer] InnerTube bridge installed (generic transport %@ on %s)", nm, class_getName(k));
            free(ms); return YES;
        }
        free(ms);
    }
    return NO;
}
// 15.x-17.x: account-scoped requests (the Shorts player's reel_item_watch / reel_watch_sequence ...) go through
// YTAccountScopedBaseInnerTubeService, a sibling of YTBaseInnerTubeService, so they never reached the bridge
static void (*orig_as_data)(id, SEL, id, id, id, id, id, BOOL);
static void tr_as_data(id self_, SEL _cmd, id httpReq, id service, id identity, id dataBlock, id errorBlock, BOOL retry) {
    id db = TRHeapBlock(dataBlock), eb = TRHeapBlock(errorBlock);
    TRRememberIdentity(self_, identity);
    BOOL handled = TRBridgeIntercept(self_, httpReq, nil, ^(id result) { TRSafeBlock1(db, result); }, ^(NSError *e) { TRSafeBlock1(eb, e); });
    if (!handled) orig_as_data(self_, _cmd, httpReq, service, identity, dataBlock, errorBlock, retry);
}
static void (*orig_as_stream)(id, SEL, id, id, id, id, BOOL);
static void tr_as_stream(id self_, SEL _cmd, id httpReq, id identity, id valueHandler, id completionHandler, BOOL retry) {
    id vh = TRHeapBlock(valueHandler), ch = TRHeapBlock(completionHandler);
    TRRememberIdentity(self_, identity);
    BOOL handled = TRBridgeIntercept(self_, httpReq, nil,
        ^(id result) { if (result) TRSafeBlock1(vh, result); TRSafeBlock1(ch, nil); },
        ^(NSError *e) { TRSafeBlock1(ch, e); });
    if (!handled) orig_as_stream(self_, _cmd, httpReq, identity, valueHandler, completionHandler, retry);
}
static void TRInstallAccountScopedTransport(void) {
    Class as = NSClassFromString(@"YTAccountScopedBaseInnerTubeService");
    if (!as) return;
    SEL ds = NSSelectorFromString(@"performHTTPRequest:service:withIdentity:dataBlock:errorBlock:retryEnabled:");
    SEL ss = NSSelectorFromString(@"performHTTPRequest:withIdentity:valueHandler:completionHandler:retryEnabled:");
    Method dm = class_getInstanceMethod(as, ds), sm = class_getInstanceMethod(as, ss);
    // only methods the class itself declares (an inherited one is already hooked on its own class)
    BOOL ownD = NO, ownS = NO;
    unsigned n = 0; Method *ms = class_copyMethodList(as, &n);
    for (unsigned i = 0; i < n; i++) { if (ms[i] == dm) ownD = YES; if (ms[i] == sm) ownS = YES; }
    free(ms);
    if (dm && ownD) MSHookMessageEx(as, ds, (IMP)tr_as_data, (IMP *)&orig_as_data);
    if (sm && ownS) MSHookMessageEx(as, ss, (IMP)tr_as_stream, (IMP *)&orig_as_stream);
    NSLog(@"[TubeReplacer] InnerTube bridge: account-scoped transport data=%d stream=%d", ownD, ownS);
}
static void (*orig_v14)(id, SEL, id, id, id, id, BOOL, BOOL);
static void tr_v14(id self_, SEL _cmd, id httpReq, id identity, id dataBlock, id errorBlock, BOOL retry, BOOL nilSignedOut) {
    id db = TRHeapBlock(dataBlock), eb = TRHeapBlock(errorBlock);
    TRRememberIdentity(self_, identity);
    BOOL handled = TRBridgeIntercept(self_, httpReq, nil, ^(id result) { TRSafeBlock1(db, result); }, ^(NSError *e) { TRSafeBlock1(eb, e); });
    if (!handled) orig_v14(self_, _cmd, httpReq, identity, dataBlock, errorBlock, retry, nilSignedOut);
}


// YouTube Studio fetches its InnerTube protobufs with its own GTMHTTPFetcher (KATProtoService), which none of the hooks above see.
// Take those requests at the URL protocol level: the bridge answers them, anything it declines goes on to the real server.
@interface TRStudioProtocol : NSURLProtocol
@end
@implementation TRStudioProtocol {
    NSURLConnection *_pass;
}
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if ([NSURLProtocol propertyForKey:@"TRStudioPass" inRequest:request]) return NO;
    NSURL *u = [request URL];
    return [[u host] hasSuffix:@"googleapis.com"] && [[u path] rangeOfString:@"/youtubei/v1/"].location != NSNotFound;
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
    NSMutableURLRequest *req = [[[self request] mutableCopy] autorelease];
    if (![req HTTPBody] && [req HTTPBodyStream]) {
        NSMutableData *all = [NSMutableData data]; NSInputStream *st = [req HTTPBodyStream]; [st open];
        uint8_t buf[4096]; NSInteger n;
        while ((n = [st read:buf maxLength:sizeof buf]) > 0) [all appendBytes:buf length:n];
        [st close]; [req setHTTPBody:all]; [req setHTTPBodyStream:nil];
    }
    NSLog(@"[TubeReplacer] studio request: %@ (%lu body bytes)", [[req URL] absoluteString], (unsigned long)[[req HTTPBody] length]);
    __block TRStudioProtocol *me = [self retain];
    BOOL handled = NO;
    @try {
        handled = TRBridgeIntercept(nil, req, nil,
            ^(id result) {
                NSData *d = [result isKindOfClass:[NSData class]] ? result : ([result respondsToSelector:@selector(data)] ? [result performSelector:@selector(data)] : [NSData data]);
                NSHTTPURLResponse *resp = [[[NSHTTPURLResponse alloc] initWithURL:[req URL] statusCode:200 HTTPVersion:@"HTTP/1.1"
                    headerFields:@{ @"Content-Type": @"application/x-protobuf", @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)[d length]] }] autorelease];
                [[me client] URLProtocol:me didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
                [[me client] URLProtocol:me didLoadData:d];
                [[me client] URLProtocolDidFinishLoading:me];
                [me release];
            },
            ^(NSError *e) {
                [[me client] URLProtocol:me didFailWithError:e ?: TRError(305, @"Request failed.")];
                [me release];
            });
    } @catch (NSException *ex) { NSLog(@"[TubeReplacer] studio request threw %@", ex); }
    if (!handled) {
        [me release];
        NSMutableURLRequest *pass = [[req mutableCopy] autorelease];
        [NSURLProtocol setProperty:@YES forKey:@"TRStudioPass" inRequest:pass];
        _pass = [[NSURLConnection alloc] initWithRequest:pass delegate:self startImmediately:YES];
    }
}
- (void)stopLoading { [_pass cancel]; [_pass release]; _pass = nil; }
- (void)connection:(NSURLConnection *)c didReceiveResponse:(NSURLResponse *)r { [[self client] URLProtocol:self didReceiveResponse:r cacheStoragePolicy:NSURLCacheStorageNotAllowed]; }
- (void)connection:(NSURLConnection *)c didReceiveData:(NSData *)d { [[self client] URLProtocol:self didLoadData:d]; }
- (void)connectionDidFinishLoading:(NSURLConnection *)c { [[self client] URLProtocolDidFinishLoading:self]; }
- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e { [[self client] URLProtocol:self didFailWithError:e]; }
@end

// Studio 1.6+ / 17.x fetch their protobuf requests with GTMSessionFetcher (NSURLSession), which only sees an NSURLProtocol that
// is listed on its session configuration: add ours to every session the app creates.
static NSURLSession *(*orig_sessCfg3)(id, SEL, NSURLSessionConfiguration *, id, NSOperationQueue *);
static NSURLSession *(*orig_sessCfg1)(id, SEL, NSURLSessionConfiguration *);
static void TRAddStudioProtocol(NSURLSessionConfiguration *cfg) {
    if (!cfg) return;
    @try {
        NSArray *cur = cfg.protocolClasses ?: [NSArray array];
        if ([cur containsObject:[TRStudioProtocol class]]) return;
        NSMutableArray *a = [NSMutableArray arrayWithObject:[TRStudioProtocol class]]; [a addObjectsFromArray:cur];
        cfg.protocolClasses = a;
        static int logged = 0; if (logged++ < 3) NSLog(@"[TubeReplacer] studio: URL protocol added to a session configuration");
    } @catch (NSException *e) {}
}
static NSURLSession *tr_sessCfg3(id self_, SEL _cmd, NSURLSessionConfiguration *cfg, id delegate, NSOperationQueue *q) { TRAddStudioProtocol(cfg); return orig_sessCfg3(self_, _cmd, cfg, delegate, q); }
static NSURLSession *tr_sessCfg1(id self_, SEL _cmd, NSURLSessionConfiguration *cfg) { TRAddStudioProtocol(cfg); return orig_sessCfg1(self_, _cmd, cfg); }

// YouTube Studio (ytcreator): every request ends in YTBaseNetworkService's
// performHTTPRequest:withAuthorizer:backgroundCompletionBlock:retryConfig: (completion block: data, error). The Apiary transport the
// other apps are hooked at is not on its path, so take the InnerTube requests here.
static void (*orig_bg)(id, SEL, id, id, id, id);
static void tr_bg(id self_, SEL _cmd, id httpReq, id authorizer, id completion, id retryConfig) {
    NSString *us = [[(NSURLRequest *)httpReq URL] absoluteString];
    NSLog(@"[TubeReplacer] studio request: %@", us);
    if ([us rangeOfString:@"/youtubei/v1/"].location != NSNotFound && completion) {
        id cb = TRHeapBlock(completion);
        BOOL handled = TRBridgeIntercept(self_, httpReq, nil,
            ^(id result) { TRSafeBlock2(cb, result, nil); },
            ^(NSError *e) { TRSafeBlock2(cb, nil, e ?: TRError(305, @"Request failed.")); });
        if (handled) return;
    }
    orig_bg(self_, _cmd, httpReq, authorizer, completion, retryConfig);
}

%ctor {
    @autoreleasepool {
        if (!TRBridgeEnabled()) return;
        %init;
        // start looking for a short now, so the Shorts tab can open the vertical player when the tab bar is built
        if (TRHasShorts()) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_global_queue(0, 0), ^{ TRShortsSeed(); });
        if (NSClassFromString(@"YTDistillerService") && !NSClassFromString(@"YTCommentThreadCellController")) { %init(Distiller); }
        if (NSClassFromString(@"YTCommentThreadCellController")) { %init(Replies11); }
        if (majorVersion() >= 11 && NSClassFromString(@"YTSubscribeSwitchController")) {
            if ([NSClassFromString(@"YTSubscribeSwitchController") instancesRespondToSelector:@selector(updateSubscribeSwitchContainerWithToggleButtonAnimated:)]) { %init(SwitchLook); }
            if ([NSClassFromString(@"YTSubscribeSwitchController") instancesRespondToSelector:@selector(updateSubscribeSwitchContainerWithNotificationButtonAnimated:)]) { %init(SwitchLook15); }
        }
        if (majorVersion() >= 11 && [NSClassFromString(@"YTCompactChannelCell") instancesRespondToSelector:@selector(enableSubscribeSwitch)]) { %init(CompactChannelLook); }
        if (NSClassFromString(@"YTSectionReloadCommandHandler")) %init(ChanChipReload);
        if (majorVersion() == 14 && [NSClassFromString(@"YTVideoWithContextNode") respondsToSelector:@selector(cellSizeForEntry:size:)]) %init(V14CardSpace);
        if (majorVersion() == 14 && NSClassFromString(@"YTRelatedVideosViewController")) {
            TRForceConfigFlag(@"YTIMainAppHotConfig", @"iosEnableFullscreenRelatedsCustomSafeAreaInsets", YES);
            TRForceConfigFlag(@"YTIMainAppHotConfig", @"iosEnableFullscreenRelatedsSwipeToExpandFix", YES);
            TRForceConfigFlag(@"YTIMainAppHotConfig", @"disableFullscreenRelatedsForNonLandscapeMobile", NO);
            TRForceConfigFlag(@"YTIMainAppColdConfig", @"fullscreenEngagementTapToOpenEnabled", YES);
            %init(V14Relateds);
        }
        if (TRIsKidsApp() && NSClassFromString(@"MLStreamManifest") && [NSClassFromString(@"MLStreamManifest") instancesRespondToSelector:@selector(filterStreamsByScreenSizeAndNetworkStatus:requiresHLSOnCellNetworks:)]) %init(KidsHD);
        if (TRWantsSortMenu() && [NSClassFromString(@"YTColdConfig") instancesRespondToSelector:@selector(isChannelSortEnabled)]) %init(ChannelSortFlag);
        if ((TRWantsPills() || TRPrePillEra()) && NSClassFromString(@"YTC4TabbedHeaderViewController")) %init(AboutTap);
        if ((TRPrePillEra() || (majorVersion() >= 15 && majorVersion() <= 19)) && NSClassFromString(@"YTCommentsHeaderView") && NSClassFromString(@"YTCommentsHeaderCellController")) %init(CommentsTeaser);
        if (TRWantsPills() && NSClassFromString(@"YTSlimVideoScrollableDetailsActionsView") && NSClassFromString(@"YTSlimVideoDetailsActionView")) { %init(PillBar); NSLog(@"[TubeReplacer] watch page: pill buttons on"); }
        if ([NSClassFromString(@"YTReelPlayerViewController") instancesRespondToSelector:@selector(showErrorViewWithError:errorType:)]
            && [NSClassFromString(@"YTReelPlayerViewController") instancesRespondToSelector:@selector(playbackController:didFailWithError:)]) { %init(ReelDiag); }
        if (0 && [NSClassFromString(@"YTReelShelfItemView") instancesRespondToSelector:@selector(reelThumbnail)]) { %init(ShortsShelfLook); } // videoType 2 does it properly
        { id d = [[NSUserDefaults standardUserDefaults] objectForKey:@"TRAutoplayOn"]; if (d) { gTRAutoplayOn = [d intValue] ? 1 : 0; gTRAutoplayExplicit = YES; } }
        if ([NSClassFromString(@"YTWatchPlaybackController") instancesRespondToSelector:@selector(shouldAutonavToNextVideo)]) { %init(AutoplayGate); }
        if (majorVersion() >= 11 && majorVersion() <= 13 && [NSClassFromString(@"YTSettings") instancesRespondToSelector:@selector(autonavSettingsState)]
            && [NSClassFromString(@"YTAutonavController") instancesRespondToSelector:@selector(playAutonav)]
            && [NSClassFromString(@"YTAutonavEndscreenController") instancesRespondToSelector:@selector(shouldStartCountdown)]) { %init(Autoplay13); }
        if ([NSClassFromString(@"YTSettings") instancesRespondToSelector:@selector(isAutoplayEnabled)]) { %init(AutoplaySettings); }
        else if ([NSClassFromString(@"YTAutonavStateEntityModel") instancesRespondToSelector:@selector(isAutonavOn)]) { %init(AutoplayEntity); }
        { Class ov = NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController");
          if ([ov instancesRespondToSelector:@selector(isAutoplayEnabled)] && [ov instancesRespondToSelector:@selector(didToggleAutoplay:autonavSettingsState:)]) { %init(AutoplayOverlay); } }
        if (majorVersion() == 12 && NSClassFromString(@"YTCreatorEndscreenViewController")) { %init(EndCardImages); }
        if (NSClassFromString(@"YTAddToPlaylistController")) { %init(AddToDiag); }
        if (majorVersion() >= 15 && NSClassFromString(@"YTPivotBarViewController")) { %init(ShortsPivot); }
        if ((majorVersion() == 15 || majorVersion() == 16) && [NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController") instancesRespondToSelector:@selector(didPressPlay:)]
            && class_getInstanceVariable(NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController"), "_playerState")) { %init(PlayRetry); }
        if (class_getInstanceVariable(NSClassFromString(@"YTPlaybackButton"), "_currentTapTargetSize")) { %init(PlaybackTapTarget); }
        if (majorVersion() >= 11 && majorVersion() <= 13 && NSClassFromString(@"YTChannelListSubMenuView")) { %init(SubStripDark); }
        if (majorVersion() == 13 && TRIsPad() && [NSClassFromString(@"YTAppInnerTubeControllerFactory") instancesRespondToSelector:@selector(controllerForNavigationEndpoint:parentResponder:)]
            && [NSClassFromString(@"YTIBrowseRequest") respondsToSelector:@selector(browseIDForLibraryTab)] && NSClassFromString(@"YTWrapperSplitViewController")) { %init(SubsSplit13); }
        if (majorVersion() >= 11 && majorVersion() <= 13 && [NSClassFromString(@"YTChannelListSubMenuAvatarViewController") instancesRespondToSelector:@selector(loadWithModel:)]
            && [NSClassFromString(@"YTChannelListSubMenuAvatarView") instancesRespondToSelector:@selector(setStatus:)] && 0) { %init(SubStripLive); } // red ring: off, the app's own red dot is wanted
        if (majorVersion() == 16 && [[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad && NSClassFromString(@"YTGridVideoView")) { %init(GridAvatars); }
        if (majorVersion() >= 16 && majorVersion() <= 17 && [NSClassFromString(@"YTSearchResultsViewController") instancesRespondToSelector:@selector(updateNavBar)]) { %init(SearchNav16); }
        if (NSClassFromString(@"MLScreenSizeFormatConstraint")) { %init(ScreenSizeAny); }
        if (majorVersion() == 10 && [NSClassFromString(@"MLStreamManifest") instancesRespondToSelector:NSSelectorFromString(@"filterStreamsByScreenSizeAndNetworkStatus:requiresHLSOnCellNetworks:")]) { %init(AllQualities10); }
        if (0 && majorVersion() == 16 && [[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad && NSClassFromString(@"YTRefactoredWrapperSplitViewController") // off: the split lost the top bar and its taps
            && [NSClassFromString(@"YTBrowseViewController") instancesRespondToSelector:@selector(browseIdentifier)]) { %init(LibrarySplit); }
        if ((majorVersion() == 15 || majorVersion() == 16) && [NSClassFromString(@"YTAppBrowseServiceLibraryResponseProvider") instancesRespondToSelector:@selector(getInitialResponseForBrowseRequest:withBrowseID:continuationToken:withProviderBlock:)]) { %init(LibraryNoLocal); }
        // 15.x top bar bell left off on request; 16.x gets its own bell from the top bar renderer (see the mobileTopbarRenderer buttons)
        if (majorVersion() >= 15 && majorVersion() <= 19 && NSClassFromString(@"YTHeaderContentComboViewController") && NSClassFromString(@"YTHeaderViewController") && NSClassFromString(@"YTUIResources")) { %init(TopbarBell16); }
        if (majorVersion() == 10 && NSClassFromString(@"GOOActionSheet")) { %init(SheetDiag); NSLog(@"[TubeReplacer] add-to diagnostics installed"); }
        if (majorVersion() == 11 && NSClassFromString(@"YTCompactPlaylistCell") && NSClassFromString(@"YTPlaylistThumbnailView")) { %init(AccountPlaylists); }
        if (NSClassFromString(@"YTTeaserRepliesView") && NSClassFromString(@"YTCommentThreadCellController")) {
            Class rr = NSClassFromString(@"YTICommentRepliesRenderer");
            if (!(rr && class_getInstanceMethod(rr, NSSelectorFromString(@"firstReply")))) { %init(TeaserReplies); }
        }
        Class ssoid = NSClassFromString(@"SSOIdentityPrivate");
        if (ssoid && class_getInstanceMethod(ssoid, @selector(auth))) {
            MSHookMessageEx(ssoid, @selector(auth), (IMP)tr_sso_auth, (IMP *)&orig_sso_auth);
            if (class_getInstanceMethod(ssoid, @selector(userFullName))) MSHookMessageEx(ssoid, @selector(userFullName), (IMP)tr_sso_fullName, (IMP *)&orig_sso_fullName);
            if (class_getInstanceMethod(ssoid, @selector(setAuth:))) MSHookMessageEx(ssoid, @selector(setAuth:), (IMP)tr_sso_setAuth, (IMP *)&orig_sso_setAuth);
        }
        Class yid = NSClassFromString(@"YTIdentity");
        if (yid && class_getInstanceMethod(yid, @selector(authorization)))
            MSHookMessageEx(yid, @selector(authorization), (IMP)tr_ytid_authorization, (IMP *)&orig_ytid_authorization);
        if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.google.ios.ytcreator"]) {
            SEL aSel = NSSelectorFromString(@"performHTTPRequest:withAuthorizer:backgroundCompletionBlock:retryConfig:");
            Class ac = NSClassFromString(@"YTBaseNetworkService") ?: NSClassFromString(@"YTBaseService");
            if (ac && class_getInstanceMethod(ac, aSel)) { MSHookMessageEx(ac, aSel, (IMP)tr_bg, (IMP *)&orig_bg); NSLog(@"[TubeReplacer] InnerTube bridge installed (Studio network transport on %@)", NSStringFromClass(ac)); }
            else NSLog(@"[TubeReplacer] InnerTube bridge: Studio network transport missing");
            [NSURLProtocol registerClass:[TRStudioProtocol class]];
            Class sessMeta = object_getClass([NSURLSession class]);
            SEL s3 = @selector(sessionWithConfiguration:delegate:delegateQueue:), s1 = @selector(sessionWithConfiguration:);
            if (class_getInstanceMethod(sessMeta, s3)) MSHookMessageEx(sessMeta, s3, (IMP)tr_sessCfg3, (IMP *)&orig_sessCfg3);
            if (class_getInstanceMethod(sessMeta, s1)) MSHookMessageEx(sessMeta, s1, (IMP)tr_sessCfg1, (IMP *)&orig_sessCfg1);
        }
        if (!NSClassFromString(@"YTBaseApiaryService") && !NSClassFromString(@"YTBaseInnerTubeService") && NSClassFromString(@"YTInnerTubeServiceImpl")) {
            if (!TRInstallV18Transport()) NSLog(@"[TubeReplacer] InnerTube bridge: 18.x transport methods missing");
            return;
        }
        Class c = NSClassFromString(@"YTBaseApiaryService");
        if (!c && NSClassFromString(@"YTBaseInnerTubeService")) {
            Class v12 = NSClassFromString(@"YTBaseInnerTubeService");
            SEL v12Sel = NSSelectorFromString(@"performHTTPRequest:withIdentity:dataBlock:errorBlock:retryEnabled:");
            SEL v14Sel = NSSelectorFromString(@"performHTTPRequest:withIdentity:dataBlock:errorBlock:retryEnabled:nilIdentityIsSignedOut:");
            SEL v1147Sel = NSSelectorFromString(@"performHTTPRequest:withIdentity:parser:dataBlock:errorBlock:retryEnabled:");
            if (class_getInstanceMethod(v12, v1147Sel)) {
                MSHookMessageEx(v12, v1147Sel, (IMP)tr_v1147, (IMP *)&orig_v1147);
                NSLog(@"[TubeReplacer] InnerTube bridge installed (11.47+ InnerTube service transport)");
            } else if (class_getInstanceMethod(v12, v14Sel)) {
                MSHookMessageEx(v12, v14Sel, (IMP)tr_v14, (IMP *)&orig_v14);
                NSLog(@"[TubeReplacer] InnerTube bridge installed (14.x InnerTube service transport)");
                TRInstallStreamTransport(v12);
            } else if (class_getInstanceMethod(v12, v12Sel)) {
                MSHookMessageEx(v12, v12Sel, (IMP)tr_v12, (IMP *)&orig_v12);
                NSLog(@"[TubeReplacer] InnerTube bridge installed (12.x InnerTube service transport)");
            } else { if (!TRInstallGenericTransport(v12)) NSLog(@"[TubeReplacer] InnerTube bridge: 12.x transport method missing"); TRInstallStreamTransport(v12); }
            if (majorVersion() >= 15) TRInstallAccountScopedTransport();
            return;
        }
        SEL dataSel  = NSSelectorFromString(@"performHTTPRequest:withRequest:parser:dataBlock:errorBlock:retryEnabled:");
        SEL retrySel = NSSelectorFromString(@"performHTTPRequest:withRequest:parser:responseBlock:errorBlock:retryEnabled:");
        SEL plainSel = NSSelectorFromString(@"performHTTPRequest:withRequest:parser:responseBlock:errorBlock:");

        if (class_getInstanceMethod(c, dataSel)) {
            // 10.x / 11.x: the responseBlock variant forwards here, and InnerTube services call this directly
            MSHookMessageEx(c, dataSel, (IMP)tr_data, (IMP *)&orig_data);
            NSLog(@"[TubeReplacer] InnerTube bridge installed (dataBlock transport)");
        } else if (class_getInstanceMethod(c, retrySel)) {
            MSHookMessageEx(c, retrySel, (IMP)tr_resp_retry, (IMP *)&orig_resp_retry);
            NSLog(@"[TubeReplacer] InnerTube bridge installed (responseBlock+retry transport)");
        } else if (class_getInstanceMethod(c, plainSel)) {
            MSHookMessageEx(c, plainSel, (IMP)tr_resp, (IMP *)&orig_resp);
            NSLog(@"[TubeReplacer] InnerTube bridge installed (responseBlock transport)");
        } else {
            NSLog(@"[TubeReplacer] InnerTube bridge: no transport method found");
        }
    }
}


// diagnostics for the comment buttons (v11): what the app does when a like / dislike / reply is tapped
%hook YTCommentBaseCellController
- (void)didPressLike:(id)a toggleButtonRenderer:(id)r {
    NSLog(@"[TubeReplacer] comment tap: like renderer=%@", [r class]);
    %orig;
}
- (void)didPressDislike:(id)a toggleButtonRenderer:(id)r {
    NSLog(@"[TubeReplacer] comment tap: dislike renderer=%@", [r class]);
    %orig;
}
- (void)didPressCreateReply:(id)a buttonRenderer:(id)r {
    NSLog(@"[TubeReplacer] comment tap: reply renderer=%@", [r class]);
    %orig;
}
%end
