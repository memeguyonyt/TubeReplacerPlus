#import "trc.h"
#import "common/SABR/TRMuxer.h"

NSString *TRCXMLEscape(NSString *s) {
    if (!s) return @"";
    NSMutableString *m = [NSMutableString stringWithString:s];
    [m replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, [m length])];
    [m replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, [m length])];
    [m replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, [m length])];
    [m replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, [m length])];
    // control characters are not allowed in XML
    NSMutableString *o = [NSMutableString stringWithCapacity:[m length]];
    for (NSUInteger i = 0; i < [m length]; i++) { unichar c = [m characterAtIndex:i]; if (c >= 0x20 || c == 9 || c == 10 || c == 13) [o appendFormat:@"%C", c]; }
    return o;
}

NSString *TRCURLEncode(NSString *s) {
    if (!s) return @"";
    return [(NSString *)CFURLCreateStringByAddingPercentEscapes(NULL, (CFStringRef)s, NULL, CFSTR("!*'();:@&=+$,/?#[]%"), kCFStringEncodingUTF8) autorelease];
}

NSString *TRCDecodeURL(NSString *s) {
    if (!s) return @"";
    NSString *p = [s stringByReplacingOccurrencesOfString:@"+" withString:@" "];
    NSString *d = [p stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    return d ?: p;
}

static NSDateFormatter *TRCFmt(void) {
    static NSDateFormatter *f = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        f = [[NSDateFormatter alloc] init];
        [f setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
        [f setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
        [f setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss.000'Z'"];
    });
    return f;
}
NSString *TRCISODate(NSDate *d) {
    NSString *s = nil;
    @synchronized (TRCFmt()) { s = [TRCFmt() stringFromDate:d ?: [NSDate dateWithTimeIntervalSince1970:0]]; }
    return s;
}

NSString *TRCISODuration(NSInteger sec) {
    if (sec < 0) sec = 0;
    NSInteger h = sec / 3600, m = (sec % 3600) / 60, s = sec % 60;
    NSMutableString *o = [NSMutableString stringWithString:@"PT"];
    if (h) [o appendFormat:@"%ldH", (long)h];
    if (m || h) [o appendFormat:@"%ldM", (long)m];
    [o appendFormat:@"%ldS", (long)s];
    return o;
}

NSDictionary *TRCQueryOf(NSURL *url, NSData *body) {
    NSMutableDictionary *q = [NSMutableDictionary dictionary];
    void (^parse)(NSString *) = ^(NSString *s) {
        for (NSString *kv in [s componentsSeparatedByString:@"&"]) {
            if (![kv length]) continue;
            NSRange r = [kv rangeOfString:@"="];
            NSString *k = r.location == NSNotFound ? kv : [kv substringToIndex:r.location];
            NSString *v = r.location == NSNotFound ? @"" : [kv substringFromIndex:r.location + 1];
            q[TRCDecodeURL(k)] = TRCDecodeURL(v);
        }
    };
    if ([url query]) parse([url query]);
    if ([body length]) {
        NSString *b = [[[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] autorelease];
        if ([b length] && [b rangeOfString:@"="].location != NSNotFound && ![b hasPrefix:@"{"] && ![b hasPrefix:@"["]) parse(b);
    }
    return q;
}

NSString *TRCJSONString(id obj) {
    if (!obj) return @"null";
    NSData *d = nil;
    @try { d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil]; } @catch (NSException *e) {}
    return d ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease] : @"null";
}

NSString *TRCRouteURLFor(NSString *vid, int height, int itag) {
    // Google style parameters: some clients read the expiry from the link (and rebuild the link from its parts)
    NSString *u = TRStreamRouteURLForHeight(vid, height);
    if (!u) return nil;
    return [u stringByAppendingFormat:@"%@expire=%ld&ratebypass=yes&itag=%d&source=youtube", [u rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&", (long)[[NSDate date] timeIntervalSince1970] + 21600, itag];
}
// the default link: the best quality up to 720p (a local HLS stream), the plain 360p stream when that cannot be made
NSString *TRCRouteURL(NSString *vid) { return TRCRouteURLFor(vid, 0, 18); }

NSString *TRCThumb(NSString *vid, NSString *name) { return [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/%@.jpg", vid, name ?: @"default"]; }


// Log to the system log and to a file the person can fetch: TubeReplacerClients.log in the app's Documents folder
// (or the shared locations when the app cannot write there).
#import "../common/TRFileLog.h"
static TRFileLogState *gTRLogState = NULL;
void TRCLogf(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    TRSyslogLine(msg);
    @try {
        static TRFileLogState *st = NULL;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ st = TRFileLogSetup(@"TubeReplacerClients.log", @[@"/var/mobile/Documents", @"/var/tmp"], 400000); });
        static NSString *app = nil;
        if (!app) { app = [([[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleIdentifier"] ?: @"?") copy]; }
        NSData *line = [[NSString stringWithFormat:@"%@ [%@] %@\n", [NSDate date], app, msg] dataUsingEncoding:NSUTF8StringEncoding];
        TRFileLogAppend(st, line);
        gTRLogState = st;
    } @catch (NSException *e) {}
    [msg release];
}
void TRLogFlushNow(void) { TRFileLogFlushNow(gTRLogState); }
