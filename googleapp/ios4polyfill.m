// iOS 4.3 support for the Google YouTube app (1.0.x runs on iOS 4.3).
// Everything here only fills in what the running system lacks: on iOS 5+ the system's own
// implementations are used and nothing is added.
//  - NSJSONSerialization (iOS 5): a complete JSON reader / writer, reached through TRJSONClass()
//  - +[NSURLConnection sendAsynchronousRequest:queue:completionHandler:] (iOS 5)
//  - -[UIColor getRed:green:blue:alpha:] / getWhite:alpha: / getHue:saturation:brightness:alpha: (iOS 5)
//  - -[UIViewController presentViewController:animated:completion:] / dismissViewControllerAnimated:completion: (iOS 5)
//  - object subscripting (iOS 6) on every NSArray / NSDictionary, -[NSArray firstObject] (iOS 7 public),
//    -[UIImage imageWithRenderingMode:] (iOS 7, returns the image unchanged)
#define TR_IOS4COMPAT_IMPL 1
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <math.h>
#include <errno.h>
#ifdef TR_HAVE_TLS
#import "common/tls/TRTLS.h"
// a response for an answer that came through the tweak's own TLS (NSHTTPURLResponse has no public initializer before iOS 5)
@interface TRTLSHTTPResponse : NSHTTPURLResponse { NSInteger _trStatus; NSDictionary *_trHeaders; }
@end
@implementation TRTLSHTTPResponse
- (id)initWithURL:(NSURL *)u status:(NSInteger)st headers:(NSDictionary *)h {
    if ((self = [super initWithURL:u MIMEType:[h[@"content-type"] description] ?: @"application/octet-stream" expectedContentLength:-1 textEncodingName:nil])) { _trStatus = st; _trHeaders = [h copy]; }
    return self;
}
- (NSInteger)statusCode { return _trStatus; }
- (NSDictionary *)allHeaderFields { return _trHeaders; }
- (void)dealloc { [_trHeaders release]; [super dealloc]; }
@end
#endif

#pragma mark - JSON

@interface TRJSONPolyfill : NSObject
@end

static NSError *TRJSONError(NSString *msg, NSUInteger at) {
    return [NSError errorWithDomain:NSCocoaErrorDomain code:3840
                           userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@ around character %lu.", msg, (unsigned long)at] }];
}

typedef struct {
    const unsigned char *p, *end, *start;
    BOOL mutableContainers, mutableLeaves;
    NSString *err;
} TRJReader;

static void TRJSkip(TRJReader *r) {
    while (r->p < r->end && (*r->p == ' ' || *r->p == '\t' || *r->p == '\n' || *r->p == '\r')) r->p++;
}

static id TRJValue(TRJReader *r, int depth);

static int TRJHex(unsigned char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static NSString *TRJString(TRJReader *r) {
    // r->p is just past the opening quote
    const unsigned char *s = r->p;
    BOOL plain = YES;
    while (r->p < r->end && *r->p != '"') {
        if (*r->p == '\\') { plain = NO; r->p += 2; continue; }
        r->p++;
    }
    if (r->p >= r->end) { r->err = @"Unterminated string"; return nil; }
    const unsigned char *e = r->p;
    r->p++; // closing quote
    if (plain) {
        NSString *str = [[NSString alloc] initWithBytes:s length:(NSUInteger)(e - s) encoding:NSUTF8StringEncoding];
        if (!str) str = [[NSString alloc] initWithBytes:s length:(NSUInteger)(e - s) encoding:NSISOLatin1StringEncoding];
        return [str autorelease];
    }
    NSMutableData *buf = [NSMutableData dataWithCapacity:(NSUInteger)(e - s)];
    const unsigned char *q = s;
    while (q < e) {
        if (*q != '\\') {
            const unsigned char *run = q;
            while (q < e && *q != '\\') q++;
            [buf appendBytes:run length:(NSUInteger)(q - run)];
            continue;
        }
        q++;
        if (q >= e) break;
        unsigned char c = *q++;
        char out = 0;
        switch (c) {
            case '"': out = '"'; break;
            case '\\': out = '\\'; break;
            case '/': out = '/'; break;
            case 'b': out = '\b'; break;
            case 'f': out = '\f'; break;
            case 'n': out = '\n'; break;
            case 'r': out = '\r'; break;
            case 't': out = '\t'; break;
            case 'u': {
                if (e - q < 4) { r->err = @"Bad \\u escape"; return nil; }
                unsigned int cp = 0;
                for (int i = 0; i < 4; i++) { int h = TRJHex(q[i]); if (h < 0) { r->err = @"Bad \\u escape"; return nil; } cp = (cp << 4) | (unsigned int)h; }
                q += 4;
                if (cp >= 0xD800 && cp <= 0xDBFF && e - q >= 6 && q[0] == '\\' && q[1] == 'u') {
                    unsigned int lo = 0; BOOL ok = YES;
                    for (int i = 0; i < 4; i++) { int h = TRJHex(q[2 + i]); if (h < 0) { ok = NO; break; } lo = (lo << 4) | (unsigned int)h; }
                    if (ok && lo >= 0xDC00 && lo <= 0xDFFF) { cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00); q += 6; }
                }
                if (cp >= 0xD800 && cp <= 0xDFFF) cp = 0xFFFD; // lone surrogate
                unsigned char u[4]; NSUInteger n;
                if (cp < 0x80) { u[0] = (unsigned char)cp; n = 1; }
                else if (cp < 0x800) { u[0] = 0xC0 | (cp >> 6); u[1] = 0x80 | (cp & 0x3F); n = 2; }
                else if (cp < 0x10000) { u[0] = 0xE0 | (cp >> 12); u[1] = 0x80 | ((cp >> 6) & 0x3F); u[2] = 0x80 | (cp & 0x3F); n = 3; }
                else { u[0] = 0xF0 | (cp >> 18); u[1] = 0x80 | ((cp >> 12) & 0x3F); u[2] = 0x80 | ((cp >> 6) & 0x3F); u[3] = 0x80 | (cp & 0x3F); n = 4; }
                [buf appendBytes:u length:n];
                continue;
            }
            default: out = (char)c; break;
        }
        [buf appendBytes:&out length:1];
    }
    NSString *str = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
    if (!str) str = [[NSString alloc] initWithData:buf encoding:NSISOLatin1StringEncoding];
    return [str autorelease];
}

static id TRJNumber(TRJReader *r) {
    const unsigned char *s = r->p;
    BOOL isFloat = NO;
    if (r->p < r->end && (*r->p == '-' || *r->p == '+')) r->p++;
    while (r->p < r->end) {
        unsigned char c = *r->p;
        if (c >= '0' && c <= '9') { r->p++; continue; }
        if (c == '.' || c == 'e' || c == 'E' || c == '+' || c == '-') { isFloat = YES; r->p++; continue; }
        break;
    }
    NSUInteger len = (NSUInteger)(r->p - s);
    if (!len || len > 63) { r->err = @"Bad number"; return nil; }
    char tmp[64]; memcpy(tmp, s, len); tmp[len] = 0;
    if (!isFloat) {
        errno = 0;
        long long v = strtoll(tmp, NULL, 10);
        if (errno != ERANGE) return [NSNumber numberWithLongLong:v];
        if (tmp[0] != '-') { errno = 0; unsigned long long u = strtoull(tmp, NULL, 10); if (errno != ERANGE) return [NSNumber numberWithUnsignedLongLong:u]; }
    }
    return [NSNumber numberWithDouble:strtod(tmp, NULL)];
}

static id TRJValue(TRJReader *r, int depth) {
    if (depth > 512) { r->err = @"Too deeply nested"; return nil; }
    TRJSkip(r);
    if (r->p >= r->end) { r->err = @"Unexpected end of data"; return nil; }
    unsigned char c = *r->p;
    if (c == '{') {
        r->p++;
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        TRJSkip(r);
        if (r->p < r->end && *r->p == '}') { r->p++; return r->mutableContainers ? d : [NSDictionary dictionaryWithDictionary:d]; }
        while (1) {
            TRJSkip(r);
            if (r->p >= r->end || *r->p != '"') { r->err = @"Expected a key"; return nil; }
            r->p++;
            NSString *k = TRJString(r);
            if (!k) return nil;
            TRJSkip(r);
            if (r->p >= r->end || *r->p != ':') { r->err = @"Expected ':'"; return nil; }
            r->p++;
            id v = TRJValue(r, depth + 1);
            if (!v) return nil;
            [d setObject:v forKey:k];
            TRJSkip(r);
            if (r->p < r->end && *r->p == ',') { r->p++; continue; }
            if (r->p < r->end && *r->p == '}') { r->p++; break; }
            r->err = @"Expected ',' or '}'"; return nil;
        }
        return r->mutableContainers ? d : [NSDictionary dictionaryWithDictionary:d];
    }
    if (c == '[') {
        r->p++;
        NSMutableArray *a = [NSMutableArray array];
        TRJSkip(r);
        if (r->p < r->end && *r->p == ']') { r->p++; return r->mutableContainers ? a : [NSArray arrayWithArray:a]; }
        while (1) {
            id v = TRJValue(r, depth + 1);
            if (!v) return nil;
            [a addObject:v];
            TRJSkip(r);
            if (r->p < r->end && *r->p == ',') { r->p++; continue; }
            if (r->p < r->end && *r->p == ']') { r->p++; break; }
            r->err = @"Expected ',' or ']'"; return nil;
        }
        return r->mutableContainers ? a : [NSArray arrayWithArray:a];
    }
    if (c == '"') {
        r->p++;
        NSString *s = TRJString(r);
        return (s && r->mutableLeaves) ? [NSMutableString stringWithString:s] : s;
    }
    if (c == 't' && r->end - r->p >= 4 && !memcmp(r->p, "true", 4)) { r->p += 4; return [NSNumber numberWithBool:YES]; }
    if (c == 'f' && r->end - r->p >= 5 && !memcmp(r->p, "false", 5)) { r->p += 5; return [NSNumber numberWithBool:NO]; }
    if (c == 'n' && r->end - r->p >= 4 && !memcmp(r->p, "null", 4)) { r->p += 4; return [NSNull null]; }
    if (c == '-' || (c >= '0' && c <= '9')) return TRJNumber(r);
    r->err = @"Invalid value";
    return nil;
}

static void TRJWriteString(NSMutableData *out, NSString *s) {
    NSUInteger n = [s length];
    unichar *buf = malloc(sizeof(unichar) * (n ? n : 1));
    [s getCharacters:buf range:NSMakeRange(0, n)];
    NSMutableString *m = [NSMutableString stringWithCapacity:n + 2];
    [m appendString:@"\""];
    NSUInteger runStart = 0;
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = buf[i];
        NSString *esc = nil;
        switch (c) {
            case '"': esc = @"\\\""; break;
            case '\\': esc = @"\\\\"; break;
            case '\n': esc = @"\\n"; break;
            case '\r': esc = @"\\r"; break;
            case '\t': esc = @"\\t"; break;
            case '\b': esc = @"\\b"; break;
            case '\f': esc = @"\\f"; break;
            default: if (c < 0x20) esc = [NSString stringWithFormat:@"\\u%04x", c]; break;
        }
        if (esc) {
            if (i > runStart) [m appendString:[NSString stringWithCharacters:buf + runStart length:i - runStart]];
            [m appendString:esc];
            runStart = i + 1;
        }
    }
    if (n > runStart) [m appendString:[NSString stringWithCharacters:buf + runStart length:n - runStart]];
    [m appendString:@"\""];
    free(buf);
    [out appendData:[m dataUsingEncoding:NSUTF8StringEncoding]];
}

static BOOL TRJWrite(NSMutableData *out, id obj, int depth) {
    if (depth > 512) return NO;
    if ([obj isKindOfClass:[NSString class]]) { TRJWriteString(out, obj); return YES; }
    if ([obj isKindOfClass:[NSNull class]]) { [out appendBytes:"null" length:4]; return YES; }
    if ([obj isKindOfClass:[NSNumber class]]) {
        NSNumber *num = obj;
        const char *t = [num objCType];
        char tmp[64];
        if ((CFTypeRef)num == kCFBooleanTrue || (CFTypeRef)num == kCFBooleanFalse || (t && t[0] == 'c' && ([num intValue] == 0 || [num intValue] == 1) && CFGetTypeID((CFTypeRef)num) == CFBooleanGetTypeID())) {
            if ([num boolValue]) [out appendBytes:"true" length:4]; else [out appendBytes:"false" length:5];
            return YES;
        }
        if (t && (t[0] == 'f' || t[0] == 'd')) {
            double d = [num doubleValue];
            if (isnan(d) || isinf(d)) return NO;
            if (d == floor(d) && fabs(d) < 1e15) snprintf(tmp, sizeof tmp, "%lld", (long long)d);
            else { snprintf(tmp, sizeof tmp, "%.15g", d); if (strtod(tmp, NULL) != d) snprintf(tmp, sizeof tmp, "%.17g", d); }
        } else if (t && (t[0] == 'Q' || t[0] == 'L' || t[0] == 'I')) {
            snprintf(tmp, sizeof tmp, "%llu", [num unsignedLongLongValue]);
        } else {
            snprintf(tmp, sizeof tmp, "%lld", [num longLongValue]);
        }
        [out appendBytes:tmp length:strlen(tmp)];
        return YES;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        [out appendBytes:"{" length:1];
        BOOL first = YES;
        for (id k in obj) {
            if (![k isKindOfClass:[NSString class]]) return NO;
            if (!first) [out appendBytes:"," length:1];
            first = NO;
            TRJWriteString(out, k);
            [out appendBytes:":" length:1];
            if (!TRJWrite(out, [obj objectForKey:k], depth + 1)) return NO;
        }
        [out appendBytes:"}" length:1];
        return YES;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        [out appendBytes:"[" length:1];
        BOOL first = YES;
        for (id v in obj) {
            if (!first) [out appendBytes:"," length:1];
            first = NO;
            if (!TRJWrite(out, v, depth + 1)) return NO;
        }
        [out appendBytes:"]" length:1];
        return YES;
    }
    return NO;
}

static BOOL TRJValid(id obj, int depth) {
    if (depth > 512) return NO;
    if ([obj isKindOfClass:[NSString class]] || [obj isKindOfClass:[NSNull class]]) return YES;
    if ([obj isKindOfClass:[NSNumber class]]) { double d = [obj doubleValue]; return !isnan(d) && !isinf(d); }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        for (id k in obj) if (![k isKindOfClass:[NSString class]] || !TRJValid([obj objectForKey:k], depth + 1)) return NO;
        return YES;
    }
    if ([obj isKindOfClass:[NSArray class]]) { for (id v in obj) if (!TRJValid(v, depth + 1)) return NO; return YES; }
    return NO;
}

@implementation TRJSONPolyfill
+ (id)JSONObjectWithData:(NSData *)data options:(NSUInteger)opt error:(NSError **)error {
    if (error) *error = nil;
    if (![data length]) { if (error) *error = TRJSONError(@"No data", 0); return nil; }
    TRJReader r;
    r.start = r.p = [data bytes];
    r.end = r.p + [data length];
    if (r.end - r.p >= 3 && r.p[0] == 0xEF && r.p[1] == 0xBB && r.p[2] == 0xBF) r.p += 3; // BOM
    r.mutableContainers = (opt & 1) != 0;
    r.mutableLeaves = (opt & 2) != 0;
    r.err = nil;
    TRJSkip(&r);
    BOOL fragmentsOK = (opt & 4) != 0;
    if (!fragmentsOK && r.p < r.end && *r.p != '{' && *r.p != '[') { if (error) *error = TRJSONError(@"JSON text did not start with array or object", 0); return nil; }
    id v = nil;
    @autoreleasepool { v = [TRJValue(&r, 0) retain]; }
    if (v) {
        TRJSkip(&r);
        if (r.p < r.end) { [v release]; v = nil; r.err = @"Garbage at end"; }
    }
    if (!v && error) *error = TRJSONError(r.err ?: @"Invalid JSON", (NSUInteger)(r.p - r.start));
    return [v autorelease];
}
+ (id)JSONObjectWithStream:(NSInputStream *)stream options:(NSUInteger)opt error:(NSError **)error {
    NSMutableData *d = [NSMutableData data];
    uint8_t b[4096];
    if ([stream streamStatus] == NSStreamStatusNotOpen) [stream open];
    NSInteger n;
    while ((n = [stream read:b maxLength:sizeof b]) > 0) [d appendBytes:b length:(NSUInteger)n];
    return [self JSONObjectWithData:d options:opt error:error];
}
+ (NSData *)dataWithJSONObject:(id)obj options:(NSUInteger)opt error:(NSError **)error {
    if (error) *error = nil;
    NSMutableData *out = [NSMutableData data];
    if (!([obj isKindOfClass:[NSDictionary class]] || [obj isKindOfClass:[NSArray class]]) || !TRJWrite(out, obj, 0)) {
        if (error) *error = TRJSONError(@"Invalid object for JSON", 0);
        NSLog(@"[TubeReplacer] JSON write: invalid object (%@)", NSStringFromClass([obj class]));
        return nil;
    }
    return out;
}
+ (BOOL)isValidJSONObject:(id)obj {
    return ([obj isKindOfClass:[NSDictionary class]] || [obj isKindOfClass:[NSArray class]]) && TRJValid(obj, 0);
}
@end

Class TRJSONClass(void) {
    // iOS 5+: always the system's NSJSONSerialization; our reader / writer only stands in on iOS 4
    static Class c = Nil;
    if (!c) {
        Class sys = NSClassFromString(@"NSJSONSerialization");
        c = sys ?: [TRJSONPolyfill class];
        if (!sys) NSLog(@"[TubeReplacer] iOS 4: using the built-in JSON reader / writer");
    }
    return c;
}

#pragma mark - Methods iOS 4.3 lacks

static void TRAddIfMissing(Class cls, SEL sel, IMP imp, const char *types) {
    if (!cls || class_getInstanceMethod(cls, sel)) return;
    class_addMethod(cls, sel, imp, types);
}
static void TRAddClassIfMissing(Class cls, SEL sel, IMP imp, const char *types) {
    if (!cls || class_getClassMethod(cls, sel)) return;
    class_addMethod(object_getClass(cls), sel, imp, types);
}

// +[NSURLConnection sendAsynchronousRequest:queue:completionHandler:]
static void TRSendAsync(id self, SEL _cmd, NSURLRequest *request, NSOperationQueue *queue, void (^handler)(NSURLResponse *, NSData *, NSError *)) {
    NSURLRequest *req = [request copy];
    // no queue, or the main one (iOS 3 has no +mainQueue and no operation blocks): the handler runs on the main thread
    BOOL toMain = !queue || ![NSOperationQueue respondsToSelector:@selector(mainQueue)] || queue == [NSOperationQueue mainQueue]
                  || ![queue respondsToSelector:@selector(addOperationWithBlock:)];
    NSOperationQueue *q = [queue retain];
    void (^h)(NSURLResponse *, NSData *, NSError *) = handler ? Block_copy(handler) : nil;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSURLResponse *resp = nil; NSError *err = nil;
        NSData *data = nil;
#ifdef TR_HAVE_TLS
        // iOS 3 / 4 reach Google only with TLS 1.0: through the tweak's own TLS when it works
        if (TRTLSAvailable() && [[[[req URL] scheme] lowercaseString] isEqualToString:@"https"]) {
            NSInteger st = 0; NSDictionary *rh = nil; NSString *te = nil;
            data = TRTLSRequest([req HTTPMethod] ?: @"GET", [req URL], [req allHTTPHeaderFields], [req HTTPBody], [req timeoutInterval] > 0 ? [req timeoutInterval] : 30, &st, &rh, &te);
            if (data) resp = [[[TRTLSHTTPResponse alloc] initWithURL:[req URL] status:st headers:rh] autorelease];
        }
#endif
        if (!data) data = [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:&err];
        [resp retain]; [data retain]; [err retain];
        void (^fin)(void) = ^{
            if (h) h(resp, data, err);
            [resp release]; [data release]; [err release];
            if (h) Block_release(h);
            [q release]; [req release];
        };
        if (toMain) dispatch_async(dispatch_get_main_queue(), fin);
        else [q addOperationWithBlock:fin];
        [pool drain];
    });
}

// UIColor component getters
static BOOL TRColorRGBA(UIColor *c, CGFloat *r, CGFloat *g, CGFloat *b, CGFloat *a) {
    CGColorRef cg = [c CGColor];
    if (!cg) return NO;
    CGColorSpaceModel m = CGColorSpaceGetModel(CGColorGetColorSpace(cg));
    const CGFloat *k = CGColorGetComponents(cg);
    size_t n = CGColorGetNumberOfComponents(cg);
    if (m == kCGColorSpaceModelRGB && n >= 3) { *r = k[0]; *g = k[1]; *b = k[2]; *a = n > 3 ? k[3] : 1; return YES; }
    if (m == kCGColorSpaceModelMonochrome && n >= 1) { *r = *g = *b = k[0]; *a = n > 1 ? k[1] : 1; return YES; }
    return NO;
}
static BOOL TRGetRGBA(UIColor *self, SEL _cmd, CGFloat *r, CGFloat *g, CGFloat *b, CGFloat *a) {
    CGFloat R, G, B, A;
    if (!TRColorRGBA(self, &R, &G, &B, &A)) return NO;
    if (r) *r = R; if (g) *g = G; if (b) *b = B; if (a) *a = A;
    return YES;
}
static BOOL TRGetWhite(UIColor *self, SEL _cmd, CGFloat *w, CGFloat *a) {
    CGColorRef cg = [self CGColor];
    if (!cg || CGColorSpaceGetModel(CGColorGetColorSpace(cg)) != kCGColorSpaceModelMonochrome) return NO;
    const CGFloat *k = CGColorGetComponents(cg);
    size_t n = CGColorGetNumberOfComponents(cg);
    if (w) *w = k[0]; if (a) *a = n > 1 ? k[1] : 1;
    return YES;
}
static BOOL TRGetHSBA(UIColor *self, SEL _cmd, CGFloat *h, CGFloat *s, CGFloat *v, CGFloat *a) {
    CGFloat R, G, B, A;
    if (!TRColorRGBA(self, &R, &G, &B, &A)) return NO;
    CGFloat mx = MAX(R, MAX(G, B)), mn = MIN(R, MIN(G, B)), d = mx - mn, H = 0;
    if (d > 0) {
        if (mx == R) H = fmod((G - B) / d, 6);
        else if (mx == G) H = (B - R) / d + 2;
        else H = (R - G) / d + 4;
        H /= 6; if (H < 0) H += 1;
    }
    if (h) *h = H; if (s) *s = mx > 0 ? d / mx : 0; if (v) *v = mx; if (a) *a = A;
    return YES;
}

// modal presentation with a completion block
static void TRPresentVC(UIViewController *self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    [self presentModalViewController:vc animated:animated];
    if (completion) dispatch_async(dispatch_get_main_queue(), completion);
}
static void TRDismissVC(UIViewController *self, SEL _cmd, BOOL animated, void (^completion)(void)) {
    [self dismissModalViewControllerAnimated:animated];
    if (completion) dispatch_async(dispatch_get_main_queue(), completion);
}

// subscripting
static id TRArrSub(NSArray *self, SEL _cmd, NSUInteger i) { return [self objectAtIndex:i]; }
static void TRMArrSet(NSMutableArray *self, SEL _cmd, id o, NSUInteger i) {
    if (i == [self count]) [self addObject:o]; else [self replaceObjectAtIndex:i withObject:o];
}
static id TRDictSub(NSDictionary *self, SEL _cmd, id k) { return [self objectForKey:k]; }
static void TRMDictSet(NSMutableDictionary *self, SEL _cmd, id o, id k) {
    if (o) [self setObject:o forKey:k]; else [self removeObjectForKey:k];
}
static id TRFirstObject(NSArray *self, SEL _cmd) { return [self count] ? [self objectAtIndex:0] : nil; }
static id TRSelfWithMode(UIImage *self, SEL _cmd, NSInteger mode) { return self; }

__attribute__((constructor(101))) static void TRInstallIOS4Polyfills(void) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    // iOS 4 only (and only where really missing): on iOS 5 and later nothing here is added or changed.
    // Decided without touching UIKit (this runs while the app is still loading): NSJSONSerialization exists from iOS 5.
    if (!objc_getClass("NSJSONSerialization")) {
        TRAddClassIfMissing([NSURLConnection class], @selector(sendAsynchronousRequest:queue:completionHandler:), (IMP)TRSendAsync, "v@:@@@?");
        Class color = objc_getClass("UIColor");
        TRAddIfMissing(color, @selector(getRed:green:blue:alpha:), (IMP)TRGetRGBA, "c@:^f^f^f^f");
        TRAddIfMissing(color, @selector(getWhite:alpha:), (IMP)TRGetWhite, "c@:^f^f");
        TRAddIfMissing(color, @selector(getHue:saturation:brightness:alpha:), (IMP)TRGetHSBA, "c@:^f^f^f^f");
        Class vc = objc_getClass("UIViewController");
        TRAddIfMissing(vc, @selector(presentViewController:animated:completion:), (IMP)TRPresentVC, "v@:@c@?");
        TRAddIfMissing(vc, @selector(dismissViewControllerAnimated:completion:), (IMP)TRDismissVC, "v@:c@?");
        TRAddIfMissing([NSArray class], @selector(objectAtIndexedSubscript:), (IMP)TRArrSub, "@@:I");
        TRAddIfMissing([NSMutableArray class], @selector(setObject:atIndexedSubscript:), (IMP)TRMArrSet, "v@:@I");
        TRAddIfMissing([NSDictionary class], @selector(objectForKeyedSubscript:), (IMP)TRDictSub, "@@:@");
        TRAddIfMissing([NSMutableDictionary class], @selector(setObject:forKeyedSubscript:), (IMP)TRMDictSet, "v@:@@");
        TRAddIfMissing([NSArray class], @selector(firstObject), (IMP)TRFirstObject, "@@:");
        TRAddIfMissing(objc_getClass("UIImage"), @selector(imageWithRenderingMode:), (IMP)TRSelfWithMode, "@@:i");
    }
    [pool drain];
}
