// trc_proto.m - the NSURLProtocol that answers the dead backends, and its registration
#import "trc.h"
#import <objc/runtime.h>
#import <substrate.h>
#import "common/SABR/TRMuxer.h"

enum { TRCNone = 0, TRCGDataK = 1, TRCInfoK, TRCWatchK, TRCTextK, TRCV3K, TRCCustomK, TRCAuthK, TRCGetVideoK, TRCIframeK };

static int TRCKindOf(NSURLRequest *req) {
    if ([NSURLProtocol propertyForKey:@"TRCSkip" inRequest:req]) return TRCNone;
    NSURL *u = [req URL];
    NSString *scheme = [[u scheme] lowercaseString];
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return TRCNone;
    NSString *host = [[u host] lowercaseString], *path = [u path] ?: @"";
    if (TRCAuthOwns(u)) return TRCAuthK;
    if ([host isEqualToString:@"gdata.youtube.com"] || [host isEqualToString:@"uploads.gdata.youtube.com"]) return TRCGDataK;
    if ([host isEqualToString:@"youtube.com"] || [host hasSuffix:@".youtube.com"] || [host isEqualToString:@"youtube.googleapis.com"]) {
        if ([path isEqualToString:@"/get_video_info"]) return TRCInfoK;
        if ([path isEqualToString:@"/get_video"]) return TRCGetVideoK;
        if ([path isEqualToString:@"/iframe_api"] || [path hasSuffix:@"/www-widgetapi.js"]) return TRCIframeK;
        if ([path isEqualToString:@"/watch"] && [[u query] rangeOfString:@"v="].location != NSNotFound) return TRCWatchK;
        if ([path hasPrefix:@"/embed/"] && [path length] > 7) return TRCWatchK;
        if ([path isEqualToString:@"/api/timedtext"]) return TRCTextK;
        return TRCNone;
    }
    if ([host isEqualToString:@"video.google.com"] && [path hasPrefix:@"/timedtext"]) return TRCTextK;
    if ([host isEqualToString:@"www.google.com"] && [path hasPrefix:@"/youtube/accounts/applelogin"]) return TRCCustomK; // MiTube's sign-in handshake
    if ([host isEqualToString:@"www.googleapis.com"] || [host isEqualToString:@"googleapis.com"]) {
        if ([path hasPrefix:@"/youtube/v3/"] || [path hasPrefix:@"/rpc"] || [path hasPrefix:@"/batch"]) return TRCV3K;
        return TRCNone;
    }
    if ([host hasSuffix:@"codebeam.com"]) return TRCCustomK;
    if ([host hasSuffix:@"ilegendsoft.com"]) return TRCCustomK;   // PlayTube Pro (TopRankApps): ad, tracking and cloud-parameter servers, answered at once so nothing waits on them
    if ([host isEqualToString:@"featureswitch1.appspot.com"] || [host isEqualToString:@"ytburlretriever.appspot.com"]) return TRCCustomK;   // MyTube 1.1 (netpowerapps): feature switch fetched synchronously at launch, and a media-url fallback server; both gone
    if ([host isEqualToString:@"213.8.5.154"] || [host hasSuffix:@"tfsiphoneapps.com"]) return TRCCustomK;   // iTube / PlayTube family: their dead control server, which blackholes and hangs the splash screen
    if ([host hasSuffix:@"mobixus.com"] && [[req HTTPMethod] isEqualToString:@"POST"]) return TRCCustomK; // iVideo / NetTube control server
    if ([host hasSuffix:@"creativeapis.com"] && [path rangeOfString:@"_split.php"].location != NSNotFound) return TRCCustomK;
    return TRCNone;
}

static NSData *TRCBodyOf(NSURLRequest *req) {
    if ([req HTTPBody]) return [req HTTPBody];
    NSInputStream *s = [req HTTPBodyStream];
    if (!s) return nil;
    NSMutableData *d = [NSMutableData data];
    [s open];
    uint8_t buf[4096];
    for (;;) { NSInteger n = [s read:buf maxLength:sizeof buf]; if (n <= 0) break; [d appendBytes:buf length:n]; }
    [s close];
    return d;
}

// the emulated reply for a request (nil when it is not ours / not handled); jsonp callbacks are applied
static NSDictionary *TRCReplyFor(NSURLRequest *req, NSData *body) {
    int kind = TRCKindOf(req);
    if (kind == TRCNone) return nil;
    NSDictionary *r = nil;
    TRCAuthPrepare(req);
    @try {
        NSURL *u = [req URL]; NSString *m = [req HTTPMethod] ?: @"GET";
        switch (kind) {
            case TRCGDataK: r = TRCHandleGData(u, m, body); break;
            case TRCInfoK: r = TRCHandleVideoInfo(u); break;
            case TRCWatchK: r = TRCHandleWatchPage(u); break;
            case TRCTextK: r = TRCHandleTimedText(u); break;
            case TRCV3K: r = TRCHandleV3(u, m, body); break;
            case TRCCustomK: r = TRCHandleCustom(u, m, body); break;
            case TRCAuthK: r = TRCHandleAuth(u, m, body); break;
            case TRCGetVideoK: r = TRCHandleGetVideo(u); break;
            case TRCIframeK: r = TRCHandleIframeApi(u); break;
        }
    } @catch (NSException *e) { TRCLog(@"handler threw %@ for %@", e, [req URL]); }
    TRCAuthSetActive(NO);
    TRCLog(@"reply kind=%d %@ %@ -> %@ (%lu bytes)", kind, [req HTTPMethod] ?: @"GET", [[req URL] absoluteString], r ? (r[@"status"] ?: @"200") : @"not handled", (unsigned long)[r[@"body"] length]);
    if (r && kind == TRCCustomK) { NSString *bs = [[[NSString alloc] initWithData:r[@"body"] ?: [NSData data] encoding:NSUTF8StringEncoding] autorelease]; TRCLog(@"  body: %@", [bs length] > 300 ? [bs substringToIndex:300] : bs); }
    if (!r) return nil;
    NSString *cb = TRCQueryOf([req URL], nil)[@"callback"];
    if ([cb length] && [r[@"type"] hasPrefix:@"application/json"]) {
        NSString *s = [NSString stringWithFormat:@"%@(%@);", cb, [[[NSString alloc] initWithData:r[@"body"] encoding:NSUTF8StringEncoding] autorelease]];
        NSMutableDictionary *m = [[r mutableCopy] autorelease]; m[@"body"] = [s dataUsingEncoding:NSUTF8StringEncoding]; r = m;
    }
    return r;
}

@interface TRCProtocol : NSURLProtocol
@end

@implementation TRCProtocol {
    NSThread *trcThread;
    NSString *trcMode;   // the run loop mode the load was started in (a synchronous request spins its thread in a private mode)
}
// the client (WebKit, NSURLConnection, ...) must be called from the thread that started the load
- (void)trcRun:(id)blk { void (^b)(void) = blk; b(); }
- (void)trcOnThread:(void (^)(void))b {
    if (!trcThread || [NSThread currentThread] == trcThread) { b(); return; }
    NSMutableArray *modes = [NSMutableArray arrayWithObjects:NSRunLoopCommonModes, NSDefaultRunLoopMode, @"NSURLConnectionRequestMode", nil];
    if (trcMode && ![modes containsObject:trcMode]) [modes addObject:trcMode];
    [self performSelector:@selector(trcRun:) onThread:trcThread withObject:[[b copy] autorelease] waitUntilDone:NO modes:modes];
}
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    int k = TRCKindOf(request);
    if (k == TRCNone) { // what else the app asks for (every host except ads, analytics and thumbnails, each address once): shows what is missing when something does not load
        static NSMutableSet *seen = nil; static int n = 0;
        NSString *h = [[[request URL] host] lowercaseString];
        if (h && ([[[request URL] scheme] hasPrefix:@"http"]) && ![h hasSuffix:@"gstatic.com"] && ![h hasSuffix:@"doubleclick.net"] && ![h hasSuffix:@"googlesyndication.com"] && ![h hasSuffix:@"admob.com"] && ![h hasSuffix:@"google-analytics.com"] && ![h hasSuffix:@"ytimg.com"] && ![NSURLProtocol propertyForKey:@"TRCSkip" inRequest:request]) {
            @synchronized ([NSNumber class]) {
                if (!seen) seen = [[NSMutableSet alloc] init];
                NSString *key = [[request URL] absoluteString];
                if (key && n < 400 && ![seen containsObject:key]) { [seen addObject:key]; n++; TRCLog(@"not handled: %@ %@", [request HTTPMethod] ?: @"GET", key); }
            }
        }
    }
    return k != TRCNone;
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }

- (void)startLoading {
    NSURLRequest *req = [self request];
    NSData *body = TRCBodyOf(req);
    trcThread = [[NSThread currentThread] retain];
    CFStringRef cm = CFRunLoopCopyCurrentMode(CFRunLoopGetCurrent());
    trcMode = cm ? [(NSString *)cm copy] : nil;
    if (cm) CFRelease(cm);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            NSDictionary *r = TRCReplyFor(req, body);
            if (r && r[@"location"]) {
                NSURL *to = [NSURL URLWithString:r[@"location"] relativeToURL:[req URL]];
                NSMutableURLRequest *nr = [NSMutableURLRequest requestWithURL:to cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:60];
                NSString *ua = [req valueForHTTPHeaderField:@"User-Agent"]; if (ua) [nr setValue:ua forHTTPHeaderField:@"User-Agent"];
                NSHTTPURLResponse *rr = [[[NSHTTPURLResponse alloc] initWithURL:[req URL] statusCode:302 HTTPVersion:@"HTTP/1.1" headerFields:@{ @"Location": [to absoluteString], @"Content-Length": @"0" }] autorelease];
                [self trcOnThread:^{ [[self client] URLProtocol:self wasRedirectedToRequest:nr redirectResponse:rr]; }];
                return;
            }
            if (!r) {
                // not something we emulate: fetch the real thing
                NSMutableURLRequest *pr = [[req mutableCopy] autorelease];
                [NSURLProtocol setProperty:@YES forKey:@"TRCSkip" inRequest:pr];
                NSURLResponse *resp = nil; NSError *err = nil;
                NSData *d = [NSURLConnection sendSynchronousRequest:pr returningResponse:&resp error:&err];
                [self trcOnThread:^{
                    if (!resp) { [[self client] URLProtocol:self didFailWithError:err ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorResourceUnavailable userInfo:nil]]; return; }
                    [[self client] URLProtocol:self didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
                    if ([d length]) [[self client] URLProtocol:self didLoadData:d];
                    [[self client] URLProtocolDidFinishLoading:self];
                }];
                return;
            }
            NSData *data = r[@"body"] ?: [NSData data];
            NSMutableDictionary *h = [NSMutableDictionary dictionary];
            h[@"Content-Type"] = r[@"type"] ?: @"text/plain";
            h[@"Content-Length"] = [NSString stringWithFormat:@"%lu", (unsigned long)[data length]];
            h[@"Access-Control-Allow-Origin"] = @"*";
            NSHTTPURLResponse *resp = [[[NSHTTPURLResponse alloc] initWithURL:[req URL] statusCode:[r[@"status"] integerValue] HTTPVersion:@"HTTP/1.1" headerFields:h] autorelease];
            [self trcOnThread:^{
                [[self client] URLProtocol:self didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
                if (![[req HTTPMethod] isEqualToString:@"HEAD"] && [data length]) [[self client] URLProtocol:self didLoadData:data];
                [[self client] URLProtocolDidFinishLoading:self];
            }];
        }
    });
}
- (void)stopLoading { [trcThread release]; trcThread = nil; [trcMode release]; trcMode = nil; }
@end

#pragma mark - NSURLSession configurations

static NSArray *(*orig_protocolClasses)(id, SEL);
static NSArray *tr_protocolClasses(id self, SEL _cmd) {
    NSArray *o = orig_protocolClasses ? orig_protocolClasses(self, _cmd) : nil;
    NSMutableArray *a = [NSMutableArray arrayWithObject:[TRCProtocol class]];
    if (o) [a addObjectsFromArray:o];
    return a;
}

#pragma mark - CFNetwork (ASIHTTPRequest and friends)

static CFHTTPMessageRef (*orig_CFHTTPMessageCreateRequest)(CFAllocatorRef, CFStringRef, CFURLRef, CFStringRef);
static CFHTTPMessageRef tr_CFHTTPMessageCreateRequest(CFAllocatorRef alloc, CFStringRef method, CFURLRef url, CFStringRef version) {
    if (url) {
        NSURL *u = (NSURL *)url;
        NSMutableURLRequest *probe = [NSMutableURLRequest requestWithURL:u];
        if (TRCKindOf(probe) != TRCNone) {
            NSString *loc = TRProxyURLFor(u);
            NSURL *lu = loc ? [NSURL URLWithString:loc] : nil;
            if (lu) { TRCLog(@"cfnetwork %@ -> local", u); return orig_CFHTTPMessageCreateRequest(alloc, method, (CFURLRef)lu, version); }
        }
    }
    return orig_CFHTTPMessageCreateRequest(alloc, method, url, version);
}

// Apps that talk CFNetwork directly (ASIHTTPRequest) switch SSL on for https URLs by setting stream properties. The request was redirected to our plain
// local server, so those properties would turn the connection into TLS and the local server would never answer: ignore them for the redirected streams.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static NSMutableSet *gLocalStreams = nil;
static CFReadStreamRef (*orig_CFReadStreamCreateForHTTPRequest)(CFAllocatorRef, CFHTTPMessageRef);
static CFReadStreamRef tr_CFReadStreamCreateForHTTPRequest(CFAllocatorRef alloc, CFHTTPMessageRef msg) {
    CFReadStreamRef s = orig_CFReadStreamCreateForHTTPRequest(alloc, msg);
    if (s) {
        BOOL local = NO;
        CFURLRef u = msg ? CFHTTPMessageCopyRequestURL(msg) : NULL;
        if (u) { NSURL *nu = (NSURL *)u; local = [[nu host] isEqualToString:@"127.0.0.1"] && [[nu path] hasPrefix:@"/x/"]; CFRelease(u); }
        NSValue *k = [NSValue valueWithPointer:s];
        @synchronized (gLocalStreams) { if (local) [gLocalStreams addObject:k]; else [gLocalStreams removeObject:k]; }
    }
    return s;
}
static Boolean (*orig_CFReadStreamSetProperty)(CFReadStreamRef, CFStringRef, CFTypeRef);
static Boolean tr_CFReadStreamSetProperty(CFReadStreamRef s, CFStringRef key, CFTypeRef val) {
    if (s && key && ([(NSString *)key isEqualToString:(NSString *)kCFStreamPropertySSLSettings] || [(NSString *)key isEqualToString:(NSString *)kCFStreamPropertySocketSecurityLevel])) {
        BOOL local; @synchronized (gLocalStreams) { local = [gLocalStreams containsObject:[NSValue valueWithPointer:s]]; }
        if (local) return true;
    }
    return orig_CFReadStreamSetProperty(s, key, val);
}
static void (*orig_CFReadStreamClose)(CFReadStreamRef);
static void tr_CFReadStreamClose(CFReadStreamRef s) {
    if (s) @synchronized (gLocalStreams) { [gLocalStreams removeObject:[NSValue valueWithPointer:s]]; }
    orig_CFReadStreamClose(s);
}
#pragma clang diagnostic pop

static NSDictionary *TRCProxyServe(NSString *method, NSString *url, NSDictionary *headers, NSData *body) {
    @autoreleasepool {
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
        [req setHTTPMethod:method];
        for (NSString *k in headers) if (![k isEqualToString:@"Host"] && ![k isEqualToString:@"Content-Length"]) [req setValue:headers[k] forHTTPHeaderField:k];
        NSDictionary *r = TRCReplyFor(req, body);
        if (r) return [r retain];   // released by the connection thread below is not possible; the leak is one small dictionary per request
        NSMutableURLRequest *pr = [[req mutableCopy] autorelease];
        if (body) [pr setHTTPBody:body];
        [NSURLProtocol setProperty:@YES forKey:@"TRCSkip" inRequest:pr];
        NSHTTPURLResponse *resp = nil;
        NSData *d = [NSURLConnection sendSynchronousRequest:pr returningResponse:&resp error:nil];
        if (!resp) return [@{ @"status": @502, @"type": @"text/plain", @"body": [NSData data] } retain];
        return [@{ @"status": @([resp statusCode]), @"type": [resp MIMEType] ?: @"application/octet-stream", @"body": d ?: [NSData data] } retain];
    }
}

#pragma mark - setup

// ProTube rebuilds a stream link as scheme://host/path?query from NSURL parts and drops the port, which the local stream server needs:
// for the local links the host then reads "127.0.0.1:<port>"
static NSString *(*orig_NSURLhost)(NSURL *, SEL);
static NSString *tr_NSURLhost(NSURL *self, SEL _cmd) {
    NSString *h = orig_NSURLhost(self, _cmd);
    @try {
        if ([h isEqualToString:@"127.0.0.1"]) {
            NSNumber *port = [self port];
            if (port && [[self path] hasPrefix:@"/r/"]) return [NSString stringWithFormat:@"127.0.0.1:%@", port];
        }
    } @catch (NSException *e) {}
    return h;
}

// ProTube upgrades every http:// stream link to https://, which the plain local stream server cannot answer: leave the local links alone
static NSString *(*orig_replaceOcc)(NSString *, SEL, NSString *, NSString *);
static NSString *tr_replaceOcc(NSString *self, SEL _cmd, NSString *target, NSString *repl) {
    if ([target isEqualToString:@"http://"] && [self hasPrefix:@"http://127.0.0.1"]) return self;
    return orig_replaceOcc(self, _cmd, target, repl);
}

// App Transport Security (iOS 9) refuses the plain http links of the local stream server: tell the system the app allows arbitrary loads
static NSDictionary *TRCATS(void) { return @{ @"NSAllowsArbitraryLoads": @YES, @"NSAllowsArbitraryLoadsInWebContent": @YES, @"NSAllowsArbitraryLoadsForMedia": @YES }; }
static CFTypeRef (*orig_CFBundleGetValue)(CFBundleRef, CFStringRef);
static CFTypeRef tr_CFBundleGetValue(CFBundleRef b, CFStringRef key) {
    if (key && CFStringCompare(key, CFSTR("NSAppTransportSecurity"), 0) == kCFCompareEqualTo && b == CFBundleGetMainBundle()) return (CFTypeRef)TRCATS();
    return orig_CFBundleGetValue(b, key);
}
static id (*orig_objectForInfo)(NSBundle *, SEL, NSString *);
static id tr_objectForInfo(NSBundle *self, SEL _cmd, NSString *key) {
    if ([key isEqualToString:@"NSAppTransportSecurity"] && self == [NSBundle mainBundle]) return TRCATS();
    return orig_objectForInfo(self, _cmd, key);
}
static NSDictionary *(*orig_infoDictionary)(NSBundle *, SEL);
static NSDictionary *tr_infoDictionary(NSBundle *self, SEL _cmd) {
    NSDictionary *d = orig_infoDictionary(self, _cmd);
    if (self != [NSBundle mainBundle] || d[@"NSAppTransportSecurity"]) return d;
    NSMutableDictionary *m = [[d mutableCopy] autorelease]; m[@"NSAppTransportSecurity"] = TRCATS();
    return m;
}

// Media played by the system (mediaserverd) reads the app's Info.plist from disk: the hooks above cannot reach it. Write the ATS exception into the plist itself
// (takes effect from the next launch of the app; silently skipped when the app bundle is read only).
static void TRCPatchInfoPlist(void) {
    @try {
        NSString *path = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Info.plist"];
        NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!d) return;
        NSDictionary *ats = d[@"NSAppTransportSecurity"];
        if ([ats[@"NSAllowsArbitraryLoads"] boolValue] && [ats[@"NSAllowsArbitraryLoadsForMedia"] boolValue]) return;
        d[@"NSAppTransportSecurity"] = TRCATS();
        NSError *err = nil;
        NSData *out = [NSPropertyListSerialization dataWithPropertyList:d format:NSPropertyListBinaryFormat_v1_0 options:0 error:&err];
        BOOL ok = out && [out writeToFile:path atomically:YES];
        TRCLog(@"ATS exception written to Info.plist: %@ (%@) - restart the app once", ok ? @"yes" : @"no", ok ? @"" : (err ?: @"bundle not writable"));
    } @catch (NSException *e) {}
}

extern void (*TRMuxLogHook)(NSString *);
static void TRCMuxLog(NSString *line) { TRCLog(@"%@", line); }

__attribute__((constructor)) static void TRCInit(void) {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        TRCLog(@"loaded in %@", bid);
        [NSURLProtocol registerClass:[TRCProtocol class]];
        if ([bid isEqualToString:@"de.j-gessner.protube2"]) TRCPatchInfoPlist();
        if ([bid hasPrefix:@"de.j-gessner."]) {
            MSHookMessageEx([NSURL class], @selector(host), (IMP)tr_NSURLhost, (IMP *)&orig_NSURLhost);
            MSHookMessageEx([NSString class], @selector(stringByReplacingOccurrencesOfString:withString:), (IMP)tr_replaceOcc, (IMP *)&orig_replaceOcc);
        }
        Class cfg = NSClassFromString(@"NSURLSessionConfiguration");
        if (cfg) {
            id inst = [cfg performSelector:@selector(defaultSessionConfiguration)];
            Class real = inst ? [inst class] : cfg;
            MSHookMessageEx(real, @selector(protocolClasses), (IMP)tr_protocolClasses, (IMP *)&orig_protocolClasses);
        }
        MSHookFunction((void *)CFHTTPMessageCreateRequest, (void *)tr_CFHTTPMessageCreateRequest, (void **)&orig_CFHTTPMessageCreateRequest);
        gLocalStreams = [[NSMutableSet alloc] init];
        MSHookFunction((void *)CFReadStreamCreateForHTTPRequest, (void *)tr_CFReadStreamCreateForHTTPRequest, (void **)&orig_CFReadStreamCreateForHTTPRequest);
        MSHookFunction((void *)CFReadStreamSetProperty, (void *)tr_CFReadStreamSetProperty, (void **)&orig_CFReadStreamSetProperty);
        MSHookFunction((void *)CFReadStreamClose, (void *)tr_CFReadStreamClose, (void **)&orig_CFReadStreamClose);
        TRMuxLogHook = TRCMuxLog;
        MSHookFunction((void *)CFBundleGetValueForInfoDictionaryKey, (void *)tr_CFBundleGetValue, (void **)&orig_CFBundleGetValue);
        MSHookMessageEx([NSBundle class], @selector(objectForInfoDictionaryKey:), (IMP)tr_objectForInfo, (IMP *)&orig_objectForInfo);
        MSHookMessageEx([NSBundle class], @selector(infoDictionary), (IMP)tr_infoDictionary, (IMP *)&orig_infoDictionary);
        TRSetProxyHandler(^NSDictionary *(NSString *method, NSString *url, NSDictionary *headers, NSData *body) {
            return [TRCProxyServe(method, url, headers, body) autorelease];
        });
        static NSMutableDictionary *last = nil;
        last = [[NSMutableDictionary alloc] init];
        {   // the "Other YouTube apps quality" setting (360 = the plain stream as before)
            NSDictionary *pr = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist"];
            id q = pr[@"ClientsQuality"];
            TRSetRouteQuality([q respondsToSelector:@selector(intValue)] ? [q intValue] : 360);
        }
        TRSetStreamResolver(^NSDictionary *(NSString *vid) {
            NSDate *prev; @synchronized (last) { prev = last[vid]; last[vid] = [NSDate date]; }
            if (prev && [[NSDate date] timeIntervalSinceDate:prev] > 5) TRCForgetPlayer(vid);   // a refresh after the link stopped working
            NSDictionary *s = TRCStreamFor(vid);
            TRCLog(@"resolve %@ -> %@", vid, s[@"url"] ? @"stream" : (s[@"error"] ?: @"none"));
            return s[@"url"] ? s : nil;
        });
    }
}
